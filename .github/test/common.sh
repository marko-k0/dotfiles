#!/bin/bash
# Shared assertion library for the end-to-end tests (ubuntu.sh, arch.sh).
# Sourced, not executed. Every function fails the test on the first violated
# assumption. The distro scripts keep only what genuinely differs: bootstrap
# (apt vs pacman), the mise-vs-distro negative checks, and the final banner.
# Runs as root: provisions a test user with passwordless sudo, runs init.sh as
# that user, then asserts the installed state.

TEST_HOME=/home/tester
# Used by tool_pin and check_pinned_versions; set by the sourcing script.
: "${REPO:?REPO must point at the checkout before sourcing common.sh}"
DATA="$REPO/.chezmoidata/software.yaml"

# Containers ship their own /etc/gai.conf. Mirror the host workaround: on
# networks where IPv6 to dl.google.com and sigstore TUF fails, downloads 404.
# No-op on IPv4-only runners (GitHub Actions).
gai_config_prefer_ipv4() {
    grep -qE '^precedence[[:space:]]+::ffff:0:0/96' /etc/gai.conf 2>/dev/null \
        || echo 'precedence ::ffff:0:0/96 100' >> /etc/gai.conf
}

# Read a pinned version for a mise tool from the data file.
# Note: no `| head -1` here (or `grep -q` downstream): with pipefail, a consumer
# exiting early sends SIGPIPE to the producer and the pipeline returns 141.
tool_pin() {
    sed -n '/^  tools:/,/^[a-z]/p' "$DATA" \
        | grep -E "^    \"?$1\"?:" \
        | sed 's/.*"\([^"]*\)"[[:space:]]*$/\1/'
}

# software.yaml lists tailscale, whose apt package lives on
# pkgs.tailscale.com; the bootstrap repo hook skips under DOTFILES_CI, so the
# ubuntu test provisioner must reproduce it (same apt line as the hook).
tailscale_repo_for_ci() {
    local codename=""
    if [ -r /etc/os-release ]; then
        # shellcheck source=/dev/null  # runtime file, nothing to follow
        . /etc/os-release
        codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    fi
    [ -n "$codename" ] || { echo "ERROR: no distro codename for tailscale repo" >&2; exit 1; }
    curl -fsSL --retry 3 --max-time 30 \
        -o /usr/share/keyrings/tailscale-archive-keyring.gpg \
        "https://pkgs.tailscale.com/stable/ubuntu/$codename.noarmor.gpg"
    echo "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu $codename main" \
        > /etc/apt/sources.list.d/tailscale.list
}

run_init_as_tester() {
    echo "=== Running init.sh as tester ==="
    su tester -c "HOME=$TEST_HOME bash $REPO/init.sh" 2>&1 | tee /tmp/init.log
}

check_setup_scripts_ran() {
    echo "=== All setup scripts must have run ==="
    # claude skips in CI (its installer 403s datacenter IPs)
    for stage in packages warp mise tmux fish nvim-plugins shell; do
        grep -q "==> \[$stage\]" /tmp/init.log || {
            echo "ERROR: [${stage}] script never ran" >&2; exit 1;
        }
    done
    grep -q "\[claude\] CI environment detected" /tmp/init.log || {
        echo "ERROR: claude script did not hit its CI skip" >&2; exit 1;
    }
    # Gated service (data `warp_proxy = true` on ovh0 only): without the data
    # key the hook must still run and skip cleanly.
    grep -q "\[warp\] not enabled on this machine" /tmp/init.log || {
        echo "ERROR: warp hook did not hit its disabled skip" >&2; exit 1;
    }
    # Same for the attended token keeper (data `bws = true`). Its unit and arm
    # script must not be managed without the key either.
    grep -q "\[bws-key\] not enabled on this machine" /tmp/init.log || {
        echo "ERROR: bws-key hook did not hit its disabled skip" >&2; exit 1;
    }
    if [ -e "$TEST_HOME/.local/share/dotfiles/bws-key.service" ] \
            || [ -e "$TEST_HOME/.local/share/dotfiles/bws-key-arm.sh" ]; then
        echo "ERROR: bws-key files managed without the data key" >&2; exit 1
    fi
    # Same contract for the litellm gateway (`litellm = true` on ovh0 only).
    grep -q "\[litellm\] not enabled on this machine" /tmp/init.log || {
        echo "ERROR: litellm hook did not hit its disabled skip" >&2; exit 1;
    }
}

