#!/bin/bash
# rustup: the toolchain manager only. Rust itself stays out of software.yaml on
# purpose. mise's rust backend exports RUSTUP_TOOLCHAIN, which rustup ranks
# above a repository's rust-toolchain.toml, so a mise-pinned Rust silently
# overrides the version a project asks for. Here rustup installs one floating
# default (bare cargo/rust-analyzer outside a repo still work) and every repo
# that pins a channel gets that channel instead.
set -euo pipefail
log() { echo "==> [rustup] $*"; }

# Toolchain downloads are hundreds of MB; CI asserts the manager only.
if [ -n "${DOTFILES_CI:-}" ]; then
    log "CI environment detected, skipping"
    exit 0
fi

if [ -r /etc/os-release ]; then
    # shellcheck source=/etc/os-release
    . /etc/os-release
    case "${ID:-}" in
        raspbian|raspios) log "Raspbian: rustup not installed here"; exit 0 ;;
    esac
fi

RUSTUP="$(command -v rustup 2>/dev/null || true)"
[ -n "$RUSTUP" ] || RUSTUP="$HOME/.local/share/mise/shims/rustup"
if [ ! -x "$RUSTUP" ]; then
    echo "ERROR: [rustup] not found; is the mise hook installed?" >&2
    exit 1
fi

# A mise shim is a symlink chain ending at the mise binary and dispatches on
# argv[0], so a link to it named rustup-init only makes mise answer "rustup-init
# is not a valid shim". rustup dispatches on argv[0] too, so the proxies step
# needs the real binary: detect a shim by what it resolves to (or by the default
# shim directory, where readlink -f is unavailable) and ask mise for the install.
shim=""
case "$(basename "$(readlink -f "$RUSTUP" 2>/dev/null || printf '%s' "$RUSTUP")")" in
    mise) shim=1 ;;
esac
case "$RUSTUP" in
    */mise/shims/*) shim=1 ;;
esac
if [ -n "$shim" ]; then
    MISE_BIN="$(command -v mise 2>/dev/null || true)"
    [ -n "$MISE_BIN" ] || MISE_BIN="$HOME/.local/bin/mise"
    resolved="$("$MISE_BIN" which rustup 2>/dev/null || true)"
    if [ -z "$resolved" ] || [ ! -x "$resolved" ]; then
        echo "ERROR: [rustup] '$RUSTUP' is a mise shim and 'mise which rustup' returned nothing; run 'mise install'" >&2
        exit 1
    fi
    RUSTUP="$resolved"
fi

# `rustup toolchain install` writes no cargo/rustc proxies in ~/.cargo/bin; only
# the rustup-init entry point sets those up. The same binary serves both, keyed
# on argv[0], so a temporary rustup-init link runs the full install.
if [ -x "$HOME/.cargo/bin/cargo" ]; then
    log "cargo proxies already present"
else
    log "Setting up ~/.cargo/bin proxies"
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' EXIT
    ln -s "$RUSTUP" "$tmpdir/rustup-init"
    if ! "$tmpdir/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none; then
        echo "ERROR: [rustup] could not set up ~/.cargo/bin" >&2
        exit 1
    fi
fi

# A default toolchain keeps bare `cargo`/`rust-analyzer` usable outside a repo
# that pins one; rust-toolchain.toml still wins inside such repos. An existing
# default is left alone, so this never overrides a toolchain you chose yourself.
if [ -n "$("$RUSTUP" default 2>/dev/null || true)" ]; then
    log "default toolchain already set"
else
    log "Installing stable (minimal, plus rust-analyzer and rust-src)"
    "$RUSTUP" toolchain install stable --profile minimal --no-self-update \
        --component rust-analyzer,rust-src
    "$RUSTUP" default stable
fi
