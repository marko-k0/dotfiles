# Unit tests for the secret-sync tool.
#
# Run: uv run pytest tests/test_unit.py
# (or python3 -m pytest once pytest is installed). The tool is imported
# directly from its chezmoi-mangled path.
#
# What is covered:
# - config parsing (machines, keys, specs, invalid TOML)
# - octal mode parsing ("600" -> 0o600)
# - per-format parse/render/quote roundtrips and merge rules
# - atomic write semantics (create, replace, chmod-only, no-rewrite)
# - state sidecar record/drop/entries
# - backend indexing by name and id, newline and missing-value guards
# - lock behavior
#"""

from __future__ import annotations

import importlib.util
import base64
import json
import os
import stat
from pathlib import Path

import pytest

TOOL_PATH = (Path(__file__).resolve().parent.parent
             / "private_dot_local/share/secret-sync/executable_sync.py")


def _load():
    spec = importlib.util.spec_from_file_location("secret_sync_tool", TOOL_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


tool = _load()


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
@pytest.fixture()
def tmp_home(tmp_path, monkeypatch):
    """Isolated HOME + XDG_STATE_HOME; everything under one temp dir."""
    home = tmp_path / "home"
    state = tmp_path / "state"
    home.mkdir()
    state.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("XDG_STATE_HOME", str(state))
    return home


@pytest.fixture()
def cap_log(capsys):
    """Read captured stdout (the tool's log channel)."""
    class Cap:
        def out(self) -> str:
            return capsys.readouterr().out

        def err(self) -> str:
            return capsys.readouterr().err

    return Cap()


def write_cfg(tmp: Path, **keyspec) -> Path:
    """Build a minimal config: machines.testbox + arbitrary key sections.

    Values that are not TOML-ready (bare paths/names) get quoted
    automatically; pass raw strings (with quotes) for exact control.
    """
    lines = ["[machines.testbox]", 'keys = ["EXAMPLE_KEY", "ANOTHER_KEY"]', ""]
    for name, sect in keyspec.items():
        lines.append(f"[keys.{name}]")
        for k, v in sect.items():
            if isinstance(v, list):
                v = "[" + ", ".join(
                    x if x.startswith('"') else f'"{x}"' for x in v) + "]"
            elif isinstance(v, str) and not v.startswith('"'):
                v = f'"{v}"'
            lines.append(f"{k} = {v}")
        lines.append("")
    cfg = tmp / "config.toml"
    cfg.write_text("\n".join(lines))
    return cfg


# ---------------------------------------------------------------------------
# config parsing
# ---------------------------------------------------------------------------
class TestConfig:
    def test_machines_and_keys(self, tmp_path):
        cfg = write_cfg(tmp_path,
                        EXAMPLE_KEY={"secret": "EXAMPLE_KEY",
                                     "files": ["~/.config/example/env"]})
        c = tool.Config(cfg)
        assert c.key_names_for("testbox") == ["EXAMPLE_KEY", "ANOTHER_KEY"]
        assert c.key_names_for("nosuch") == []
        assert c.key_spec("EXAMPLE_KEY")["secret"] == "EXAMPLE_KEY"
        assert c.known_machines() == ["testbox"]

    def test_invalid_toml_dies(self, tmp_path, cap_log):
        bad = tmp_path / "bad.toml"
        bad.write_text("[machines.testbox\nkeys = ")
        with pytest.raises(SystemExit):
            tool.Config(bad)
        assert "not valid TOML" in cap_log.err()

    def test_machine_missing_spec_is_empty(self, tmp_path):
        cfg = write_cfg(tmp_path)
        c = tool.Config(cfg)
        assert c.key_spec("UNDECLARED") == {}


# ---------------------------------------------------------------------------
# octal mode
# ---------------------------------------------------------------------------
class TestParseMode:
    @pytest.mark.parametrize("raw, expected", [
        ("600", 0o600),
        ("644", 0o644),
        ("0600", 0o600),
        ("777", 0o777),
    ])
    def test_string_octal(self, raw, expected):
        assert tool.parse_mode(raw) == expected

    def test_toml_integer_600_also_octal(self):
        # configs always quote the mode, but a bare int must not become 0o1130
        assert tool.parse_mode(600) == 0o600


# ---------------------------------------------------------------------------
# dotenv
# ---------------------------------------------------------------------------
class TestDotenv:
    def test_quote_safe_value_unquoted(self):
        assert tool.dotenv_quote("safe_Value-1.0") == "safe_Value-1.0"

    def test_quote_specials(self):
        assert tool.dotenv_quote('has space and "quote"') == \
            '"has space and \\"quote\\""'
        assert tool.dotenv_quote("") == '""'
        assert tool.dotenv_quote("123") == '"123"'  # digits quote: type safety

    def test_parse_line_roundtrip(self):
        line = 'export EXAMPLE_KEY="complex \\"val\\""'
        k, v, exp = tool.dotenv_parse_line(line)
        assert (k, exp) == ("EXAMPLE_KEY", True)
        assert v == 'complex "val"'

    def test_parse_rejects_non_kv(self):
        assert tool.dotenv_parse_line("just a line") == (None, None, False)
        assert tool.dotenv_parse_line("# comment") == (None, None, False)

    def test_merge_inline_comment_does_not_poison_grouping(self):
        # Greptile round 6: "KEY=old # don't edit" - the apostrophe in the
        # inline comment must NOT open a multiline quote group that
        # swallows the NEXT assignment (sync would delete OTHER)
        text = "KEY=old # don't edit\nOTHER=keep\n"
        merged, found, dup, pos = tool.dotenv_merge(text, "KEY", "new")
        assert found and not dup
        lines = merged.splitlines()
        assert lines[0] == "KEY=new"  # simple value: no quotes needed
        assert lines[1] == "OTHER=keep"  # neighbor survives

    def test_merge_inline_comment_hash_in_quoted_value_is_data(self):
        # but a '#' INSIDE a quoted value is still data, not a comment
        text = 'KEY="a#b"\nOTHER=keep\n'
        merged, found, _, _ = tool.dotenv_merge(text, "KEY", "a#b")
        assert found and merged == text  # unchanged: kept byte for byte

    def test_merge_unchanged_keeps_bytes(self):
        text = '# comment\nEXAMPLE_KEY="same"\nOTHER=keep\n'
        merged, found, dup, pos = tool.dotenv_merge(text, "EXAMPLE_KEY", "same")
        assert merged == text and found and not dup and pos == 2

    def test_merge_change_preserves_position_and_export(self):
        text = 'export EXAMPLE_KEY="old"\nAFTER=yes\n'
        merged, _, _, pos = tool.dotenv_merge(text, "EXAMPLE_KEY", "new value")
        lines = merged.splitlines()
        assert lines[0] == 'export EXAMPLE_KEY="new value"'
        assert lines[1] == "AFTER=yes" and pos == 1

    def test_merge_append_order_stable(self):
        m1, *_ = tool.dotenv_merge("X=1\n", "ANOTHER_KEY", "one")
        m2, *_ = tool.dotenv_merge(m1, "EXAMPLE_KEY", "uno")
        assert m2.splitlines()[-2:] == ["ANOTHER_KEY=one", "EXAMPLE_KEY=uno"]

    def test_merge_unmanaged_keys_survive(self):
        merged, *_ = tool.dotenv_merge("HAND=x\nEXAMPLE_KEY=gone\n",
                                       "EXAMPLE_KEY", "back")
        assert "HAND=x" in merged.splitlines()

    def test_merge_duplicate_first_updated_rest_dropped(self):
        merged, found, dup, _ = tool.dotenv_merge(
            "EXAMPLE_KEY=1\nMID=y\nEXAMPLE_KEY=2\n", "EXAMPLE_KEY", "dup")
        occurrences = [ln for ln in merged.splitlines()
                       if ln.startswith("EXAMPLE_KEY=")]
        assert occurrences == ["EXAMPLE_KEY=dup"] and found and dup

    def test_multiline_quoted_value_is_one_unit(self):
        # Greptile round 4: quoted multiline OTHER contains a line that looks
        # like EXAMPLE_KEY=; merging EXAMPLE_KEY must not touch its interior
        text = 'HAND=1\nOTHER="a\nEXAMPLE_KEY=inside\nb"\nTAIL=2\n'
        merged, found, dup, pos = tool.dotenv_merge(
            text, "EXAMPLE_KEY", "real")
        assert found is False and dup is False
        assert 'OTHER="a\nEXAMPLE_KEY=inside\nb"' in merged
        assert merged.splitlines()[-1] == "EXAMPLE_KEY=real"
        assert "HAND=1" in merged.splitlines() and "TAIL=2" in merged.splitlines()

    def test_merge_quoting_style_churn_is_not_a_change(self):
        # stored single-quoted, value parses equal -> line kept byte for byte
        text = "EXAMPLE_KEY='same'\n"
        merged, *_ = tool.dotenv_merge(text, "EXAMPLE_KEY", "same")
        assert merged == text

    @pytest.mark.parametrize("value", [
        "a\\nb",           # literal backslash + n (Greptile: decode-order bug)
        'a\\"b',           # backslash + quote
        "a\\\\b",          # doubled backslash
        "\\nstart",        # escape at start
        "end\\n",           # escape at end
    ])
    def test_quote_parse_roundtrip(self, value):
        # quoting then parsing must return the original value exactly
        line = tool.dotenv_render("K", value, False)
        k, parsed, _ = tool.dotenv_parse_line(line)
        assert (k, parsed) == ("K", value), f"line={line!r} parsed={parsed!r}"


# ---------------------------------------------------------------------------
# fish
# ---------------------------------------------------------------------------
class TestFish:
    def test_quote_escapes_backslash_and_quote(self):
        assert tool.fish_quote("it's") == "'it\\'s'"
        assert tool.fish_quote("a\\b") == "'a\\\\b'"

    def test_parse_roundtrip(self):
        line = "set -gx EXAMPLE_KEY 'it\\'s'"
        k, v = tool.fish_parse_line(line)
        assert (k, v) == ("EXAMPLE_KEY", "it's")

    def test_parse_ignores_other_lines(self):
        assert tool.fish_parse_line("set -l x 1")[0] is None
        assert tool.fish_parse_line("set -gx")[0] is None

    def test_merge_replaces_in_place_and_appends(self):
        merged, found, dup = tool.fish_merge(
            "set -gx OLD 1\nset -gx EXAMPLE_KEY stale\n", "EXAMPLE_KEY", "new")
        assert merged.splitlines() == ["set -gx OLD 1",
                                       "set -gx EXAMPLE_KEY 'new'"]
        assert found and not dup

    def test_merge_drops_duplicates(self):
        merged, _, dup = tool.fish_merge(
            "set -gx EXAMPLE_KEY a\nset -gx EXAMPLE_KEY b\n",
            "EXAMPLE_KEY", "c")
        assert dup
        assert merged.splitlines() == ["set -gx EXAMPLE_KEY 'c'"]


# ---------------------------------------------------------------------------
# systemd-env
# ---------------------------------------------------------------------------
class TestSystemdEnv:
    def test_quote_only_when_needed(self):
        assert tool.systemd_quote("plain") == "plain"
        assert tool.systemd_quote("a b") == '"a b"'
        assert tool.systemd_quote("") == '""'
        assert tool.systemd_quote('has"quote') == '"has\\"quote"'

    def test_parse_strips_quotes(self):
        assert tool.systemd_parse_line('K="v v"') == ("K", "v v")
        assert tool.systemd_parse_line("K='sq'") == ("K", "sq")

    def test_backslash_value_is_quoted_and_roundtrips(self):
        # Greptile: unquoted a\b would be read by systemd as escape-ab
        value = "a\\nb"
        rendered = tool.systemd_quote(value)
        assert rendered.startswith('"') and rendered.endswith('"')
        k, parsed = tool.systemd_parse_line(f"KEY={rendered}")
        assert (k, parsed) == ("KEY", value)

    def test_singlequote_value_is_double_quoted(self):
        # Greptile round 2: KEY='abc' would be stripped by systemd to abc
        value = "'abc'"
        rendered = tool.systemd_quote(value)
        assert rendered == '"\'abc\'"'
        k, parsed = tool.systemd_parse_line(f"KEY={rendered}")
        assert (k, parsed) == ("KEY", value)

    def test_embedded_hash_is_literal(self):
        # Greptile round 3: abc#def written unquoted must read back intact;
        # only " #..." (space-hash) is a trailing comment
        value = "abc#def"
        rendered = tool.systemd_quote(value)
        assert rendered == "abc#def"  # no quoting needed
        k, parsed = tool.systemd_parse_line(f"KEY={rendered}")
        assert (k, parsed) == ("KEY", "abc#def")

    def test_inline_hash_is_data(self):
        # Greptile round 4: systemd EnvironmentFile treats only whole comment
        # lines as comments; the service receives "value # note" verbatim
        k, parsed = tool.systemd_parse_line("KEY=value # note")
        assert (k, parsed) == ("KEY", "value # note")

    def test_merge_in_place(self):
        merged, found, dup = tool.systemd_merge("K=old\nX=1\n", "K", "new")
        assert merged.splitlines() == ["K=new", "X=1"] and found and not dup

    def test_multiline_quoted_value_is_one_unit(self):
        # Greptile round 4: a quoted multiline OTHER assignment contains a
        # line that LOOKS like KEY=...; it must never be rewritten
        text = 'OTHER="first\nKEY=inside\nlast"\nTAIL=1\n'
        merged, found, dup = tool.systemd_merge(text, "KEY", "new")
        assert found is False and dup is False
        # OTHER survives verbatim; KEY appended at the end
        assert 'OTHER="first\nKEY=inside\nlast"' in merged
        assert "KEY=new" in merged.splitlines()[-1]

    def test_multiline_quoted_value_updated_as_whole(self, cap_log):
        # replacing a multiline assignment swaps the whole logical unit
        text = 'OTHER="first\nKEY=inside\nlast"\n'
        merged, found, _ = tool.systemd_merge(text, "OTHER", "simple")
        assert found
        assert merged.splitlines() == ["OTHER=simple"]


# ---------------------------------------------------------------------------
# format selection
# ---------------------------------------------------------------------------
class TestFormatFor:
    def test_explicit_wins(self, tmp_path):
        assert tool.format_for(tmp_path / "x.env", "fish") == "fish"

    @pytest.mark.parametrize("name, expected", [
        ("rc.fish", "fish"),
        ("master_key.txt", "raw"),
        ("environment", "dotenv"),
        ("app.env", "dotenv"),
    ])
    def test_by_extension(self, tmp_path, name, expected):
        assert tool.format_for(tmp_path / name, None) == expected


# ---------------------------------------------------------------------------
# atomic write
# ---------------------------------------------------------------------------
class TestAtomicWrite:
    def test_creates_with_mode(self, tmp_path):
        target = tmp_path / "sub" / "new.env"
        assert tool.atomic_write(target, "K=v\n", 0o600) is True
        assert target.read_text() == "K=v\n"
        assert stat.S_IMODE(target.stat().st_mode) == 0o600

    def test_replaces_content(self, tmp_path):
        target = tmp_path / "f.env"
        target.write_text("old\n")
        assert tool.atomic_write(target, "new\n", 0o600) is True
        assert target.read_text() == "new\n"
        assert stat.S_IMODE(target.stat().st_mode) == 0o600

    def test_identical_content_no_rewrite(self, tmp_path, cap_log):
        target = tmp_path / "f.env"
        target.write_text("same\n")
        os.chmod(target, 0o600)
        before = target.stat().st_mtime_ns
        assert tool.atomic_write(target, "same\n", 0o600) is False
        assert target.stat().st_mtime_ns == before
        assert "UNCHANGED" in cap_log.out()

    def test_mode_mismatch_is_chmod_only(self, tmp_path, cap_log):
        target = tmp_path / "f.env"
        target.write_text("same\n")
        os.chmod(target, 0o644)
        assert tool.atomic_write(target, "same\n", 0o600) is False
        assert stat.S_IMODE(target.stat().st_mode) == 0o600
        assert "CHMOD-ONLY" in cap_log.out()

    def test_symlink_escape_refused(self, tmp_home, tmp_path):
        # outside the fake HOME: the redirect destination is what must be
        # protected
        outside = tmp_path / "victim"
        outside.write_text("x\n")
        link = tmp_home / "link.env"
        link.symlink_to(outside)
        with pytest.raises(SystemExit):
            tool.atomic_write(link, "evil\n", 0o600)
        assert outside.read_text() == "x\n"

    def test_parent_dir_symlink_escape_refused(self, tmp_home, tmp_path):
        # Greptile finding: a non-symlink final path under a symlinked PARENT
        # directory must not bypass the guard
        outside = tmp_path / "outside-dir"
        outside.mkdir()
        linkdir = tmp_home / ".config"
        linkdir.mkdir()
        (linkdir / "example").symlink_to(outside)
        target = linkdir / "example" / "env"
        with pytest.raises(SystemExit):
            tool.atomic_write(target, "evil\n", 0o600)
        assert not target.exists()
        assert list(outside.iterdir()) == []  # nothing written out there

    def test_parent_dir_symlink_inside_home_allowed(self, tmp_home):
        # a parent symlink pointing INSIDE home is fine
        real = tmp_home / "real-dir"
        real.mkdir()
        alias = tmp_home / "alias-dir"
        alias.symlink_to(real)
        assert tool.atomic_write(alias / "f.env", "v\n", 0o600) is True
        assert (real / "f.env").read_text() == "v\n"

    def test_no_temp_file_left_behind(self, tmp_path):
        target = tmp_path / "f.env"
        tool.atomic_write(target, "v\n", 0o600)
        leftovers = [p for p in tmp_path.iterdir() if p != target]
        assert leftovers == []

    def test_failed_write_leaves_no_plaintext_temp(self, tmp_path, monkeypatch):
        # Greptile round 2: a failed chmod/rename must not leave a plaintext
        # .secret-sync.* copy beside the target
        target = tmp_path / "f.env"

        def boom(*a, **kw):
            raise OSError("disk on fire")

        monkeypatch.setattr(tool.os, "chmod", boom)
        with pytest.raises(OSError):
            tool.atomic_write(target, "plaintext\n", 0o600)
        leftovers = [p for p in tmp_path.iterdir()
                     if p.name.startswith(".secret-sync.")]
        assert leftovers == []


# ---------------------------------------------------------------------------
# state sidecar
# ---------------------------------------------------------------------------
class TestState:
    def test_record_replaces_and_entries(self, tmp_home):
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv"})
        st.record("K1", {"/b/env": "dotenv"})  # replaces older record
        st.record("K2", {"/c/env": "raw"})
        assert st.entries() == {"K1": {"/b/env": ["dotenv"]},
                                "K2": {"/c/env": ["raw"]}}

    def test_record_extend_keeps_skipped_paths(self, tmp_home):
        # Greptile: replacing the record loses paths skipped by --target;
        # extend merges so cleanup stays possible for them
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv", "/b/env": "dotenv"})
        # only /b written this run (same format)
        st.record("K1", {"/b/env": "dotenv"}, extend=True)
        assert st.entries()["K1"] == {"/a/env": ["dotenv"],
                                      "/b/env": ["dotenv"]}

    def test_record_extend_keeps_multiple_formats(self, tmp_home):
        # same path written with different formats across config edits:
        # cleanup must be able to try both
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv"})
        st.record("K1", {"/a/env": "fish"}, extend=True)
        assert st.entries()["K1"] == {"/a/env": ["dotenv", "fish"]}

    def test_record_extend_dedups(self, tmp_home):
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv"})
        st.record("K1", {"/a/env": "dotenv"}, extend=True)
        assert st.entries()["K1"] == {"/a/env": ["dotenv"]}

    def test_record_empty_extend_writes_nothing(self, tmp_home):
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv"})
        st.record("K1", {}, extend=True)  # nothing written: keep old record
        assert st.entries()["K1"] == {"/a/env": ["dotenv"]}

    def test_v1_rows_parse_as_bare_paths(self, tmp_home):
        # sidecar written before fmt-v2: rows are key + bare paths
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.path.write_text("OLD\t/a/env\t/b/env\n")
        assert st.entries() == {"OLD": {"/a/env": [], "/b/env": []}}

    def test_failed_state_rewrite_preserves_records(self, tmp_home, monkeypatch):
        # Greptile round 2: a torn state write must not destroy cleanup
        # records for previously synced keys
        import os as _os
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("KEEP", {"/old/env": "dotenv"})

        def boom(*a, **kw):
            raise OSError("no space left")

        monkeypatch.setattr(_os, "replace", boom)
        with pytest.raises(OSError):
            st.record("KEEP", {"/new/env": "dotenv"})
        monkeypatch.undo()
        # the old record survived
        assert st.entries()["KEEP"] == {"/old/env": ["dotenv"]}
        # and no temp litter remains
        litter = [p for p in st.dir.iterdir()
                  if p.name.startswith(".state.")]
        assert litter == []

    def test_drop(self, tmp_home):
        st = tool.State(tmp_home.parent / "state", "testbox")
        st.record("K1", {"/a/env": "dotenv"})
        st.drop("K1")
        assert st.entries() == {}
        st.drop("NEVER_THERE")  # no sidecar -> no error

    def test_entries_empty_when_no_sidecar(self, tmp_home):
        assert tool.State(tmp_home.parent / "state", "other").entries() == {}


# ---------------------------------------------------------------------------
# backend
# ---------------------------------------------------------------------------
def make_fake_cli(tmp: Path, listing, rc=0, payload=None) -> Path:
    """Fake backend CLI printing a JSON listing, byte-exact even for control
    characters in values (payload travels base64-encoded)."""
    cli = tmp / "fake-cli"
    b64 = base64.b64encode(json.dumps(listing).encode()).decode()
    cli.write_text("#!/bin/bash\n"
                   "python3 -c 'import sys, base64, json; "
                   "sys.stdout.write(json.dumps(json.loads(" 
                   "base64.b64decode(" 
                   f"\"{b64}\").decode())))'\n")
    cli.chmod(0o755)
    return cli


class TestBackend:
    def test_index_by_key_and_id(self, tmp_path):
        listing = [{"key": "EXAMPLE_KEY", "id": "id-1111", "value": "alpha"},
                   {"key": "OTHER", "id": "id-9999", "value": "beta"}]
        b = tool.Backend(str(make_fake_cli(tmp_path, listing)))
        assert b.value_of("EXAMPLE_KEY") == "alpha"
        assert b.value_of("id-9999") == "beta"

    def test_one_subprocess_call_per_run(self, tmp_path, cap_log):
        listing = [{"key": "K", "id": "i", "value": "v"}]
        counter = tmp_path / "count"
        cli = tmp_path / "fake-cli"
        cli.write_text(f'#!/bin/bash\necho x >> {counter}\n'
                       f"printf '{json.dumps(listing)}'\n")
        cli.chmod(0o755)
        b = tool.Backend(str(cli))
        b.value_of("K")
        b.value_of("K")
        b.value_of("K")
        assert counter.read_text() == "x\n"  # exactly one call

    def test_missing_secret_dies(self, tmp_path, cap_log):
        listing = [{"key": "OTHER", "id": "i", "value": "v"}]
        b = tool.Backend(str(make_fake_cli(tmp_path, listing)))
        with pytest.raises(SystemExit):
            b.value_of("MISSING_KEY")
        assert "not found" in cap_log.err()

    def test_newline_value_refused(self, tmp_path, cap_log):
        # a REAL newline character inside the backend value
        listing = [{"key": "K", "id": "i", "value": "line1\nline2"}]
        b = tool.Backend(str(make_fake_cli(tmp_path, listing)))
        with pytest.raises(SystemExit):
            b.value_of("K")
        err = cap_log.err()
        assert "newline" in err
        assert "line1" not in err  # the value itself never printed

    @pytest.mark.parametrize("sep", ["\r", "\v", "\f", "\u2028", "\x85"])
    def test_other_line_separators_refused(self, tmp_path, cap_log, sep):
        # Greptile round 3: splitlines() splits on more than \n; any of those
        # characters would corrupt the file on the next merge
        listing = [{"key": "K", "id": "i", "value": f"a{sep}b"}]
        b = tool.Backend(str(make_fake_cli(tmp_path, listing)))
        with pytest.raises(SystemExit):
            b.value_of("K")
        err = cap_log.err()
        assert "line separator" in err
        assert f"a{sep}b" not in err

    def test_token_file_passed_to_cli(self, tmp_path, monkeypatch, cap_log):
        # Greptile round 3: the documented token file must actually reach the
        # CLI child process
        monkeypatch.setenv("HOME", str(tmp_path / "home"))
        tokdir = tmp_path / "home/.config/bws"
        tokdir.mkdir(parents=True)
        (tokdir / "token").write_text("tok-abc123\n")
        seen_env = {}

        class FakeProc:
            stdout = "[]"
            returncode = 0

        def fake_run(cmd, **kw):
            seen_env.update(kw["env"])
            return FakeProc()

        monkeypatch.setattr(tool.subprocess, "run", fake_run)
        b = tool.Backend(str(tmp_path / "any-cli"))
        b._fetch()
        assert seen_env["BWS_ACCESS_TOKEN"] == "tok-abc123"

    def test_env_token_wins_over_file(self, tmp_path, monkeypatch):
        monkeypatch.setenv("HOME", str(tmp_path / "home"))
        monkeypatch.setenv("BWS_ACCESS_TOKEN", "env-token")
        tokdir = tmp_path / "home/.config/bws"
        tokdir.mkdir(parents=True)
        (tokdir / "token").write_text("file-token\n")
        seen_env = {}

        class FakeProc:
            stdout = "[]"
            returncode = 0

        def fake_run(cmd, **kw):
            seen_env.update(kw["env"])
            return FakeProc()

        monkeypatch.setattr(tool.subprocess, "run", fake_run)
        b = tool.Backend(str(tmp_path / "any-cli"))
        b._fetch()
        assert seen_env["BWS_ACCESS_TOKEN"] == "env-token"

    def test_cli_failure_prints_token_hint(self, tmp_path, cap_log):
        cli = tmp_path / "fail-cli"
        cli.write_text("#!/bin/bash\nexit 7\n")
        cli.chmod(0o755)
        b = tool.Backend(str(cli))
        with pytest.raises(SystemExit):
            b.value_of("K")
        err = cap_log.err()
        assert "token" in err and "chmod 600" in err

    def test_unparsable_json_dies(self, tmp_path, cap_log):
        payload = "not json at all"
        cli = tmp_path / "junk-cli"
        cli.write_text(f"#!/bin/bash\nprintf %s '{payload}'\n")
        cli.chmod(0o755)
        b = tool.Backend(str(cli))
        with pytest.raises(SystemExit):
            b.value_of("K")
        assert "unparsable" in cap_log.err()


# ---------------------------------------------------------------------------
# locking
# ---------------------------------------------------------------------------
class TestLock:
    def test_second_lock_exits(self, tmp_path, cap_log):
        root = tmp_path / "state"
        with tool.Lock(root):
            with pytest.raises(SystemExit):
                with tool.Lock(root):
                    pass
            assert "holds the lock" in cap_log.err()

    def test_released_allows_reentry(self, tmp_path):
        root = tmp_path / "state"
        with tool.Lock(root):
            pass
        with tool.Lock(root):
            pass


# ---------------------------------------------------------------------------
# no-leak guarantees
# ---------------------------------------------------------------------------
class TestNoLeak:
    def test_log_channel_never_carries_values(self, tmp_path, cap_log):
        sentinel = "v3ry-s3cr3t-sent1el"
        target = tmp_path / "t.env"
        # exercise every logging path with a sentinel-bearing input nearby
        merged, *_ = tool.dotenv_merge("HAND=1\n", "KEY_X", sentinel)
        target.write_text(merged)
        tool.log("SYNC step done")
        tool.warn("duplicate risk")
        assert sentinel not in cap_log.out()
        assert sentinel not in cap_log.err()
        # but the value did land in the file where it belongs
        assert sentinel in target.read_text()

    def test_verbose_only_prints_sha_prefix(self, tmp_path, cap_log, capsys):
        listing = [{"key": "K", "id": "i", "value": "s3cr3t-value"}]
        cfg = tmp_path / "cfg.toml"
        cfg.write_text('[machines.m]\nkeys = ["K"]\n\n[keys.K]\n'
                       'secret = "K"\nfiles = []\n')
        b = tool.Backend(str(make_fake_cli(tmp_path, listing)))
        tool.fetch_values(b, tool.Config(cfg), "m", verbose=True)
        out = capsys.readouterr().out
        assert "s3cr3t-value" not in out
        assert "sha256:" in out


# ---------------------------------------------------------------------------
# kv merge fallbacks (fish/systemd shared helper, defensive branches)
# ---------------------------------------------------------------------------
class TestKvMergeFallbacks:
    def test_non_matching_lines_pass_through(self):
        # systemd_parse_line returns (None, None) on non-KV lines: they must
        # survive a merge untouched
        text = "# comment\nnot a kv\nK=1\n"
        merged, found, dup = tool.systemd_merge(text, "K", "2")
        assert merged.splitlines() == ["# comment", "not a kv", "K=2"]
        assert found and not dup

    def test_append_when_key_missing(self, cap_log):
        merged, found, dup = tool.fish_merge("OTHER=1\n", "K", "v")
        assert merged.splitlines() == ["OTHER=1", "set -gx K 'v'"]
        assert not found and not dup


# ---------------------------------------------------------------------------
# parse_line_for dispatch (verify/check read targets through this)
# ---------------------------------------------------------------------------
class TestParseLineFor:
    def test_fish_dispatch(self):
        k, v = tool.parse_line_for("fish", "set -gx K 'val'")
        assert (k, v) == ("K", "val")

    def test_systemd_dispatch(self):
        k, v = tool.parse_line_for("systemd-env", 'K="q v"')
        assert (k, v) == ("K", "q v")

    def test_dotenv_fallback_dispatch(self):
        k, v, _ = tool.dotenv_parse_line("K=1")
        assert tool.parse_line_for("dotenv", "K=1") == (k, v)
        assert tool.parse_line_for("anything-else", "K=1") == ("K", "1")


# ---------------------------------------------------------------------------
# merge dispatch
# ---------------------------------------------------------------------------
class TestMergeInto:
    def test_merge_dispatch(self):
        m, *_ = tool.merge_into("K=1\n", "K", "2 spaces", "dotenv")
        assert 'K="2 spaces"' in m
        m, *_ = tool.merge_into("set -gx K 1\n", "K", "2", "fish")
        assert "set -gx K '2'" in m
        m, *_ = tool.merge_into("K=1\n", "K", "2", "systemd-env")
        assert "K=2" in m

    def test_unknown_format_dies(self, cap_log):
        with pytest.raises(SystemExit):
            tool.merge_into("", "K", "v", "yaml")
        assert "unknown format" in cap_log.err()
