#!/bin/bash
# Claude Code installer (claude.ai/install.sh).
# Runs via chezmoi AFTER dotfiles are written.
set -euo pipefail
log() { echo "==> [claude] $*"; }

# downloads.claude.ai 403s datacenter IPs (CI runners), so skip there.
# The installer also wants an interactive terminal on some setups.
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
    *raspbian*) log "Raspbian: Claude Code not installed here"; exit 0 ;;
esac

if command -v claude >/dev/null 2>&1; then
    log "Claude Code already installed"
else
    # Download first: `curl ... | bash` runs an empty/truncated script and
    # exits 0 when the download fails, which reads as success.
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    if curl -fsSL --max-time 120 -o "$tmp" https://claude.ai/install.sh && [ -s "$tmp" ]; then
        bash "$tmp"
    else
        echo "ERROR: [claude] could not download the installer" >&2
        exit 1
    fi
fi
