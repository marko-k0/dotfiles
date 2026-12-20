# End-to-end tests for the secret-sync tool.
#
# Every test drives the real CLI as a subprocess (direct exec, shebang does
# the interpreter choice) against a fake backend CLI, in an isolated temp
# HOME-like tree. No network, no token, synthetic EXAMPLE_KEY values only.
#
# Run: uv run --with pytest pytest tests/test_e2e.py

from __future__ import annotations

import json
import os
import stat
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
TOOL = REPO / "private_dot_local/share/secret-sync/executable_sync.py"

def tool_sidecar_entries(env) -> dict[str, dict[str, list[str]]]:
    """Read the tool's prune sidecar for the test machine, mirroring the
    tool's own parser: key -> {path: [formats]} (v1 rows: bare paths)."""
    sidecar = env.state / "secret-sync" / "testbox.keys"
    if not sidecar.exists():
        return {}
    out: dict[str, dict[str, list[str]]] = {}
    for ln in sidecar.read_text().splitlines():
        parts = ln.split("\t")
        if len(parts) < 2:
            continue
        key, rest = parts[0], parts[1:]
        rec: dict[str, list[str]] = {}
        if rest[0] == "fmt-v2":
            pairs = rest[1:]
            for i in range(0, len(pairs), 2):
                rec.setdefault(pairs[i], [])
                if i + 1 < len(pairs) and pairs[i + 1]:
                    rec[pairs[i]].append(pairs[i + 1])
        else:
            for p in rest:
                rec.setdefault(p, [])
        out[key] = rec
    return out

LISTING = [
    {"key": "EXAMPLE_KEY", "id": "id-1111", "value": "alpha-1"},
    {"key": "ANOTHER_KEY", "id": "id-9999", "value": "gamma-3"},
]


class Env:
    """One isolated scenario tree: fake HOME, backend fixture, config."""

    def __init__(self, tmp_path):
        self.root = tmp_path
        self.home = tmp_path / "home"
        self.state = tmp_path / "state"
        self.home.mkdir()
        self.state.mkdir()
        self.fixture = LISTING
        self._write_fake_cli()
        self._write_config()

    # -- fixture plumbing ---------------------------------------------------
    def _write_fake_cli(self):
        cli = self.root / "fake-cli"
        cli.write_text("#!/bin/bash\n"
                       f"cat '{self.root / 'fixture.json'}'\n")
        cli.chmod(0o755)
        self.cli = cli
        self._write_fixture()

    def _write_fixture(self):
        (self.root / "fixture.json").write_text(json.dumps(self.fixture))

    def flip_value(self, old: str, new: str):
        """Server-side drift: rewrite the fixture like a rotated secret."""
        text = (self.root / "fixture.json").read_text()
        (self.root / "fixture.json").write_text(text.replace(old, new))

    def make_cli_fail(self):
        self.cli.write_text("#!/bin/bash\necho backend down >&2\nexit 9\n")
        self.cli.chmod(0o755)

    def _write_config(self):
        self.cfg = self.root / "config.toml"
        self._render_config(
            keys='"EXAMPLE_KEY", "ANOTHER_KEY"',
            sections="""
[keys.EXAMPLE_KEY]
secret = "EXAMPLE_KEY"
files  = ["%HOME%/.config/example/env"]

[keys.ANOTHER_KEY]
secret = "id-9999"
files  = ["%HOME%/example/raw.txt"]
format = "raw"
mode   = "600"
""".replace("%HOME%", str(self.home)))

    def _render_config(self, keys: str, sections: str):
        self.cfg.write_text(
            f"[machines.testbox]\nkeys = [{keys}]\n{sections}\n")

    # -- running the tool ---------------------------------------------------
    def run(self, *args, expect_rc=0):
        env = dict(os.environ,
                   XDG_STATE_HOME=str(self.state),
                   SYNC_FAKE_CLI=str(self.cli))
        proc = subprocess.run([str(TOOL), *args,
                               "--config", str(self.cfg),
                               "--machine", "testbox"],
                              capture_output=True, text=True, env=env)
        if expect_rc is not None:
            assert proc.returncode == expect_rc, (
                f"rc={proc.returncode}\nSTDOUT:{proc.stdout}\nSTDERR:{proc.stderr}")
        return proc

    # -- assertions helpers ---------------------------------------------------
    def env_file(self) -> Path:
        return self.home / ".config/example/env"

    def raw_file(self) -> Path:
        return self.home / "example/raw.txt"

    def out_with_values(self, proc) -> str:
        # every stdout+stderr must stay free of secret values; tests assert
        # on this constantly
        return proc.stdout + proc.stderr


