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
# sysctl weakening, and even that is reverted when it does not fix bwrap.
# Runs via chezmoi whenever this script's contents change (run_onchange).
set -euo pipefail
log() { echo "==> [userns] $*"; }
warn() { echo "WARNING: [userns] $*" >&2; }

RESTRICT_FILE=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
EXTRA_PROFILE=/usr/share/apparmor/extra-profiles/bwrap-userns-restrict
ETC_PROFILE=/etc/apparmor.d/bwrap-userns-restrict
HOOK_MARKER="# managed by dotfiles run_onchange_36_userns_sandbox"
SYSCTL_NAME=kernel.apparmor_restrict_unprivileged_userns
SYSCTL_CONF=/etc/sysctl.d/90-allow-userns.conf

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
    log "no $SYSCTL_NAME sysctl; skipping"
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

# Ownership: this hook may only rewrite a profile file it wrote itself
# (identified by the marker). Anything else in /etc/apparmor.d attaching
# /usr/bin/bwrap - the distro's own files or an administrator's customized
# copy - is left untouched, with or without backup.
hook_owns_profile() {
    [ -f "$ETC_PROFILE" ] && grep -qF "$HOOK_MARKER" "$ETC_PROFILE"
}

# Loading is asserted, not assumed: files matching on disk do not prove the
# profile is loaded into the kernel (a previous run can have copied fine and
# failed at parser time). Always reload when we reach the install branch;
# apparmor_parser -r on a loaded, identical profile is cheap and idempotent.
load_profile() {
    local file="$1"
    local name
    name="$(sed -n 's/^profile \([^ ]*\).*/\1/p' "$file" | head -1)"
    if [ -z "$name" ]; then
        warn "cannot extract profile name from $file"
        return 1
    fi
    if ! $SUDO apparmor_parser -r "$file" 2>/dev/null; then
        warn "apparmor_parser failed for $file"
        return 1
    fi
    # Confirm the kernel actually took it. securityfs lists entries as
    # "name (mode)", e.g. "bwrap (enforce)": match the name at line start,
    # not the whole line. Root-readable, hence the SUDO.
    if ! $SUDO grep -qE "^${name}([[:space:]]|$)" \
        /sys/kernel/security/apparmor/profiles 2>/dev/null; then
        warn "profile ${name} absent from the kernel profile list"
        return 1
    fi
    return 0
}

# podman, buildah and crun already have distro-shipped userns profiles; do not
# touch them. Any other profile attaching /usr/bin/bwrap (excluding the file
# this hook owns) also wins: defer to it.
existing=""
for f in /etc/apparmor.d/*; do
    [ "$f" = "$ETC_PROFILE" ] && continue
    if grep -qE '^profile [^[:space:]]+ /usr/bin/bwrap([[:space:]]|$)' "$f" 2>/dev/null; then
        existing="$f"
        break
    fi
done

installed=""
if [ -n "$existing" ]; then
    log "existing bwrap profile found in ${existing}; leaving it alone"
    installed="existing"
elif hook_owns_profile && [ -f "$EXTRA_PROFILE" ] && cmp -s "$EXTRA_PROFILE" "$ETC_PROFILE"; then
    # Our copy of the reference profile, unchanged upstream. Still (re)load it:
    # identical bytes do not prove the kernel has the profile loaded (e.g. the
    # previous run failed between cp and parser).
    log "bwrap profile file is current; ensuring it is loaded"
    if load_profile "$ETC_PROFILE"; then
        installed="reference"
    else
        warn "profile is on disk but will not load; see errors above"
    fi
elif hook_owns_profile || [ ! -f "$ETC_PROFILE" ]; then
    # Either no profile file yet, or one this hook wrote (safe to rewrite).
    if [ -f "$EXTRA_PROFILE" ]; then
        log "installing distro reference profile ${EXTRA_PROFILE##*/}"
        $SUDO cp "$EXTRA_PROFILE" "$ETC_PROFILE"
    else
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
        if ! load_profile "$ETC_PROFILE"; then
            log "abi/4.0 parse failed; retrying without the abi line"
            $SUDO sed -i '/^abi <abi\/4.0>/d' "$ETC_PROFILE"
        fi
    fi
    if load_profile "$ETC_PROFILE"; then
        installed="new"
    else
        warn "could not load $ETC_PROFILE; removing our file to avoid a stale half-state"
        $SUDO rm -f "$ETC_PROFILE"
    fi
else
    # A profile file exists that this hook does not own and no other file
    # attaches /usr/bin/bwrap: treat it as administrator policy.
    log "${ETC_PROFILE} exists but is not managed by this hook; leaving it alone"
    installed="admin"
fi

# The proof is functional: whatever policy is in place, bwrap must work.
if [ -n "$installed" ] && bwrap --ro-bind / / --dev /dev true 2>/dev/null; then
    log "bwrap userns OK; $SYSCTL_NAME stays 1"
    exit 0
fi

# Weakened fallback only when policy did not help: disable the restriction
# system-wide, LIVE FIRST, and persist it only after the probe actually
# passes. If even that cannot make bwrap work (e.g. exhausted namespace
# limits), roll everything back: leaving the machine weakened without a
# working sandbox survives reboots and helps nobody.
log "WARNING: bwrap still failing; trying weakened fallback ($SYSCTL_NAME=0)"
prev_value="$(cat "$RESTRICT_FILE")"
prev_conf=""
[ -f "$SYSCTL_CONF" ] && prev_conf="$(cat "$SYSCTL_CONF")"

# shellcheck disable=SC2317,SC2329  # only referenced by the EXIT trap string below
cleanup_fallback() {
    $SUDO sysctl -w "$SYSCTL_NAME=$prev_value" >/dev/null
    if [ -n "$prev_conf" ]; then
        printf '%s\n' "$prev_conf" | $SUDO tee "$SYSCTL_CONF" >/dev/null
    else
        $SUDO rm -f "$SYSCTL_CONF"
    fi
}

# Any exit past this point happens with the LIVE setting at 0: restore state
# no matter how we leave (failed probe, failed conf write, interrupt). rc is
# pre-assigned so shellcheck sees the assignment the trap reads.
rc=0
trap 'rc=$?; cleanup_fallback; warn "fallback rolled back (rc=$rc)"; exit $rc' EXIT

if ! $SUDO sysctl -w "$SYSCTL_NAME=0" >/dev/null; then
    warn "cannot set $SYSCTL_NAME at runtime; giving up"
    exit 1
fi
if bwrap --ro-bind / / --dev /dev true 2>/dev/null; then
    # Persist only when the weakened state is proven to work AND the write
    # succeeds; otherwise the trap restores the protected setting.
    if printf '# Warning: fallback written by dotfiles run_onchange_36_userns_sandbox\n%s = 0\n' "$SYSCTL_NAME" \
        | $SUDO tee "$SYSCTL_CONF" >/dev/null; then
        trap - EXIT
        warn "fallback applied and persisted ($SYSCTL_CONF): the sandbox works only with AppArmor userns protection disabled. Investigate the profile instead of keeping this long-term."
        exit 0
    fi
    warn "could not persist $SYSCTL_CONF; restoring protection"
    exit 1
fi

warn "bwrap fails even with the restriction disabled"
exit 1
