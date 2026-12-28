# dotfiles

Personal dotfiles managed with [chezmoi](https://www.chezmoi.io/).

## Quick start

```bash
git clone git@github.com:marko-k0/dotfiles.git ~/code/dotfiles
cd ~/code/dotfiles
bash init.sh
```

That's the only entry point, for every supported distro (Ubuntu 24.04, Arch,
Raspbian). `init.sh` installs curl (if missing) and a **pinned** chezmoi
(`CHEZMOI_VERSION` at the top of `init.sh`; the pin is the first release where
post-quantum age keys are the default), points chezmoi at the checkout, and runs
`chezmoi apply`. An older chezmoi is upgraded in place, so re-running `init.sh`
(or `./update.sh`, which also checks the pin) is how an existing machine gets a
newer one. Everything else happens inside chezmoi:

- `run_once_before_*` scripts run **before** dotfiles are written (distro
  packages, Neovim migration cleanup)
- dotfiles are written (templates branch on the distro via `.osRelease`)
- `run_after_05_mise.sh` installs the mise-managed tools with `--locked` against
  the committed `mise.lock` (runs on every apply, ~20ms no-op), links selected
  ones into `/usr/local/bin`, and creates the `kubectl-*` plugin links
- `run_once_after_*` scripts run **after** (TPM, plugin syncs, Claude Code,
  Raspbian VPNs)
- `run_after_10_fish` runs on every apply and reconciles fish plugins to
  `fish_plugins` only when they drift (a pin change never alters the script's
  content hash, so `run_once_` would miss it)
- `run_once_*` scripts re-run when their content changes (login shell)

| Script | What |
|--------|------|
| `run_once_before_00_packages.sh.tmpl` | distro packages from `software.yaml` (apt / pacman; lighter set on Raspbian) |
| `run_after_15_warp_proxy.sh.tmpl` | Cloudflare WARP repo + package + proxy mode (only where data `warp_proxy = true`; every apply, so registering later is picked up) |
| `run_after_60_litellm.sh.tmpl` | local model gateway venv + system unit, keeper-gated (data `litellm = true`) |
| `run_after_05_mise.sh.tmpl` | `mise install --locked` + global symlinks + `kubectl-*` plugin links |
| `run_once_after_00_tmux.sh` | TPM + tmux plugins |
| `run_after_10_fish.sh` | Fisher + fish plugins, reconciled to `fish_plugins` when it drifts |
| `run_once_after_20_nvim_plugins.sh` | headless `Lazy! sync` |
| `run_after_65_omnigent.sh.tmpl` | keeps the pinned omnigent uv tool installed (only where data `omnigent = true`) |
| `run_once_after_30_claude.sh` | Claude Code |
| `run_once_after_50_vpn.sh` | Tailscale + NordVPN (Raspbian only) |
| `run_onchange_55_shell.sh` | fish as login shell |

Re-running `init.sh` (or `chezmoi apply`) is always safe: `run_once` scripts
re-run only when their content changes, and the mise hook reconciles state.

## Verify an install

```bash
go version                              # pinned binary, symlinked as /usr/local/bin/go
mise ls                                 # tools and the pins they came from
mise which nvim && nvim --version       # shim -> versioned install
fish -c 'kubectl version --client'      # shims resolve inside fish (incl. fish -c)
kubectl plugin list                      # kubectl-ctx, kubectl-tree, ... all discoverable
test -f ~/.config/mise/mise.lock && echo "lock deployed"
git -C ~/.config/nvim status                # config is chezmoi-managed (no clone)
nvim --headless '+lua print(vim.g.colors_name)' +qa   # gruvbox-material (LazyVim)
./update.sh                             # should finish with "done: everything up to date"
```

## Declarative software

Everything installed is described in one file, `.chezmoidata/software.yaml`:

```yaml
mise:
  install_mode: hybrid          # user | hybrid | all
  global_tools: [go]            # symlinked into /usr/local/bin (hybrid)
  global_link_dir: /usr/local/bin
  tools:
    go: "1.27.3"
    neovim: "0.12.6"
    fzf: "0.74.5"
    kubectl: "1.37.2"
    kind: "0.33.0"
    helm: "4.3.1"
    kubectx: "0.11.0"           # also provides kubens
    oh-my-posh: "31.3.0"
    uv: "0.12.23"
    "aqua:cilium/cilium-cli": "0.20.2"
    node: "22.23.5"                          # runtime for the agent CLIs
    "aqua:rust-lang/rustup": "1.29.4"        # manager only, no Rust version
    "npm:@openai/codex": "0.160.0"
    "npm:@earendil-works/pi-coding-agent": "1.0.2"

packages:
  debian:   [fish, tmux, git, curl, powerline, direnv, kitty-terminfo]
  arch:     [fish, tmux, git, curl, powerline, kitty-terminfo, direnv]
  raspbian: [fish, tmux, vim, git, curl, fzf, direnv]
```

**Which list a tool belongs in.** Distro packages when the tool needs system
integration (login shell, terminfo, daemons, PAM, `/etc` files), sits in a
prompt hot path, or is a security primitive whose distro backports matter
(git, curl). Everything else that ships release binaries goes to mise. A tool
may appear in only one list; CI enforces that for debian and arch.

`node` is the case that decides on a version, not a category: `pi` declares
`node >=22.19`, debian 24.04 ships 18, so node is a mise tool and no distro
`nodejs`/`npm` is declared. Mason's npm-backed servers and the two agent CLIs
then share one interpreter instead of racing a distro copy.

Beyond the core set, the same file declares two groups that are kept out of the
snippet above for readability:

- **service/cluster ops tooling** (mise): `istioctl`, `kubebuilder`, `yq`,
  `fortio`, `grpcurl`, `crane`, `k9s`, `stern`, `dlv`, `golangci-lint`,
  `kubens`, `pluto`, `kubeconform`, `kube-score`, `trivy`, `sloth`
- **kubectl plugins** (mise, no krew): `kubectl-tree`, `kubectl-view-secret`,
  `kubectl-df-pv`, `kubectl-foreach`, `kubectl-edit-secret`
- **verification / security tooling** (mise): `cosign`, `gitleaks`,
  `jactionlint`, `zizmor`, `shellcheck`, `shfmt`, `vale`
- **host diagnostics** (distro): `btop`/`htop`, `ncdu`, `fio`, `tcpdump`,
  `mtr`, `iftop`, `nmap`, `lsof`, `strace`, `iotop`, `bpftrace`, `sysstat`
  (`sar`/`iostat`/`mpstat`), `perf`, plus `conntrack`, `socat`, `stress-ng`,
  `iperf3`, `hping3`, `tree`
- **remote access** (distro): `mosh` (roaming/intermittent-link shell; needs
  UDP `60000-61000` open toward the host) and `tailscale` (mesh VPN). On
  Ubuntu/Debian the `tailscale` package comes from `pkgs.tailscale.com`,
  which the bootstrap adds via `.chezmoiscripts/run_once_before_00-tailscale-repo.sh`
  (Arch has it in `extra/`). `tailscaled` is then enabled and started by
  `.chezmoiscripts/run_once_after_45_tailscale.sh`; join with
  `sudo tailscale up`

`perf` comes from `linux-tools-generic` on Ubuntu, i.e. the archive's newest
kernel tools rather than the running kernel. On a host whose kernel is older
than that, install `linux-tools-$(uname -r)` to match.

**How tools are exposed** (`mise.install_mode`):

| mode | behaviour |
|---|---|
| `user` | tools live in `~/.local/share/mise`, reachable through mise shims only |
| `hybrid` (default) | as `user`, plus tools in `global_tools` are symlinked as real binaries into `global_link_dir` |
| `all` | every mise tool is symlinked into `global_link_dir` |

In `hybrid` mode `/usr/local/bin/go` points straight at the versioned binary,
so scripts, systemd, `sudo` and GUI-launched editors see Go with no shim
overhead. Switching modes is a one-line edit in the data file; the next apply
re-runs the hook and links (or stops linking) accordingly.

**Hook knobs** for bootstrapping live in the same block, so the hook carries no
policy of its own: `installer_url` (default `https://mise.run`),
`install_retries` / `retry_delay_seconds` for flaky downloads, and
`create_gobin_dir` for the `core:go` GOBIN directory mise exports but never
creates.

