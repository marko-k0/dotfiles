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
# Both modes start from the committed lock: `mise lock` keeps locked versions
# unless it has to move them, so the result changes when the manifest does
# (a version bumped in software.yaml, a tool added or removed) and not when a
# registry publishes a new patch under a semver range. That distinction is the
# whole point: an npm-backed tool's dependency sidecar used to be re-resolved
# from scratch on every run, so an unrelated upstream patch made CI red on
# every branch with nothing in this repo to fix. Use `--bump` to take those
# upstream updates on purpose.
#
# Usage:
#   ./lock.sh            # write the lock, keeping locked versions that still match
#   ./lock.sh --check    # exit non-zero if the manifest needs a lock change (CI)
#   ./lock.sh --bump     # also re-resolve version ranges, then write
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
bump=0
case "${1:-}" in
    --check) mode="check" ;;
    --bump) bump=1 ;;
    "") ;;
    *) echo "usage: $0 [--check|--bump]" >&2; exit 2 ;;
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

# Seed the committed lock before locking, so `mise lock` starts from what is
# already pinned instead of resolving every range from nothing. Both the lock
# and the npm dependency sidecars go in, because mise addresses the sidecars by
# relative path and would otherwise consider them absent and rebuild them.
# A sidecar the repo does not have stays absent, so the diff below still reports
# it: seeding must not hide a lock that is missing a file.
if [ -f "$LOCK" ]; then
    cp "$LOCK" "$work/mise.lock"
fi
if [ -d "$SIDE" ]; then
    mkdir -p "$work/.mise/locks"
    cp -R "$SIDE/." "$work/.mise/locks/"
fi

lock_args=()
if [ "$bump" = 1 ]; then
    lock_args+=("--bump")
fi
(cd "$work" && "$MISE_BIN" lock "${lock_args[@]}")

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
