#!/bin/bash
# tailscaled post-install enablement (after the packages hook installed it).
# Without this hook the daemon stays disabled until someone remembers to run
# systemctl manually. Runs via chezmoi AFTER dotfiles are written; a fresh
# machine reaches here with tailscaled installed but inactive.
set -euo pipefail
log() { echo "==> [tailscale] $*"; }

command -v tailscaled >/dev/null 2>&1 || { log "tailscaled not installed, skipping"; exit 0; }
command -v systemctl >/dev/null 2>&1 || { log "no systemctl, skipping"; exit 0; }

# Ask whether PID 1 is systemd, NOT whether the system is healthy:
# is-system-running reports degraded (nonzero exit) when any unrelated unit
# failed, which must not block enabling tailscaled. A missing /run/systemd/
# system means no systemd at all (containers, WSL1): skip there.
if [ ! -d /run/systemd/system ]; then
    log "systemd not active, skipping"
    exit 0
fi

# is-enabled covers both disabled and the static/generate "not-found" states.
if systemctl is-enabled tailscaled >/dev/null 2>&1; then
    log "tailscaled already enabled"
else
    log "enabling tailscaled"
    SUDO=""
    [ "$(id -u)" -eq 0 ] || SUDO="sudo"
    $SUDO systemctl enable tailscaled
fi

# The daemon being active is orthogonal to enabled: a live machine needs it
# running now, not just on the next boot.
if systemctl is-active --quiet tailscaled; then
    log "tailscaled already running"
else
    log "starting tailscaled"
    SUDO=""
    [ "$(id -u)" -eq 0 ] || SUDO="sudo"
    $SUDO systemctl start tailscaled
fi

log "join the tailnet with: sudo tailscale up"