# Gated targets: the hooks always run, so the files are what prove the gate.
# This machine has no `[data]` opt-ins, so none of them may exist.
check_gated_services_absent() {
    echo "=== Gated services stay off without their data key ==="
    if [ -e "$TEST_HOME/.litellm" ]; then
        echo "ERROR: ~/.litellm exists without data litellm = true" >&2; exit 1
    fi
    if [ -e "$TEST_HOME/.local/share/dotfiles/litellm-gateway.service" ]; then
        echo "ERROR: litellm systemd unit deployed without data litellm = true" >&2
        exit 1
    fi
    # The unit is a system unit now: the old user-unit path must stay empty.
    if [ -e "$TEST_HOME/.config/systemd/user/litellm-gateway.service" ]; then
        echo "ERROR: stale litellm user unit deployed" >&2; exit 1
    fi
}

check_core_binaries() {
    echo "=== Assertions ==="
    # Hybrid mode: go is a real binary in /usr/local/bin (no shims, no mise)
    test -x /usr/local/bin/go
    /usr/local/bin/go version
    # Linked, not shimmed, so GOPATH has to come from Go's own env file: ~/go
    # here means a script or editor is about to build a second module cache.
    go_gopath="$(su tester -c 'env -u GOPATH /usr/local/bin/go env GOPATH' 2>/dev/null || true)"
    [ "$go_gopath" = "$TEST_HOME/Dev/go" ] || {
        echo "ERROR: go env GOPATH is '${go_gopath}', expected ${TEST_HOME}/Dev/go" >&2
        exit 1; }
    test -x /usr/bin/fish
    test -x /usr/bin/direnv
    test -f "$TEST_HOME/.config/fish/config.fish"
    fish -n "$TEST_HOME/.config/fish/config.fish"
    grep -q "mise activate fish" "$TEST_HOME/.config/fish/config.fish"
    test -f "$TEST_HOME/.config/mise/config.toml"
    test -f "$TEST_HOME/.tmux.conf"
    test -f "$TEST_HOME/.ssh/rc"        # agent-forwarding helper deployed
    test -f "$TEST_HOME/.local/bin/chezmoi"
    # chezmoi is pinned in init.sh (v2.75.0+ can *create* post-quantum age
    # recipients, not just read them). Assert the pin actually installed, so a
    # change to the installer flags cannot silently fall back to "latest".
    local chezmoi_pin chezmoi_got
    chezmoi_pin="$(sed -n 's/^CHEZMOI_VERSION="\(.*\)"/\1/p' "$REPO/init.sh")"
    chezmoi_got="$("$TEST_HOME/.local/bin/chezmoi" --version \
        | sed -n '1s/^chezmoi version \([^,]*\).*/\1/p')"
    if [ -z "$chezmoi_pin" ] || [ "$chezmoi_got" != "$chezmoi_pin" ]; then
        echo "ERROR: chezmoi '${chezmoi_got}' != pinned '${chezmoi_pin}' in init.sh" >&2
        exit 1
    fi
    echo "chezmoi ${chezmoi_got} matches the init.sh pin"
}

