#!/bin/bash
# Refresh the tooling that chezmoi hooks install, plus the plugin managers.
#
# Version policy: dev tools (go, neovim, kubectl, ...) are pinned in
# .chezmoidata/software.yaml. Bump the pin and run `chezmoi apply` to change a
# version; this script does not float them. It applies any "latest" pins,
# reports lockfile drift (the lock is committed, so relocking is an explicit
# step), and updates the plugin managers.
#
# Usage:
#   ./update.sh            # mise tools, lockfile drift check, plugin managers
#   ./update.sh --system   # also upgrade distro packages (apt/pacman)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$REPO_DIR/.chezmoiscripts"

# mise shims so mise-managed tools (nvim, fzf, ...) resolve in this
# non-interactive shell.
if [ -d "$HOME/.local/share/mise/shims" ]; then
    PATH="$HOME/.local/share/mise/shims:$PATH"
    export PATH
fi

log()  { echo "==> [update] $*"; }
warn() { echo "WARNING: [update] $*" >&2; }

usage() {
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

SYSTEM=false
for arg in "$@"; do
    case "$arg" in
        --system) SYSTEM=true ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown option: $arg (try --help)" >&2
            exit 2
            ;;
    esac
done

# Track failures instead of aborting: one dead network call should not stop the
# rest of the update.
failed=()
run_step() {
    local name="$1"
    shift
    if "$@"; then
        return 0
    fi
    warn "${name} failed"
    failed+=("$name")
}

# Hooks are templates: chezmoi renders them (applying .chezmoidata/software.yaml)
# before running. Render the same way here so update.sh executes exactly what
# `chezmoi apply` would.
# shellcheck disable=SC2317,SC2329  # called indirectly through run_step "$@"
render_and_run() {
    local tmpl="$1" tmp rc
    tmp="$(mktemp)"
    if ! chezmoi execute-template --source "$REPO_DIR" < "$tmpl" > "$tmp"; then
        warn "cannot render ${tmpl##*/}"
        rm -f "$tmp"
        return 1
    fi
    bash "$tmp"
    rc=$?
    rm -f "$tmp"
    return "$rc"
}

