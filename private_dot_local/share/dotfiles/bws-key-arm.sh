#!/bin/bash
# Arm the Bitwarden SM machine token keeper: prompt for the machine-account
# access token and store it root-only in tmpfs for the lifetime of this boot.
#
# Called by bws-key.service (see that unit for the gating model). Idempotent:
# if a key is already stored, exits 0 without prompting (keeper restart case).
#
# The key is held in /run/bws-key/access-token (0600, root) and is used by
# consumers through the environment:
#   BWS_ACCESS_TOKEN="$(cat /run/bws-key/access-token)" bws secret get <uuid>
# (bws has no token-file option; --access-token takes the value itself).
# Consumers must NOT have Requires= dropped to Wants=: the queueing
# behaviour IS the security property.
set -euo pipefail

log()  { echo "==> [bws-key] $*"; }
warn() { echo "WARNING: [bws-key] $*" >&2; }

RUNDIR=/run/bws-key
TOKEN_FILE="$RUNDIR/access-token"
PROMPT="Bitwarden SM machine access token"

if [ -s "$TOKEN_FILE" ]; then
    log "already armed (key present from earlier this boot); nothing to do"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: [bws-key] must run as root (systemd does this); abort" >&2
    exit 1
fi

# systemd-ask-password reads from the active console. In an SSH session answer
# the pending prompt with:  sudo systemd-tty-ask-password-agent --query
# A trailing newline is stripped. An empty answer is refused and re-prompted
# here, in-process: exiting instead would end the oneshot unit, so the unit
# would leave "activating" and every queued dependent would fail its
# dependency job rather than waiting for the next answer.
log "waiting for $PROMPT (console prompt)"
while :; do
    answer="$(systemd-ask-password --timeout=0 "$PROMPT")" || {
        warn "could not read the key (no console?)"; exit 1;
    }
    if [ -n "$answer" ]; then
        break
    fi
    warn "empty key entered; refusing to store it (ask again)"
done

# Never put the token on a command line or in a here-doc that could hit a
# shell history or ps listing: write via stdin redirection from the variable
# using printf's %s (no echo, no echo -e mangling).
umask 077
printf '%s\n' "$answer" > "$TOKEN_FILE"
unset answer

chmod 0600 "$TOKEN_FILE"
log "key stored in tmpfs ($TOKEN_FILE); valid until reboot"
