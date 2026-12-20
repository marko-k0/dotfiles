# secret-sync

Materializes values for machine-gated services from an encrypted local config
into the files those services read. The tool is plaintext and reviewable; only
the mapping (`config.toml`) is age-encrypted in this repo and decrypted by
chezmoi at apply time.

## Layout

    ~/.local/share/secret-sync/
        sync.py        this tool (chezmoi-managed, 0755; Python 3 stdlib only)
        config.toml    the mapping (chezmoi-managed, encrypted in the repo, 0600)
        README.md      this file

The config decrypts only on machines whose age identity is a recipient of the
ciphertext. Revocation therefore means: remove the machine's recipient and
re-encrypt the config, because existing ciphertext still decrypts for the old
recipient.

## Config schema

    [machines.example-host]
    keys = ["EXAMPLE_KEY", "ANOTHER_KEY"]

    [keys.EXAMPLE_KEY]
    secret = "EXAMPLE_KEY"                 # key name in the backend, or an explicit id
    files  = ["~/.config/example/env"]     # one secret can feed several targets
    # optional: format = dotenv | fish | raw | systemd-env   (default: by extension)
    # optional: mode = "600"
    # optional: prune = true

Machine selection comes from the data value the hook passes
(`secret_machine`), never from `hostname`: hostnames change when a VM moves.
An unknown machine name fails with one actionable line.

## Backend access

The backend CLI ships via mise (see `software.yaml`, the machine-account CLI).
Authenticate with a machine-account access token:

    mkdir -p ~/.config/bws && chmod 700 ~/.config/bws
    $EDITOR ~/.config/bws/token        # paste the token; keep it 0600, never commit

or export the token as an environment variable for the current session
(`BWS_ACCESS_TOKEN` takes precedence over the file). EU and self-hosted
installations need a one-time server-base configuration; see the CLI's
`--servers-config` option. Sessions cache under `~/.config/bws/state`.

The provider rate-limits many sessions from one address, so the tool calls
`secret list --output json` once per run and indexes the result by key name
and id. It never calls per-secret get.

## Modes

    sync.py                          sync (fetch + write)
    sync.py --if-stale               offline check first; fetch only when stale
    sync.py --check                  fetch, compare, never write; non-zero on drift
    sync.py --verify                 fully offline existence/mode/key-name check
    sync.py --dry-run                names only
    sync.py --machine <name>         override machine selection
    sync.py --config <path>          alternate config (tests)
    sync.py --target <path>          restrict to one target
    sync.py --verbose                names plus sha256 prefixes only
    sync.py --self-test              embedded assertions (no token, no network)

Sync is never implicit. A normal `chezmoi apply` or `chezmoi update` performs
zero network calls and zero writes from this tool; the hook runs `--verify`
only and prints the one command to run when something is missing. Machines
that should sync automatically on apply set the data key explicitly.

## Merge rules (merge, never own)

For dotenv targets:

- parsed value unchanged: the original line is left byte for byte
- parsed value differs: replaced in place, preserving an `export ` prefix and
  the key's position
- key missing: appended at the end, in manifest order
- keys not in the manifest: never touched
- duplicate key: first occurrence updated, later ones removed with a warning
- value containing a newline: refused with an error, never a partial write
- quoting: unquoted when safe, otherwise double-quoted with `"` and `\`
  escaped. Single quotes are forbidden in dotenv targets: the litellm
  bring-up script strips only double quotes.
- drift compares parsed values, not raw lines, so quote-style churn is not
  drift

fish targets get `set -gx KEY 'value'` lines with fish quoting;
systemd-env targets follow systemd's quoting rules; raw targets hold a whole
single value with a trailing newline (the intended shape for
`master_key.txt`).

## Write safety

Temp file plus rename in the same directory; mode enforced (default 0600);
chmod-only when the mode is wrong and the content already matches; symlinks
that escape `$HOME` are refused; concurrent runs serialize on a lock under
`XDG_STATE_HOME`; a file whose final content would be identical is never
rewritten. `prune` removes only keys recorded in the sidecar state file under
`XDG_STATE_HOME`, never keys added by hand. The sidecar records the format
each file was written with, so cleanup re-reads the file the same way even
when the filename does not end in `.fish`/`.txt`; pre-format sidecar rows
(v1) still work via filename inference. No value is ever printed, logged
or echoed, including in error paths; `--verbose` prints names plus sha256
prefixes only.

Missing token: the run skips with the exact command to create the token and
the exact command to run afterwards.

## Service-hook integration

Before restarting a gated service, its hook should verify what it will read:

    ~/.local/share/secret-sync/sync.py --verify --target <their env file>

which fails with one actionable line naming what is missing.

## Local pre-commit gate

Because CI cannot decrypt, verify locally before pushing changes to the
encrypted config:

    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    chezmoi cat ~/.local/share/secret-sync/config.toml > "$TMP/config.toml"
    uv run --with pytest pytest tests/ -q          # unit + e2e (from the repo checkout)
    ~/.local/share/secret-sync/sync.py sync --dry-run --config "$TMP/config.toml" --machine <your-machine>
