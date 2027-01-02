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
# `mise lock` keeps a version that is already locked, so seeding the committed
# lock makes the result move only when the manifest does (a bump in
# software.yaml, a tool added or removed) and not when a registry publishes a
# new patch under a semver range. That is the point: resolving from nothing
# made one unrelated upstream patch redden every branch, with nothing here to
# fix. `--bump` takes those upstream updates on purpose.
#
# Usage:
#   ./lock.sh            # write the lock
#   ./lock.sh --check    # exit non-zero if the manifest needs a lock change (CI)
#   ./lock.sh --bump     # re-resolve the ranges as well, then write
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MISE_DIR="$REPO_DIR/private_dot_config/mise"
DATA="$REPO_DIR/.chezmoidata/software.yaml"
LOCK="$MISE_DIR/mise.lock"
# npm-backed tools resolve their dependency tree into sidecar files the lock
# references by relative path (`aube.path = ".mise/locks/<tool>/<ver>"`). They
# are committed beside the lock because `mise install` dies with "dependency
# sidecar ...: No such file or directory" when they are absent.
# `dot_mise` is chezmoi's spelling; it deploys as ~/.config/mise/.mise.
SIDE="$MISE_DIR/dot_mise/locks"

case "${1:-}" in
    "")     mode="write" ;;
    --check) mode="check" ;;
    --bump) mode="bump" ;;
    *) echo "usage: $0 [--check|--bump]" >&2; exit 2 ;;
esac

pinned="$(sed -n 's/^  mise_version: "\(.*\)"/\1/p' "$DATA" | head -1)"
[ -n "$pinned" ] || { echo "ERROR: mise_version not found in $DATA" >&2; exit 1; }

# An older mise earlier on PATH must not shadow the one the mise hook installed
# in ~/.local/bin: the digests come from the aqua snapshot it bundles.
mise_bin=""
tried=""
for candidate in "$(command -v mise || true)" "$HOME/.local/bin/mise"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    version="$("$candidate" --version 2>/dev/null | awk '{print $1}')"
    tried="$tried ${candidate:-none} (${version:-unknown})"
    [ "$version" = "$pinned" ] && { mise_bin="$candidate"; break; }
done
if [ -z "$mise_bin" ]; then
    echo "ERROR: no mise $pinned found; tried:${tried:- none}" >&2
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
    < "$MISE_DIR/config.toml.tmpl" > "$work/mise.toml"

export MISE_DATA_DIR="$work/data" MISE_CONFIG_DIR="$work/cfg"
"$mise_bin" trust -q "$work/mise.toml" 2>/dev/null || true

# Seed what is committed: the lock, and the sidecars beside it, which mise
# addresses by relative path and would otherwise rebuild. A sidecar the repo
# does not have stays absent, so the diff below still reports it.
if [ -f "$LOCK" ]; then
    cp "$LOCK" "$work/mise.lock"
fi
if [ -d "$SIDE" ]; then
    mkdir -p "$work/.mise/locks"
    cp -R "$SIDE/." "$work/.mise/locks/"
fi

lock_args=()
[ "$mode" = bump ] && lock_args+=(--bump)
(cd "$work" && "$mise_bin" lock "${lock_args[@]}")

if [ "$mode" != check ]; then
    cp "$work/mise.lock" "$LOCK"
    rm -rf "$SIDE"
    if [ -d "$work/.mise/locks" ]; then
        cp -R "$work/.mise/locks" "$SIDE"
    fi
    echo "wrote $LOCK"
    exit 0
fi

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