# Clipboard over ssh/mosh: tmux only emits OSC 52 when the outer terminfo has an
# Ms entry (xterm-256color ships without one), set-clipboard must be "on"
# because "external" drops OSC 52 writes from applications, and y must really
# copy. Functional check, not just a string match.
check_tmux_clipboard() {
    cat > /tmp/tmux-clipboard-check.sh <<'SH'
#!/bin/sh
set -e
tmux -L citest -f "$HOME/.tmux.conf" new-session -d -s cb 'sh -c "printf \"alpha\nbravo\n\"; sleep 60"'
[ "$(tmux -L citest show -s set-clipboard)" = "set-clipboard on" ] || {
    echo "ERROR: tmux set-clipboard is not on" >&2; exit 1; }
tmux -L citest show -s terminal-overrides | grep -q 'Ms=' || {
    echo "ERROR: tmux terminal-overrides lacks Ms (OSC 52)" >&2; exit 1; }
# mosh 1.4.0 only relays "ESC ] 52 ; c ; <base64> BEL"; tmux's copy-mode passes
# an EMPTY selection, so Ms must hardcode 'c'. It must still reference %p1:
# ncurses' tiparm_s() returns NULL when a parameter is skipped and tmux then
# writes nothing at all, which silently kills copying on every transport.
tmux -L citest show -s terminal-overrides | grep -q 'Ms=.*;c;' || {
    echo "ERROR: Ms must hardcode selection 'c' (mosh drops ']52;;')" >&2; exit 1; }
tmux -L citest show -s terminal-overrides | grep -q 'Ms=.*%p1' || {
    echo "ERROR: Ms must reference %p1 (tiparm_s returns NULL otherwise)" >&2; exit 1; }
tmux -L citest list-keys -T copy-mode-vi | grep -q 'y .*copy-selection' || {
    echo "ERROR: copy-mode-vi y is not bound to copy-selection" >&2; exit 1; }
# Reloading must not print option errors (e.g. tmux-3.5-only options on 3.4)
# and must not grow terminal-overrides (set -as vs set -g).
tmux -L citest source-file "$HOME/.tmux.conf" 2>/tmp/tmux-src.err || true
tmux -L citest source-file "$HOME/.tmux.conf" 2>>/tmp/tmux-src.err || true
if grep -qE 'invalid option|unknown option|unknown command' /tmp/tmux-src.err; then
    echo "ERROR: tmux config reload reported an error:" >&2
    cat /tmp/tmux-src.err >&2
    exit 1
fi
entries="$(tmux -L citest show -s terminal-overrides | wc -l | tr -d ' ')"
if [ "$entries" -ne 2 ]; then
    echo "ERROR: terminal-overrides has $entries entries after reloads (expected 2)" >&2
    tmux -L citest show -s terminal-overrides >&2
    exit 1
fi
# default-shell is fish, which takes a moment to start and print; entering
# copy-mode before that gives an empty pane (blank-line copy).
i=0
while [ $i -lt 200 ]; do
    tmux -L citest capture-pane -p -t cb | grep -q alpha && break
    sleep 0.1
    i=$((i + 1))
done
tmux -L citest capture-pane -p -t cb | grep -q alpha || {
    echo "ERROR: pane never rendered the test text" >&2; exit 1; }
tmux -L citest copy-mode -t cb
# Jump to the marker line: the pane can contain shell startup noise above it.
tmux -L citest send-keys -t cb -X search-backward alpha
tmux -L citest send-keys -t cb -X begin-selection
tmux -L citest send-keys -t cb -X end-of-line
tmux -L citest send-keys -t cb y
sleep 0.3
tmux -L citest show-buffer | grep -q '^alpha' || {
    echo "ERROR: y did not copy the selection into a tmux buffer" >&2; exit 1; }
tmux -L citest kill-server
echo "tmux clipboard checks passed"
SH
    chmod 755 /tmp/tmux-clipboard-check.sh
    su tester -c /tmp/tmux-clipboard-check.sh
}

check_nvim_installed() {
    # Fully managed LazyVim config (nothing cloned)
    test -f "$TEST_HOME/.config/nvim/init.lua"
    test -f "$TEST_HOME/.config/nvim/lua/config/lazy.lua"
    test -f "$TEST_HOME/.config/nvim/lua/plugins/theme.lua"
    # lazy.nvim sync actually installed LazyVim and the theme
    test -d "$TEST_HOME/.local/share/nvim/lazy/LazyVim"
    test -d "$TEST_HOME/.local/share/nvim/lazy/gruvbox-material"
    # one representative plugin per extra added in this branch
    for p in mini.surround inc-rename.nvim vim-illuminate nvim-treesitter-context \
        SchemaStore.nvim helm-ls.nvim; do
        test -d "$TEST_HOME/.local/share/nvim/lazy/$p"
    done
}

