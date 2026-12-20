#!/bin/bash
# Tailscale bootstrap, MUST run before the packages hook. chezmoi executes
# run_once_before_ scripts in ASCENDING lexical order, so a hook that sorts
# before "run_once_before_00_packages.sh" needs '-' not '_' after the number
# ('-' sorts below '_' in ASCII): hence "00-tailscale-repo". The previous
# "_20_" name sorted after the packages hook and a fresh Ubuntu apply died on
# the missing tailscale package before this script ever ran. The apt list in
# software.yaml declares `tailscale`, but that package only exists after this
# hook adds pkgs.tailscale.com (no distro archive carries it; Arch gets it
# from extra/ and needs nothing here). Mirrors the cloudflare-warp repository
# setup in run_after_15_warp_proxy.sh.tmpl.
# Runs once; all steps are no-ops once the repo is present.
# Joining the tailnet stays manual and per machine: sudo tailscale up
set -euo pipefail
log() { echo "==> [tailscale] $*"; }

os_id=""
codename=""
if [ -r /etc/os-release ]; then
    # shellcheck source=/dev/null  # runtime file, nothing to follow
    . /etc/os-release
    os_id="${ID:-}"
    codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
fi

# Raspbian keeps its own VPN setup (run_once_after_50_vpn.sh installs
# tailscale from the upstream installer). software.yaml also lists no
# tailscale there, so skip cleanly and leave that path in charge.
case "$os_id" in
    raspbian|raspios)
        log "Raspbian: the vpn hook owns tailscale here, skipping"
        exit 0
        ;;
esac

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

log "tailscale repository added; the packages hook installs the package next"
