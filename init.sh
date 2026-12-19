#!/bin/bash
# Bootstrap: installs chezmoi, points it at this repo, applies everything.
# All real setup lives in run_once_before_* / run_once_after_* scripts that
# chezmoi executes (before/after writing dotfiles). Re-running this script is
# always safe.
#
# Usage: bash init.sh
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

# --- Minimal prerequisites: curl (for the chezmoi installer) ---------------
if ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update -qq && sudo apt-get install -y curl
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm --needed curl
    else
        echo "ERROR: curl is required to install chezmoi" >&2
        exit 1
    fi
fi

# --- chezmoi ----------------------------------------------------------------
# Pinned rather than "latest": v2.75.0 is the first release where age encryption
# uses post-quantum hybrid keys (ML-KEM-768 + X25519) by DEFAULT, i.e. the first
# version that can *create* age1pq1... recipients as well as read them. Pinning
# also keeps encryption behaviour identical across machines. Bump this line to
# upgrade; a machine already on the pin skips the download entirely.
CHEZMOI_VERSION="v2.75.0"

# Download the installer to a file first: `sh -c "$(curl ...)"` exits 0 on an
# empty download, so a failed fetch would look like success. get.chezmoi.io and
# the GitHub release it redirects to occasionally return 5xx, hence the retries.
install_chezmoi() {
    local tmp rc=0
    tmp="$(mktemp)"
    if curl -fsSL --max-time 60 -o "$tmp" https://get.chezmoi.io && [ -s "$tmp" ]; then
        sh "$tmp" -b "$HOME/.local/bin" -t "$CHEZMOI_VERSION" || rc=$?
    else
        rc=1
    fi
    rm -f "$tmp"
    return "$rc"
}

# `chezmoi --version` prints "chezmoi version v2.75.0, commit ..., built at ...".
# sed/awk instead of `| head -1` so a closed pipe cannot turn into SIGPIPE (141)
# under `set -o pipefail` on a closed stdout.
#
# Both helpers prefer the copy this script installs (~/.local/bin): a distro-wide
# /usr/local/bin/chezmoi earlier on PATH would otherwise be inspected here while
# the upgrade lands in ~/.local/bin, so the old copy would stay active and every
# run would download again.
chezmoi_bin() {
    if [ -x "$HOME/.local/bin/chezmoi" ]; then
        echo "$HOME/.local/bin/chezmoi"
    else
        command -v chezmoi 2>/dev/null || true
    fi
}

installed_chezmoi_version() {
    local bin
    bin="$(chezmoi_bin)"
    [ -n "$bin" ] || return 1
    "$bin" --version 2>/dev/null | sed -n '1s/^chezmoi version \([^,]*\).*/\1/p'
}

installed="$(installed_chezmoi_version || true)"
if [ "$installed" = "$CHEZMOI_VERSION" ]; then
    echo "==> chezmoi ${installed} already installed"
else
    if [ -n "$installed" ]; then
        echo "==> Upgrading chezmoi ${installed} -> ${CHEZMOI_VERSION}..."
    else
        echo "==> Installing chezmoi ${CHEZMOI_VERSION}..."
    fi
    for attempt in 1 2 3; do
        if install_chezmoi; then
            break
        fi
        if [ "$attempt" -eq 3 ]; then
            if [ -n "$installed" ]; then
                echo "ERROR: could not upgrade chezmoi after 3 attempts" >&2
                echo "       continuing with ${installed}; encrypted targets may not apply" >&2
            else
                echo "ERROR: could not install chezmoi after 3 attempts" >&2
                exit 1
            fi
        fi
        if [ "$attempt" -lt 3 ]; then
            echo "    download failed (attempt ${attempt}/3), retrying in 5s" >&2
            sleep 5
        fi
    done
fi
export PATH="$HOME/.local/bin:$PATH"
command -v chezmoi >/dev/null 2>&1 || {
    echo "ERROR: chezmoi is not on PATH after installation" >&2
    exit 1
}
# Whatever happened above, say so if we are not on the pin: an older chezmoi
# cannot create post-quantum recipients (encrypted_*.age targets then fail).
actual_version="$(installed_chezmoi_version || true)"
if [ "$actual_version" != "$CHEZMOI_VERSION" ]; then
    echo "WARNING: chezmoi ${actual_version:-unknown} != pinned ${CHEZMOI_VERSION}" >&2
    echo "         PQ age keys (age1pq1...) need ${CHEZMOI_VERSION} or newer" >&2
fi

# --- Point chezmoi at this checkout (supports worktrees) --------------------
# Only the sourceDir key is replaced: other settings in an existing
# chezmoi.toml ([data], [edit], [diff], ...) are preserved. The previous file
# is kept as a backup the first time this points somewhere else.
echo "==> Configuring chezmoi source: ${REPO_DIR}"
mkdir -p "$HOME/.config/chezmoi"
cfg="$HOME/.config/chezmoi/chezmoi.toml"
if [ -f "$cfg" ]; then
    if ! grep -qxF "sourceDir = \"${REPO_DIR}\"" "$cfg"; then
        backup="${cfg}.bak-$(date +%Y%m%d-%H%M%S)"
        cp "$cfg" "$backup"
        echo "    previous config backed up to ${backup}"
    fi
    # grep exits 1 when every line matches (cfg holds only sourceDir), which
    # is exactly the steady state after the first run: keep the empty result.
    # Any other rc is a real error (unreadable cfg, bad pattern): stop before
    # the rewrite below would replace chezmoi.toml with stale contents.
    grep -vE '^[[:space:]]*sourceDir[[:space:]]*=' "$cfg" > "${cfg}.tmp" || {
        rc=$?
        [ "$rc" -eq 1 ] || exit "$rc"
    }
else
    : > "${cfg}.tmp"
fi
{
    printf 'sourceDir = "%s"\n' "$REPO_DIR"
    cat "${cfg}.tmp"
} > "$cfg"
rm -f "${cfg}.tmp"

# --- Apply: writes dotfiles, runs run_once_* setup scripts -----------------
echo "==> Applying dotfiles and running setup scripts..."
chezmoi apply

echo ""
echo "Done!"
echo "Post-install:"
echo "  - Log out and back in for fish to become your default shell"
echo "  - Run 'tide configure' to set up the fish prompt"
echo "  - codecompanion.nvim uses the local litellm gateway (override with LLM_URL/LLM_API_KEY/LLM_MODEL)"
echo "  - Dev tools (go, neovim, kubectl, ...) are managed by mise; pins live in"
echo "    .chezmoidata/software.yaml and './update.sh' refreshes the tooling"
