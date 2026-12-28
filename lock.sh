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
# npm-backed tools resolve their dependency tree into sidecar files that the
# lock references by relative path (`aube.path = ".mise/locks/<tool>/<ver>"`).
# They sit beside the lock, so they are committed and deployed with it: with
# the lock present but the sidecars missing, `mise install` dies with
# "dependency sidecar ...: No such file or directory" before installing anything.
# Source dir is spelled `dot_mise` because chezmoi drops a source entry whose
# name starts with a dot; it deploys as ~/.config/mise/.mise.
SIDE="$REPO_DIR/private_dot_config/mise/dot_mise/locks"

mode="write"
case "${1:-}" in
    --check) mode="check" ;;
    "") ;;
    *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

pinned="$(sed -n 's/^  mise_version: "\(.*\)"/\1/p' "$DATA" | head -1)"
[ -n "$pinned" ] || { echo "ERROR: mise_version not found in $DATA" >&2; exit 1; }

# Pick a mise that matches the pin, wherever it is: an older copy earlier on
# PATH must not shadow the one the mise hook installed in ~/.local/bin.
mise_version() { "$1" --version 2>/dev/null | awk '{print $1}'; }

MISE_BIN=""
tried=""
for candidate in "$(command -v mise 2>/dev/null || true)" "$HOME/.local/bin/mise"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    version="$(mise_version "$candidate")"
    tried="${tried} ${candidate} (${version:-unknown})"
    if [ "$version" = "$pinned" ]; then
        MISE_BIN="$candidate"
        break
    fi
done

if [ -z "$MISE_BIN" ]; then
    echo "ERROR: no mise ${pinned} found; tried:${tried:- none}" >&2
    echo "       run 'chezmoi apply' (the mise hook installs the pinned version)" >&2
    exit 1
fi

work="$(mktemp -d)"
# `mise lock` unpacks node into the temporary data dir to resolve the npm tools'
# dependency sidecars, and a plain `rm -rf` of that tree can lose the race with
# the tail end of the extraction ("Directory not empty"). Cleanup must never
# decide the exit status, so retry once and ignore the result either way.
trap 'rm -rf "$work" 2>/dev/null || { sleep 1; rm -rf "$work" 2>/dev/null; } || true' EXIT

chezmoi execute-template --source "$REPO_DIR" \
    < "$REPO_DIR/private_dot_config/mise/config.toml.tmpl" > "$work/mise.toml"

export MISE_DATA_DIR="$work/data" MISE_CONFIG_DIR="$work/cfg"
"$MISE_BIN" trust -q "$work/mise.toml" 2>/dev/null || true
(cd "$work" && "$MISE_BIN" lock)

if [ "$mode" = "check" ]; then
    rc=0
    diff -u "$LOCK" "$work/mise.lock" || rc=1
    if [ -d "$SIDE" ] || [ -d "$work/.mise/locks" ]; then
        diff -ru "$SIDE" "$work/.mise/locks" || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: mise.lock is not current; run ./lock.sh and commit the result" >&2
        exit 1
    fi
    echo "mise.lock is current"
else
    cp "$work/mise.lock" "$LOCK"
    rm -rf "$SIDE"
    if [ -d "$work/.mise/locks" ]; then
        mkdir -p "$(dirname "$SIDE")"
        cp -R "$work/.mise/locks" "$SIDE"
    fi
    echo "wrote $LOCK"
fi