check_nvim_loads() {
    # the config loads without startup errors
    load_log="$(su tester -c "nvim --headless '+lua vim.print(\"nvim-ok\")' +qa" 2>&1 || true)"
    printf '%s\n' "$load_log" | grep -q 'nvim-ok'
    if printf '%s\n' "$load_log" | grep -qE 'E5113|Error detected|Failed to load'; then
        echo "ERROR: Neovim config failed to load:" >&2
        printf '%s\n' "$load_log" >&2
        exit 1
    fi
    # the managed theme must actually be the active one
    theme_log="$(su tester -c "nvim --headless '+lua print([[colors=]] .. tostring(vim.g.colors_name))' +qa" 2>&1 || true)"
    if ! printf '%s\n' "$theme_log" | grep -q 'colors=gruvbox-material'; then
        echo "ERROR: active colorscheme is not gruvbox-material:" >&2
        printf '%s\n' "$theme_log" >&2
        exit 1
    fi
    # The picker must be telescope, not the v16 default (snacks.picker): that is
    # what makes every <leader>f* key use the telescope spec from lua/plugins.
    picker_log="$(su tester -c "nvim --headless '+lua local p = require([[lazyvim.util.pick]]).picker; print([[picker=]] .. (p and p.name or [[none]]))' +qa" 2>&1 || true)"
    if ! printf '%s\n' "$picker_log" | grep -q 'picker=telescope'; then
        echo "ERROR: LazyVim picker is not telescope:" >&2
        printf '%s\n' "$picker_log" >&2
        exit 1
    fi

    # LazyVim treesitter (main) compiles parsers at install time and needs
    # cc/tree-sitter-cli/tar/curl; a fresh distro container ships none of
    # them, so the first :TSUpdate reports "Unmet requirements ... C
    # compiler". That is exactly the failure users see on open, so assert
    # the requirement probe passes instead of trusting transitive deps.
    ts_log="$(su tester -c "nvim --headless '+lua local ok, health = require([[lazyvim.util.treesitter]]).check(); print([[ts-ok=]] .. tostring(ok)); for k, v in pairs(health) do print([[ts-req-]] .. k .. [[=]] .. tostring(v)) end' +qa" 2>&1 || true)"
    if ! printf '%s\n' "$ts_log" | grep -q 'ts-ok=true'; then
        echo "ERROR: LazyVim treesitter requirements unmet (C compiler/tree-sitter-cli/tar/curl):" >&2
        printf '%s\n' "$ts_log" >&2
        exit 1
    fi
}

# OSC 52 wiring in lua/config/options.lua: it is a fallback for environments
# with no real system clipboard (remote, or a local box with no usable
# wl-copy/xclip), where it is copy-only; y and "+y must emit the escape
# sequence. Locally with a real clipboard tool nothing is overridden, so
# LazyVim's clipboard=unnamedplus keeps using it and y/p work. nvim_ui_send is
# stubbed, so no terminal is needed.
check_nvim_osc52() {
    cat > /tmp/clipcheck.lua <<'LUA'
local cb = vim.g.clipboard or {}
io.write("provider=" .. tostring(cb.name or "none") .. "\n")
io.write(string.format("copy=%d paste=%d clipboard=%q\n",
  cb.copy and vim.tbl_count(cb.copy) or 0,
  cb.paste and vim.tbl_count(cb.paste) or 0,
  vim.o.clipboard))
local n = 0
for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "TextYankPost" })) do
  if a.group_name == "dotfiles-osc52" then n = n + 1 end
