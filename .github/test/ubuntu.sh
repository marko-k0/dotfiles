#!/bin/bash
# Full end-to-end test of this repo on a bare Ubuntu container (both LTS
# releases; the ubuntu-2404 and ubuntu-2604 CI jobs pass no arguments and run
# this script unchanged). Used by CI (.github/workflows/ci.yml) and runnable
# locally:
#   docker run --rm --network host -v "$PWD":/repo -w /repo \
#     ubuntu:24.04 bash /repo/.github/test/ubuntu.sh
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

apt-get update -qq
apt-get install -y sudo git curl >/dev/null
# tailscale is declared in software.yaml but lives on pkgs.tailscale.com, and
# the bootstrap repo hook skips in CI, so provision it here (before `apt-get
# update` runs again inside init.sh's packages hook).
tailscale_repo_for_ci
useradd -m -s /bin/bash tester
echo "tester ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/tester
chmod 440 /etc/sudoers.d/tester

run_init_as_tester
check_setup_scripts_ran
check_gated_services_absent

check_core_binaries
# fzf and neovim come from mise, not from apt
if dpkg -l fzf neovim 2>/dev/null | grep '^ii' >/dev/null; then
    echo "ERROR: fzf/neovim should be mise-managed, not apt-installed" >&2; exit 1
fi

check_tmux_clipboard
check_nvim_installed
check_nvim_loads
check_nvim_osc52
check_nvim_clone_failure_exits
check_fish_bindings

# Declared versions must actually be installed; kubectl pin is asserted on
# Ubuntu only (the apt list also carries the kubectl-needing plugin links).
pinned_kubectl="$(tool_pin kubectl)"
echo "pinned: kubectl=${pinned_kubectl}"
if [ -n "$pinned_kubectl" ] && [ "$pinned_kubectl" != "latest" ]; then
    su tester -c "fish -c 'kubectl version --client'" | grep -F "v${pinned_kubectl}" >/dev/null
fi
# mise-managed CLI tools resolve through shims in a login shell
su tester -c "fish -c 'kind --version'" | grep 'kind version' >/dev/null
su tester -c "fish -c 'helm version --short'" | grep 'v' >/dev/null

check_pinned_versions
check_mise_tools_resolve
check_kubectl_plugins
check_diagnostics_present

# Both documented entry points must work end to end (not just shellcheck):
# re-running the bootstrap and refreshing tooling/plugins.
check_init_rerun_is_safe
check_update_sh_passes

echo "UBUNTU: ALL ASSERTIONS PASSED"
