#!/bin/bash
# Regenerate (or verify) private_dot_config/mise/mise.lock.
#
# The lock is committed: it records a per-platform sha256 for every tool, and
# the mise hook installs with --locked, so an artifact that is not in the lock
# is refused instead of trusted. It is generated from the *rendered*
# config.toml (the same output chezmoi deploys), using the mise version pinned
# in software.yaml, because mise bundles the aqua-registry snapshot that
# supplies the digests.
#
# Usage:
#   ./lock.sh            # rewrite the committed lock
#   ./lock.sh --check    # exit non-zero if the lock is not current (CI)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA="$REPO_DIR/.chezmoidata/software.yaml"
LOCK="$REPO_DIR/private_dot_config/mise/mise.lock"

mode="write"
case "${1:-}" in
    --check) mode="check" ;;
    "") ;;
    *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

pinned="$(sed -n 's/^  mise_version: "\(.*\)"/\1/p' "$DATA" | head -1)"
[ -n "$pinned" ] || { echo "ERROR: mise_version not found in $DATA" >&2; exit 1; }

MISE_BIN="$(command -v mise 2>/dev/null || true)"
[ -n "$MISE_BIN" ] || MISE_BIN="$HOME/.local/bin/mise"
[ -x "$MISE_BIN" ] || { echo "ERROR: mise not found" >&2; exit 1; }

current="$("$MISE_BIN" --version | awk '{print $1}')"
if [ "$current" != "$pinned" ]; then
    echo "ERROR: mise ${current} != pinned ${pinned}" >&2
    echo "       install the pinned version (init.sh does this) before locking" >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

chezmoi execute-template --source "$REPO_DIR" \
    < "$REPO_DIR/private_dot_config/mise/config.toml.tmpl" > "$work/mise.toml"

export MISE_DATA_DIR="$work/data" MISE_CONFIG_DIR="$work/cfg"
"$MISE_BIN" trust -q "$work/mise.toml" 2>/dev/null || true
(cd "$work" && "$MISE_BIN" lock)

if [ "$mode" = "check" ]; then
    if ! diff -u "$LOCK" "$work/mise.lock"; then
        echo "ERROR: mise.lock is not current; run ./lock.sh and commit the result" >&2
        exit 1
    fi
    echo "mise.lock is current"
else
    cp "$work/mise.lock" "$LOCK"
    echo "wrote $LOCK"
fi