@pytest.fixture()
def env(tmp_path):
    return Env(tmp_path)


# ---------------------------------------------------------------------------
# sync
# ---------------------------------------------------------------------------
class TestSync:
    def test_fresh_sync_writes_both_targets(self, env):
        proc = env.run("sync")
        assert "EXAMPLE_KEY=alpha-1" in env.env_file().read_text()
        assert env.raw_file().read_text() == "gamma-3\n"
        assert "alpha-1" not in env.out_with_values(proc)
        assert "gamma-3" not in env.out_with_values(proc)

    def test_modes_enforced(self, env):
        env.run("sync")
        assert stat.S_IMODE(env.env_file().stat().st_mode) == 0o600
        assert stat.S_IMODE(env.raw_file().stat().st_mode) == 0o600

    def test_idempotent_second_run_no_writes(self, env):
        env.run("sync")
        proc = env.run("sync")
        assert "UNCHANGED" in proc.stdout
        assert "CHMOD-ONLY" not in proc.stdout

    def test_hand_added_keys_survive(self, env):
        env.env_file().parent.mkdir(parents=True, exist_ok=True)
        env.env_file().write_text("HAND_ADDED=keep\n")
        env.run("sync")
        content = env.env_file().read_text()
        assert "HAND_ADDED=keep" in content
        assert "EXAMPLE_KEY=alpha-1" in content

    def test_duplicate_key_warns_and_dedups(self, env):
        env.env_file().parent.mkdir(parents=True, exist_ok=True)
        env.env_file().write_text("EXAMPLE_KEY=one\nMID=y\nEXAMPLE_KEY=two\n")
        proc = env.run("sync")
        lines = [ln for ln in env.env_file().read_text().splitlines()
                 if ln.startswith("EXAMPLE_KEY=")]
        assert lines == ["EXAMPLE_KEY=alpha-1"]
        assert "WARNING" in proc.stderr and "duplicate" in proc.stderr
        assert "two" not in proc.stderr  # stale values never logged

    def test_update_in_place_preserves_neighbors(self, env):
        env.env_file().parent.mkdir(parents=True, exist_ok=True)
        env.env_file().write_text("FIRST=1\nEXAMPLE_KEY=stale\nLAST=9\n")
        env.run("sync")
        lines = env.env_file().read_text().splitlines()
        assert lines == ["FIRST=1", "EXAMPLE_KEY=alpha-1", "LAST=9"]

    def test_target_scoping_writes_only_requested(self, env):
        env.run("sync", "--target", str(env.raw_file()))
        assert not env.env_file().exists()
        assert env.raw_file().read_text() == "gamma-3\n"

    def test_scoped_sync_not_blocked_by_unreachable_other_secret(self, env):
        # Greptile round 2: an unreachable secret feeding an unrelated target
        # must not block --target repair/check of the requested one
        env.run("sync")
        # rotate ANOTHER_KEY server-side AND remove EXAMPLE_KEY entirely;
        # mutate self.fixture first, then persist once
        env.fixture = [
            {"key": "ANOTHER_KEY", "id": "id-9999", "value": "gamma-new"}
        ]
        env._write_fixture()
        proc = env.run("sync", "--target", str(env.raw_file()))
        assert env.raw_file().read_text() == "gamma-new\n"
        # --check --target also survives with the unrelated secret still gone
        proc = env.run("--check", "--target", str(env.raw_file()))
        assert "no drift" in proc.stdout

    def test_backend_down_leaves_no_partial_state(self, env):
        env.make_cli_fail()
        proc = env.run("sync", expect_rc=1)
        assert not env.env_file().exists()
        assert not env.raw_file().exists()
        assert "token" in proc.stderr
        # runnable commands, no <placeholder> angle brackets (Greptile P2)
        for ln in proc.stderr.splitlines():
            if "==>" in ln:  # skip the log prefix, which owns the arrow
                continue
            assert "<" not in ln and ">" not in ln, ln
        assert "mkdir -p ~/.config/bws" in proc.stderr

    def test_repair_hint_is_runnable(self, env):
        env.run("sync")
        env.env_file().chmod(0o644)  # break the mode
        proc = env.run("--verify", expect_rc=1)
        hint = next(ln for ln in proc.stdout.splitlines() if "run:" in ln)
        # hint must carry an absolute, executable path (not a bare command
        # name that only works if the tool dir is on PATH)
        assert str(TOOL.resolve()) in hint
        assert "--machine testbox" in hint

    def test_verify_unmatched_target_fails(self, env):
        # Greptile P1: --verify --target with a path no config entry names
        # must fail, not silently report success
        env.run("sync")
        proc = env.run("--verify", "--target", str(env.home / "nope.env"),
                       expect_rc=2)
        assert "matches no configured target" in proc.stderr

    def test_verify_target_scoping(self, env):
        env.run("sync")
        env.env_file().unlink()
        proc = env.run("--verify", "--target", str(env.raw_file()))
        # raw file intact -> pass even though env file is gone
        assert proc.returncode == 0


