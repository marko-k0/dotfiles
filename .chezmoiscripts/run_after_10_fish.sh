#!/bin/bash
# Fisher + fish plugins (from ~/.config/fish/fish_plugins).
# Runs via chezmoi AFTER dotfiles are written, on EVERY apply: fish_plugins is a
# dotfile, so a pin change never alters this script's content hash and a
# run_once_ hook would never notice it. The no-op path is one `fisher list`
# call; `fisher update` (which re-downloads every plugin) only runs on drift.
#
# `fisher update` with no arguments reconciles to fish_plugins: it installs what
# is missing, updates what is listed, and removes what is no longer listed.
set -euo pipefail
log() { echo "==> [fish] $*"; }

os_id=""
if [ -r /etc/os-release ]; then
    # shellcheck source=/etc/os-release
    . /etc/os-release
    os_id="${ID:-}"
fi
case "$os_id" in
    *raspbian*) log "Raspbian: Fisher skipped (fish too old for plugins)"; exit 0 ;;
esac

command -v fish >/dev/null 2>&1 || { log "fish not installed, skipping"; exit 0; }

# The plugin list is deployed by chezmoi; skip plugin install when it was
# deliberately removed (Raspbian compat).
PLUGINS="$HOME/.config/fish/fish_plugins"
if [ ! -f "$PLUGINS" ]; then
    log "no fish_plugins, skipping Fisher"
    exit 0
fi

# Plugin specs are "owner/repo" or "owner/repo@ref" (fisher lowercases them).
# Normalize both sides before comparing so ordering/whitespace do not matter.
normalize() {
    sed -e 's/[[:space:]]//g' | grep -v '^$' | tr '[:upper:]' '[:lower:]' | sort -u
}

desired="$(normalize < "$PLUGINS")"
installed=""
if fish -c 'functions -q fisher' 2>/dev/null; then
    installed="$(fish -c 'fisher list' 2>/dev/null | normalize)"
fi

if [ -n "$installed" ] && [ "$installed" = "$desired" ]; then
    log "plugins match fish_plugins"
    exit 0
fi

log "Installing/updating plugins"
if ! fish -c 'functions -q fisher' 2>/dev/null; then
    # Fisher bootstraps from a script fetched at install time, and the fetch is
    # the fragile part: an error page or an empty body used to be piped
    # straight into `source`, which fails to parse, leaves `fisher` undefined,
    # and then `fisher install` exits 127 - the hook dies over a 5xx. Fetch to a
    # file, check it is actually fisher and that it parses, retry, and only then
    # install.
    fisher_src="$(mktemp)"
    # Removed on every path: a failed `source` or `fisher install` under `set -e`
    # used to exit with the download still in the temporary directory.
    trap 'rm -f "$fisher_src"' EXIT
    tries=0
    fetched=""
    while [ "$tries" -lt 3 ]; do
        tries=$((tries + 1))
        # `fish -n` parses without running, so a body that looks like fisher and
        # is truncated mid-definition is retried like any other bad fetch
        # instead of being sourced outside the loop and ending the hook. Its
        # parse error is left on stderr, because that is the only clue when a
        # fetch keeps looking good and keeps being unusable.
        if curl -fsSL --max-time 60 -o "$fisher_src" \
                https://raw.githubusercontent.com/jorgebucaran/fisher/main/functions/fisher.fish &&
            grep -q 'function fisher' "$fisher_src" &&
            fish -n "$fisher_src"; then
            fetched=1
            break
        fi
        log "fisher bootstrap unusable (attempt ${tries} of 3)"
        sleep 3
    done
    if [ -z "$fetched" ]; then
        echo "ERROR: could not fetch the fisher bootstrap script after 3 attempts" >&2
        exit 1
    fi
    # shellcheck disable=SC2016  # $argv is fish's, expanded by the shell this spawns
    fish -c 'source "$argv[1]"; and fisher install jorgebucaran/fisher' "$fisher_src"
fi
fish -c 'fisher update'
log "Fisher and plugins up to date"
