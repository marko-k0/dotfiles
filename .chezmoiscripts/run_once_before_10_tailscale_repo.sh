#!/bin/bash
# Tailscale bootstrap, run BEFORE the packages hook (run_once_before_):
# the apt list in software.yaml declares `tailscale`, but that package only
# exists after this hook adds pkgs.tailscale.com (no distro archive carries
# it; Arch gets it from extra/ and needs nothing here). Mirrors the
# cloudflare-warp repository setup in run_after_15_warp_proxy.sh.tmpl.
# Runs once; all steps are no-ops once the repo is present.
# Joining the tailnet stays manual and per machine: sudo tailscale up
set -euo pipefail
log() { echo "==> [tailscale] $*"; }

# CI containers run the same init flow; adding a third-party apt repo there
# both slows every run and tests Tailscale's CDN more than our repo. CI
# asserts the binaries exist but not the apt source.
if [ -n "${DOTFILES_CI:-}" ]; then
    log "CI environment detected, skipping"
    exit 0
fi

if ! command -v apt-get >/dev/null 2>&1; then
    # Arch ships tailscale in extra/; nothing to prepare there.
    log "no apt-get: Arch and others get tailscale from the distro repo, skipping"
    exit 0
fi

KEYRING=/usr/share/keyrings/tailscale-archive-keyring.gpg
LIST=/etc/apt/sources.list.d/tailscale.list

if [ -s "$KEYRING" ] && [ -s "$LIST" ]; then
    log "tailscale apt repository already present"
    exit 0
fi

log "adding the Tailscale apt repository"
SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO="sudo"

codename=""
if [ -r /etc/os-release ]; then
    # shellcheck source=/dev/null  # runtime file, nothing to follow
    . /etc/os-release
    codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
fi
[ -n "$codename" ] || {
    echo "ERROR: [tailscale] cannot determine the distro codename for the apt line" >&2
    exit 1
}

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
# $codename.noarmor.gpg / $codename.tailscale-keyring.list are exactly the
# artifacts Tailscale's own install.sh uses for apt-keyring setups.
curl -fsSL --retry 3 --max-time 30 \
    -o "$tmp" "https://pkgs.tailscale.com/stable/ubuntu/$codename.noarmor.gpg"
[ -s "$tmp" ] || { echo "ERROR: [tailscale] empty repository key download" >&2; exit 1; }
$SUDO install -m 0644 "$tmp" "$KEYRING"

echo "deb [signed-by=$KEYRING] https://pkgs.tailscale.com/stable/ubuntu $codename main" \
    | $SUDO tee "$LIST" >/dev/null
$SUDO chmod 0644 "$LIST"

log "tailscale repository added; run_once_before_00_packages.sh installs the package next"
