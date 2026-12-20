#!/usr/bin/env python3
"""secret-sync: materialize values from an encrypted local config into the
files that machine-gated services read.

Everything (machine -> keys, key -> target files, formats) comes from the
config file passed via --config; nothing is hardcoded here. The backend CLI
name is the only external knowledge and it is overridable for tests.

Modes:
  sync        (default) fetch from the backend, write target files
  --if-stale  offline check first; fetch+write only when --verify would fail
  --check     fetch, compare parsed values, report drift, never write
  --verify    fully offline: every declared target exists, is 0600 and
              contains every declared key name; non-zero on failure
  --dry-run   names only, no fetch, no write
Flags:
  --machine <name>   override machine selection (hook passes the chezmoi
                     data value; hostnames change when a VM moves)
  --config <path>    config file (default: <tool dir>/config.toml)
  --target <path>    restrict the run to one target file
  --verbose          names plus sha256 prefixes only, never values

Sync is never implicit: no mode here runs during `chezmoi apply`; the hook
only calls --verify. Unit and end-to-end tests live under tests/ in the repo
and run in CI.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

LOG_PREFIX = "==> [secret-sync]"
STATE_SUBDIR = "secret-sync"

# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------
LINEBREAK_RE = re.compile(r"[\n\r\v\f\u2028\u2029\x85\u001c-\u001e]")


def reject_unwritable_lines(value: str, secret: str) -> str:
    """Merge functions iterate splitlines()-separable characters; a value
    holding any of them would corrupt the file on the next read."""
    if LINEBREAK_RE.search(value):
        die(f"value for '{secret}' contains a line separator; refusing to write")
    return value


def log(msg: str) -> None:
    print(f"{LOG_PREFIX} {msg}")


def warn(msg: str) -> None:
    print(f"{LOG_PREFIX} WARNING: {msg}", file=sys.stderr)


def die(msg: str, code: int = 1) -> None:
    print(f"{LOG_PREFIX} ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


def sha_prefix(data: bytes) -> str:
    """12 hex chars: enough to correlate runs, useless for reconstruction."""
    return hashlib.sha256(data).hexdigest()[:12]


def parse_mode(value) -> int:
    """Config modes are digits read as octal, like chmod (600 = 0o600)."""
    return int(str(value), 8)


# ---------------------------------------------------------------------------
# config
# ---------------------------------------------------------------------------
class Config:
    def __init__(self, path: Path):
        self.path = path
        try:
            with open(path, "rb") as fh:
                self.raw = tomllib.load(fh)
        except tomllib.TOMLDecodeError as exc:
            die(f"config {path} is not valid TOML: {exc}")
        self.machines: dict[str, list[str]] = {
            name: [str(k) for k in sect.get("keys", [])]
            for name, sect in self.raw.get("machines", {}).items()
        }
        self.keys: dict[str, dict] = self.raw.get("keys", {})

    def key_names_for(self, machine: str) -> list[str]:
        return self.machines.get(machine, [])

    def key_spec(self, key: str) -> dict:
        return self.keys.get(key, {})

    def known_machines(self) -> list[str]:
        return sorted(self.machines)


# ---------------------------------------------------------------------------
# dotenv format: KEY=quote(value) lines, optional `export ` prefix.
# Merge rules: parsed-equal keeps the original line byte for byte; a change
# replaces in place preserving `export ` and position; missing appends; later
# duplicates are dropped; unmanaged lines untouched.
# ---------------------------------------------------------------------------
SAFE_RE = re.compile(r"^[A-Za-z0-9_@/:+.,=%^~-]+$")


def dotenv_needs_quotes(value: str) -> bool:
    return value == "" or value.isdigit() or SAFE_RE.match(value) is None


def dotenv_quote(value: str) -> str:
    if dotenv_needs_quotes(value):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    return value


def dotenv_parse_line(line: str) -> tuple[str | None, str | None, bool]:
    """-> (key, parsed_value, had_export); (None, None, False) if not KV."""
    stripped = line.strip()
    had_export = False
    if stripped.startswith("export "):
        had_export = True
        stripped = stripped[len("export "):]
    m = re.match(r"^([A-Za-z_][A-Za-z0-9_.-]*)\s*=\s?(.*)$", stripped)
    if not m:
        return None, None, False
    key, raw = m.group(1), m.group(2)
    if raw.startswith('"') and raw.endswith('"') and len(raw) >= 2:
        # one left-to-right pass: backslash-n -> newline, backslash-quote ->
        # quote, double-backslash -> backslash. Chained .replace() calls
        # decode a literal backslash+n twice and break write/read round-trips.
        val = re.sub(r'\\(["\\n])',
                     lambda mm: {'"': '"', '\\': '\\',
                                 'n': '\n'}[mm.group(1)],
                     raw[1:-1])
    elif raw.startswith("'") and raw.endswith("'") and len(raw) >= 2:
        val = raw[1:-1]
    else:
        # strip trailing inline comment and whitespace
        val = raw.split("#", 1)[0].strip()
    return key, val, had_export


def dotenv_render(key: str, value: str, had_export: bool) -> str:
    prefix = "export " if had_export else ""
    return f"{prefix}{key}={dotenv_quote(value)}"


def dotenv_merge(text: str, key: str, value: str) -> tuple[str, bool, bool, int | None]:
    """-> (new_text, found, duplicate_removed, first_line_position).

    Operates on LOGICAL lines: a quoted multiline value (open quote at end
    of line continues) is one unit and its interior is never mistaken for
    separate assignments."""
    out: list[str] = []
    first_pos: int | None = None
    pos_running = 0
    dup = False
    lines = text.splitlines()
    consumed = 0
    for start, end in _logical_lines(text, dotenv_parse_line, "#"):
        out.extend(lines[consumed:start])
        consumed = end
        pos_running += 1
        line = lines[start]
        k, parsed, had_export = dotenv_parse_line(line)
        if k == key:
            if first_pos is None:
                first_pos = pos_running
                # unchanged parsed value: keep the original lines byte for
                # byte (quote-style churn is not a change)
                if parsed == value:
                    out.extend(lines[start:end])
                else:
                    out.append(dotenv_render(key, value, had_export))
            else:
                dup = True  # drop later duplicates
            continue
        out.extend(lines[start:end])
    out.extend(lines[consumed:])
    found = first_pos is not None
    if not found:
        out.append(dotenv_render(key, value, False))
        first_pos = pos_running + 1
    return "\n".join(out) + ("\n" if out else ""), found, dup, first_pos


# ---------------------------------------------------------------------------
# fish format: set -gx KEY 'value'  (\ and ' escaped inside single quotes)
# ---------------------------------------------------------------------------
FISH_SET_RE = re.compile(r"^\s*set\s+-gx\s+([A-Za-z_][A-Za-z0-9_-]*)\s+(.*)$")


def fish_quote(value: str) -> str:
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"


def fish_parse_line(line: str) -> tuple[str | None, str | None]:
    m = FISH_SET_RE.match(line)
    if not m:
        return None, None
    raw = m.group(2).strip()
    if raw.startswith("'") and raw.endswith("'") and len(raw) >= 2:
        return m.group(1), raw[1:-1].replace("\\'", "'").replace("\\\\", "\\")
    return m.group(1), raw


def fish_merge(text: str, key: str, value: str) -> tuple[str, bool, bool]:
    return _kv_merge(text, key, f"set -gx {key} {fish_quote(value)}",
                     fish_parse_line)


# ---------------------------------------------------------------------------
# systemd-env format: KEY=value; systemd EnvironmentFile quoting (quotes
# strip; we emit double quotes only when the value needs them)
# ---------------------------------------------------------------------------
def systemd_quote(value: str) -> str:
    # backslash and single-quote force quoting too: systemd would read an
    # unquoted a\b as escape-ab, and KEY='abc' strips the quotes entirely
    if value == "" or any(c in value for c in ' \t"\'\\'):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    return value


def systemd_parse_line(line: str) -> tuple[str | None, str | None]:
    m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_.-]*)\s*=\s?(.*)$", line)
    if not m:
        return None, None
    raw = m.group(2)
    if raw.startswith('"') and raw.endswith('"') and len(raw) >= 2:
        return m.group(1), raw[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    if raw.startswith("'") and raw.endswith("'") and len(raw) >= 2:
        return m.group(1), raw[1:-1]
    # systemd EnvironmentFile strips only WHOLE comment lines; an inline
    # "# note" is data the service will receive, so it must stay
    return m.group(1), raw.strip()


def systemd_merge(text: str, key: str, value: str) -> tuple[str, bool, bool]:
    return _kv_merge(text, key, f"{key}={systemd_quote(value)}",
                     systemd_parse_line)


def inline_comment_char(fmt: str) -> str | None:
    """Character starting an inline comment for a format, if any.
    Only dotenv strips trailing "# ..." comments; fish and systemd treat
    '#' as value data (systemd strips whole-line comments only)."""
    return "#" if fmt == "dotenv" else None


def _logical_lines(text: str, parse,
                   comment_char: str | None = None) -> list[tuple[int, int]]:
    """Group physical lines into logical assignments, format-aware:
    - full-line comments (parse() returns no key) start a new group and can
      never continue a multiline value
    - a line ending inside an open quote continues onto the next line
    - comment_char: inline-comment marker ('#' for dotenv): everything from
      there on is not value data and cannot open a quote (Greptile: the
      apostrophe in KEY=old # don't edit must not start a multiline group
      that swallows the NEXT assignment)
    Returns (start_idx, end_idx) pairs, end exclusive."""
    groups: list[tuple[int, int]] = []
    start = None
    quote: str | None = None
    lines = text.splitlines()
    for i, line in enumerate(lines):
        is_comment = parse(line)[0] is None
        if quote is None:
            start = i
            quote = None if is_comment else _open_quote(line,
                                                        comment_char=comment_char)
        else:
            quote = _open_quote(line, quote, comment_char=comment_char)
        if quote is None and start is not None:
            groups.append((start, i + 1))
            start = None
    if start is not None:
        groups.append((start, len(lines)))  # unterminated tail
    return groups


def _open_quote(line: str, quote: str | None = None,
                comment_char: str | None = None) -> str | None:
    """Quote char still open after consuming line, or None."""
    i = 0
    while i < len(line):
        ch = line[i]
        if ch == "\\":
            i += 2  # skip escaped character
            continue
        if quote:
            if ch == quote:
                quote = None
        else:
            if comment_char and ch == comment_char:
                break  # inline comment: rest of line is not value data
            if ch in ('"', "'"):
                quote = ch
        i += 1
    return quote


def _kv_merge(text: str, key: str, rendered: str, parse,
              comment_char: str | None = None) -> tuple[str, bool, bool]:
    """Shared merge over LOGICAL lines: quoted multiline values are one
    unit and are never mistaken for separate assignments (Greptile: a
    'KEY=inside' fragment inside OTHER="..." must not be rewritten)."""
    lines = text.splitlines()
    out: list[str] = []
    found = dup = False
    consumed = 0
    for start, end in _logical_lines(text, parse, comment_char):
        out.extend(lines[consumed:start])
        consumed = end
        k, _ = parse(lines[start])
        if k == key:
            if not found:
                found = True
                out.append(rendered)
            else:
                dup = True
            continue
        out.extend(lines[start:end])
    out.extend(lines[consumed:])
    if not found:
        out.append(rendered)
    return "\n".join(out) + ("\n" if out else ""), found, dup


FORMATS = ("dotenv", "fish", "raw", "systemd-env")


def format_for(path: Path, explicit: str | None) -> str:
    if explicit:
        return explicit
    name = path.name
    if name.endswith(".fish"):
        return "fish"
    if name.endswith(".txt"):
        return "raw"
    return "dotenv"


# ---------------------------------------------------------------------------
# filesystem helpers
# ---------------------------------------------------------------------------
def resolve_target(p: str) -> Path:
    return Path(os.path.expanduser(p))


def refuse_escaping_symlink(path: Path) -> None:
    """Targets must stay under $HOME even if a symlink redirects them.

    Checks the final component AND every existing parent: a directory
    symlink (e.g. ~/.config/example -> /somewhere) must not become a
    secret-write path either.
    """
    home = Path.home()
    # deepest existing ancestor; anything above it does not exist yet and
    # therefore cannot be a symlink
    probe = path
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    for candidate in (path, probe):
        if candidate.is_symlink():
            resolved = candidate.resolve()
            if resolved != home and home not in resolved.parents:
                die(f"target {path} is a symlink escaping $HOME; "
                    f"refusing to write")


def atomic_write(path: Path, content: str, mode: int) -> bool:
    """Write only when content/mode differ. Returns True if bytes changed."""
    refuse_escaping_symlink(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        if path.read_bytes() == content.encode():
            cur_mode = stat.S_IMODE(path.stat().st_mode)
            if cur_mode != mode:
                os.chmod(path, mode)
                log(f"CHMOD-ONLY {path}")
            else:
                log(f"UNCHANGED {path}")
            return False
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".secret-sync.")
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(content)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError:
        # never leave a plaintext temp copy beside the target
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


class Lock:
    """Serializes concurrent runs via flock on a state-dir lockfile."""

    def __init__(self, state_root: Path):
        state_root.mkdir(parents=True, exist_ok=True)
        self.path = state_root / "lock"
        self.handle = open(self.path, "w")

    def __enter__(self):
        try:
            fcntl.flock(self.handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            die("another secret-sync run holds the lock; exiting")
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.handle, fcntl.LOCK_UN)
        self.handle.close()
        return False


# ---------------------------------------------------------------------------
# state sidecar: KEY\ttarget-path lines. Records only keys this tool wrote,
# so prune never touches hand-added keys.
# ---------------------------------------------------------------------------
class State:
    def __init__(self, state_root: Path, machine: str):
        self.dir = state_root / STATE_SUBDIR
        self.dir.mkdir(parents=True, exist_ok=True)
        self.path = self.dir / f"{machine}.keys"

    def _rewrite(self, lines: list[str]) -> None:
        """Replace the sidecar atomically; a torn write must never destroy
        cleanup records for previously synced keys."""
        fd, tmp = tempfile.mkstemp(dir=str(self.dir), prefix=".state.")
        try:
            with os.fdopen(fd, "w") as fh:
                fh.write("\n".join(lines) + ("\n" if lines else ""))
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    def record(self, key: str,
               target_formats: dict[str, str | list[str]],
               extend: bool = False) -> None:
        """Record cleanup paths and the format(s) each was written with.

        extend=False replaces the record (callers passing a complete map);
        extend=True merges with existing paths so a target skipped by
        --target keeps its record (and formats) until actually cleaned.
        """
        if extend:
            merged = self.entries().get(key, {})
            for p, f in target_formats.items():
                merged.setdefault(p, [])
                for one in ([f] if isinstance(f, str) else f):
                    if one and one not in merged[p]:
                        merged[p] = merged[p] + [one]
            target_formats = merged
        if not target_formats:
            return
        rows = ["fmt-v2"]
        for p, fmts in sorted(target_formats.items()):
            if isinstance(fmts, str):
                fmts = [fmts]
            for f in (fmts or [""]):
                rows.extend([p, f])
        kept = self._lines_without(key)
        kept.append("\t".join([key, *rows]))
        self._rewrite(kept)

    def drop(self, key: str) -> None:
        self._rewrite(self._lines_without(key))

    def entries(self) -> dict[str, dict[str, list[str]]]:
        """key -> {path: [formats that path was written with]}.

        Record layout v2: one row per key as
        KEY TAB fmt-v2 TAB path TAB fmt TAB path TAB fmt...
        An empty fmt means the format is unknown; cleanup then infers
        from the filename. v1 rows (KEY TAB path TAB path...) have no
        fmt-v2 marker and parse as bare paths.
        """
        if not self.path.exists():
            return {}
        out: dict[str, dict[str, list[str]]] = {}
        for ln in self.path.read_text().splitlines():
            parts = ln.split("\t")
            if len(parts) < 2:
                continue
            key, rest = parts[0], parts[1:]
            rec: dict[str, list[str]] = {}
            if rest[0] == "fmt-v2":
                pairs = rest[1:]
                for i in range(0, len(pairs), 2):
                    path = pairs[i]
                    fmt = pairs[i + 1] if i + 1 < len(pairs) else ""
                    rec.setdefault(path, [])
                    if fmt and fmt not in rec[path]:
                        rec[path].append(fmt)
            else:
                # v1 row: bare paths, no formats recorded
                for p in rest:
                    rec.setdefault(p, [])
            out[key] = rec
        return out

    def _lines_without(self, key: str) -> list[str]:
        if not self.path.exists():
            return []
        return [ln for ln in self.path.read_text().splitlines()
                if ln.split("\t", 1)[0] != key]


# ---------------------------------------------------------------------------
# backend: one list call per run (rate-limit friendly), indexed by name and id
# ---------------------------------------------------------------------------
class Backend:
    def __init__(self, cli: str):
        self.cli = cli
        self._index: dict[str, dict] | None = None
        # optional token file (documented setup); passed to the CLI via
        # BWS_ACCESS_TOKEN so the documented flow actually works
        self.token_file = Path.home() / ".config/bws/token"

    def _child_env(self) -> dict[str, str]:
        env = dict(os.environ)
        if "BWS_ACCESS_TOKEN" not in env and self.token_file.is_file():
            token = self.token_file.read_text().strip()
            if token:
                env["BWS_ACCESS_TOKEN"] = token
        return env

    def _fetch(self) -> dict[str, dict]:
        if self._index is not None:
            return self._index
        try:
            proc = subprocess.run(
                [self.cli, "secret", "list", "--output", "json"],
                capture_output=True, text=True, check=True,
                env=self._child_env())
        except (FileNotFoundError, subprocess.CalledProcessError):
            self._token_hint()
        index: dict[str, dict] = {}
        dupe_names: set[str] = set()
        try:
            for obj in json.loads(proc.stdout):
                for lookup in (obj.get("key"), obj.get("id")):
                    if not lookup:
                        continue
                    prev = index.get(lookup)
                    if prev is not None and prev.get("id") != obj.get("id"):
                        # two different secrets answering the same name (or
                        # id): ambiguous, refusing beats guessing wrong
                        dupe_names.add(lookup)
                    index[lookup] = obj
        except json.JSONDecodeError:
            die("backend returned unparsable JSON; check CLI output")
        if dupe_names:
            die("backend listing has multiple secrets with the same "
                f"name/id: {', '.join(sorted(dupe_names))}; "
                "select the intended one by its explicit id in the config "
                '(secret = "<id>")')
        self._index = index
        return index

    @staticmethod
    def _token_hint() -> None:
        print(
            f"{LOG_PREFIX} ERROR: backend unreachable or token missing.\n"
            f"{LOG_PREFIX} create the machine-account token by hand:\n"
            f"{LOG_PREFIX}   mkdir -p ~/.config/bws && chmod 700 ~/.config/bws\n"
            f"{LOG_PREFIX}   $EDITOR ~/.config/bws/token        # paste the token, then: chmod 600 ~/.config/bws/token\n"
            f"{LOG_PREFIX} then re-run the same command that failed.",
            file=sys.stderr)
        sys.exit(1)

    def value_of(self, secret: str) -> str:
        obj = self._fetch().get(secret)
        if obj is None or obj.get("value") is None:
            die(f"secret '{secret}' not found in backend listing")
        val = obj["value"]
        if "\n" in val:
            die(f"value for '{secret}' contains a newline; refusing to write")
        return reject_unwritable_lines(val, secret)


# ---------------------------------------------------------------------------
# apply: fetch value, merge or render, write atomically
# ---------------------------------------------------------------------------
def merge_into(text: str, key: str, value: str, fmt: str) -> tuple[str, bool, bool]:
    if fmt == "dotenv":
        merged, found, dup, _ = dotenv_merge(text, key, value)
        return merged, found, dup
    if fmt == "fish":
        return fish_merge(text, key, value)
    if fmt == "systemd-env":
        return systemd_merge(text, key, value)
    die(f"unknown format {fmt}")


def parser_for(fmt: str):
    """2-tuple (key, value) line parser for the format."""
    if fmt == "fish":
        return fish_parse_line
    if fmt == "systemd-env":
        return systemd_parse_line
    return lambda ln: dotenv_parse_line(ln)[:2]


def group_keys_for(fmt: str, text: str) -> list[str]:
    """Key names of whole logical assignments in text, for the given format.
    verify/check/prune must reason about whole units, not physical lines."""
    parse = parser_for(fmt)
    cc = inline_comment_char(fmt)
    lines = text.splitlines()
    keys = []
    for start, _end in _logical_lines(text, parse, cc):
        k, _ = parse(lines[start])
        if k:
            keys.append(k)
    return keys


def prune_line_kept(fmt: str, text: str, key: str) -> str:
    """Remove whole assignments named `key` from text (format-aware);
    quoted multiline interiors are never touched."""
    parse = parser_for(fmt)
    cc = inline_comment_char(fmt)
    lines = text.splitlines()
    out: list[str] = []
    consumed = 0
    for start, end in _logical_lines(text, parse, cc):
        out.extend(lines[consumed:start])
        consumed = end
        k, _ = parse(lines[start])
        if k == key:
            continue  # drop this whole unit
        out.extend(lines[start:end])
    out.extend(lines[consumed:])
    return "\n".join(out) + ("\n" if out else "")


def parse_line_for(fmt: str, line: str) -> tuple[str | None, str | None]:
    if fmt == "fish":
        return fish_parse_line(line)
    if fmt == "systemd-env":
        return systemd_parse_line(line)
    k, v, _ = dotenv_parse_line(line)
    return k, v


def apply_kv(backend: Backend, cfg: Config, key: str, target: Path,
             fmt: str, mode: int, verbose: bool) -> None:
    value = backend.value_of(cfg.key_spec(key).get("secret", key))
    if fmt == "raw":
        changed = atomic_write(target, value + "\n", mode)
    else:
        text = target.read_text() if target.exists() else ""
        merged, _, dup = merge_into(text, key, value, fmt)
        if dup:
            warn(f"duplicate key {key} in {target}: "
                 f"first occurrence updated, later ones removed")
        changed = atomic_write(target, merged, mode)
    if verbose and changed:
        log(f"  written sha256:{sha_prefix(target.read_bytes())}")


# ---------------------------------------------------------------------------
# mode handlers
# ---------------------------------------------------------------------------
def require_machine(cfg: Config, machine: str | None) -> str:
    known = ", ".join(cfg.known_machines())
    if not machine:
        die("no machine selected: pass --machine <name> (the hook passes the "
            f"data value); config knows these machines: {known}")
    if machine not in cfg.machines:
        die(f"machine '{machine}' is not in the config; "
            f"known machines: {known}")
    return machine


def cmd_verify(cfg: Config, machine: str, only: Path | None) -> int:
    """Fully offline: targets exist, mode matches, key name present."""
    bad = False
    matched = False
    for key in cfg.key_names_for(machine):
        spec = cfg.key_spec(key)
        mode = parse_mode(spec.get("mode", 600))
        for tf in spec.get("files", []):
            target = resolve_target(tf)
            if only and target != only:
                continue
            matched = True
            fmt = format_for(target, spec.get("format"))
            if not target.exists():
                log(f"MISSING target {target} (key {key})")
                bad = True
                continue
            cur_mode = stat.S_IMODE(target.stat().st_mode)
            if cur_mode != mode:
                log(f"WRONG-MODE {target} has {cur_mode:o}, want {mode:o}")
                bad = True
                continue
            if fmt == "raw":
                log(f"OK {target} (raw, mode {cur_mode:o})")
                continue
            text = target.read_text()
            if key in group_keys_for(fmt, text):
                log(f"OK {target} contains {key} (mode {cur_mode:o})")
            else:
                log(f"MISSING key {key} in {target}")
                bad = True
    if only and not matched:
        # the requested path matches no configured target: likely a typo or
        # a stale path; never report success in that case
        die(f"--target {only} matches no configured target for machine "
            f"'{machine}'", code=2)
    if bad:
        tool_hint = (f"{Path(__file__).resolve()} sync --machine {machine}")
        if only:
            tool_hint += f" --target {only}"
        print(f"{LOG_PREFIX} run: {tool_hint}")
        return 1
    log("verify: all declared targets present")
    return 0


def cmd_dry_run(cfg: Config, machine: str, only: Path | None) -> int:
    for key in cfg.key_names_for(machine):
        spec = cfg.key_spec(key)
        for tf in spec.get("files", []):
            target = resolve_target(tf)
            if only and target != only:
                continue
            fmt = format_for(target, spec.get("format"))
            log(f"WOULD-WRITE {target} <- {key} ({fmt})")
    return 0


def keys_in_scope(cfg: Config, machine: str,
                  only: Path | None) -> list[str]:
    """Machine keys whose target list intersects the --target filter."""
    keys = cfg.key_names_for(machine)
    if not only:
        return keys
    return [k for k in keys
            if any(resolve_target(tf) == only
                   for tf in cfg.key_spec(k).get("files", []))]


def fetch_values(backend: Backend, cfg: Config, machine: str,
                 verbose: bool, keys: list[str] | None = None) -> dict[str, str]:
    values: dict[str, str] = {}
    for key in (keys if keys is not None else cfg.key_names_for(machine)):
        val = backend.value_of(cfg.key_spec(key).get("secret", key))
        values[key] = val
        if verbose:
            log(f"FETCHED {key} sha256:{sha_prefix(val.encode())}")
    return values


def cmd_sync(backend: Backend, cfg: Config, machine: str, only: Path | None,
             state: State, verbose: bool) -> int:
    # fetch only keys in scope: an unreachable unrelated secret must not
    # block repairing/checking the requested target
    fetch_values(backend, cfg, machine, verbose,
                 keys=keys_in_scope(cfg, machine, only))
    for key in cfg.key_names_for(machine):
        spec = cfg.key_spec(key)
        mode = parse_mode(spec.get("mode", 600))
        targets = [resolve_target(tf) for tf in spec.get("files", [])]
        written: dict[str, str] = {}
        for target in targets:
            if only and target != only:
                continue
            fmt = format_for(target, spec.get("format"))
            if fmt == "raw":
                # raw files ARE the secret; cleanup cannot remove one
                # assignment, so pruning must never claim this target
                if spec.get("prune") is True:
                    warn(f"prune ignored for raw target {target}: "
                         f"cleanup cannot un-write a raw file")
                apply_kv(backend, cfg, key, target, fmt, mode, verbose)
                continue
            apply_kv(backend, cfg, key, target, fmt, mode, verbose)
            # remember the format used: cleanup must re-read the file the
            # same way it was written, filename inference is not enough
            # (Greptile: fish-format file without a .fish suffix)
            written[str(target)] = fmt
        if spec.get("prune") is True:
            # track what THIS run actually wrote, keeping any still-uncleaned
            # paths from earlier runs (a skipped target keeps its record)
            state.record(key, written, extend=True)
    prune_stale(cfg, machine, only, state)
    return 0


def prune_stale(cfg: Config, machine: str, only: Path | None,
                state: State) -> None:
    """Remove keys the config no longer declares, from files this tool
    wrote (tracked in the state sidecar).

    A target skipped by --target keeps its record: cleanup must stay
    possible for a later unrestricted run.
    """
    now_keys = cfg.key_names_for(machine)
    for key, path_formats in list(state.entries().items()):
        if key in now_keys:
            continue
        remaining: dict[str, list[str]] = {}
        for tstr, fmts in path_formats.items():
            target = Path(tstr)
            if only and target != only:
                # not in scope this run: keep the record
                remaining[tstr] = fmts
                continue
            if not target.exists():
                continue
            text = target.read_text()
            if fmts:
                # try EVERY format recorded for this path (Greptile: a path
                # once written dotenv then rewritten fish carries both;
                # pruning only the first leaves the other secret behind)
                candidates = fmts
            else:
                candidates = [format_for(target, None)]  # legacy v1 row
            new_text = text
            for fmt in candidates:
                pruned = prune_line_kept(fmt, new_text, key)
                if pruned != new_text:
                    atomic_write(target, pruned,
                                 stat.S_IMODE(target.stat().st_mode))
                    log(f"PRUNE {key} from {target} ({fmt})")
                    new_text = pruned
            if new_text != text:
                # every recorded format removed: drop this path entirely;
                # anything left keeps the record for a later run
                remaining.pop(tstr, None)
            else:
                # no assignment matched in any recorded format: keep the
                # record (with ALL formats) so cleanup stays retryable
                remaining[tstr] = fmts
                log(f"PRUNE {key} from {target}: no assignment found, "
                    f"keeping record")
        if remaining:
            # keep the still-uncleaned paths (with ALL their formats) for a
            # later unrestricted run
            state.record(key, remaining)
        else:
            state.drop(key)


def cmd_check(backend: Backend, cfg: Config, machine: str,
              only: Path | None) -> int:
    """Fetch and compare parsed values; never write."""
    values = fetch_values(backend, cfg, machine, verbose=False,
                          keys=keys_in_scope(cfg, machine, only))
    rc = 0
    for key in cfg.key_names_for(machine):
        spec = cfg.key_spec(key)
        for tf in spec.get("files", []):
            target = resolve_target(tf)
            if only and target != only:
                continue
            fmt = format_for(target, spec.get("format"))
            if not target.exists():
                log(f"DRIFT {target} missing entirely")
                rc = 1
                continue
            if fmt == "raw":
                if target.read_text() != values[key] + "\n":
                    log(f"DRIFT {target} (raw) differs")
                    rc = 1
                else:
                    log(f"OK {target}")
                continue
            # compare the value the target format actually uses, over whole
            # logical assignments only; any occurrence differing from the
            # backend is drift either way
            parse = parser_for(fmt)
            cc = inline_comment_char(fmt)
            content = target.read_text()
            lines = content.splitlines()
            hits = [v for start, _end in _logical_lines(content, parse, cc)
                    for k, v in [parse(lines[start])] if k == key]
            if not hits:
                log(f"DRIFT {target}: {key} absent")
                rc = 1
            elif any(v != values[key] for v in hits):
                log(f"DRIFT {target}: {key} differs from backend")
                rc = 1
            else:
                log(f"OK {target}: {key} matches")
    if rc == 0:
        log("check: no drift")
    return rc


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode_pos", nargs="?", choices=["sync"])
    parser.add_argument("--if-stale", dest="mode_flag", action="store_const",
                        const="if-stale")
    parser.add_argument("--check", dest="mode_flag", action="store_const",
                        const="check")
    parser.add_argument("--verify", dest="mode_flag", action="store_const",
                        const="verify")
    parser.add_argument("--dry-run", dest="mode_flag", action="store_const",
                        const="dry-run")
    parser.add_argument("--machine")
    parser.add_argument("--config")
    parser.add_argument("--target")
    parser.add_argument("--verbose", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    mode = args.mode_flag or args.mode_pos or "sync"

    cfg_path = (Path(args.config) if args.config
                else Path(__file__).resolve().parent / "config.toml")
    if not cfg_path.exists():
        die(f"config not found: {cfg_path} (pass --config <path>)")
    cfg = Config(cfg_path)
    machine = require_machine(cfg,
                              args.machine or os.environ.get("SECRET_MACHINE"))
    only = resolve_target(args.target) if args.target else None
    state_root = Path(os.environ.get(
        "XDG_STATE_HOME", str(Path.home() / ".local/state")))
    backend = Backend(os.environ.get("SYNC_FAKE_CLI")
                      or os.environ.get("SYNC_CLI", "bws"))

    if mode == "verify":
        return cmd_verify(cfg, machine, only)
    if mode == "dry-run":
        return cmd_dry_run(cfg, machine, only)
    if mode == "check":
        return cmd_check(backend, cfg, machine, only)
    if mode == "if-stale":
        if cmd_verify(cfg, machine, only) == 0:
            log("if-stale: targets fresh; no fetch")
            return 0
        log("if-stale: targets stale; syncing")
    with Lock(state_root):
        state = State(state_root, machine)
        return cmd_sync(backend, cfg, machine, only, state, args.verbose)


if __name__ == "__main__":
    sys.exit(main())