# chezmoi is pinned in init.sh rather than software.yaml: it has to exist before
# chezmoi can read any data file. Without this step a machine provisioned before
# a pin bump keeps its old binary forever, because `chezmoi update` pulls the
# repo but never re-runs init.sh -- and an older chezmoi cannot *create*
# post-quantum age recipients (age1pq1...), it can only read them.
# shellcheck disable=SC2317,SC2329  # called indirectly through run_step "$@"
refresh_chezmoi() {
    local pin bin active installed after attempt tmp rc
    pin="$(sed -n 's/^CHEZMOI_VERSION="\(.*\)"/\1/p' "$REPO_DIR/init.sh")"
    if [ -z "$pin" ]; then
        warn "no CHEZMOI_VERSION pin found in init.sh; not touching chezmoi"
        return 0
    fi
    # Inspect the copy this repo installs into (~/.local/bin), not just whatever
    # `chezmoi` resolves to: a distro-wide /usr/local/bin/chezmoi earlier on
    # PATH would otherwise be checked here while the upgrade lands in
    # ~/.local/bin, so the old copy stays active and every run re-downloads.
    bin="$HOME/.local/bin/chezmoi"
    [ -x "$bin" ] || bin="$(command -v chezmoi 2>/dev/null || true)"
    if [ -z "$bin" ]; then
        warn "chezmoi not found in ~/.local/bin or on PATH; skipping its version check"
        return 0
    fi
    active="$(command -v chezmoi 2>/dev/null || true)"
    if [ -n "$active" ] && [ "$(readlink -f "$active")" != "$(readlink -f "$bin")" ]; then
        warn "chezmoi on PATH is ${active}, but this repo manages ${bin}"
    fi
    installed="$("$bin" --version 2>/dev/null \
        | sed -n '1s/^chezmoi version \([^,]*\).*/\1/p')"
    if [ "$installed" = "$pin" ]; then
        log "chezmoi ${installed} is at the pin"
        return 0
    fi
    log "Upgrading chezmoi ${installed:-unknown} -> ${pin}"
    # Same retry shape as init.sh: get.chezmoi.io and the GitHub release it
    # redirects to return 5xx often enough to matter, and an empty download
    # piped straight into `sh` would exit 0.
    for attempt in 1 2 3; do
        tmp="$(mktemp)"
        rc=0
        if curl -fsSL --max-time 60 -o "$tmp" https://get.chezmoi.io && [ -s "$tmp" ]; then
            sh "$tmp" -b "$HOME/.local/bin" -t "$pin" || rc=$?
        else
            rc=1
        fi
        rm -f "$tmp"
        if [ "$rc" -eq 0 ]; then
            break
        fi
        if [ "$attempt" -lt 3 ]; then
            warn "chezmoi download failed (attempt ${attempt}/3), retrying in 5s"
            sleep 5
        fi
    done
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    # Verify the copy that was just installed, regardless of which binary was
    # inspected above. Returning 0 while an older binary is still first on PATH
    # is how this step silently stops working.
    after="$("$HOME/.local/bin/chezmoi" --version 2>/dev/null \
        | sed -n '1s/^chezmoi version \([^,]*\).*/\1/p')"
    if [ "$after" != "$pin" ]; then
        warn "installed chezmoi reports ${after:-unknown}, expected ${pin}"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Distro packages (opt-in: this is the one step that upgrades the whole system)
# ---------------------------------------------------------------------------
if $SYSTEM; then
    if command -v apt-get >/dev/null 2>&1; then
        log "Upgrading distro packages (apt)"
        run_step "apt upgrade" bash -c 'sudo apt-get update -qq && sudo apt-get -y upgrade'
    elif command -v pacman >/dev/null 2>&1; then
        log "Upgrading distro packages (pacman)"
        run_step "pacman -Syu" sudo pacman -Syu --noconfirm
    else
        warn "no supported package manager (apt-get/pacman)"
    fi
fi

# ---------------------------------------------------------------------------
# chezmoi itself (pinned in init.sh; see refresh_chezmoi above)
# ---------------------------------------------------------------------------
if command -v chezmoi >/dev/null 2>&1; then
    log "Checking chezmoi version"
    run_step "chezmoi" refresh_chezmoi
else
    warn "chezmoi not found; skipping its version check"
fi

# ---------------------------------------------------------------------------
# mise-managed tools (versions from .chezmoidata/software.yaml)
# ---------------------------------------------------------------------------
MISE_BIN="$(command -v mise 2>/dev/null || true)"
[ -n "$MISE_BIN" ] || MISE_BIN="$HOME/.local/bin/mise"
if [ -x "$MISE_BIN" ]; then
    # mise is pinned in software.yaml: the committed mise.lock is only
    # reproducible under the version that generated it.
    pinned_mise="$(sed -n 's/^  mise_version: "\(.*\)"/\1/p' \
        "$REPO_DIR/.chezmoidata/software.yaml" | head -1)"
    current_mise="$("$MISE_BIN" --version | awk '{print $1}')"
    if [ -n "$pinned_mise" ] && [ "$current_mise" != "$pinned_mise" ]; then
        warn "mise ${current_mise} != pinned ${pinned_mise}; the mise hook below installs the pinned version"
    fi
    # Pins govern upgrades; this only moves tools declared as "latest".
    log "Upgrading mise tools"
    run_step "mise upgrade" "$MISE_BIN" upgrade --yes
    # Re-run the apply hook so system tool symlinks/shim dirs follow the pins.
    # It also installs the pinned mise, so the lock check below runs against it.
    run_step "mise apply" render_and_run "$SCRIPTS/run_after_05_mise.sh.tmpl"
    # The lock is committed: relocking is an explicit step (`./lock.sh`), so
    # only report drift here.
    log "Checking committed lockfile"
    run_step "lock check" "$REPO_DIR/lock.sh" --check
else
    warn "mise not found; skipping toolchain updates"
fi

# Neovim config is fully chezmoi-managed (LazyVim), so there is no upstream tree
# to pull: lazy.nvim updates LazyVim and every plugin.

# ---------------------------------------------------------------------------
# Cloudflare WARP proxy (report only)
# ---------------------------------------------------------------------------
# The package and its state belong to warp-svc, and `--system` (apt upgrade) is
# what actually updates it. This only surfaces a disconnected proxy, because a
# silently-down proxy makes the per-request `curl -x` calls fail later.
if command -v warp-cli >/dev/null 2>&1; then
    log "Checking the WARP proxy"
    # Capture first: `cmd | grep -q` under pipefail can return 141.
    warp_status="$(warp-cli --accept-tos status 2>/dev/null || true)"
    # Connected does not imply proxy mode: a full-tunnel setup is also
    # "Connected", and there is no localhost proxy in that case.
    warp_mode="$(warp-cli --accept-tos settings 2>/dev/null \
        | sed -n 's/.*Mode: //p' || true)"
    case "$warp_status" in
        *"Status update: Connected"*)
            case "$warp_mode" in
                WarpProxy*)
                    log "WARP: connected (proxy on 127.0.0.1:${warp_mode##*port })"
                    ;;
                *)
                    log "WARP: connected (mode: ${warp_mode:-unknown}; no local proxy)"
                    ;;
            esac
            ;;
        *) warn "WARP: not connected (check: warp-cli --accept-tos status)" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Plugin managers (their own update paths)
# ---------------------------------------------------------------------------
if [ -x "$HOME/.tmux/plugins/tpm/bin/update_plugins" ]; then
    log "Updating tmux plugins"
    run_step "tpm" "$HOME/.tmux/plugins/tpm/bin/update_plugins" all
fi

if command -v fish >/dev/null 2>&1 \
    && [ -f "$HOME/.config/fish/fish_plugins" ] \
    && fish -c 'functions -q fisher' 2>/dev/null; then
    log "Updating fish plugins (fisher)"
    run_step "fisher" fish -c 'fisher update' >/dev/null
fi

if command -v nvim >/dev/null 2>&1 && [ -f "$HOME/.config/nvim/lua/config/lazy.lua" ]; then
    log "Updating Neovim plugins (Lazy)"
    # Headless Lazy update; quiet (very noisy) and non-fatal when offline.
    run_step "lazy" nvim --headless "+Lazy! update" +qa >/dev/null 2>&1
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
if [ "${#failed[@]}" -eq 0 ]; then
    log "done: everything up to date"
    exit 0
fi

warn "finished with ${#failed[@]} failure(s): ${failed[*]}"
exit 1