mise's own `install --system` is deliberately not used: `core:go` rejects it
("automatic system installation currently supports binary-download backends
only" on mise 2026.11.2), and symlinking the user-store binary gives the same
global visibility without needing `/etc/mise/config.toml`.

**Tool options (table specs).** A tool value can be a table instead of a version
string; it is rendered into `config.toml` as a TOML inline table, so every option
the backend supports is available:

```toml
"http:jcode" = { version = "1.10.0", url = "https://github.com/1jehuang/jcode/releases/download/v{{ version }}/jcode-{{ os() }}-{{ arch(x64=\"x86_64\", arm64=\"aarch64\") }}.tar.gz", rename_exe = "jcode", filter_bins = ["jcode"] }
```

jcode needs this form: its release ships a launcher that is not named `jcode`
for the `github` backend to shim, so `rename_exe` renames it and `filter_bins`
keeps that one command.

**Rust is not a mise tool.** Only `rustup` is pinned, as a plain aqua binary.
The toolchains are deliberately unpinned: mise's `rust` backend exports
`RUSTUP_TOOLCHAIN`, which rustup ranks *above* a repository's
`rust-toolchain.toml`, so a mise-pinned Rust silently overrides the version a
project asks for. `run_once_after_35_rustup.sh` sets up `~/.cargo/bin` by
running the mise-provided binary as `rustup-init` (only that entry point writes
the cargo/rustc proxies) and sets a floating `stable` default when no default
toolchain is configured yet, so a bare `cargo` works while any repo that pins a
channel gets that channel. An existing default is never overridden. Both rustup
and the mise shim dispatch on `argv[0]`, so the hook resolves the real install
(`mise which rustup`) before creating the `rustup-init` link: linking the shim
would just make mise answer "rustup-init is not a valid shim".

**Bumping a version** is a data edit:

```bash
$EDITOR .chezmoidata/software.yaml   # go: "1.27.3" -> "1.28.0"
./lock.sh                            # update the committed lock (renders + locks)
chezmoi apply                        # renders config.toml, installs, re-links
```

`chezmoi apply` alone would fail on purpose: the hook installs with `--locked`,
so a version that is not in `mise.lock` is rejected instead of fetched. Run
`./lock.sh` *before* applying; CI runs `./lock.sh --check` and fails on any
diff, which is how a republished artifact (same version, different digest) gets
caught.

`version: "latest"` opts a single tool back into tracking upstream.

**kubectl plugins.** krew is not used. kubectl resolves `kubectl foo-bar` to an
executable named `kubectl-foo_bar` only, so plugins whose shipped filename
differs get a symlink in `~/.local/bin` (declared as `kubectl_plugin_links:` in
`software.yaml`, recreated on every apply):

| You type | mise provides | link |
|---|---|---|
| `kubectl tree` | `kubectl-tree` | – |
| `kubectl foreach` | `kubectl-foreach` | – |
| `kubectl edit-secret` | `kubectl-edit_secret` | – |
| `kubectl ctx` / `kubectl ns` | `kubectx` / `kubens` | `kubectl-ctx` / `kubectl-ns` |
| `kubectl view-secret` | `kubectl-view-secret` (+ aqua adds `kubectl-view_secret`) | – |
| `kubectl df-pv` | `df-pv` | `kubectl-df_pv` |

Plugins that are not in the aqua registry (`df-pv`, `foreach`, `edit-secret`)
are installed through mise's `github:` backend. They are declared without an
`asset_pattern` on purpose: mise then selects each platform's own archive
(amd64, arm64, macOS, Windows), and the per-platform digests live in the
committed lock. They match the publishers' `checksums.txt`, but there is no
signature to verify against.

**Project-level pins still work, with one wrinkle.** mise resolves versions per
directory, so a repo with its own `mise.toml` overrides the pinned version inside
an interactive shell (fish activates the shims). The `/usr/local/bin` symlink,
however, always points at the globally pinned binary, which is what scripts,
systemd and `sudo` see. That split is intentional: interactive shells can switch
versions, everything else gets a stable floor.

**Not managed here:** `docker`. It comes from Docker's own apt repository
(`docker-ce`, containerd, buildx and compose plugins) plus a daemon, a systemd
unit and the `docker` group. Declaring distro `docker.io` would replace that
setup, and mise cannot manage a daemon. It is left as a documented follow-up.

## Distro differences

Handled inside the scripts/templates, no per-distro bootstrap needed:

- **Ubuntu/Debian**: mise provides Neovim, fzf and the CLI tools (apt's are old)
- **Arch**: same, because mise owns those tools on both distros; pacman only
  installs the system-integrated set
- **Raspbian**: lighter package set (vim, no powerline), minimal fish config
  (old fish), `dot_vimrc` deployed via a templated `.chezmoiignore` rule,
  no Neovim/mise/Claude

## Machine-specific services

Some things belong on exactly one machine. Same rule as everywhere else in this
repo: the files live in the source tree, and chezmoi data decides whether they
are used. Three so far, all currently `ovh0` only: the WARP proxy, the local
model gateway (litellm) and the omnigent agent host.

### WARP proxy

Cloudflare WARP in proxy mode on `127.0.0.1:40000`, used per request
(`curl -x http://127.0.0.1:40000 ...`); nothing is rerouted globally. Enable it
on a machine with the data key, then apply:

```toml
[data]
warp_proxy = true
```

`run_after_15_warp_proxy.sh.tmpl` installs the package and sets proxy mode on
every apply, so it also finishes the setup after registration. Registration is
manual and once per machine:

```bash
warp-cli --accept-tos registration new     # prints a URL to approve (--team <name> for Zero Trust)
warp-cli --accept-tos registration show
chezmoi apply
```

Check with `warp-cli --accept-tos settings | grep Mode:` (`Mode: WarpProxy on
port 40000`; port from `services.warp_proxy.port`).

**Arch:** the hook skips, it is apt-only. Install `cloudflare-warp-bin` from the
AUR (`yay -S cloudflare-warp-bin`) and run the same `warp-cli` commands; remove
with `sudo pacman -Rns cloudflare-warp-bin`.

Disable: set the key to `false`, apply, then `warp-cli --accept-tos disconnect`
and remove the package.

### Local model gateway (litellm)

litellm on `127.0.0.1:4000` (port from `services.litellm.port`) in front of Near
AI Cloud, DeepInfra and OpenRouter, so harnesses talk to one address instead of
a provider directly:

| Client wire | Endpoint | Why it matters |
|---|---|---|
| OpenAI chat | `/v1/chat/completions` | works against Near as-is |
| OpenAI responses | `/v1/responses` | bridged to chat; Near's own shim rejects tool calls |
| Anthropic messages | `/v1/messages` | bridged to chat; Near rejects `temperature` on Claude |

Model ids are the dashed group names (`Near/GLM-5.3-Flash`,
`DeepInfra/DeepSeek-V4-Pro`, `OpenRouter/GPT-6-Luna`, ...); the older spaced
names still resolve through `router_settings.model_group_alias`.

Enable it on a machine, then apply:

```toml
[data]
litellm = true

# upstream keys: env var name -> Bitwarden SM secret id
[data.litellm_keys]
NEARAI_API_KEY = "<sm-id>"
DEEPINFRA_API_KEY = "<sm-id>"
OPENROUTER_API_KEY = "<sm-id>"
```

The ids are per-machine data, not repo content: a fork must not inherit ids
it cannot read, so `software.yaml` carries none. Add or rename a provider by
editing that map; `up.sh` pairs names and ids for you (sorted by name), and
the apply warns when the map is missing while `bws = true`.

The apply renders `~/.litellm/config.yaml` (model list only, no credentials),
builds `~/.litellm/.venv` from the pinned
`litellm[proxy,extra-proxy]` version in `software.yaml`, generates
`~/.litellm/db_password.txt` once (`0600`), and reconciles
`litellm-gateway.service`. Installing the system unit
needs sudo (membership of the `sudo` group or a NOPASSWD rule); without it the
hook prints one line and leaves the rest of the apply intact.

The unit is a SYSTEM unit (runs as your login user, installed into
`/etc/systemd/system` by the hook) and the proxy is its **tracked** process:
`Type=simple`, `Restart=on-failure`, so a crash is restarted instead of
silently taking the gateway down. `ExecStartPre=up.sh --prepare` does the
one-off work on every start: starts PostgreSQL in the `litellm-db` container
on `127.0.0.1:5433` (spend logs), fetches the upstream keys, and
writes the proxy environment (`0600`, tmpfs) to the unit's
`RuntimeDirectory`; systemd then execs the proxy with exactly that
environment.

With the keeper enabled (`bws = true`) the unit also carries
`Requires=bws-key.service` + `After=bws-key.service` and
`LoadCredential=bws-token:/run/bws-key/access-token`, so its start job
**queues** until the keeper is armed and the gateway starts by itself the
moment the token is entered. `up.sh` then makes one `bws secret list` call and
indexes the result by the ids from chezmoi data `litellm_keys` (SM allows
duplicate names). Without `bws = true` the keeper lines are not rendered at
all and the keys come from an env file, so `litellm = true` alone still works
on a machine that never enrolled.

The PostgreSQL password is generated per machine and never a fixed literal:
`DATABASE_URL` and the container both use `db_password.txt`, so another local
account cannot connect to the published loopback port with a known password.

Enroll a machine (the keeper steps themselves are under *Attended secret
keeper* above):

```bash
# in ~/.config/chezmoi/chezmoi.toml:
#   [data]
#   litellm = true
#   bws = true
#
#   [data.litellm_keys]
#   NEARAI_API_KEY = "<sm-id>"   # and the other two providers
chezmoi apply                                # config + unit install/enable
sudo systemd-tty-ask-password-agent --query  # arm the keeper; gateway starts
```

Without a keeper token `up.sh` still accepts an env file (`$LITELLM_ENV_FILE`,
`~/.litellm/env`, `~/.omnigent/env`), so a machine that never enrolled can
keep hand-editing `~/.omnigent/env` as before. (`NEARAI_API_KEY` and
`OPENAI_API_KEY` are the same Near AI Cloud key.)

The proxy does not authenticate: `config.yaml` sets no master key, so clients
send no credential at all (jcode and omnigent use a fixed placeholder). That is
only acceptable because the listener is `127.0.0.1`, and it costs three things:
`/key/generate` and `/spend/logs` answer any local process without credentials,
and spend rows are attributed to `litellm_proxy_master_key` rather than to a
per-client key. Tag requests with `user` to keep them apart; litellm records it
in the spend log's `end_user` column.

Check it:

```bash
systemctl status litellm-gateway.service
sudo journalctl -u litellm-gateway.service -n 30
curl -s http://127.0.0.1:4000/v1/models | head -20
```

Disable: set `litellm = false`, apply (the config and unit asset become
ignored), then `sudo systemctl disable --now litellm-gateway.service`,
`sudo rm -f /etc/systemd/system/litellm-gateway.service`, `rm -rf ~/.litellm`
(which also discards `db_password.txt`, so recreate the container if you keep
it) and, if the spend logs are disposable, `docker rm -f litellm-db`.

### Omnigent agent host

`omnigent` is the agent host behind the web UI and the ACP harnesses. Only
`config.yaml` (and its `db_check.py` helper) is managed; `chat.db`, `artifacts/`,
`daemons/` and `cache/` are runtime state and stay untouched.

It is enabled per machine through chezmoi's `[data]` table, which lives in that
machine's own `~/.config/chezmoi/chezmoi.toml` and is deliberately not in this
repo: the host id names the machine and the origins name its tailnet URL.

```toml
[data]
omnigent = true
omnigent_host_name = "ovh0"
omnigent_host_id = "0123456789abcdef0123456789abcdef"   # 32-char hex, one per machine
omnigent_origins = ["http://localhost:6767", "http://127.0.0.1:6767", "https://ovh0.tale-bowfin.ts.net"]
```

The tailnet entry is the node's own name: `tailscale status --json` prints it as
`Self.DNSName`, with a trailing dot to strip.

`omnigent_host_id` is required on purpose: omnigent writes a generated identity
into `config.yaml` when `host:` is missing, and a managed file that the app
writes to shows up as permanent chezmoi drift. The provider refs carry a
literal `"unused"` placeholder rather than a key: the local gateway
authenticates nothing, and a non-empty placeholder is needed because omnigent
parses an empty `api_key_ref` away and then reports that the family has no
credential. Nothing secret is involved, and no environment variable has to be
exported for the config to work. `omnigent_origins` also renders
`OMNIGENT_WS_ALLOWED_ORIGINS` into the fish config, which is what the server's
CSRF/CSWSH guard checks for browser sessions arriving through `tailscale serve`.

**Reaching it from the tailnet.** Two commands, both per machine:

```bash
omni-server --background           # self-daemonizing, pid in ~/.omnigent/local_server.pid
tailscale serve --bg 6767          # once per node; tailscaled keeps it across restarts
```

`omni-server` is the thin wrapper described above: same arguments as
`omni server`, but it sources `~/.config/environment.d/90-omnigent.conf` first,
so the start does not inherit whatever the calling shell happens to hold.

The repository installs and enables `tailscaled`, but not the node login or the
serve mapping, so a machine that has just applied this needs both. The serve
proxy is what answers `https://<host>.<tailnet>.ts.net` on port 443, and the same
origin has to be in `omnigent_origins`: the proxy alone is not enough, because
the CORS list and the CSRF/CSWSH guard reject a browser whose `Origin` is not
listed there.

**Who can reach that port.** `tailscale serve` has no allowlist of its own, so
once it is up every device on the tailnet can open
`https://<host>.<tailnet>.ts.net`. Limiting it to particular devices is a
tailnet policy change, not a flag: in the admin console's Access Controls, add
a grant for `tcp:443` to the node as destination. The node has to be tagged for
that to bite, because the default policy grants `autogroup:self` to
`autogroup:self` and tagged nodes fall outside it; ACLs are allow-lists with no
deny, so a narrower rule for a port the broad grant already covers changes
nothing. `tailscale funnel` is the opposite direction: it publishes the port to
the internet, where these ACLs do not apply at all.

The guard that answers `403 ... requires a trusted Origin header` reads
`OMNIGENT_WS_ALLOWED_ORIGINS` from the **server's environment**; there is no
config-file key for it. `config.fish` exports it from the same
`omnigent_origins` list, so a server started through `omni-server` or from a fish
shell is covered and a plain restart picks up a changed origin list. That restart
has to keep the `--agent` flags from the section below: they are start-time only,
so `omni-server stop && omni-server --background` without them drops the
sandboxed profiles from the picker. A bare `omni server` started from anything
that did not export the variable (a non-interactive ssh, cron, a shell opened
before the last apply) comes back in single-user mode.

**Authentication.** By default this server is a single-user local host: it boots
with `OMNIGENT_LOCAL_SINGLE_USER`, which answers every request as the reserved
`local` user and asks for no credentials at all. The measurement that settled it
was taken inside a `jcode-sandbox` box while that sandbox still shared the host
network namespace: `GET /v1/hosts` answered `200` and
`GET /v1/hosts/<id>/filesystem/etc` listed the host's `/etc`, and none of that
is covered by the sandbox policy. The jcode sandbox now has a namespace of its
own with one door per forwarded port, so host loopback is no longer among the
things it can reach and that particular path is closed. It was never the whole
exposure: `tailscale
serve` proxies the port, so any device on the tailnet gets the same access
without a browser (verified from another node: `200`, `/etc` listed), and a
harness confined by omnigent rather than by `jcode-sandbox` does not get that
namespace at all.

`OMNIGENT_AUTH_ENABLED=1` therefore lives in three places, each covering what the
others cannot. `~/.config/environment.d/90-omnigent.conf` is the one the systemd
user manager reads, so units and timers it starts get accounts mode.
`~/.local/bin/omni-server` sources that same file and execs `omni server`, so a
start from any shell has it whether or not that shell's startup file exported
anything, and it refuses to start at all when the file is missing or does not
enable accounts mode. `omni server stop` and `status` still go through, because
neither starts anything. And `config.fish` exports the variable for interactive
use. With one of those in force the server boots in accounts mode, where an
unauthenticated request gets `401 {"code":"unauthorized"}`, from loopback and
from the tailnet alike.

That is the shape the failure taught us: a bare `omni server` inherits whatever
the calling shell happens to hold, and a shell opened before the last apply holds
nothing, so the server comes back in single-user mode and the tailnet notice
above returns. `omni-server` removes the shell from the question, which is why
the start instructions below use it. Two limits stay: the user manager reads
`environment.d` at start, so a machine whose manager is already running needs
`systemctl --user daemon-reload` before units it starts see the values, and no
path here changes the environment of a shell that is already open.

The file carries the other variables those daemons read for the same reason:
`OMNIGENT_HARNESS_IDLE_TIMEOUT_S`, `HARNESS_ACP_PROMPT_TIMEOUT_S` and
`OMNIGENT_WS_ALLOWED_ORIGINS`. Variables that only shape an interactive shell
(`PATH`, `EDITOR`) stay in `config.fish`.

`HARNESS_ACP_PROMPT_TIMEOUT_S` needs one companion line. omnigent spawns each
session's runner from an **allowlist** of the host environment
(`omnigent/host/connect.py`) so the host owner's secrets do not reach it, and the
ACP deadline is not on that list: the host holds 900s, the runner runs the ACP
executor and keeps the built-in 300s, and a slow first turn dies with
`inner executor error: Timeout waiting for ACP response` exactly 300s in.
`OMNIGENT_RUNNER_ENV_PASSTHROUGH` names the variables that still get through, so
the deadline only takes effect when it is listed there too. The measurement is
one call to their own builder: pass it a host env holding 900 and it comes back
without that name, then with it once the passthrough lists it. OMNIGENT_-prefixed
names are not blanket-forwarded either — each one is on the list by name.

The admin account is created on the first boot that sees
`OMNIGENT_ACCOUNTS_INIT_ADMIN_PASSWORD` (optionally with
`OMNIGENT_ACCOUNTS_INIT_ADMIN_USERNAME`): export it for that one start, then
unset it. The password is not managed here and never belongs in this repo. Sign
in with `omni login <server-url>` for the CLI or through the web UI; later
requests carry the cookie, so each machine needs that login once, and the host
daemon needs it too. The admin username defaults to the OS user that booted the
server (`OMNIGENT_ACCOUNTS_INIT_ADMIN_USERNAME` overrides it), which is not the
`admin` that `omni login` offers as its default answer. `POST /auth/login`
returns a JWT that API clients send as `Authorization: Bearer`, and the signing
key is generated once and kept in the data directory, so a restart does not log
you out. The omnigent hook reads that stored token too, so an apply still reports
which sandboxed profiles the running server has; without a login it says it could
not check instead of pretending a restart is due.

Two consequences. The auth mode is part of the server's config signature, so a
start without the export respawns the server in single-user mode and the 401 goes
away: start it through `omni-server` rather than a bare `omni server`, and keep
`environment.d` deployed for anything systemd starts. And a sandboxed session
that must call the API has to be given a credential deliberately, which is the
point.

`omni login` records the server it just signed in to in `~/.omnigent/config.yaml`,
which its own YAML writer rewrites without the comments or quoting the template
puts there. That makes the next apply show a formatting-only diff on a managed
file: take the overwrite. It also means the host id the app wrote during a
`omni host reset-id` wins only if `omnigent_host_id` in the data was updated to
match, otherwise an apply puts the old id back and the host is refused as already
registered to another account.

Moving it to another machine means a new `omnigent_host_id` and that machine's
hostname in `omnigent_origins`.

Models: `.chezmoidata/software.yaml` holds one curated `model_allowlist` that
the generated config applies to every harness, plus a `default_model` per
harness. `claude-native` defaults to `OpenRouter/Claude-Sonnet-5.5`, the other
three to `OpenRouter/GLM-5.3-Flash`. Every id is a group the committed gateway
config serves: one OpenRouter group is left out (`Qwen3.8-Flash`, upstream 404),
and the OpenRouter Claude trio depends on the gateway change that adds those
groups. The list is
load-bearing for `jcode`, whose ACP picker never queries a provider and treats
fewer than two ids as "no choices". Four harnesses are configured (`jcode`,
`pi`, `codex`, `claude`); any other harness has no binding and falls back to
omnigent's own defaults.

**SQLite.** `chat.db` is SQLite, and omnigent already sets, per connection,
`journal_mode=WAL`, `synchronous=NORMAL`, `busy_timeout=20000` and
`foreign_keys=ON` (checked in `omnigent/db/utils.py`). That is the recommended
baseline. `cache_size`, `temp_store` and `mmap_size` are **not** set and cannot
be set from outside: they are per-connection PRAGMAs with no config or env knob,
so tuning them needs an upstream change. What is available locally is data, not
pragmas -- on this host nearly the whole file is `conversation_items` plus its
FTS index, with zero free pages, so `VACUUM` reclaims nothing and retention is
the only real lever.

```bash
~/.omnigent/db_check.py              # size, free pages, largest tables, backup files
~/.omnigent/db_check.py --optimize   # refresh planner stats (safe while running)
~/.omnigent/db_check.py --vacuum     # reclaim free pages (needs the server stopped)
```

**The process is not managed, and needs no unit.** `omni-server --background`
detaches itself (pid in `~/.omnigent/local_server.pid`, log under
`~/.omnigent/logs/server/`), which is all a local install needs, and the config
is read fresh per request, so a config change is a restart rather than a
re-install. Where the host has to survive a reboot, upstream ships the unit
itself: `omni host enable` writes
`~/.config/systemd/user/omnigent-host.service` and `omni host disable` removes
it, capturing the calling shell's environment into `Environment=` lines and
recording the file in omnigent's own install ledger. That is why chezmoi renders
no unit here: it would mean two owners of one file, and re-deriving an
environment only the CLI knows how to build. Enable it once per machine, then
`loginctl enable-linger "$USER"`, which omnigent does not set and a user unit
needs to start without a login.

### Sandboxed agent profiles

omnigent confines a session only when the agent says so: it builds its own
built-in agents with `os_env.sandbox.type: none`, the bundle it generates from
an `acp:` entry is hardcoded to `none`, and `inference.harnesses` has no
`os_env` field. Two boundaries exist here, one per kind of harness.

**ACP (jcode).** The `acp:` block in the managed `config.yaml` launches
`jcode-sandbox acp --provider-profile litellm`, so the ai-jail policy this repo
already maintains contains the whole jcode process tree and the workspace stays
the only writable place. A session must have its workspace under `~/Dev`
(`JCODE_SANDBOX_WORKSPACE` moves that root), because the wrapper refuses to
start elsewhere.

The entry is named `Jcode` for a reason. omnigent ships a builtin `jcode` ACP row
whose command is fixed to `jcode acp` and whose generated bundle hardcodes
`sandbox.type: none`, so the builtin cannot be confined. A configured agent
whose slug matches a builtin row shadows it, which is what makes this the *only*
jcode entry in the picker: same name, same agent id, sandboxed command. A
sandbox-flavoured name such as `Jcode (sandbox)` slugs to `jcode-sandbox`, does
not shadow, and leaves the unconfined builtin next to it.

**Native harnesses.** `~/.omnigent/agents/{claude,codex,pi}-sandbox/config.yaml`
ship `os_env.sandbox` with `linux_bwrap`. They are registered by the server
process, not uploaded: `omni agent add` rejects any grant outside the workspace
("must be relative paths within the workspace"), and these profiles need the
harness's own home, so the only route is a start-time flag:

```bash
omni-server --background \
  --agent ~/.omnigent/agents/claude-sandbox \
  --agent ~/.omnigent/agents/codex-sandbox \
  --agent ~/.omnigent/agents/pi-sandbox
```

The omnigent hook prints exactly that line on apply. If a server is already
answering it asks `/v1/agents` which profiles it actually loaded and warns only
about the ones missing, so a correctly started server is silent.
`~/.omnigent/agents` is not auto-loaded, and a
parent directory is not accepted either, so each bundle needs its own flag. They
appear next to the built-ins in the picker under those names. `omni agent list`
is not a check for them: it asks for `scope=user`, which only covers bundles
installed with `omni agent add`, so it reports "No agents yet" while the
start-time bundles are loaded. Use the picker, or `GET /v1/agents` with the
token the login stored.

| Profile | Writes | Reads |
|---|---|---|
| `claude-sandbox` | workspace, `~/.claude` | `~/.claude`, `~/.claude.json`, mise tree, `~/.config/gh` |
| `codex-sandbox` | workspace, `~/.codex` | `~/.codex`, mise tree, `~/.config/gh` |
| `pi-sandbox` | workspace, `~/.omnigent/pi-native` | `~/.pi`, mise tree, `~/.config/gh` |

`~/.config/gh` is there because a cleared environment plus no `gh` config is the
combination that reads as a bug: the CLI is installed but unauthenticated, so any
PR work inside the sandbox fails. The path is granted read-only and `gh` reads its
token from `hosts.yml`, so nothing has to pass `GH_TOKEN` through the environment
(which the sandbox strips on purpose). Rendered with omnigent's own builder, the
grant becomes `--ro-bind-try /home/ubuntu/.config/gh /home/ubuntu/.config/gh`. The
token is readable by the session, which is the same trade an unsandboxed shell
makes; scope the login rather than treating the fence as protection. In a managed
sandbox (the `IS_SANDBOX=1` host image) none of this applies: there omnigent's own
credential broker installs a `git credential.helper` that fetches the token per
operation and writes `hosts.yml` for `gh` from the server's credential endpoint.

The login is a user OAuth token because `gh project` on a project you own cannot be
reached with a fine-grained PAT, so `repo` is as narrow as this gets while Projects v2
works; a tighter boundary has to come from a proxy rather than the token. Two things
break the mount on a different machine: a keyring-backed `gh` login leaves `hosts.yml`
without the token, and the sandbox has no D-Bus to read it back, so `gh` looks
unauthenticated until the login is redone with `--insecure-storage`; and the git helper
must stay host-scoped (`credential.https://github.com.helper`) instead of a global
`credential.helper`, which would hand the token to whatever host a repo names. This
grant is a stopgap, not the design. agentgateway already runs here for MCP and can
inject an `Authorization` header from a file it holds, so the plan is to put it in
front of git and the GitHub API too. It is a reverse proxy with static routes and
no forward-proxy mode, so it cannot be the sandbox's egress door and will not see
traffic by itself: a sandboxed `git` or `gh` would be pointed at it (`url.insteadOf`,
a `GH_HOST`-style base URL) and carry a placeholder instead of a token, with the
repo allow-list as routes in its config rather than a scope on the token. That is
blocked on its credential wiring, so the read-only mount stays until then.

`cwd` is read-only by default, which is why the workspace is listed explicitly,
and dotfiles below a granted root are masked unless named in `cwd_allow_hidden`,
so a broad read grant cannot reach `~/.ssh`. Three constraints from omnigent's
side: worker `egress_rules` are implemented for Codex and the Claude SDK only, so
these profiles get `allow_network: true` to reach the loopback gateway instead of
an allow-list; `copilot`, `cursor`, `hermes` and `antigravity` refuse confinement
outright; and a policy that cannot be built stops the session rather than running
unconfined. On this host `bwrap` is 0.9.0, which predates the
`--overlay-src`/`--tmp-overlay` flags, so disposable `copy_on_write` write paths
are unavailable until it reaches 0.11.

## What's included

- **Fish shell** - Vi mode, Tide prompt, fzf integration, git aliases
- **Neovim** - LazyVim with the gruvbox-material theme, LSP, Copilot, codecompanion, DAP debugging
- **Tmux** - Powerline status bar, vim-style navigation, clipboard integration
- **Kitty** - Gruvbox Dark Soft theme, custom tab bar
- **Unprivileged-userns sandbox support** - bubblewrap works under Ubuntu's AppArmor userns restriction, for sandboxed agents (`omnigent` `linux_bwrap`, `ai-jail`); see [Unprivileged userns / bwrap](#unprivileged-userns--bwrap)
- **Ops tooling** - cluster/service debugging (`istioctl`, `k9s`, `stern`, `grpcurl`, `dlv`, `crane`, `kubebuilder`, `yq`, ...), policy/validation (`trivy`, `kubeconform`, `kube-score`, `pluto`, `sloth`), and host diagnostics (`btop`, `ncdu`, `fio`, `tcpdump`, `mtr`, `nmap`, `strace`, `iotop`, `bpftrace`, `perf`, `sysstat`), plus remote access (`mosh`, `tailscale`)

### Unprivileged userns / bwrap

Ubuntu 24.04+ ships `kernel.apparmor_restrict_unprivileged_userns=1`, under
which `bwrap` fails with `setting up uid map: Permission denied`. That breaks
sandboxed agents that delegate to bubblewrap (`omnigent` `os_env.sandbox:
linux_bwrap`, `ai-jail`).

`.chezmoiscripts/run_onchange_36_userns_sandbox.sh` fixes this without
globally weakening AppArmor: it installs the distro's reference
`bwrap-userns-restrict` profile (from the `apparmor-profiles` package,
`bubblewrap` and `apparmor-profiles` are in `packages.debian`) and reloads it,
preferring an already-present profile if one exists. The restriction stays
enabled; `unshare --user --map-root-user` outside AppArmor still fails. Only
if the functional probe (`bwrap --ro-bind / / --dev /dev true`) still fails
does the hook fall back to `kernel.apparmor_restrict_unprivileged_userns=0`
in `/etc/sysctl.d/90-allow-userns.conf`, logging that loudly.

Verify:

```bash
bwrap --ro-bind / / --dev /dev true && echo bwrap-ok
sysctl kernel.apparmor_restrict_unprivileged_userns   # stays 1
sudo aa-status | grep bwrap                           # profile loaded
# hook is idempotent; second run only logs a no-op:
sudo bash .chezmoiscripts/run_onchange_36_userns_sandbox.sh
```

### Running jcode inside the sandbox

`~/.local/bin/jcode-sandbox` runs jcode inside an [ai-jail](https://github.com/akitaonrails/ai-jail)
box, so the tools it runs see a small, explicit filesystem instead of the whole
home directory. ai-jail owns the box itself: the namespaces, the tmpfs `$HOME`,
the host loopback ports it forwards into them, and Landlock, seccomp and rlimits
around the command. The wrapper owns what ai-jail does not: jcode's state, and
the one thing that is allowed to leave the box.

The wrapper covers the whole process tree, not just the CLI. jcode runs tools in
whichever process owns the agent: `jcode run` builds an in-process agent, an
interactive session uses the daemon, and an ACP client gets a daemon spawned for
it. Sandboxing only one of those would confine the UI and leave tool execution
on the host, so every entry point goes through the wrapper and the daemon is a
child of the sandboxed process.

In fish, `jcode` itself is the sandboxed form (see
`private_fish/functions/jcode.fish`), because the daemon is spawned by whichever
client starts first: a single un-sandboxed `jcode` would leave every later
session attached to a host daemon. Host-level work is the explicit exception.

```bash
jcode                             # interactive, sandboxed, from under ~/Dev
jcode run "..."                   # one-shot, sandboxed
jcode acp ...                     # ACP adapter, e.g. for omnigent
jcode-sandbox --status            # what the sandbox can see
jcode-sandbox --exec CMD ...      # one command in the box, no jcode
JCODE_HOST=1 jcode ...            # host: dotfiles, systemd, package work
JCODE_HOST=1 jcode update         # updates only work outside the sandbox
```

The policy is the flags the wrapper passes to ai-jail, which is why it does not
depend on `~/.config/ai-jail/config.toml` having been applied:
`--private-home --no-agent-state --no-toolchains --no-mise` for the home,
`--no-network` plus one `--forward-port` per door for the network, and one
`--map` or `--rw-map` per path.

| Path | Mode | Why |
|---|---|---|
| `~/Dev` (`JCODE_SANDBOX_WORKSPACE`) | rw | the only place the agent writes |
| `~/.local/state/jcode-sandbox` | rw | its own sessions and socket (`JCODE_HOME`, `JCODE_RUNTIME_DIR`); a pooled client gets the runtime directory read-only |
| `~/.local/bin`, `~/.local/share/mise`, `~/.config/mise`, `~/.gitconfig`, each only if it exists | ro | the toolchain, installs *and* the pins that select them |
| `~/.config/gh` (if present) | ro | `gh` and `git` over https authenticate as the host user |
| `~/.jcode/config.toml` (if present) | copy | providers and models you already configured |
| `~/.cache` | rw | `$CACHE` on disk (`~/.cache/jcode-sandbox`), so builds do not fill RAM |
| `/usr`, `/etc`, `/opt`, `/sys`, `/dev`, `/proc` | ro | the base system ai-jail gives every box |
| the invoking terminal (`--terminal-passthrough`) | rw | jcode is a TUI, and ai-jail refuses `--exec` on a terminal without it; the alternative is its PTY proxy sitting between jcode and your terminal. The same authority an unsandboxed jcode has: a tool can write escape sequences to it |
| forwarded ports | | the network it is allowed to have, see below |

The gh mount is the token decision, made visible: the box can read the host's
`hosts.yml`, so `gh pr list` and `git ls-remote https://…` work with the host's
own credential helper (measured inside the isolated sandbox: `gh api user`
returns the login, `git ls-remote` returns a commit, through the proxy). The
trade is the obvious one: anything in the session can read that token, so scope
the login instead of treating the sandbox as a boundary. A host that keeps the
token in a keyring and not in `hosts.yml` gets a `gh` that is installed and
unauthenticated, which looks like a bug and is not.

`~/.config/mise` is mounted for a reason that is easy to lose. A mise shim finds
its version through mise's config, so with the config hidden it falls back to
whatever versions happen to be installed: still *a* working `node` or `kubectl`,
which is why nothing fails loudly. Measured in this box, `--exec /bin/sh -c 'mise
which kubectl'` says `kubectl is a mise bin however it is not currently active`
without the mount and prints `installs/kubectl/1.37.2/kubectl` with it; the shim
on its own answered with an arbitrary installed build, not the pinned one. The
mount is read-only: the pins are the host's, which is the point of having them.

Everything else in `$HOME` is an empty tmpfs. There is no `~/.ssh`, no
`~/.config/jcode` provider env files, no `~/.jcode` history or account pool, no
`~/.omnigent` and no fish secrets. The environment is cleared too: only the names
the wrapper sets and the ones listed in `JCODE_SANDBOX_ENV_PASSTHROUGH` exist
inside, so a key exported in your shell does not travel in.

Two details of that are worth naming. The providers file is a **copy** rather
than a read-only mount: a read-only map inside a directory the same launch maps
writable makes ai-jail drop the writable one ("ignoring rw-map that overlaps a
read-only map destination"), and that directory is where the daemon keeps its
socket. The copy is refreshed on every launch, so the box has the host's file as
of the moment the session starts, and the session may edit its own copy without
touching the host's. And the tmpfs `$HOME` has no size flag in ai-jail, so a
runaway write there is bounded by half of RAM (bwrap's default) rather than by a
number this repo chooses; language caches go to `$CACHE` on disk for that reason.
The cache is bound from `~/.cache/jcode-sandbox`, deliberately outside the
state directory: anything under the state can be replaced by a session, so the
wrapper refuses symlinks at every path it maps and a swapped path stops startup
instead of exposing the real `$HOME`. The cwd must be under the workspace, so a
session cannot start in a directory the box does not have.

With omnigent, either wrap the harness (`command: jcode-sandbox acp` in a custom
ACP agent) or let omnigent do it: its `os_env.sandbox` does confine ACP harness
workers on `linux_bwrap` and fails closed when it cannot, so an agent bundle with
`os_env.sandbox` is the supported path there. Do not configure both.

What this does not do: it shares the host kernel, so it is not a boundary against
a kernel exploit. It also dies on a Ctrl-C: the terminal delivers `SIGINT` to
the whole foreground group and the box terminates on it, so an interrupted
session is gone rather than returned to the prompt. The wrapper deliberately does
not trap `INT` in a terminal, because that would only add its own teardown on top.
The network is a namespace of its own, covered next.

### The network inside the sandbox

The sandbox has no address, no route and no resolver. What it has instead is one
forwarded port per door: ai-jail relays the named host loopback ports into the
namespace, and nothing else on the host loopback is reachable. There is no way to
reach a name at all except through the one door that is a proxy.

```mermaid
flowchart LR
  subgraph SB["sandbox: own netns, only lo"]
    J["jcode client"]
    T["tools run here"]
    D["jcode daemon<br/>JCODE_HOME, JCODE_RUNTIME_DIR"]
  end

  subgraph HS["host netns"]
    L["litellm :4000"]
    P["egress proxy<br/>on a kernel-chosen port<br/>allowlist, address guard, 443 only"]
    HD["host daemon socket<br/>$XDG_RUNTIME_DIR"]
    OM["omnigent :6767"]
    OT["rest of loopback"]
    NET["internet"]
  end

  J <-->|"unix socket"| D
  D --> T
  D -->|"model calls, forwarded :4000"| L
  D -->|"web tools via HTTPS_PROXY"| P -->|"allowlisted hosts"| NET
  L --> NET
  J -.->|"closed"| HD
  J -.->|"closed"| OM
  J -.->|"closed"| OT
  J -.->|"no DNS, no direct route"| NET
```

| Door | What it is |
|---|---|
| `127.0.0.1:4000` | the model gateway, always on, so the agent can still think |
| `127.0.0.1:<chosen>` | `jcode-sandbox-egress`, bound to a port the kernel picks (so concurrent sessions cannot collide) and handed to the session as `HTTPS_PROXY`: CONNECT only, port 443 only, host allowlist, and the name is resolved on the host with the answer checked before connecting. `--status` prints the port it got. |
| `JCODE_SANDBOX_DOORS` | extra doors as `name=port`, e.g. `api=8095` for a keyed API gateway: it keeps the credentials, the sandbox gets the port. The name is a name (`A-Za-z0-9_-`, not `llm`), the port is 1-65535 and neither may repeat |

The daemon is not a door, because it is inside: the whole process tree goes in,
so a sandboxed `jcode` talks to a daemon in a sandbox rather than the one running
on the host. `JCODE_HOME` and `JCODE_RUNTIME_DIR` point into the session's own
state, the host's `$XDG_RUNTIME_DIR` is not mapped (`/run` is a tmpfs), and the
token and history state in `~/.jcode` is not there. That transport is a path
socket, which is not namespace-scoped, so the network namespace leaves it
working; an abstract socket would not be, and the smoke test is what would notice
that change.

It is one daemon per box, and which box is decided by the invocation. An
interactive launch keeps the shared state directory, so `--resume` and history
work across launches and one user keeps one daemon. `jcode-sandbox acp` shares
one pool (`sessions/pool-acp`), because a daemon per worker is a process per
worker and `JCODE_SANDBOX_POOL=<name>` picks a different pool. A daemon executes
tool calls in the process tree and namespace it was started in, so a pool means
one box for tool calls, with that box's workspace, allowlist and doors; a caller
that wants a box per client sets `JCODE_SANDBOX_POOL=none`, which gives
`sessions/session-<time>-<pid>` removed on exit. The box maps `JCODE_HOME` and
`JCODE_RUNTIME_DIR` rather than the parent, so one session cannot see another
session's state, and a launch killed outright is pruned by the next one: a
per-client launch holds `session.lock` for as long as it runs, so a lock that can
be taken is a launch that is gone. The daemon's own lock is not that signal,
because `--exec` and `jcode run` never start a daemon and an ACP client has not
taken it yet at the moment another launch prunes.

A pool's daemon belongs to no session. `jcode-sandbox pool start <name>` launches
a keeper in a detached box (its own session, so no terminal signal and no parent
death reaches it), one keeper per pool is enforced by a lock it holds for its
lifetime (`keeper.lock`, on a fixed descriptor that is closed for the box and for
the egress proxy, so a keeper killed outright stays replaceable), the keeper holds
`run/jcode-daemon.lock` and restarts the daemon
whenever it lets go, and a pooled client maps the pool's runtime directory
read-only: it can connect, and it cannot create a socket, so a pool that is down
fails closed with the command to start it instead of quietly making this session
the owner. `jcode-sandbox pool status <name>` says whether the keeper and the
daemon are up, and `pool stop <name>` takes both down, including the box, because
a group signal alone does not reliably kill it. When the keeper belongs to
`jcode-pool@<name>.service` the wrapper refuses instead of pretending: that unit
restarts what is killed, so the unit is what has to be stopped.

On a machine with systemd, `jcode-pool@<name>.service` is the same keeper under a
supervisor that restarts it (`Restart=always`, `KillMode=control-group`), owned by
the user manager so it outlives every login:

```fish
systemctl --user start jcode-pool@acp     # the pool acp clients use by default
jcode-sandbox pool status acp             # keeper and daemon, from the wrapper
```

Both paths keep the same invariant, and it is the one that matters: tool calls
execute in the namespace the daemon was started in, so the daemon must not belong
to a session. What the owner does not change is that a pool is one box: every
client it serves shares that namespace, that workspace and those doors.

The egress proxy belongs to the box it serves, not to the wrapper that started
it. A session's box dies with its wrapper, so its proxy leaves with the wrapper
too, and a `SIGKILL` cannot leave a listener behind. A keeper's box does not die
with the keeper - that is what lets the next launch adopt the daemon - so its
proxy stays while the pool is up and `pool stop` is what reaps it. Neither
holds the keeper's lock either way: a killed keeper's pool is replaceable
because nothing it started keeps `keeper.lock` open.

The internet is therefore not "on" or "off": it is the list in
`~/.config/jcode-sandbox/allowlist` (exact hosts, or `.example.com` for
subdomains, or a bare `*` for any public host or address). It ships as a bare
`*`, because a policy that has to be edited before a session can open a link
costs more than it saves, and an empty or missing list still refuses everything.
The address check is what makes the door worth having at all: a name that
resolves to `127.0.0.1`, RFC1918, link-local, CGNAT or IPv6 ULA is refused, and
so is any address in an IPv6 prefix that carries an IPv4 one - NAT64's
`64:ff9b::/96` and `64:ff9b:1::/48`, and 6to4's `2002::/16` - which is checked
explicitly rather than left to the standard library, whose classification of
those prefixes has changed between releases. So an allowlisted name cannot be
used to reach the loopback services the namespace just closed. That holds for
`*` too: it means the public internet, not everything, because the door is still
CONNECT-only on port 443 and every answer is still checked, whether the target
was named or written as a literal in either address family. Every decision goes
to `~/.local/state/jcode-sandbox-logs/net-egress.log` (`JCODE_SANDBOX_LOGDIR`
moves the directory): an `allow` line when a tunnel is established (session,
host, address) and a `close` line when it ends (bytes each way, duration), so
the decision is on disk before the traffic rather than after it. Fields are
escaped, so a host cannot forge a second line. Those logs sit outside
`~/.local/state/jcode-sandbox` on purpose: the state directory is writable inside
the sandbox, so a log the host appends to must not be something a session can
replace with a symlink.

The door speaks just enough HTTP to refuse: a request head that runs past 64
lines or 16 KiB is answered with `431` instead of being forwarded, bytes a
client pipelines with its `CONNECT` are passed upstream rather than buffered
away, and a client that half-closes ends that direction only, so a response
still arrives. A reset is the opposite case and ends both directions: an
upstream that goes away is not waited on, because the alternative is a host
thread parked in `recv` for as long as the far side stays quiet.

What a session loses, even with `*`: anything that is not HTTPS on port 443
(plain `http://` mirrors, `git://`, ssh remotes), and any client that ignores
`HTTPS_PROXY` and opens its own sockets, since the namespace has no route of its
own. The door carries TCP on 443 and nothing else, so HTTP/3, WebTransport and
UDP protocols cannot reach the network at all and their clients have to fall
back to `h2` or `h1` over TCP; the proxy's own control plane is HTTP/1.1
`CONNECT` because that is the one thing every client agrees on for a proxy, and
the tunnel payload is untouched. `git clone` over https, `gh` and registry
installs do work through the door. `JCODE_SANDBOX_NETWORK=shared` puts the box
back in the host namespace for the case "is the sandbox or the network in the
way"; it is a debugging switch, not a mode to live in.

`jcode-sandbox --exec CMD ...` runs one command inside the box instead of jcode,
which is how the isolation is looked at from outside rather than trusted. The
three tests are that, split up: `.github/test/egress_proxy_test.py` covers every
refusal the proxy makes before it dials, over both listener forms; and
`.github/test/netns_smoke.sh` covers the wiring around it - a box with no route
and no interface but `lo`, an allowlisted host carried through the door, a
refusal that lands in the audit log, a host loopback service that was never
forwarded staying unreachable, and the state scopes. `.github/test/pool_owner_test.sh`
covers the owner. All three run in CI against the real box; the smoke test skips
with exit 0 and a printed reason when the host cannot nest a namespace, because a
runner without one is not a bug in the sandbox, and on a machine that can, the
same command is the quickest way to check a change to the network policy.

Two measured things about the box shape the wrapper, and both are worth knowing
before changing it. ai-jail's `--lockdown` silently drops `--env` and every
`--map` (the launch succeeds and the mounts are simply absent), so the wrapper
uses the explicit flags instead of that switch. And its seccomp filter refuses
the netlink socket, so `ip route` and `hostname -I` do not work inside the box:
the smoke test reads `/proc/net/route` and `/proc/net/dev` instead.

jcode is pinned in `software.yaml` like every other tool, but through the
`http` backend: the release ships a launcher named `jcode-<os>-<arch>` plus a
large `.bin`, and mise's `github` backend makes shims from archive member names,
so it can never produce a `jcode` command. `rename_exe = "jcode"` renames the
launcher (it finds its `.bin` through its own resolved path), `filter_bins` keeps
that one shim, and `checksum_url` points at the release's `SHA256SUMS` so
`./lock.sh` records a digest per platform. ai-jail is pinned the same way, with
its release's own `.sha256`.

## The local gateway profile

Where the litellm gateway exists (`litellm = true` makes `~/.litellm/config.yaml`
appear), the apply hook `run_after_62_jcode_profile.sh.tmpl` adds what is
missing to `~/.jcode/config.toml` and leaves everything else alone: jcode
rewrites that file on its own (model choice, update checks, hotkeys), so it is
owned by jcode, not chezmoi. The two keys it may add are the
`[providers.litellm]` block and `[features] check_updates`, each skipped when the
file already has them.

The gateway does not authenticate, so `api_key` is an empty string. jcode
refuses a provider with no key field at all, but accepts an empty one, which
keeps every secret out of a file chezmoi or a fork might read. The default group
is `OpenRouter/GLM-5.3-Flash`, because Near and DeepInfra answer 402 when their
balance is empty and a fresh machine would otherwise look broken. Only that
group is listed; pick the rest from the gateway with `/model`, or refresh the
catalog with `/model refresh`.

The pin only holds if jcode does not replace itself: release builds default to
`--auto-update` on startup, which would overwrite the pinned binary. The apply
hook sets `[features] check_updates = false` in `~/.jcode/config.toml` for that
reason, add-only: if you set the key yourself, your value stays. Re-enable it
there if you want `jcode update` to work on a machine where the pin does not
matter.

To bump jcode, change the version in `.chezmoidata/software.yaml`, run
`./lock.sh`, and `chezmoi apply`. If a machine still has the old
`curl | bash` install in `~/.local/bin/jcode`, delete it so the mise shim is the
only `jcode`.

The wrapper passes `--no-update` as well, so nothing updates from inside the
sandbox, where the install tree is read-only.

### Neovim plugins

Rust (rustaceanvim, crates.nvim), Go (gopls, goimports/gofumpt, delve),
Docker/Kubernetes YAML/Helm/JSON (`lang.docker`, `lang.yaml`, `lang.helm`,
`lang.json`), Copilot, codecompanion (routed through the local litellm
gateway), Telescope, Aerial, Neogit, nvim-dap,
maximize.nvim.

codecompanion lives under `<leader>i` ("+ai"): `<leader>ic` toggles the chat,
`<leader>ie` runs an inline edit on a selection and `<leader>ia` opens the
actions palette. Two keys are unavailable: `<leader>a` is the Aerial toggle
(also `<leader>cs`), and `<leader>c` is LazyVim's code prefix, where a language
server installs buffer-local `<leader>ca` (Code Action) and `<leader>cc` (Run
Codelens) maps on attach that override any global binding, which is why an
earlier `<leader>cc` chat key did nothing.

Quality-of-life extras: `coding.mini-surround` (`gsa`/`gsd`/`gsr`), `editor.inc-rename`
(live rename preview via `<leader>cr`), `editor.illuminate` (highlight other
references) and `ui.treesitter-context` (sticky function/block header).

The fuzzy finder is **telescope** with the ivy layout. `lua/config/options.lua`
sets `vim.g.lazyvim_picker = "telescope"`; it must live there rather than in
`init.lua`, because LazyVim's own `options.lua` (which sets `"auto"`) loads
first and the choice has to be in place before the extras are resolved. Since
LazyVim v16 the default is `snacks.picker`, and a telescope spec that is not
selected that way gets installed but never registered (so keymaps would quietly
use snacks). Remove that line, and the telescope spec in
`lua/plugins/editor.lua`, to go back to snacks.

Moving inside a picker (telescope defaults, nothing custom): typing filters,
`<C-n>`/`<C-p>` move the selection, `j`/`k` work in normal mode, `<Tab>`/`<S-Tab>`
multi-select.

The config is plain files managed by chezmoi (`init.lua`, `lua/config/*.lua`,
`lua/plugins/*.lua`); there is no upstream starter clone. `lua/config/lazy.lua`
clones lazy.nvim on first start, and the `run_once_after_20_nvim_plugins.sh` hook
runs a headless `Lazy! sync` so a fresh machine comes up with every plugin.

### Clipboard over ssh, mosh and tmux

Copying from a remote machine to the local clipboard uses **OSC 52**, which is
relayed by ssh and by mosh (mosh forwards `OSC 52;c;` writes to the local
terminal). Nothing needs X forwarding or `xclip` on the server.

OSC 52 is a **fallback**, not the default: it is installed only when there is
no usable system clipboard, meaning a remote session (`SSH_CONNECTION` or
`MOSH_IP`) or a local box without `wl-copy`/`xclip`/`xsel` and a display. On a
normal desktop nothing is overridden, so Neovim's own
`clipboard=unnamedplus` keeps using the real clipboard and `y`/`p` behave
normally. Overriding it locally was a bug: `p` then went through the OSC 52
provider, which cannot read (see below), so local copy/paste broke while the
remote path kept working.

| Action | How |
|---|---|
| tmux copy-mode -> local clipboard | `prefix [`, select, `y` (tmux emits OSC 52) |
| Neovim -> local clipboard | `y` (autocmd on `TextYankPost`) or `"+y` |
| local clipboard -> remote editor/shell | the terminal's paste, e.g. `Ctrl+Shift+V` in kitty |

Two tmux settings are required and are set in `dot_tmux.conf.common`:

- `set -g terminal-overrides ',*:Ms=\E]52;c;%p1%l%p2%s\007'` - tmux only emits
  OSC 52 when the outer terminal's terminfo has an `Ms` entry, and Ubuntu's
  `xterm-256color`/`xterm-kitty` do not, so without it copies are silently lost.
  The selection is hardcoded to `c`, and `%p1` is consumed with `%l` (length,
  no output), because **mosh only relays `ESC ] 52 ; c ; <base64> BEL`** while
  tmux's own copy-mode emits an empty selection (`ESC ] 52 ; ; ...`). A plain
  `%p2%s` without `%p1` is not an option either: ncurses' `tiparm_s()` returns
  NULL when a parameter is skipped and tmux then writes nothing.
- `set -s set-clipboard on` - with `external`, tmux drops OSC 52 writes coming
  from applications, so Neovim copies never leave the server.

One consequence of the hardcoded `c`: an application copying to the *primary*
selection (`"*` in Neovim) lands on the clipboard instead. mosh cannot carry `p`
at all, so this is the better trade. Over plain ssh both forms work unchanged.

`tmux-yank` is not used: it pipes the selection into `xsel`/`xclip`/`wl-copy`,
which fail on a headless remote (no `$DISPLAY`), and when none of those tools
exists it replaces `y` with an error binding. `y` and mouse-drag yank are bound
directly to tmux's OSC 52 path instead.

Two of these behave differently after `chezmoi apply` on a machine whose tmux has
been running for a while:

- **`set-clipboard`** is read on every copy, so `tmux source-file ~/.tmux.conf`
  (or `prefix r`) is enough.
- **`terminal-overrides`** is parsed once, when the client's tty is created
  (`tty_update_features()`), so a reload updates the option but *not* the
  already-attached client. Detach and reattach to get a fresh client
  (`tmux detach-client -s <session>`, then `tmux attach -t <session>`), or
  restart the server. Verified: same client still emitted `]52;;` after a
  reload; a reattached client emitted `]52;c;`.

A fresh login starts a new server and client, so `init.sh` needs nothing.

What does not work, by design:

- **Programmatic paste from the local clipboard** (`"+p` in Neovim, `xsel -o`
  on the server). tmux does not forward OSC 52 read queries in any mode, and
  this repo's `kitty.conf` grants only write permissions
  (`clipboard_control write-clipboard write-primary no-append`), so reads are
  denied at the terminal. Use the terminal's paste instead.
- **`clipboard=unnamedplus`** is not set remotely (LazyVim already leaves
  `clipboard` empty when `SSH_CONNECTION` is set), and the local fallback clears
  it too. It would route `p`/`P` through the clipboard provider, which either
  stalls for ten seconds waiting for a read reply or pastes characterwise and
  loses linewise semantics, and it would send every delete to the local
  clipboard. On a desktop with a real clipboard provider it is left as LazyVim
  set it.

## Post-install

- Log out and back in for fish shell to take effect
- Run `tide configure` to set up the fish prompt
- `codecompanion` uses the local litellm gateway at
  `http://127.0.0.1:4000` (model `OpenRouter/DeepSeek-V4.1-Flash`), so no
  provider API key is needed. The adapter is plain OpenAI-compatible, so any
  endpoint works: set `LLM_URL`, `LLM_API_KEY` and `LLM_MODEL` (for example in
  `~/.config/fish/secrets.fish`). Direct OpenRouter is
  `LLM_URL=https://openrouter.ai/api` with `LLM_MODEL=deepseek/deepseek-v4.1-flash-1017`
  and your own `sk-or-v1-...` key; keep `/v1` off `LLM_URL` in every case
- Start `nvim` once interactively: the headless plugin sync in the apply hook
  installs LazyVim and the plugins, but Mason's tool downloads (LSP servers,
  debug adapters) are background jobs that outlive that headless run. They
  finish on the first interactive start, where Mason shows progress

## Updating

### Taking a merged change on another machine

chezmoi is pull-based: a merge reaches a machine only when that machine pulls.
On every already-provisioned machine that is one command:

```bash
chezmoi update      # git pull --autostash --rebase in the checkout, then apply
```

It pulls `sourceDir` (the checkout `init.sh` configured) and applies, so hooks
re-run as after `init.sh`. `chezmoi apply` alone does not pull, and
`./update.sh` only refreshes tool versions; neither brings new commits in. To
review first: `chezmoi update --apply=false`, then `chezmoi diff`.

Two rules:

- **Keep the checkout read-only on every machine.** Local edits are autostashed,
  and if that conflicts the conflict markers land in the files written to `$HOME`.
- **Keep it on `master`.** `chezmoi update` pulls whatever branch is checked out.

**Changing what is installed, or which version** - edit
`.chezmoidata/software.yaml` and run `chezmoi apply`. It renders
`~/.config/mise/config.toml`, installs or removes tools, and re-links the
global symlinks. Versions are pins, not drift: nothing moves unless you change
a pin (or declare `"latest"` for a tool).

**Refreshing mise, plugins and helper tooling** - `./update.sh`:

```bash
./update.sh            # mise upgrade + lockfile drift check + plugin updates
./update.sh --system   # also apt upgrade / pacman -Syu
```

| Component | Update |
|-----------|--------|
| mise itself | `mise self-update` (run by `./update.sh`) |
| any mise tool (go, neovim, kubectl, k9s, trivy, node, …) | bump the pin in `software.yaml`, then `chezmoi apply` |
| LazyVim + nvim plugins | `nvim --headless "+Lazy! update" +qa` (also `./update.sh`) |
| tmux plugins | `~/.tmux/plugins/tpm/bin/update_plugins all`, then `prefix + I` |
| fish plugins | `fish -c 'fisher update'` (the apply hook does this automatically when `fish_plugins` changes) |
| system packages | `sudo apt-get update && sudo apt-get upgrade` / `sudo pacman -Syu` |
| Claude Code | self-updates in place |

### Lockfile

`~/.config/mise/mise.lock` is **committed** (repo path
`private_dot_config/mise/mise.lock`) and deployed by chezmoi. The mise hook
installs with `--locked`, so an artifact that is not in the lock fails instead
of being fetched and trusted.

- Regenerate after any pin change: `./lock.sh`, then commit. `./update.sh` only
  reports drift (`./lock.sh --check`); a version bump is an explicit, reviewable
  diff.
- mise itself is pinned (`mise_version` in `software.yaml`) because the lock's
  digests come from the aqua-registry snapshot bundled with a mise release.
  Regenerating with a different mise version changes the lock, so the hook
  installs the pinned version whenever the machine has another one.
- Bumping `mise_version` and the tools in one go: change both, run `./lock.sh`
  with the new mise installed, then commit the config and the lock together.
- CI regenerates the lock and diffs it: a version bump is expected to change it,
  a digest change for an unchanged version means an upstream artifact was
  republished.
- The lock records per-platform sha256 and URLs, plus `provenance` where the
  recipe declares cosign, SLSA or GitHub attestations.
- npm-backed tools (the agent CLIs) also get dependency sidecars under
  `private_dot_config/mise/.mise/locks/<tool>/<version>/` (`aube-lock.yaml` plus
  the `package.json` it resolved), which the lock references by relative path.
  They are committed and deployed with the lock: leave them out and
  `mise install --locked` dies with `dependency sidecar ...: No such file or
  directory` before installing anything, which is how a lock-only checkout
  failed in CI. `./lock.sh` writes and verifies them alongside `mise.lock`.

`~/.config/nvim/lazy-lock.json` is the equivalent for Neovim: written by
lazy.nvim on every sync/update, machine-local and likewise not managed by
chezmoi. Commit-worthy if you ever want identical plugin revisions across
machines; deleting it only means the next sync resolves plugins fresh.

### One owner per tool

A tool lives in `packages:` or in `mise.tools:`, never both; CI enforces that
for debian and arch. When a tool moves to mise, remove the hand-installed copy
so two versions cannot shadow each other:

```bash
type -p kubectl kind helm cilium uv oh-my-posh   # should be mise or /usr/local/bin
rm ~/.local/bin/kubectl ~/.local/bin/kind         # after checking each one
```

Hand-installed copies that are now pinned (`vale`) should also be removed so
they cannot shadow the mise copy. `gopls` is not pinned: Neovim's Mason installs
it, and a hand-built `gopls` in `$GOPATH/bin` only shadows the version the editor uses.

```bash
rm -f ~/.local/bin/vale ~/Dev/go/bin/gopls
```

Nothing warns about a leftover copy any more: if a tool runs a version you did
not expect, check with `type -p <tool>`.

### Go workspace layout

`GOPATH` is `~/Dev/go`, so the module cache and `go install` output live with the
code. That holds for anything that runs the linked binary: `go` is a real binary
in `/usr/local/bin`, so scripts, systemd units and GUI editors never see fish's
variables or mise's `[env]`, and the mise hook therefore runs
`go env -w GOPATH=$HOME/Dev/go`, writing `~/.config/go/env` (Go's own interface,
left unmanaged) where every invocation reads it. `GOBIN` is not written there, so
installed programs fall back to `$GOPATH/bin`, which is the directory fish puts
on `PATH`; the same hook creates it, because fish skips a PATH entry that does not
exist yet and Go only creates it on the first `go install`.

**Exception: a mise-activated shell.** Activation puts mise's shims *and* its own
`GOPATH`/`GOBIN` exports (`<mise install>/packages` and `<mise install>/bin`)
ahead of everything else, and the shim re-exports them for the process it starts,
so `go install` there lands in mise's install dir and the module cache in mise's
packages dir. Setting `GOPATH`/`GOBIN` in the shell cannot override that.

The linked binary is only half a fix: it ignores the shim, but it still inherits
the shell's environment, so `/usr/local/bin/go install ...` inside an activated
shell writes to mise's `GOBIN` as well. Clear both to keep the output in the
workspace:

```bash
env -u GOBIN GOPATH="$HOME/Dev/go" /usr/local/bin/go install ./...
```

Without that, accept mise's own directories.

### Migrating from the previous setup

**GOPATH moved to `~/Dev/go`.** A machine that still has `~/go` can rename it,
which is instant on the same filesystem and path-independent for the module
cache:

```bash
mkdir -p ~/Dev && [ -e ~/go ] && [ ! -e ~/Dev/go ] && mv ~/go ~/Dev/go
```

**If you already have a global mise config, merge it first.** This repo now
manages `~/.config/mise/config.toml`, and `chezmoi apply` replaces that file
when it exists and is unmanaged (no prompt, unlike files chezmoi wrote itself).
Check before applying:

```bash
ls -l ~/.config/mise/                     # does config.toml already exist?
mise ls                                   # what is installed
```

Any pin that only lives there (and is not in `.chezmoidata/software.yaml`) will
be dropped from the config by the apply. Add it to the `mise.tools:` map first,
then apply. Installed versions stay in `~/.local/share/mise` either way; it is
the pins, not the binaries, that would be lost.

Earlier versions of this repo installed Go into `/usr/local/go` and Neovim into
`/opt/nvim-linux-*`, and CLI tools were hand-installed into `~/.local/bin`.
mise owns those now, so remove the old copies after the first apply.

These lines work in both bash and fish. Avoid a bare `/opt/nvim-linux-*` glob in
fish: an unmatched wildcard is a hard error there and aborts the **whole**
command line, so the other removals would silently not run.

```bash
# old Go toolchain, and the PATH line the old hook appended to ~/.profile
sudo rm -rf /usr/local/go
grep -n '/usr/local/go/bin' ~/.profile      # delete that line if present

# old Neovim build (find -exec works in both shells)
sudo rm -rf /usr/local/bin/nvim
sudo find /opt -maxdepth 1 -name 'nvim-linux-*' -exec rm -rf {} +

# hand-installed CLIs now provided by mise
type -p kubectl kind helm cilium uv oh-my-posh nvim fzf
rm -f ~/.local/bin/{kubectl,kind,helm,cilium,uv,uvx,oh-my-posh,nvim}
```

Then confirm the leftovers are gone and mise is in charge:

```bash
ls -d /usr/local/go 2>/dev/null || echo "no system Go"
mise which go                    # real binary under ~/.local/share/mise/installs/
command -v go                    # shim in fish, /usr/local/bin/go in bash/systemd
```

`command -v go` must not print `/usr/local/go/bin/go`: that path means an old
toolchain is still earlier in `PATH` (typically from a stale `~/.profile` line).
Note that `readlink -f` on a mise shim resolves to the mise *binary*, not to Go;
use `mise which go` to see the actual toolchain.

To force **unchanged** hooks to re-run (blunt tool: also resets chezmoi's record
of which files were last written, so unmanaged local edits can be overwritten
without a prompt):

```bash
chezmoi state delete-bucket --bucket=scriptState   # run_once_* re-run
chezmoi state delete-bucket --bucket=entryState    # run_onchange_* re-run
chezmoi apply
```

Editing a hook's content re-runs that hook on the next apply, which is the
intended way to change what a hook does.

## Repository structure

```
dotfiles/
├── init.sh                          # Only entry point: chezmoi + apply
├── update.sh                        # Re-run hooks: toolchains + plugins
├── lock.sh                          # Regenerate/verify the committed mise.lock
├── .chezmoidata/
│   └── software.yaml                # Declarative: mise tools + distro packages
├── .gitleaks.toml                   # Secret-scan allowlist (CI: gitleaks)
├── .chezmoiscripts/                 # All run_* hooks (chezmoi executes them;
│   │                                # not written to $HOME); *.tmpl render from
│   │                                # .chezmoidata/software.yaml
│   ├── run_once_before_*.sh[.tmpl]  # distro packages
│   ├── run_after_15_warp_proxy.sh.tmpl # WARP proxy (every apply; data warp_proxy)
│   ├── run_after_60_litellm.sh.tmpl # model gateway venv + system unit (data litellm)
│   ├── run_after_05_mise.sh.tmpl    # mise install --locked + links + kubectl-*
│   ├── run_after_65_omnigent.sh.tmpl # omnigent uv tool (data omnigent)
│   ├── run_once_after_*.sh          # TPM, Fisher, nvim plugins, Claude, VPNs
│   └── run_onchange_*.sh            # login shell
├── dot_tmux.conf                    # ~/.tmux.conf
├── dot_tmux.conf.common             # ~/.tmux.conf.common
├── dot_vimrc                        # ~/.vimrc (Raspbian only, via .chezmoiignore)
├── private_dot_config/
│   ├── kitty/                       # ~/.config/kitty/
│   ├── mise/config.toml.tmpl        # ~/.config/mise/config.toml (rendered [tools])
│   ├── mise/mise.lock               # ~/.config/mise/mise.lock (committed; --locked)
│   ├── mise/dot_mise/locks/         # -> ~/.config/mise/.mise/locks (npm sidecars)
│   ├── nvim/                        # ~/.config/nvim/ (LazyVim: init.lua,
│   │   │                            # lua/config/, lua/plugins/ - all managed)
│   └── private_fish/                # ~/.config/fish/ (config.fish is a template)
├── private_dot_local/
│   └── share/dotfiles/              # ~/.local/share/dotfiles/ (system-unit
│                                    # assets installed into /etc by hooks)
├── private_dot_litellm/             # ~/.litellm/ (data litellm: config + up.sh)
├── private_dot_omnigent/            # ~/.omnigent (gated: data omnigent)
│   ├── private_config.yaml.tmpl     #   config.yaml (identity + origins from data)
│   └── executable_db_check.py       #   chat.db report / optimize / vacuum
├── private_dot_ssh/
│   └── executable_rc                # ~/.ssh/rc (SSH agent forwarding)
└── .chezmoiignore                   # Exclusions (templated: .vimrc on Raspbian,
                                     # gated services without their data key)
```

### Chezmoi naming conventions

| Prefix | Meaning |
|--------|---------|
| `dot_` | Maps to `.` (e.g. `dot_tmux.conf` -> `~/.tmux.conf`) |
| `private_` | Restricted file permissions (0600/0700) |
| `executable_` | File is made executable (0755) |
| `.tmpl` | Template, rendered at apply time |

## Manual usage

```bash
# Preview changes before applying
chezmoi diff

# Apply dotfiles
chezmoi apply

# Edit a managed file (opens source, applies on save)
chezmoi edit ~/.tmux.conf

# Render a template as chezmoi would (for testing)
chezmoi execute-template < private_dot_config/private_fish/config.fish.tmpl
```

## Security

Install integrity, in layers:

| Layer | What it does |
|---|---|
| Pinned versions | every tool is a fixed version in `software.yaml`; `latest` is opt-in per tool |
| Committed `mise.lock` | per-platform sha256 for every declared tool; the hook installs with `--locked`, so an artifact outside the lock fails instead of being trusted |
| Pinned digests | every artifact is pinned by sha256 per platform in the lock. The three `github:` plugins (`df-pv`, `foreach`, `edit-secret`) publish no signature, so their digests come from their `checksums.txt` via the lock, and a republished artifact shows up as a lock diff |
| Publisher verification | mise checks whatever the recipe declares: cosign (`cosign`, `pluto`, `trivy`, `yq`), GitHub attestations (`golangci-lint`, `uv`, `zizmor`), otherwise the release checksum file. The lock records the type it verified: `grep provenance mise.lock` |
| Explicit settings | `aqua.cosign`, `aqua.github_attestations`, `aqua.minisign`, `aqua.slsa` are set to `true` in the rendered config so a future mise default cannot silently weaken them |
| CI gates | `./lock.sh --check` drift gate, `gitleaks` secret scan, `zizmor` and `jactionlint` on the workflows, SHA-pinned `actions/checkout`, `permissions: contents: read` |

Verify by hand:

```bash
./lock.sh --check               # regenerate in a temp dir and diff; empty diff means the repo matches upstream
cosign verify-blob --help       # available for artifacts that publish signatures
mise x gitleaks@8.30.1 -- gitleaks detect --source . --no-git --redact
```

**Known limits, stated rather than hidden:**

- **Bootstrap installers run unpinned scripts.** The chezmoi installer fetch is
  the one exception to pinning: the *binary* is version-pinned (`-t
  "$CHEZMOI_VERSION"`), but the `get.chezmoi.io` script that downloads it is
  fetched over TLS and executed, and it publishes no signature. The mise
  installer is the same story.
  Both are fetched to a file with a non-empty check and retried, which catches
  truncation but not a compromised upstream. `jactionlint` reports this as
  `unverified-download`, and CI ignores it by message.
- **`protoc` and `fortio`** have no checksum in their aqua recipe; their lock
  digests come from mise's metadata service rather than the publisher.
- **`gopls` is not pinned.** mise has no aqua recipe for it and the `go:` backend
  builds from source (a module fetch that can fail behind a proxy), so the editor
  uses Mason's copy. Nothing shadows it once `$GOPATH/bin/gopls` is removed.
- **No signature gate on plugins.** `edit-secret`, `df-pv` and `foreach` are
  pinned by digest only, and mise has no per-platform `checksum` option, so
  those digests live in the lock rather than in `software.yaml`. A digest pin
  freezes the artifact you reviewed but cannot prove who built it.
- **`tmux` clipboard over mosh/ssh** lets a remote process write your local
  clipboard (OSC 52). That is required for the copy path; paste into the remote
  with the terminal's own paste, and treat clipboard content from a remote as
  untrusted.

On each machine, remove hand-installed copies so nothing shadows a pinned tool:

```bash
rm -f ~/.local/bin/{nvim,helm,k3d,kind,kubectl,oh-my-posh,uv,uvx,vale}
rm -f ~/Dev/go/bin/gopls /usr/local/bin/protoc
```

### Encrypted secrets (age, post-quantum)

chezmoi's pin (`CHEZMOI_VERSION` in `init.sh`) is the first release whose age
encryption uses **post-quantum hybrid keys (ML-KEM-768 + X25519) by default**:
`chezmoi age-keygen` emits an `AGE-SECRET-KEY-PQ-1...` identity and an
`age1pq1...` recipient, and `chezmoi add --encrypt` produces
`encrypted_<name>.age` in the source dir. Older builds (2.70.x) can read those
files but refuse the recipient, so they cannot create them.

Nothing in the repo is encrypted today. The shape if secrets are ever added:

```toml
# ~/.config/chezmoi/chezmoi.toml
encryption = "age"
[age]
    identity = "~/.config/chezmoi/age/keys.txt"   # 0600, never in the source dir
    recipient = "age1pq1..."                      # or a recipient file, one per machine
```

A missing identity aborts `apply` with exit 1, so gate the target instead of
crashing. `.chezmoiignore` is a template, and its patterns match **target**
paths, not the `encrypted_` source name:

```
{{ if not (stat "/home/USER/.config/chezmoi/age/keys.txt") }}secret.env
{{ end }}
```

There is no `warn` template function, so emit the warning from a `run_after_*.sh`
hook. `chezmoi apply -x encrypted` also works but skips every encrypted entry
silently.

### Bitwarden SM machine token keeper (`bws-key.service`)

The keeper and the services that depend on it install **system** units, so the
hook needs sudo (membership of the `sudo` group or a NOPASSWD rule). Without it
the hook prints one actionable line and the rest of the apply still lands.

The CLI has no region detection: it talks to the US hosts by default, and
`BWS_SERVER_URL` points **both** api and identity at one host, which cannot
express the EU cloud (`identity.bitwarden.eu` vs `api.bitwarden.eu`). chezmoi
therefore manages `~/.config/bws/config` (only on machines with `bws = true`):

```toml
[data]
bws_server_api = "https://api.bitwarden.eu"          # EU cloud
bws_server_identity = "https://identity.bitwarden.eu"
```

Unset means the US defaults. Do not run `bws config …` by hand on a managed
machine: the next apply overwrites it.

`bws` also keeps per-token profiles: with a token in the environment it looks
up a profile named after the token's access-token id, and only falls back to
`default` when that profile is absent. Because this file is managed, only
`default` ever exists. A manual `bws config …` that adds a token-named profile
is reverted by the next apply.

Service secrets (provider API keys for the local gateway and credential proxy)
never live in a file at rest. The machine holds the Bitwarden SM **machine
access token** only in tmpfs, entered by a human once per boot. Designed for
headless remote VMs over SSH, but nothing prevents it on a desktop:

- `bws-key.service` (system unit; shipped as an asset in
  `~/.local/share/dotfiles/` and installed root-owned into
  `/etc/systemd/system/` by its hook when chezmoi data `bws = true`)
  starts into `activating` and raises a system password request. Answer it
  over SSH (the primary path):

  ```bash
  sudo systemd-tty-ask-password-agent --query
  # Bitwarden SM machine access token: <paste token>
  ```

  New SSH sessions also see a broadcast notice while the request is pending.
  On a machine with a physical console the same request is answered there
  instead; nothing differs.
- Once armed, the token sits at `/run/bws-key/access-token` (0600, root,
  tmpfs) and is gone at the next reboot. `bws` has no token-file option, so
  consumers pass it through the environment, e.g.
  `BWS_ACCESS_TOKEN="$(cat /run/bws-key/access-token)" bws secret get <uuid>`
  (`bws --access-token` takes the value itself, not a path).
- Services that need secrets declare `Requires=bws-key.service` +
  `After=bws-key.service`. Their start jobs **queue** while the keeper waits
  (`TimeoutStartSec=0` is deliberate), so an unattended reboot neither hangs
  nor starts anything secret-dependent: queued services start by themselves
  the moment the key is entered, from whichever session armed it.
- Restarts of an already-armed keeper skip the prompt (the arm script is
  idempotent and the runtime directory survives restarts within one boot),
  while an explicit `systemctl stop` removes the runtime directory: stopping
  the keeper therefore disarms the machine and dependents wait for a fresh
  key entry.

Enable on a machine (remote VM or localhost, same steps):

```toml
[data]
bws = true
```

then apply and arm via the SSH command above.

To disable on a machine, remove the `bws` key and apply, then clean up the
installed copies: they live outside `$HOME`, so chezmoi cannot remove them,
and an already-armed keeper keeps running until it is stopped (removing the
data key only stops chezmoi managing the assets):

```bash
sudo systemctl disable --now bws-key.service
sudo rm -f /etc/systemd/system/bws-key.service /usr/local/sbin/bws-key-arm
sudo systemctl daemon-reload
sudo rm -rf /run/bws-key
```

After that the token is gone and every dependent is gated off again. A reboot
alone also clears the tmpfs token, but the installed unit would still start
and prompt at the next boot, so run the commands above if you meant to
disarm the machine.

Trust model, stated plainly: no TPM on these VMs, so this defends against
plaintext-at-rest and against unattended secret use, not against root (root
can always read tmpfs). Same trust level as the sudo model; strictly less
exposure than a 0600 file on disk.

## Troubleshooting

**`mise install` fails with `404` on `https://dl.google.com/go/...`, or uv's
attestation check fails with `TUF repository load failed`.** Both point at the
same cause: on networks whose IPv6 route to Google's CDN is broken, IPv4 works
and every IPv6 request 404s. Prefer IPv4 in `/etc/gai.conf`:

```bash
echo 'precedence ::ffff:0:0/96 100' | sudo tee -a /etc/gai.conf
```

Check before adding it: Ubuntu ships that exact line **commented out**, so a
`grep -q` guard matches the comment and silently does nothing. Anchor on
`^precedence`. Delete the line again if the IPv6 route gets fixed. The CI
container tests apply the same line, for the same reason (containers have their
own `/etc`).

**`command not found` for a mise tool in a non-interactive shell.** Only fish
activates mise (via `config.fish`); plain `bash`/`sh` scripts need
`mise exec -- <cmd>`, or the tool belongs in `global_tools` so `hybrid` mode
symlinks it into `/usr/local/bin`.

**`rust-analyzer` reports `mise ERROR shim fallback recursion detected`.**
Only a leftover mise `rust` entry causes this. mise's rust backend exports
`RUSTUP_TOOLCHAIN` and ships its own `rust-analyzer` shim, while rustup also
writes a `rust-analyzer` proxy into `~/.cargo/bin`; when the toolchain lacks the
component, the proxy reports "unavailable for the active toolchain", falls back
to `PATH`, finds mise's shim, and recurses. This repo installs no Rust through
mise, so check for a stale entry:

```bash
mise ls rust                          # anything here is from an old config
mise uninstall rust
```

Rust comes from rustup instead (see "Rust is not a mise tool" above): the
toolchain that a repository requests through `rust-toolchain.toml` supplies its
own components, and the floating `stable` default installed by
`run_once_after_35_rustup.sh` carries `rust-analyzer` and `rust-src`. Add a
component to a pinned toolchain with `rustup component add rust-analyzer`, never
by declaring a mise `rust` tool.

**`mise WARN [sloth] aqua version filter error: Invalid operand for operator !`**
(repeated once per release tag). The aqua registry entry for `slok/sloth` declares
`version_filter: not Version startsWith "sloth-helm-chart-"`; mise 2026.11.2's
filter evaluator cannot parse that expression and logs a warning for every tag
while still resolving the pinned version correctly. Fixed in mise 2026.11.3, so
`mise self-update` (which `./update.sh` runs) removes the noise. Alternatively,
install sloth through `ubi:slok/sloth`, which has no version filter.

## CI

GitHub Actions runs on every push/PR (plus a weekly scheduled run to catch
upstream breakage: new tool versions, URL rot):

- **lint** — shellcheck on plain scripts and on rendered hook templates; renders
  `~/.config/mise/config.toml` and validates it as TOML; asserts that no tool is
  declared in both a distro package list and `mise.tools`; renders the fish
  config for both the Ubuntu and Raspbian branches and parse-checks it with
  `fish -n`; verifies `.chezmoiignore` deploys `.vimrc` only on Raspbian and
  keeps `init.sh`/`update.sh` out of `$HOME`
- **ubuntu-2404 / ubuntu-2604 / archlinux** — full end-to-end: the exact
  `init.sh` a fresh machine would run, inside the official `ubuntu:24.04`,
  `ubuntu:26.04` (next LTS: catches distro drift early; planned to replace the
  24.04 job) / `archlinux:base-devel` containers as an unprivileged user with
  sudo, then assertions on the installed state: every mise tool at its pinned
  version, `/usr/local/bin/go` is a real
  symlink (no shim), Neovim/kubectl/kind/helm resolve through shims in a login
  shell, distro packages present, the LazyVim config loads with no startup
  errors, the fish config parses and starts. Both Ubuntu jobs also re-run
  `init.sh` (bootstrap must be idempotent) and run a full `update.sh` pass.
  Shared assertions live in `.github/test/common.sh`; the distro scripts keep
  only bootstrap and the mise-vs-distro negative checks.

The Claude Code installer is skipped in CI (`DOTFILES_CI=1`): claude.ai serves
HTTP 403 to datacenter IPs, so that install can only be verified on a real
machine.

To run the same tests locally:

```bash
docker run --rm --network host -e DOTFILES_CI=1 -v "$PWD":/repo -w /repo \
  ubuntu:24.04 bash /repo/.github/test/ubuntu.sh
docker run --rm --network host -e DOTFILES_CI=1 -v "$PWD":/repo -w /repo \
  ubuntu:26.04 bash /repo/.github/test/ubuntu.sh
docker run --rm --network host -e DOTFILES_CI=1 -v "$PWD":/repo -w /repo \
  archlinux:base-devel bash /repo/.github/test/arch.sh
```
