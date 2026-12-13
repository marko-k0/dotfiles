#!/bin/bash
# Happier installer (happier.dev).
# Runs via chezmoi AFTER dotfiles are written.
set -euo pipefail
log() { echo "==> [happier] $*"; }

# Same reasoning as the Claude script: avoid network-flaky installers in CI.
if [ -n "${DOTFILES_CI:-}" ]; then
    log "CI environment detected, skipping"
    exit 0
fi

os_id=""
if [ -r /etc/os-release ]; then
    # shellcheck source=/etc/os-release
    . /etc/os-release
    os_id="${ID:-}"
fi
case "$os_id" in
    *raspbian*) log "Raspbian: Happier not installed here"; exit 0 ;;
esac

if command -v happier >/dev/null 2>&1; then
    log "happier already installed"
else
    # Same reason as the Claude hook: fetch to a file so a failed download is
    # an error instead of an empty `bash` invocation.
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    if curl -fsSL --max-time 120 -o "$tmp" https://happier.dev/install && [ -s "$tmp" ]; then
        HAPPIER_NONINTERACTIVE=1 bash "$tmp"
    else
        echo "ERROR: [happier] could not download the installer" >&2
        exit 1
    fi
fi