end
io.write("autocmds=" .. n .. "\n")
local sent = nil
local orig = vim.api.nvim_ui_send
vim.api.nvim_ui_send = function(seq) sent = seq end
require("vim.ui.clipboard.osc52").copy("+")({ "alpha" })
io.write("direct=" .. tostring(sent) .. "\n")
sent = nil
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "yanked-line" })
vim.cmd("normal! yy")
io.write("yank=" .. tostring(sent) .. "\n")
vim.api.nvim_ui_send = orig
vim.cmd("qa!")
LUA
    clip_args="'+luafile $TEST_HOME/.config/nvim/lua/config/options.lua' '+luafile /tmp/clipcheck.lua'"
    assert_clip() {
        log="$1"; label="$2"
        printf '%s\n' "$log" | grep -q 'provider=OSC 52' || {
            echo "ERROR: $label OSC 52 provider missing:" >&2
            printf '%s\n' "$log" >&2; exit 1; }
        printf '%s\n' "$log" | grep -q 'copy=2 paste=0' || {
            echo "ERROR: $label clipboard wiring (expected copy=2 paste=0):" >&2
            printf '%s\n' "$log" >&2; exit 1; }
        printf '%s\n' "$log" | grep -q 'autocmds=1' || {
            echo "ERROR: $label TextYankPost autocmd missing:" >&2
            printf '%s\n' "$log" >&2; exit 1; }
        # base64("yanked-line"); the autocmd must have produced an OSC 52 sequence.
        printf '%s\n' "$log" | grep -q 'yank=.*eWFua2VkLWxpbmU=' || {
            echo "ERROR: $label yank did not emit OSC 52:" >&2
            printf '%s\n' "$log" >&2; exit 1; }
    }
    assert_no_override() {
        log="$1"; label="$2"
        printf '%s\n' "$log" | grep -q 'provider=none' || {
            echo "ERROR: $label system clipboard was overridden by OSC 52:" >&2
            printf '%s\n' "$log" >&2; exit 1; }
        printf '%s\n' "$log" | grep -q 'autocmds=0' || {
            echo "ERROR: $label OSC 52 autocmd installed locally:" >&2
            printf '%s\n' "$log" >&2; exit 1; }
    }
    local_clip="$(su tester -c "env -u DISPLAY -u WAYLAND_DISPLAY nvim --headless -u NONE -i NONE $clip_args" 2>&1)"
    assert_clip "$local_clip" "local fallback"
    remote_clip="$(su tester -c "SSH_CONNECTION='1.2.3.4 1 5.6.7.8 22' nvim --headless -u NONE -i NONE $clip_args" 2>&1)"
    assert_clip "$remote_clip" remote
    # With a usable system clipboard (Wayland + wl-copy, as on a desktop) nothing
    # may be overridden: LazyVim's clipboard=unnamedplus has to keep using it, or
    # local yank/paste breaks while remote keeps working.
    rm -rf /tmp/fakeclip
    mkdir -p /tmp/fakeclip
    printf '#!/bin/sh\nexit 0\n' > /tmp/fakeclip/wl-copy
    chmod 755 /tmp/fakeclip/wl-copy
    sys_clip="$(su tester -c "WAYLAND_DISPLAY=wayland-0 PATH=/tmp/fakeclip:\$PATH nvim --headless -u NONE -i NONE $clip_args" 2>&1)"
    assert_no_override "$sys_clip" "local desktop"
}

# A failed lazy.nvim clone must exit headless instead of blocking on getchar():
# without a UI getchar() waits forever, which would stall `chezmoi apply`.
check_nvim_clone_failure_exits() {
    nvim_bin="$(su tester -c "fish -c 'command -v nvim'")"
    rm -rf /tmp/nvim-hang
    mkdir -p /tmp/nvim-hang/bin /tmp/nvim-hang/data
    printf '#!/bin/sh\nexit 1\n' > /tmp/nvim-hang/bin/git
    chmod -R 777 /tmp/nvim-hang
    rc=0
    su tester -c "XDG_CONFIG_HOME=$TEST_HOME/.config XDG_DATA_HOME=/tmp/nvim-hang/data \
        PATH=/tmp/nvim-hang/bin:/usr/bin:/bin timeout 20 '$nvim_bin' --headless '+qa'" \
        >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 124 ]; then
        echo "ERROR: nvim hung when lazy.nvim could not be cloned" >&2
        exit 1
    fi
    if [ "$rc" -eq 0 ]; then
        echo "ERROR: expected a non-zero exit when the lazy.nvim clone fails" >&2
        exit 1
    fi
    echo "lazy.nvim clone failure exits cleanly (rc=${rc})"
}

