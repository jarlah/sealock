# Sealock

[![smoketest](https://github.com/jarlah/sealock/actions/workflows/smoketest.yml/badge.svg?branch=main)](https://github.com/jarlah/sealock/actions/workflows/smoketest.yml)

A network-locked container sandbox for autonomous coding agents. Run [Claude Code](https://github.com/anthropics/claude-code), [OpenAI Codex CLI](https://github.com/openai/codex), [Gemini CLI](https://github.com/google-gemini/gemini-cli), [Google Antigravity CLI](https://antigravity.google/product/antigravity-cli/), [OpenCode](https://opencode.ai), or [Aider](https://github.com/Aider-AI/aider) in a disposable, egress-restricted container with a language toolchain of your choice.

Works with standard Docker Engine, rootless Docker, Docker Desktop, and rootless Podman (including when `docker` is aliased to Podman).

## Why

- **Filesystem isolation** — only the target directory is mounted at `/app` (optionally read-only with `-r`), and the workspace is scanned for common secret files (`.env`, private keys, `*.tfvars`, `kubeconfig`, etc.) before mounting. Sealock refuses to mount `/`, your home directory or a parent of it, and reports on exit if the session changed any git hook or git config in the workspace (see [Workspace Guards](#workspace-guards)).
- **Outbound network allowlisting by default** — the agent container runs on an isolated `--internal` network with no direct internet route, no external DNS, and (on Docker Engine 28+ and rootless Podman) no route to services on the host. All outbound traffic goes through a hardened sidecar allowlisting HTTP/HTTPS proxy permitting only the agent's API endpoints plus any hosts or presets you explicitly allow (`--allow maven`, `--allow hexpm`, `--allow repo.example.com`, etc.).
- **Safe credential handling** — host login files are **never copied automatically**. By default (`--auth env`), only explicit API key environment variables are forwarded (passed by name so secrets never appear in `ps`). Host login reuse requires explicit opt-in (`--auth host`), copying only strictly allowlisted auth files into `0700`/`0600` throwaway copies deleted on exit.
- **Hardened containers** — non-root user mapped to your host UID/GID, `--init`, `--cap-drop=ALL`, and `--security-opt=no-new-privileges:true`.
- **Per-session toolchains** — layer one or more toolchains (Elixir, Java/Maven, Node 20, Rust) onto any agent (e.g. `-t java,node` or `-t elixir -t rust`) without polluting the host.
- **Multi-agent workspaces with [Herdr](https://herdr.dev)** — `herdr` is preinstalled in every image; pass `--herdr` to manage multiple parallel agent panes, git worktrees, and shell tabs inside a single locked-down session.

## Requirements

- Docker (Docker Engine, rootless Docker, Docker Desktop) or rootless Podman (via a `docker` compatibility alias or `RUNTIME=podman`). Docker Engine 28 or newer is recommended: older engines cannot keep host services out of the sandbox network (see [Outbound Access Control](#outbound-access-control)).
- Bash

## Install

Install locally with a single command (places files in `~/.local/share/sealock` and symlinks `~/.local/bin/sealock`):

```sh
curl -fsSL https://raw.githubusercontent.com/jarlah/sealock/main/install.sh | sh
```

Re-run the same command anytime to upgrade. Customize paths or pin a git tag/commit with `SEALOCK_REF`, `SEALOCK_HOME`, or `SEALOCK_BIN_DIR`.

Or clone manually and symlink `sealock` onto your `PATH`:

```sh
git clone https://github.com/jarlah/sealock.git
cd sealock
ln -s "$PWD/sealock" ~/.local/bin/sealock
```

## Usage

```sh
sealock [options]
```

### Core options

| Flag | Description | Default |
| --- | --- | --- |
| `-a`, `--agent <name>` | Agent to run (see [Agents](#agents)) | `claude` |
| `-d`, `--dir <path>` | Working directory mounted at `/app` | current directory |
| `-r`, `--readonly` | Mount the working directory read-only | off |
| `--allow-unsafe-dir` | Mount the directory even if it is `/`, your home directory (or a parent of it), or contains Sealock itself (see [Workspace Guards](#workspace-guards)) | off |
| `-t`, `--toolchain <name>` | Language toolchain(s), repeatable and comma-separated (e.g. `-t java,node`; see [Toolchains](#toolchains)) | `base` |
| `-c`, `--command <cmd>` | Run a shell command non-interactively (overrides agent CMD) | — |
| `-p`, `--prompt <text>` | Send a single prompt to the agent non-interactively, then exit | — |
| `--herdr` | Launch an interactive [Herdr](https://herdr.dev) workspace and auto-start the selected agent in pane 1 | off |
| `--no-herdr` | Disable Herdr even if `SEALOCK_HERDR` is set | off |
| `--no-build` | Skip building images (use already-built local images) | off |
| `-v`, `--verbose` | Show image build and startup output instead of the [startup animation](#startup-animation) | off |
| `-h`, `--help` | Show help and exit | — |

`-c` and `-p` are mutually exclusive, cannot be combined with `--herdr`, and drop the TTY so the script works in CI or scripts. (When `SEALOCK_HERDR=1` is set in your environment, `-c` and `-p` automatically bypass Herdr.)

### Outbound network limits

| Flag | Description | Default |
| --- | --- | --- |
| `-n`, `--net <mode>` | Outbound policy: `restricted`, `none` (offline), or `unrestricted` | `restricted` |
| `-o`, `--allow <item[,..]>` | Allow an outbound host, wildcard (`*.example.com`), `.domain`, `host:port`, IP, or preset name (repeatable and comma-separated) | agent API hosts only |
| `--allow-file <path>` | Load additional hosts/presets from a file (one per line, `#` comments allowed; repeatable) | — |
| `--allow-private` | Permit allowed hostnames to resolve to RFC1918/ULA private IPs (e.g. internal corporate Nexus/Artifactory mirrors) | off |
| `--no-agent-hosts` | Do not automatically allow the selected agent's default API hosts | off |
| `--log-egress` | Print the full allow/deny proxy log on exit | off |
| `--list-presets` | Print all built-in presets and their expanded hostnames, then exit | — |

### Credentials

| Flag | Description | Default |
| --- | --- | --- |
| `--auth <mode>` | Credential mode: `env`, `none`, or `host` (see [Credential security](#credential-security)) | `env` (agent / `-p`), `none` (`-c`) |

### Environment variables

| Env | Description | Default |
| --- | --- | --- |
| `RUNTIME` | Container runtime binary (`docker` or `podman`) | `docker` |
| `SEALOCK_NET` | Default `--net` mode (falls back to legacy `AGENT_NET`) | `restricted` |
| `SEALOCK_ALLOW` | Comma-separated extra hosts/presets combined with `--allow` (falls back to legacy `AGENT_ALLOW`) | — |
| `SEALOCK_AUTH` | Default `--auth` mode (falls back to legacy `AGENT_AUTH`) | `env` (or `none` for `-c`) |
| `SEALOCK_HERDR` | Set to `1`/`true` to launch Herdr by default for interactive sessions | `0` |
| `SEALOCK_VERBOSE` | Set to `1`/`true` to always show build and startup output (same as `--verbose`) | `0` |
| `NO_COLOR` | Set to any value to draw the startup animation without colors | — |

### Startup animation

While Sealock builds images and starts the egress proxy, the container runtime's output is captured and an ASCII sea lock is drawn instead: its gates swing shut as each startup stage finishes, then the animation is erased and a single summary line (agent, toolchains, network policy, auth mode, directory) is left behind.

```text
  ===============o============================
   ~ ~  ~   ~~   \  .   .   .   .   .   .   .
   ~   ~~  ~  ~ ~ \   .   .   .   .   .   .
  ~~  ~  ~ ~  ~    \    .   .   .   .   .   .
    ~ ~  ~   ~~  ~  > .   .   .   .   .   .
    ~   ~~  ~  ~ ~ /    .   .   .   .   .   .
   ~~  ~  ~ ~  ~  /   .   .   .   .   .   .
  ~  ~ ~  ~   ~~ /  .   .   .   .   .   .   .
  ===============o============================
     open sea               [ chamber sealed ]
```

- If a build or the proxy fails to start, the animation is removed and the captured output of the failing stage is printed, so errors are never hidden.
- Interactive sessions let the gates finish closing (this adds at most about a second, and only when every image is already cached); `-c` and `-p` runs never wait for the animation.
- Without a terminal on stderr (pipes, CI) or with `TERM=dumb`, no animation is drawn: Sealock prints one short line per stage and still hides the runtime's build output.
- Pass `-v`/`--verbose` or set `SEALOCK_VERBOSE=1` to see the full build and startup output instead.

## Outbound Access Control

In the default `restricted` mode:

1. A per-session `--internal` bridge network is created and attached to the agent container. Because `--internal` networks have no external route and no external DNS, raw sockets, `curl --noproxy '*'`, and direct DNS lookups cannot escape the container. The agent's upstream DNS is pointed at the proxy (which serves no DNS), so lookups cannot be tunnelled out through the runtime's resolver either.
   - **Host services** — on Docker the bridge of an `--internal` network normally still has an address on the host, which would let the sandbox reach anything on the host that listens on `0.0.0.0`. Sealock creates the network in Docker's `isolated` gateway mode (Docker Engine 28+) so the host has no address there. On older Docker engines Sealock prints a warning at startup instead; upgrade Docker or use `--net none` if host services must stay out of reach. Rootless Podman keeps the bridge in its own network namespace.
2. A hardened sidecar proxy (`sealock-egress-proxy`, read-only rootfs, non-root, `--cap-drop=ALL`, 128 MB memory cap) runs on both the internal network and a per-session external bridge network.
3. The agent container receives `HTTP_PROXY` / `HTTPS_PROXY` (plus `NODE_USE_ENV_PROXY=1`, `GRADLE_OPTS`, `MAVEN_OPTS`, and a portable `MAVEN_ARGS=-gs /tmp/egress-maven-settings.xml` so `mvn` and `./mvnw` work out of the box regardless of Maven's install location).
4. The proxy enforces:
   - **Exact, wildcard, and port rules** — rules without `:port` allow only TCP `80` and `443`; explicit `host:port` rules allow only that port. `*.example.com` matches subdomains only; `.example.com` matches both apex and subdomains.
   - **SSRF & DNS-rebinding defense** — resolves DNS first, validates every returned IP (judging IPv4-mapped, IPv4-compatible, NAT64 and 6to4 IPv6 addresses such as `::ffff:169.254.169.254` or `64:ff9b::a9fe:a9fe` by the IPv4 address they embed; the local-use NAT64 prefix `64:ff9b:1::/48` is always blocked, since its operator-chosen layout hides where the IPv4 address sits), blocks loopback/link-local/cloud metadata IPs unconditionally (unless literally allowlisted by IP; this includes metadata endpoints inside private or public ranges such as `100.100.100.200`, `168.63.129.16` and `fd00:ec2::254`), blocks private RFC1918/CGNAT/ULA and other non-global IPs unless `--allow-private` is passed, and connects directly to the verified IP.
   - **Corporate upstream proxy support** — if the host sets `HTTP_PROXY` or `HTTPS_PROXY`, the egress proxy chains allowed requests through it.
   - **Actionable feedback** — if any outbound request is blocked during a session, a concise summary of blocked hosts is printed on exit so you know exactly what to add with `--allow`.

### Built-in presets

Presets live in [egress/presets.conf](egress/presets.conf). Run `./sealock --list-presets` to inspect them:

| Preset | Expanded hosts |
| --- | --- |
| `maven` | `repo1.maven.org`, `repo.maven.apache.org` |
| `gradle` | `@maven` + `services.gradle.org`, `downloads.gradle.org`, `downloads.gradle-dn.com`, `plugins.gradle.org`, `plugins-artifacts.gradle.org` |
| `hexpm` (`hex`) | `hex.pm`, `repo.hex.pm`, `builds.hex.pm`, `hexdocs.pm` |
| `npm` | `registry.npmjs.org`, `registry.yarnpkg.com` |
| `cargo` (`crates`) | `crates.io`, `index.crates.io`, `static.crates.io` |
| `rustup` | `sh.rustup.rs`, `static.rust-lang.org` |
| `pypi` | `pypi.org`, `files.pythonhosted.org` |
| `go` (`golang`) | `proxy.golang.org`, `sum.golang.org`, `index.golang.org` |
| `github` | `github.com`, `api.github.com`, `raw.githubusercontent.com`, `objects.githubusercontent.com`, `codeload.github.com`, `release-assets.githubusercontent.com` |
| `nuget` | `api.nuget.org`, `globalcdn.nuget.org` |
| `rubygems` | `rubygems.org`, `index.rubygems.org` |
| `apt` | `deb.debian.org`, `security.debian.org` |

## Workspace Guards

The mounted directory is the one part of the host the agent can write to, so it is also the way back out of the sandbox: whatever the agent leaves there and the host later executes runs with your full account.

- **Unsafe mount targets are refused.** Sealock mounts the current directory by default. If that (or `-d`) is `/`, your home directory, or a parent of it, the agent would get your SSH keys, shell startup files and every other project, so Sealock exits with an error. Pass `--allow-unsafe-dir` if you really mean it.
- **Mounting Sealock itself asks first.** If the directory contains the Sealock installation (for example when working on a Sealock checkout), a writable mount lets the agent rewrite the sandbox scripts that your next `sealock` run executes on the host. Sealock asks for confirmation, and aborts when there is no TTY. `-r` or `--allow-unsafe-dir` skips the question.
- **Git hooks and config are watched.** Git runs hooks, `core.hooksPath`, `core.fsmonitor`, filters and similar settings on the host, and none of them show up in `git diff`. Before a writable session Sealock fingerprints every `.git/config`, `.git/hooks/*`, `.git/info/attributes` and gitdir/commondir pointer in the workspace (including nested repositories at any depth, vendored ones under `deps/` or `node_modules/`, submodules and worktrees; hooks are fingerprinted with their executable bit). It also watches every file in a `core.hooksPath` directory inside the workspace (set in the repository's config or in your global/system git config, e.g. `.githooks/`), the contents of a `hooks/` directory that is a symlink into the workspace, and the file a symlinked hook points to when that file is in the workspace. On exit it lists everything that was added, modified or removed:

  ```
  Warning: git configuration or hooks changed during this session in /home/me/project:
    modified  .git/config
    added     .git/hooks/pre-commit
  Git runs these on the host (outside the sandbox) the next time it is used there. Review them before running git in this directory.
  ```

  This is detection, not prevention: ordinary commands such as `git push -u` or `git remote add` also edit `.git/config` and will be listed. Use `-r` when the agent does not need to write at all.

What the guards do not cover: everything else in the workspace that you run yourself later (build scripts, `Makefile`s, `package.json` scripts, `mix.exs`, `.envrc`, editor tasks, and scripts that a hook calls rather than is, such as the `.husky/pre-commit` that Husky's `.husky/_/pre-commit` runs or an `npm test` inside a hook). Those are ordinary changes that show up in `git diff`; review the agent's work before running it on the host. Likewise, any host you allow is a place data can be sent to (`--allow github` permits pushing to any repository the agent can authenticate against).

## Credential Security

Automatically copying long-lived host OAuth tokens or entire config directories (such as `~/.gemini/`, which can contain unrelated tool data and conversation histories) into an autonomous `--yolo` container exposes them to prompt injection or malicious build scripts.

Three explicit modes are provided via `--auth`:

- **`env` (default for interactive and `-p` modes)** — forwards only explicit API key environment variables by name (`-e VAR`, never `-e VAR=VALUE` so values never appear in `ps`). No host files are copied. If no env key is set, the container starts cleanly as a throwaway session where you can log in interactively.
- **`none` (default for `-c` shell command mode)** — forwards nothing; completely throwaway.
- **`host` (explicit opt-in)** — forwards env vars **and** copies strictly allowlisted auth/config files into `0700`/`0600` temporary copies that are deleted on exit (even on `SIGINT`/`SIGTERM`). Session histories, logs, databases, and sibling tool directories (like `~/.gemini/antigravity-cli/brain/`) are never copied. When `--herdr` is enabled, `~/.config/herdr/config.toml` is also copied with container-safe overrides (never `machines.toml`, sockets, or session state).

## Multi-agent Sessions with Herdr

Every agent image (and therefore every toolchain image) includes [Herdr](https://herdr.dev), a terminal workspace manager built for AI coding agents with live `working` / `idle` / `blocked` / `done` status tracking.

Start an interactive Herdr workspace with `--herdr` (or export `SEALOCK_HERDR=1` to enable it by default for interactive sessions):

```sh
./sealock -a claude -t java --herdr --allow maven
```

What happens inside the container:

1. Herdr starts in `/app` and automatically launches the selected agent (with its autonomous flags) in the first pane (`w1:p1`).
2. Split panes (`Ctrl+B v` / `Ctrl+B -`), open new tabs (`Ctrl+B c`), or create git worktrees (`Ctrl+B Shift+G`) to run additional agents or build/test shells side by side inside the same sandbox and egress allowlist.
3. Run `sealock-agent` in any new pane to spawn another autonomous instance of the session's agent (extra flags are forwarded, e.g. `sealock-agent --model ...`).
4. Container-friendly defaults are preconfigured (`onboarding = false`, `default_shell = "/bin/bash"`, sound off, and `herdr.dev` background version/manifest checks disabled so `--net restricted` stays quiet). With `--auth host`, your `~/.config/herdr/config.toml` theme and keybindings are reused in a throwaway copy with those container-safe overrides applied.

## Agents

| Agent | CLI | Autonomous CMD | `--auth env` vars | `--auth host` minimal files |
| --- | --- | --- | --- | --- |
| `claude` | `@anthropic-ai/claude-code` | `claude --dangerously-skip-permissions` | `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN` | `~/.claude/{.credentials.json,settings.json,plugins/}`, `~/.claude.json` |
| `codex` | `@openai/codex` | `codex --dangerously-bypass-approvals-and-sandbox` | `OPENAI_API_KEY` | `~/.codex/{auth.json,config.toml}` |
| `gemini` | `@google/gemini-cli` | `gemini --yolo` | `GEMINI_API_KEY`, `GOOGLE_API_KEY`, `GOOGLE_CLOUD_*` | `~/.gemini/{oauth_creds.json,google_accounts.json,settings.json,mcp-oauth-tokens.json}` |
| `antigravity` | `agy` (official installer) | `agy --dangerously-skip-permissions` | `GEMINI_API_KEY` (auto-sets `modelProvider=gemini`), `AGY_ADC_AUTH`, `GOOGLE_CLOUD_*` | `~/.gemini/antigravity-cli/settings.json`, GCP ADC JSON (`:ro`). *(OS keyring tokens are not copied; use interactive `agy` login, `GEMINI_API_KEY`, or ADC.)* |
| `opencode` | `opencode-ai` | `opencode --auto` (`OPENCODE_PERMISSION='{"*":"allow"}'`) | `OPENCODE_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, `DEEPSEEK_API_KEY`, `GROQ_API_KEY`, `MISTRAL_API_KEY` | `~/.config/opencode/{opencode.json,tui.json}`, `~/.local/share/opencode/auth.json` |
| `aider` | `aider-chat` (pip) | `aider --yes-always` | `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `GEMINI_API_KEY`, `GROQ_API_KEY`, `MISTRAL_API_KEY`, `COHERE_API_KEY` | `~/.aider.conf.yml` (`:ro`) |

For multi-provider agents (`aider` and `opencode`), when specific provider API keys are forwarded in `--auth env` mode, the default outbound allowlist is automatically narrowed to only those active providers.

## Examples

```sh
# Claude Code in the current directory (restricted to Anthropic API only, env auth)
./sealock

# Java project with Maven Central access allowed
./sealock -a claude -t java --allow maven

# Full-stack Java + Node 20 project (stack multiple toolchains with commas or repeated -t)
./sealock -a claude -t java,node --allow maven,npm

# Manage multiple Claude panes, worktrees, and shells in one session via Herdr
./sealock -a claude -t java --herdr --allow maven

# Elixir project with Hex.pm + GitHub access allowed
./sealock -a antigravity -t elixir --allow hexpm,github

# Allow a custom internal corporate Nexus mirror (resolving to a private RFC1918 IP)
./sealock -a claude -t java --allow nexus.corp.internal:8443 --allow-private

# Load allowed hosts from a project file and inspect full proxy logs on exit
./sealock -a codex -t rust --allow-file .sealock-allowlist --log-egress

# Explicitly opt in to reusing host login files (minimal allowlisted files only)
./sealock -a claude --auth host

# OpenCode read-only with a one-shot prompt
./sealock -a opencode -r -p 'summarize README.md'

# Fully offline command execution (zero network)
./sealock -a antigravity -t rust --net none -c 'cargo --version'

# Disable outbound limits (unrestricted network)
./sealock -a gemini --net unrestricted

# Use Podman explicitly
RUNTIME=podman ./sealock -t rust --allow cargo
```

## Toolchains

Each toolchain is a Dockerfile in `dockerfiles/toolchains/` built on top of the previous layer via `--build-arg BASE_IMAGE=...`. Pass `-t` multiple times or comma-separated (e.g. `-t java,node` or `-t elixir -t rust`) to stack multiple toolchains onto one agent. Names are sorted and deduplicated canonically so `-t node,java` and `-t java,node` reuse the same cached image (`sealock-<agent>-java-node`).

| Toolchain | Adds |
| --- | --- |
| `base` | just the agent base (no extra toolchain) |
| `elixir` | Erlang/OTP 28, Elixir 1.19, hex, rebar3 (writable `MIX_HOME` / `HEX_HOME` for any UID) |
| `rust` | Rust (stable, minimal) + common native build deps (OpenSSL, ALSA, udev, Wayland, X11) |
| `java` | Eclipse Temurin JDK 24 + Maven 3.9.11 |
| `node` | Node 20 (prepended to `PATH`, overrides the base Node 22) |

### Adding a toolchain

Drop `<name>.Dockerfile` into `dockerfiles/toolchains/` starting with:

```dockerfile
ARG BASE_IMAGE
FROM ${BASE_IMAGE}
```

Keep the uid-1000 `node` user at `/home/node` intact so bind mounts stay host-owned. It appears in `-h` automatically.

### Adding an agent

1. Add `dockerfiles/agents/<name>.Dockerfile` creating a uid-1000 `node` user at `/home/node`, copying Herdr from `ARG HERDR_IMAGE=sealock-herdr` (`FROM ${HERDR_IMAGE} AS herdr-src`), installing the CLI, and setting `CMD` to the agent's autonomous entrypoint.
2. Add `agents/<name>.sh` setting `AGENT_CONTAINER_HOME`, `AGENT_CMD=(...)`, and `AGENT_DEFAULT_HOSTS=(...)`, defining `agent_prepare_mounts` (honoring `AGENT_AUTH_MODE`: `none` / `env` / `host` and appending to `AGENT_DOCKER_ARGS`), `agent_cleanup`, and optionally `agent_prompt_argv "$1"`.

## Testing

```sh
# CLI, presets, sensitive-file scanner, workspace guards, and plugin auth-isolation unit tests
./tests/test_cli.sh

# Egress proxy unit and live HTTP/CONNECT/SSRF/upstream integration tests
node --test tests/test_egress_proxy.mjs
```

## Layout

```
sealock                           # main CLI entrypoint
install.sh                        # one-line local curl | sh installer
check_sensitive.sh                # pre-mount workspace secret scanner
workspace_guard.sh                # unsafe mount target checks & git hook/config tamper report
egress/
  egress.sh                       # preset expansion, sidecar proxy & internal network lifecycle
  presets.conf                    # built-in named outbound host presets
  proxy.mjs                       # zero-dependency allowlisting HTTP/HTTPS CONNECT proxy
herdr/
  herdr.sh                        # Herdr image build, host config patching & cleanup
  config.toml                     # container-friendly default Herdr configuration
  launch.sh                       # container launcher (boots Herdr and auto-starts agent in pane 1)
  agent-helper.sh                 # `sealock-agent` helper for spawning extra autonomous agent panes
agents/
  aider.sh                        # agent plugins (auth modes, default hosts, prompt argv)
  antigravity.sh
  claude.sh
  codex.sh
  gemini.sh
  opencode.sh
dockerfiles/
  herdr.Dockerfile                # shared Herdr binary + launcher scratch stage
  proxy.Dockerfile                # hardened sidecar egress proxy image
  agents/
    aider.Dockerfile
    antigravity.Dockerfile
    claude.Dockerfile
    codex.Dockerfile
    gemini.Dockerfile
    opencode.Dockerfile
  toolchains/
    elixir.Dockerfile
    java.Dockerfile
    node.Dockerfile
    rust.Dockerfile
tests/
  test_cli.sh
  test_egress_proxy.mjs
docs/
  index.html                      # static GitHub Pages product landing page (SEO + JSON-LD)
  install.sh                      # mirror of install.sh for custom-domain curl | sh
  styles.css
  main.js
  favicon.svg
  og-image.png                    # 1200x630 Open Graph / Twitter Card social preview
  robots.txt
  sitemap.xml
  llms.txt
  site.webmanifest
```