# ---------------------------------------------------------------------------
# verify (fully offline)
# ---------------------------------------------------------------------------
    def test_verify_ignores_lookalike_inside_multiline(self, env):
        # Greptile round 6: OTHER="...KEY=alpha..." spans 3 lines; verify for
        # KEY must NOT accept it as present
        env.run("sync")
        env.env_file().write_text('OTHER="first\nKEY=alpha-1\nlast"\n')
        proc = env.run("--verify", expect_rc=1)
        assert "MISSING key EXAMPLE_KEY" in proc.stdout

    def test_check_ignores_lookalike_inside_multiline(self, env):
        env.run("sync")
        env.env_file().write_text('OTHER="first\nKEY=alpha-1\nlast"\n')
        proc = env.run("--check", expect_rc=1)
        assert "absent" in proc.stdout

    def test_verify_comment_quote_safe(self, env):
        # a full-line comment containing a quote must not open a multiline
        # group that swallows the next assignment
        env.run("sync")
        env.env_file().write_text("# don't edit\nEXAMPLE_KEY=alpha-1\n")
        proc = env.run("--verify")
        assert proc.returncode == 0

    def test_sync_inline_comment_spares_neighbor(self, env):
        # Greptile round 6 line 291: dotenv inline comment carries an
        # apostrophe; syncing the key must not swallow OTHER=keep into the
        # replacement and delete it
        env.run("sync")
        env.env_file().write_text("EXAMPLE_KEY=alpha-1 # don't edit\n"
                                  "OTHER=keep\n")
        env.run("sync")
        content = env.env_file().read_text()
        assert "EXAMPLE_KEY=" in content
        assert "OTHER=keep\n" in content

    def test_check_inline_comment_value_stripped(self, env):
        # dotenv inline comment is stripped by the parser, so after sync the
        # stored value still compares equal to the backend
        env.env_file().parent.mkdir(parents=True, exist_ok=True)
        env.env_file().write_text("EXAMPLE_KEY=alpha-1 # don't edit\n")
        proc = env.run("--check", "--target", str(env.env_file()))
        assert "matches" in proc.stdout

class TestVerify:
    def test_verify_passes_after_sync(self, env):
        env.run("sync")
        proc = env.run("--verify")
        assert "all declared targets present" in proc.stdout

    def test_verify_fails_without_targets(self, env):
        proc = env.run("--verify", expect_rc=1)
        assert "MISSING target" in proc.stdout
        assert "sync.py sync --machine testbox" in proc.stdout

    def test_verify_never_fetches(self, env):
        # verify is fully offline: with a broken CLI and no targets, verify
        # must still produce its own MISSING verdict, never a backend error
        env.make_cli_fail()
        proc = env.run("--verify", expect_rc=1)
        assert "MISSING target" in proc.stdout
        assert "backend" not in proc.stderr

    def test_verify_wrong_mode_detected(self, env):
        env.run("sync")
        env.env_file().chmod(0o644)
        proc = env.run("--verify", expect_rc=1)
        assert "WRONG-MODE" in proc.stdout

    def test_verify_missing_key_detected(self, env):
        env.run("sync")
        env.env_file().write_text("OTHER=1\n")
        proc = env.run("--verify", expect_rc=1)
        assert "MISSING key EXAMPLE_KEY" in proc.stdout


