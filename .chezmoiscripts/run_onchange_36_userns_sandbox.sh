#!/bin/bash
# Unprivileged-userns sandbox support (bubblewrap + AppArmor userns profile).
# Ubuntu 24.04+ ships kernel.apparmor_restrict_unprivileged_userns=1: bwrap
# then fails with "setting up uid map: Permission denied", which breaks
# sandboxed agents (omnigent linux_bwrap, ai-jail). The distro solves this for
# podman/buildah/crun by shipping userns-granting profiles; this hook does the
# same for bwrap, preferring the reference profile from apparmor-profiles
# over hand-written policy. Everything is scoped to /usr/bin/bwrap; ai-jail
# delegates to bwrap, so that is the only binary needing coverage. The
# restriction itself stays enabled; only a broken setup falls back to the
# sysctl weakening, and that is logged loudly.
# Runs via chezmoi whenever this script's contents change (run_onchange).
set -euo pipefail
log() { echo "==> [userns] $*"; }

RESTRICT_FILE=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
EXTRA_PROFILE=/usr/share/apparmor/extra-profiles/bwrap-userns-restrict
ETC_PROFILE=/etc/apparmor.d/bwrap-userns-restrict
HOOK_MARKER="# managed by dotfiles run_onchange_36_userns_sandbox"

# AppArmor must be active in the *kernel*, not merely installed: bare Docker
# containers have no securityfs mount, the parser then fails with the same
# rc=1 as a benign empty match, and loading policy would be impossible while
# the failing probe would trigger the sysctl weakening. Neither is wanted
# there; bwrap-under-AppArmor is a host concern.
if [ ! -d /sys/kernel/security/apparmor ]; then
    log "AppArmor not active (no securityfs); skipping"
    exit 0
fi

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
else
    SUDO="sudo"
fi

# Nothing to do on kernels without the restriction (or when it is off), or
# when AppArmor/bwrap are not present at all.
if [ ! -r "$RESTRICT_FILE" ]; then
    log "no apparmor_restrict_unprivileged_userns sysctl; skipping"
    exit 0
fi
if [ "$(cat "$RESTRICT_FILE")" != "1" ]; then
    log "unprivileged userns restriction not enabled; skipping"
    exit 0
fi
if ! command -v apparmor_parser >/dev/null 2>&1; then
    log "apparmor_parser not installed; skipping"
    exit 0
fi
if ! command -v bwrap >/dev/null 2>&1; then
    log "bwrap not installed; skipping"
    exit 0
fi

# podman, buildah and crun already have distro-shipped userns profiles; do not
# touch them. Detect any other already-loaded profile attaching /usr/bin/bwrap
# (excluding this hook's own file) and defer to it.
existing=""
for f in /etc/apparmor.d/*; do
    [ "$f" = "$ETC_PROFILE" ] && continue
    if grep -qE '^profile [^[:space:]]+ /usr/bin/bwrap([[:space:]]|$)' "$f" 2>/dev/null; then
        existing="$f"
        break
    fi
done
if [ -n "$existing" ]; then
    log "existing bwrap profile found in ${existing}; leaving it alone"
else
    if [ -f "$EXTRA_PROFILE" ]; then
        # Prefer the distro reference profile. Copy only when it differs, then
        # reload; both steps are no-ops on an unchanged system.
        if [ ! -f "$ETC_PROFILE" ] || ! cmp -s "$EXTRA_PROFILE" "$ETC_PROFILE"; then
            log "installing distro reference profile ${EXTRA_PROFILE##*/}"
            $SUDO cp "$EXTRA_PROFILE" "$ETC_PROFILE"
            $SUDO apparmor_parser -r "$ETC_PROFILE"
        else
            log "bwrap profile already current"
        fi
    else
        # Fallback: minimal generated profile with the same shape (userns
        # allowed for bwrap, children stacked without capabilities).
        if [ ! -f "$ETC_PROFILE" ] || ! grep -qF "$HOOK_MARKER" "$ETC_PROFILE"; then
            log "distro reference profile not available; writing minimal profile"
            $SUDO tee "$ETC_PROFILE" >/dev/null <<'PROFILE'
# managed by dotfiles run_onchange_36_userns_sandbox
abi <abi/4.0>,
include <tunables/global>
profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
  include if exists <local/bwrap-userns>
}
PROFILE
            if ! $SUDO apparmor_parser -r "$ETC_PROFILE" 2>/dev/null; then
                log "abi/4.0 parse failed; retrying without the abi line"
                $SUDO sed -i '/^abi <abi\/4.0>/d' "$ETC_PROFILE"
                $SUDO apparmor_parser -r "$ETC_PROFILE"
            fi
        else
            log "bwrap profile already installed"
        fi
    fi
fi

# The proof is functional: whatever policy is in place, bwrap must work.
if bwrap --ro-bind / / --dev /dev true 2>/dev/null; then
    log "bwrap userns OK; apparmor_restrict_unprivileged_userns stays 1"
    exit 0
fi

# Weakened fallback only when policy did not help: disable the restriction
# system-wide. Loud, and only on the path that needs it.
log "WARNING: bwrap still failing; weakening fallback (sysctl userns=0)"
printf '# Warning: fallback written by dotfiles run_onchange_36_userns_sandbox\nkernel.apparmor_restrict_unprivileged_userns = 0\n' \
    | $SUDO tee /etc/sysctl.d/90-allow-userns.conf >/dev/null
$SUDO sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
log "fallback applied; bwrap probe should now pass"
bwrap --ro-bind / / --dev /dev true