# fzf.fish must actually install its Ctrl-R binding. Plugin v11+ needs fish 4
# key-name syntax, which fish 3.7 mis-parses (bindings silently never fire),
# so fish_plugins pins @v10.3. Assert it, or the pin regresses silently again.
check_fish_bindings() {
    su tester -c "fish -c 'echo fish-runs'"
    fzf_bindings="$(su tester -c "timeout 20 fish -i -c 'bind \cr'" 2>/dev/null || true)"
    printf '%s\n' "$fzf_bindings" | grep -q '_fzf_search_history' || {
        echo "ERROR: fzf.fish Ctrl-R binding missing (fish/plugin version drift?):" >&2
        printf '%s\n' "$fzf_bindings" >&2
        exit 1
    }
}

# Declared versions must actually be installed (read from the data file, so a
# stale pin fails CI instead of silently installing whatever upstream ships).
check_pinned_versions() {
    pinned_go="$(tool_pin go)"
    pinned_nvim="$(tool_pin 'aqua:neovim/neovim')"
    pinned_mise="$(grep -m1 '^  mise_version:' "$DATA" | sed 's/.*"\(.*\)"/\1/')"
    echo "pinned: go=${pinned_go} neovim=${pinned_nvim}"
    if [ -n "$pinned_go" ] && [ "$pinned_go" != "latest" ]; then
        test "$(/usr/local/bin/go env GOVERSION)" = "go${pinned_go}"
    fi
    if [ -n "$pinned_nvim" ] && [ "$pinned_nvim" != "latest" ]; then
        # No `| head -1` pipeline: nvim keeps writing, head exits, SIGPIPE -> 141.
        nvim_version="$(su tester -c "fish -c 'nvim --version'")"
        case "$nvim_version" in
        *"v${pinned_nvim}"*) ;;
        *)
            echo "ERROR: pinned neovim v${pinned_nvim} not installed:" >&2
            printf '%s\n' "$nvim_version" >&2
            exit 1
            ;;
        esac
    fi
    # mise itself must be the pinned version (the lockfile is only reproducible
    # under that version)
    su tester -c "fish -c 'mise --version'" | grep -F "$pinned_mise" >/dev/null || {
        echo "ERROR: mise is not the pinned ${pinned_mise}" >&2
        exit 1
    }
}

# ops tooling: every declared mise tool must resolve through the shims
check_mise_tools_resolve() {
    su tester -c "fish -c 'command -q istioctl; and command -q kubebuilder; and command -q yq; and command -q fortio; and command -q grpcurl; and command -q crane; and command -q k9s; and command -q stern; and command -q dlv; and command -q golangci-lint; and command -q kubens; and command -q kubectx; and command -q pluto; and command -q kubeconform; and command -q kube-score; and command -q trivy; and command -q sloth; and command -q k3d; and command -q protoc; and command -q node; and command -q npm; and command -q rustup; and command -q codex; and command -q pi; and command -q kubectl-tree; and command -q kubectl-view-secret; and command -q df-pv; and command -q kubectl-foreach; and command -q kubectl-edit_secret; and command -q cosign; and command -q gitleaks; and command -q jactionlint; and command -q zizmor; and command -q vale; and command -q shellcheck; and command -q shfmt'" || {
        echo "ERROR: one or more mise tools are not on PATH" >&2
        exit 1
    }
}