# ---------------------------------------------------------------------------
# if-stale
# ---------------------------------------------------------------------------
class TestIfStale:
    def test_fresh_targets_no_fetch(self, env):
        env.run("sync")
        env.make_cli_fail()  # any fetch would fail the test
        proc = env.run("--if-stale")
        assert "targets fresh; no fetch" in proc.stdout

    def test_stale_targets_sync(self, env):
        env.make_cli_fail()  # prove no fetch happens before the verify fails
        proc = env.run("--if-stale", expect_rc=1)
        assert "targets stale" in proc.stdout

    def test_stale_then_fetch_repairs(self, env):
        env.run("sync")
        # remove the key line entirely: --verify sees MISSING -> stale
        env.env_file().write_text("HAND=1\n")
        proc = env.run("--if-stale")
        assert "targets stale" in proc.stdout
        assert "EXAMPLE_KEY=alpha-1" in env.env_file().read_text()
        assert "HAND=1" in env.env_file().read_text()


# ---------------------------------------------------------------------------
# check (fetch, compare, never write)
# ---------------------------------------------------------------------------
class TestCheck:
    def test_no_drift(self, env):
        env.run("sync")
        proc = env.run("--check")
        assert "no drift" in proc.stdout

    def test_missing_target_is_drift(self, env):
        env.run("sync")
        env.env_file().unlink()
        proc = env.run("--check", expect_rc=1)
        assert "DRIFT" in proc.stdout and "missing entirely" in proc.stdout

    def test_raw_drift_detected(self, env):
        env.run("sync")
        env.raw_file().write_text("rotated-raw\n")
        proc = env.run("--check", expect_rc=1)
        assert "DRIFT" in proc.stdout and "raw" in proc.stdout
        # no write on --check: the raw target keeps the rotated content
        assert env.raw_file().read_text() == "rotated-raw\n"

    def test_drift_detected_no_write(self, env):
        env.run("sync")
        env.flip_value("alpha-1", "rotated-7")
        proc = env.run("--check", expect_rc=1)
        assert "DRIFT" in proc.stdout
        # --check never writes: target still holds the old synced value
        assert "alpha-1" in env.env_file().read_text()
        assert "rotated-7" not in env.env_file().read_text()

    def test_drift_names_only_no_values(self, env):
        env.run("sync")
        env.flip_value("alpha-1", "rotated-7")
        proc = env.run("--check", expect_rc=1)
        assert "rotated-7" not in env.out_with_values(proc)


# ---------------------------------------------------------------------------
# dry-run
# ---------------------------------------------------------------------------
class TestDryRun:
    def test_names_only_no_fetch_no_write(self, env):
        env.make_cli_fail()
        proc = env.run("--dry-run")
        assert "WOULD-WRITE" in proc.stdout
        assert not env.env_file().exists()
        assert "alpha-1" not in proc.stdout


# ---------------------------------------------------------------------------
# prune lifecycle
# ---------------------------------------------------------------------------

