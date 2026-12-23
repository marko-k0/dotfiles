#!/bin/bash
# Full end-to-end test of this repo on a bare Arch Linux container.
# Used by CI (.github/workflows/ci.yml) and runnable locally:
#   docker run --rm --network host -v "$PWD":/repo -w /repo \
#     archlinux:base-devel bash /repo/.github/test/arch.sh
# Runs as root: provisions a test user with passwordless sudo, runs
# init.sh as that user, then asserts the installed state. All shared
# assertions live in common.sh.
set -euo pipefail

# Shared by the assertions in common.sh (sourced below, so shellcheck sees it
# as unused here) and exported for the su tester subshells.
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
export REPO
export DATA
# shellcheck source=.github/test/common.sh
. "$(dirname "$0")/common.sh"

gai_config_prefer_ipv4

pacman -Syu --noconfirm >/dev/null
pacman -S --noconfirm --needed sudo git curl >/dev/null
useradd -m -s /bin/bash tester
echo "tester ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/tester
chmod 440 /etc/sudoers.d/tester

run_init_as_tester
check_setup_scripts_ran
check_gated_services_absent

check_core_binaries
# Arch no longer installs neovim/fzf/go from pacman: mise owns them
if pacman -Q neovim >/dev/null 2>&1; then
    echo "ERROR: neovim should be mise-managed, not pacman-installed" >&2; exit 1
fi
if pacman -Q go >/dev/null 2>&1; then
    echo "ERROR: go should be mise-managed, not pacman-installed" >&2; exit 1
fi

check_tmux_clipboard
check_nvim_installed
check_nvim_loads
check_nvim_osc52
check_nvim_clone_failure_exits
check_fish_bindings

check_pinned_versions
check_mise_tools_resolve
check_kubectl_plugins
check_diagnostics_present

pacman -Qi fish tmux >/dev/null

echo "ARCH: ALL ASSERTIONS PASSED"