# Plugins must be reachable as `kubectl <name>`. `kubectl plugin list` writes a
# "warning:" line for every plugin it sees twice (mise puts both the install
# dir and the shims dir on PATH) and reports PATH directories it cannot read.
# The shims exclusions exist precisely to prevent that, so fail when either
# reappears. The exit code alone is not asserted: the base image's login PATH
# references /snap/bin, which does not exist in a container and is not ours to
# fix. Unreadable dirs under a home directory are.
check_kubectl_plugins() {
    plugin_out="$(su tester -c "fish -c 'kubectl plugin list 2>&1' || true")"
    case "$plugin_out" in
        *warning:*)
            echo "ERROR: kubectl plugin list reported duplicate plugins:" >&2
            printf '%s\n' "$plugin_out" >&2
            exit 1
            ;;
    esac
    if printf '%s\n' "$plugin_out" | grep -E 'Unable to read directory "/(home|root)/' >/dev/null; then
        echo "ERROR: kubectl plugin list reported an unreadable home directory:" >&2
        printf '%s\n' "$plugin_out" >&2
        exit 1
    fi
    plugins="$plugin_out"
    [ -n "$plugins" ] || { echo "ERROR: kubectl plugin list returned nothing" >&2; exit 1; }
    for p in kubectl-ctx kubectl-ns kubectl-tree kubectl-view_secret kubectl-df_pv kubectl-foreach kubectl-edit_secret; do
        printf '%s\n' "$plugins" | grep -q "/${p}$" || {
            echo "ERROR: kubectl plugin ${p} is not discoverable" >&2
            exit 1
        }
    done
}

# distro diagnostics: binaries provided by the apt/pacman lists (names shared
# by both distros; the pacman-only spelling differences live in software.yaml)
check_diagnostics_present() {
    for b in conntrack socat stress-ng iperf3 hping3 tree htop btop ncdu fio \
        tcpdump mtr iftop nmap lsof strace iotop sar ss ip perf df du ps vmstat; do
        command -v "$b" >/dev/null || {
            echo "ERROR: missing diagnostic tool: $b" >&2
            exit 1
        }
    done
    # shipped via packages.* on every distro (mosh-server comes with mosh;
    # tailscaled with tailscale). mosh-server is what a client actually dials,
    # so it is the binary worth asserting, not just mosh(1).
    for b in mosh mosh-server tailscale tailscaled; do
        command -v "$b" >/dev/null || {
            echo "ERROR: missing mosh/tailscale binary: $b" >&2
            exit 1
        }
    done
    # Mason needs unzip from the distro; its npm-backed LSP servers need node and
    # npm, which come from mise (asserted by check_mise_tools_resolve). Without
    # them the four yaml/docker/json servers silently fail to install (the gap
    # that produced the VM Mason errors).
    command -v unzip >/dev/null || {
        echo "ERROR: missing mason dependency: unzip" >&2
        exit 1
    }
}

# Re-run bootstrap: init.sh documents itself as always-safe to re-run, so CI
# must hold it to that. Regression guard for the grep -vE/set -e abort.
check_init_rerun_is_safe() {
    echo "=== init.sh re-run must succeed (idempotency) ==="
    su tester -c "HOME=$TEST_HOME bash $REPO/init.sh" > /tmp/init2.log 2>&1 || {
        echo "ERROR: second init.sh run failed; the bootstrap must be re-runnable:" >&2
        tail -20 /tmp/init2.log >&2
        exit 1
    }
    echo "init.sh re-run OK"
}

# update.sh is the other documented entry point; CI only shellchecks it today.
# A full pass here catches drift between the hooks and the update path.
check_update_sh_passes() {
    echo "=== update.sh full pass ==="
    su tester -c "HOME=$TEST_HOME bash $REPO/update.sh" > /tmp/update.log 2>&1 || {
        echo "ERROR: update.sh failed:" >&2
        tail -20 /tmp/update.log >&2
        exit 1
    }
    grep -q "done: everything up to date" /tmp/update.log || {
        echo "ERROR: update.sh did not report a clean pass:" >&2
        tail -20 /tmp/update.log >&2
        exit 1
    }
    echo "update.sh OK"
}