class TestPrune:
    def _config_with_prune(self, env):
        env._render_config(
            keys='"EXAMPLE_KEY"',
            sections=f"""
[keys.EXAMPLE_KEY]
secret = "EXAMPLE_KEY"
files  = ["{env.home}/.config/example/env"]
prune  = true
""")

    def test_removed_key_pruned_from_target(self, env):
        env._render_config(
            keys='"EXAMPLE_KEY", "RETIRED_KEY"',
            sections=f"""
[keys.EXAMPLE_KEY]
secret = "EXAMPLE_KEY"
files  = ["{env.home}/.config/example/env"]
prune  = true

[keys.RETIRED_KEY]
secret = "id-retired"
files  = ["{env.home}/.config/example/env"]
prune  = true
""")
        env.fixture = LISTING + [{"key": "RETIRED_KEY", "id": "id-retired",
                                  "value": "old-9"}]
        env._write_fixture()
        env.run("sync")
        assert "RETIRED_KEY=old-9" in env.env_file().read_text()
        # now retire the key: config no longer declares it
        self._config_with_prune(env)
        env.fixture = LISTING
        env._write_fixture()
        proc = env.run("sync")
        content = env.env_file().read_text()
        assert "RETIRED_KEY" not in content
        assert "PRUNE RETIRED_KEY" in proc.stdout
        assert "EXAMPLE_KEY=alpha-1" in content  # survivor intact

    def test_prune_never_eats_multiline_neighbor(self, env):
        # Greptile round 6: a quoted multiline OTHER whose interior merely
        # LOOKS like an assignment for a retired key must survive pruning
        self._config_with_prune(env)
        env._render_config(
            keys='"EXAMPLE_KEY", "RETIRED_KEY"',
            sections=f"""
[keys.EXAMPLE_KEY]
secret = "EXAMPLE_KEY"
files  = ["{env.home}/.config/example/env"]
prune  = true

[keys.RETIRED_KEY]
secret = "id-retired"
files  = ["{env.home}/.config/example/env"]
prune  = true
""")
        env.fixture = LISTING + [{"key": "RETIRED_KEY", "id": "id-retired",
                                  "value": "old-9"}]
        env._write_fixture()
        env.run("sync")
        # retire RETIRED_KEY; hand-craft drift so OTHER's interior pretends
        # to assign it. Prune must refuse to cut inside a quoted multiline.
        self._config_with_prune(env)
        env.fixture = LISTING
        env._write_fixture()
        drifted = 'OTHER="first\nRETIRED_KEY=old-9\nlast"\n'
        env.env_file().write_text(drifted)
        env.run("sync")
        content = env.env_file().read_text()
        # OTHER (with its RETIRED_KEY-looking interior) fully intact...
        assert 'OTHER="first\nRETIRED_KEY=old-9\nlast"\n' in content
        # ...while sync re-added the drifted-away managed key normally
        assert content.endswith("EXAMPLE_KEY=alpha-1\n")

    def test_hand_added_key_never_pruned(self, env):
        self._config_with_prune(env)
        env.env_file().parent.mkdir(parents=True, exist_ok=True)
        env.env_file().write_text("HAND_MADE=1\n")
        env.run("sync")
        env.run("sync")
        assert "HAND_MADE=1" in env.env_file().read_text()

    def test_target_scoped_sync_keeps_cleanup_record(self, env):
        # Greptile P1: sync --target on one file must not lose the cleanup
        # record for the key's OTHER files
        self._config_with_prune(env)
        env.raw_file().parent.mkdir(parents=True, exist_ok=True)
        # give the key a second (env-format) target via a second section
        env._render_config(
            keys='"EXAMPLE_KEY"',
            sections=f"""
[keys.EXAMPLE_KEY]
secret = "EXAMPLE_KEY"
files  = ["{env.home}/.config/example/env", "{env.home}/second.env"]
prune  = true
""")
        env.run("sync")  # records both paths
        assert tool_sidecar_entries(env)["EXAMPLE_KEY"] == {
            str(env.home / ".config/example/env"): ["dotenv"],
            str(env.home / "second.env"): ["dotenv"],
        }
        # scoped run touching only second.env
        env.run("sync", "--target", str(env.home / "second.env"))
        # retire the key entirely
        env._render_config(keys='', sections="")
        env.run("sync", "--target", str(env.home / "second.env"))
        # the scoped prune cleaned only second.env; the env-file record stays
        entries = tool_sidecar_entries(env)
        assert entries.get("EXAMPLE_KEY") == {
            str(env.home / ".config/example/env"): ["dotenv"],
        }
        assert "EXAMPLE_KEY=alpha-1" in env.env_file().read_text()
        # a later unrestricted run finishes the cleanup
        env.run("sync")
        assert "EXAMPLE_KEY" not in env.env_file().read_text()
        assert tool_sidecar_entries(env).get("EXAMPLE_KEY") is None

    def test_cleanup_uses_recorded_format_not_suffix(self, env):
        # Greptile round 7: format = "fish" on a file without a .fish
        # suffix. Cleanup used to infer dotenv from the filename, found no
        # dotenv-style assignment, printed PRUNE anyway and dropped the
        # record: the retired secret stayed forever. The recorded format
        # must drive cleanup.
        target = env.home / "example/no-suffix-env"
        env._render_config(
            keys='"FISHY_KEY"',
            sections=f"""
[keys.FISHY_KEY]
secret = "FISHY_KEY"
files  = ["{target}"]
format = "fish"
prune  = true
""")
        env.fixture = [{"key": "FISHY_KEY", "id": "id-f1",
                        "value": "splash-7"}]
        env._write_fixture()
        env.run("sync")
        content = target.read_text()
        assert content == "set -gx FISHY_KEY 'splash-7'\n"
        assert tool_sidecar_entries(env)["FISHY_KEY"] == \
            {str(target): ["fish"]}
        # retire the key; cleanup must parse the file as FISH this time
        env._render_config(keys='', sections="")
        env.fixture = []
        env._write_fixture()
        proc = env.run("sync")
        assert "PRUNE FISHY_KEY" in proc.stdout
        assert target.read_text() == ""  # fish assignment really removed
        assert tool_sidecar_entries(env).get("FISHY_KEY") is None

    def test_legacy_v1_sidecar_rows_still_prune(self, env):
        # a sidecar written by the previous version (bare paths, no
        # fmt-v2 marker) must still clean up, format inferred from filename
        self._config_with_prune(env)
        env.run("sync")
        # retire the key, then hand-rewrite the sidecar to v1 shape
        env._render_config(keys='', sections="")
        sidecar = env.state / "secret-sync" / "testbox.keys"
        sidecar.write_text(
            f"EXAMPLE_KEY\t{env.env_file()}\n")
        proc = env.run("sync")
        assert "PRUNE EXAMPLE_KEY" in proc.stdout
        assert "EXAMPLE_KEY" not in env.env_file().read_text()
        assert tool_sidecar_entries(env).get("EXAMPLE_KEY") is None

    def test_cleanup_no_match_keeps_record(self, env):
        # no assignment found in the recorded format: never drop the
        # record, a later run must be able to retry
        self._config_with_prune(env)
        env.run("sync")
        env._render_config(keys='', sections="")
        env.env_file().write_text("UNRELATED=1\n")  # assignment vanished
        env.run("sync")
        assert tool_sidecar_entries(env).get("EXAMPLE_KEY") == \
            {str(env.env_file()): ["dotenv"]}

    def test_cleanup_tries_every_recorded_format(self, env):
        # Greptile round 8: a path written dotenv then rewritten to fish
        # carries both formats; cleanup must prune BOTH assignments, not
        # stop after the first, and keep full format lists on retry
        target = env.home / "example/multi.env"
        env._render_config(
            keys='"SWITCHED_KEY"',
            sections=f"""
[keys.SWITCHED_KEY]
secret = "SWITCHED_KEY"
files  = ["{target}"]
format = "fish"
prune  = true
""")
        env.fixture = [{"key": "SWITCHED_KEY", "id": "id-sw",
                        "value": "sw-1"}]
        env._write_fixture()
        env.run("sync")  # writes fish
        # simulate an earlier dotenv-format era: seed the record with both
        target.write_text("SWITCHED_KEY=sw-1\n"
                          "set -gx SWITCHED_KEY 'sw-1'\n")
        sidecar = env.state / "secret-sync" / "testbox.keys"
        sidecar.write_text(
            f"SWITCHED_KEY\tfmt-v2\t{target}\tdotenv\t{target}\tfish\n")
        # retire the key: cleanup must remove both assignments
        env._render_config(keys='', sections="")
        env.fixture = []
        env._write_fixture()
        proc = env.run("sync")
        assert "PRUNE SWITCHED_KEY" in proc.stdout
        content = target.read_text()
        assert "SWITCHED_KEY" not in content  # both assignments gone
        assert tool_sidecar_entries(env).get("SWITCHED_KEY") is None

    def test_cleanup_partial_format_match_keeps_full_list(self, env):
        # file drifted so only the fish assignment survives: the dotenv
        # attempt matches nothing, but the record must keep BOTH formats
        # for a future run, not truncate to the last-used one
        self._config_with_prune(env)
        env.run("sync")
        env._render_config(keys='', sections="")
        env.env_file().write_text("UNRELATED=1\n")
        env.run("sync")
        sidecar = env.state / "secret-sync" / "testbox.keys"
        sidecar.write_text(
            f"EXAMPLE_KEY\tfmt-v2\t{env.env_file()}\tdotenv\t"
            f"{env.env_file()}\tfish\n")
        env.run("sync")
        assert tool_sidecar_entries(env).get("EXAMPLE_KEY") == \
            {str(env.env_file()): ["dotenv", "fish"]}

    def test_backend_duplicate_name_rejected(self, env):
        # Greptile round 8: two projects exposing EXAMPLE_KEY: last-wins
        # silently picked one. The tool must refuse ambiguity.
        env._write_fake_cli()
        (env.root / "fixture.json").write_text(json.dumps([
            {"key": "EXAMPLE_KEY", "id": "id-a", "value": "alpha-1"},
            {"key": "EXAMPLE_KEY", "id": "id-b", "value": "beta-2"},
        ]))
        proc = env.run("sync", expect_rc=1)
        assert "multiple secrets" in proc.stderr
        assert "EXAMPLE_KEY" in proc.stderr

    def test_backend_same_secret_key_and_id_still_works(self, env):
        # normal listing: key and id of the SAME object share lookups
        env.run("sync")
        assert "EXAMPLE_KEY=alpha-1" in env.env_file().read_text()

    def test_raw_target_never_claimed_by_prune(self, env):
        # Greptile P1: raw targets cannot be un-written; prune must not
        # print PRUNE for them nor record them
        env._render_config(
            keys='"ANOTHER_KEY"',
            sections=f"""
[keys.ANOTHER_KEY]
secret = "id-9999"
files  = ["{env.home}/example/raw.txt"]
format = "raw"
mode   = "600"
prune  = true
""")
        proc = env.run("sync")
        assert "prune ignored" in proc.stdout or "prune ignored" in proc.stderr
        assert tool_sidecar_entries(env).get("ANOTHER_KEY") is None
        # retire: no PRUNE claim about the raw file
        env._render_config(keys='', sections="")
        proc = env.run("sync")
        assert "PRUNE ANOTHER_KEY" not in proc.stdout
        assert env.raw_file().read_text() == "gamma-3\n"  # untouched


# ---------------------------------------------------------------------------
# machine selection
# ---------------------------------------------------------------------------
class TestMachineSelection:
    def test_missing_config_file(self, env):
        proc = subprocess.run(
            [str(TOOL), "--verify", "--config",
             str(env.root / "nonexistent.toml"), "--machine", "testbox"],
            capture_output=True, text=True,
            env=dict(os.environ, XDG_STATE_HOME=str(env.state)))
        assert proc.returncode == 1
        assert "config not found" in proc.stderr

    def test_unknown_machine_actionable_error(self, env):
        proc = subprocess.run(
            [str(TOOL), "--verify", "--config", str(env.cfg),
             "--machine", "nosuch"],
            capture_output=True, text=True,
            env=dict(os.environ, XDG_STATE_HOME=str(env.state)))
        assert proc.returncode == 1
        assert "machine 'nosuch' is not in the config" in proc.stderr

    def test_no_machine_actionable_error(self, env):
        proc = subprocess.run(
            [str(TOOL), "--verify", "--config", str(env.cfg)],
            capture_output=True, text=True,
            env=dict(os.environ, XDG_STATE_HOME=str(env.state)))
        assert proc.returncode == 1
        assert "no machine selected" in proc.stderr

    def test_secret_machine_env_fallback(self, env):
        env.run("sync")  # seeds targets
        proc = subprocess.run(
            [str(TOOL), "--verify", "--config", str(env.cfg)],
            capture_output=True, text=True,
            env=dict(os.environ, XDG_STATE_HOME=str(env.state),
                     SECRET_MACHINE="testbox"))
        assert proc.returncode == 0


# ---------------------------------------------------------------------------
# concurrency
# ---------------------------------------------------------------------------
class TestConcurrency:
    def test_verbose_sha_line_carries_no_value(self, env):
        env.run("sync", "--verbose")
        # re-run with a change so the written-sha path fires
        env.flip_value("alpha-1", "alpha-2")
        proc = env.run("sync", "--verbose")
        out = env.out_with_values(proc)
        assert "sha256:" in out
        assert "alpha-2" not in out
        assert "alpha-1" not in out
        assert "EXAMPLE_KEY=alpha-2" in env.env_file().read_text()

    def test_parallel_syncs_serialize(self, env):
        # one of the two runs may see the lock held and exit; the end state
        # must still be correct
        procs = [subprocess.Popen(
            [str(TOOL), "sync", "--config", str(env.cfg),
             "--machine", "testbox"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=dict(os.environ, XDG_STATE_HOME=str(env.state),
                     SYNC_FAKE_CLI=str(env.cli))) for _ in range(2)]
        outs = [p.communicate() for p in procs]
        codes = [p.returncode for p in procs]
        assert 0 in codes
        # the non-winner exits 1 naming the lock, never crashes
        for rc, (out, err) in zip(codes, outs):
            if rc != 0:
                assert "holds the lock" in err
        assert "EXAMPLE_KEY=alpha-1" in env.env_file().read_text()
