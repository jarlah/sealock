# AGENTS.md

Guide for coding agents working in the **Sealock** repository.

## Overview

Sealock is a network-locked container sandbox CLI (`./sealock`) for running autonomous coding agents (`claude`, `codex`, `gemini`, `antigravity`, `opencode`, `aider`) with:
- Filesystem isolation (target workspace mounted at `/app`, optional `:ro`, pre-mount secret scan, unsafe mount target refusal, git hook/config tamper report on exit)
- Default-deny outbound egress allowlisting via a hardened sidecar HTTP/HTTPS CONNECT proxy on an `--internal` network
- Strict credential isolation (`--auth env` by default, `none` for `-c`, opt-in minimal `--auth host`)
- Composable language toolchain layers (`elixir`, `java`, `node`, `rust`)
- Multi-agent terminal workspaces via [Herdr](https://herdr.dev) (`--herdr` / `SEALOCK_HERDR=1`)
- Cross-runtime support for Docker (Engine, rootless, Desktop) and rootless Podman (`RUNTIME=podman` or `docker` aliased to Podman)

## Repository Layout

```
sealock                           # Main Bash CLI entrypoint (symlink-safe)
install.sh                        # POSIX sh curl|sh installer (MUST stay identical to docs/install.sh)
check_sensitive.sh                # Pre-mount workspace secret scanner
workspace_guard.sh                # Unsafe mount target checks & git hook/config tamper report on exit
agents/                           # Agent plugins (<name>.sh)
egress/
  egress.sh                       # Preset expansion, allowlist validation, sidecar proxy & network lifecycle
  presets.conf                    # Named outbound host presets (supports @preset references)
  proxy.mjs                       # Zero-dependency Node.js ESM allowlisting HTTP/HTTPS CONNECT proxy
splash/
  splash.sh                       # Startup output capture + ASCII sea lock animation (--verbose opts out)
herdr/
  herdr.sh                        # Herdr image build, TERM normalization, host config patching & cleanup
  config.toml                     # Container-safe default Herdr config
  launch.sh                       # Container entrypoint (sealock-herdr-launch) for --herdr
  agent-helper.sh                 # Helper (sealock-agent) to spawn extra agent panes inside --herdr
dockerfiles/
  herdr.Dockerfile                # Scratch image carrying herdr binary, launch scripts & default config
  proxy.Dockerfile                # Hardened sidecar proxy image (node:22-slim)
  agents/<name>.Dockerfile        # Agent base images (sealock-<agent>)
  toolchains/<name>.Dockerfile    # Toolchain layer images (sealock-<agent>-<toolchain>)
tests/
  test_cli.sh                     # Bash syntax, CLI validation, presets, scanner, auth isolation, Herdr, install.sh, splash, workspace guard & egress isolation tests
  test_egress_proxy.mjs           # Node test suite for egress/proxy.mjs (rules, SSRF, HTTP/CONNECT, upstream chaining)
docs/                             # Static GitHub Pages landing page + mirrored docs/install.sh
  media/                          # Terminal recordings (MP4/WebM + poster PNG) embedded in the landing page
tools/
  record-demo/                    # Re-records the docs/media/ terminal videos (record-demo.sh, simulated runtime; see its README)
.github/workflows/smoketest.yml   # CI: ShellCheck, unit tests, live Docker+Podman egress & build matrix
```

## Architecture & Invariants

### Container Image Chain

Images layer in three stages:
1. `sealock-herdr` (`dockerfiles/herdr.Dockerfile`, `FROM scratch`) — Herdr binary, `sealock-herdr-launch`, `sealock-agent`, and `/etc/sealock/herdr-config.toml`.
2. `sealock-<agent>` (`dockerfiles/agents/<agent>.Dockerfile`) — takes `ARG HERDR_IMAGE=sealock-herdr`, copies Herdr artifacts, installs the agent CLI, and sets the autonomous `CMD`.
3. `sealock-<agent>-<tc1>[-<tc2>...]` (`dockerfiles/toolchains/<tc>.Dockerfile`) — chained in canonical sorted, deduplicated order (`-t node,java` and `-t java,node` both produce `sealock-<agent>-java-node`), each taking `ARG BASE_IMAGE` / `FROM ${BASE_IMAGE}` of the previous layer and preserving `WORKDIR /app` and `CMD`.

### Docker & Rootless Podman Rules (Critical)

- **UID/GID 1000 `node` user**: Docker runs with `--user "$(id -u):$(id -g)"`; rootless Podman runs with `--userns=keep-id:uid=1000,gid=1000 --group-add keep-groups` (required on LDAP/AD hosts so `crun` does not fail `setgroups`). Every agent Dockerfile **must** define uid/gid `1000` user `node` with `HOME=/home/node`, world-writable `/home/node` and `/home/node/.config`, and `/app` owned by `node:node`.
- **Toolchain Dockerfiles**: Must start with `ARG BASE_IMAGE` / `FROM ${BASE_IMAGE}` / `USER root`, prepend to `${PATH}` (never overwrite it), make shared caches/homes writable for arbitrary UIDs, avoid altering `WORKDIR`/`CMD`, and finish with `USER node`.
- **Podman short-name qualification**: When `IS_PODMAN=1`, local base image `--build-arg` refs must be prefixed with `localhost/` (e.g. `localhost/sealock-claude`) so enforcing short-name resolution never prompts interactively.

### Agent Plugin Contract (`agents/<name>.sh`)

Each plugin is sourced by `sealock` and must provide:
- `AGENT_CONTAINER_HOME="/home/node"`
- `AGENT_CMD=(...)` — autonomous command used by `--herdr` (`sealock-herdr-launch` / `sealock-agent`)
- `AGENT_DEFAULT_HOSTS=(...)` — default outbound API endpoints allowed in `--net restricted`
- `agent_prepare_mounts` — reads `AGENT_AUTH_MODE` (`none` | `env` | `host`) and appends flags to `AGENT_DOCKER_ARGS`
- `agent_cleanup` — removes all temporary files/dirs (invoked via `EXIT`/`INT`/`TERM` traps)
- Optional `agent_prompt_argv "$prompt"` — populates `AGENT_PROMPT_ARGV` for `-p`/`--prompt`

Security rules for plugins:
- Forward env secrets **by name only** (`-e VAR`, never `-e VAR=VALUE`) so values never appear in `ps`.
- Never copy host files in `none` or `env` modes (except generated non-secret config like Antigravity's `modelProvider` stub).
- In `host` mode, copy only strictly allowlisted credential/config files into `0700`/`0600` temp copies — never session histories, logs, SQLite DBs, or sibling tool directories (e.g. `~/.gemini/antigravity-cli/brain/`).
- Multi-provider agents (`aider`, `opencode`) narrow `AGENT_DEFAULT_HOSTS` to active API key providers in `env` mode.

### Egress Proxy (`egress/`)

- In `--net restricted` (default), `egress_start` creates a per-session `--internal` network (agent + proxy) and an external bridge network (proxy only). The agent container has no direct route or external DNS.
- The agent network must also keep the host out of reach: on Docker it is created with `gateway_mode_ipv4/ipv6=isolated` (Engine 28+; otherwise the bridge has a host address and every host service on `0.0.0.0` is reachable from the sandbox), with a plain `--internal` network plus an `_egress_warn` as the fallback. The agent container gets `--dns <proxy ip>` so the runtime's resolver has no upstream to forward external lookups to.
- Anything that originates inside the sandbox and is printed on the host (proxy log lines, blocked-host summary, workspace paths) must have control bytes stripped first. Secrets for the proxy container (upstream proxy URLs) are forwarded by name only, like agent credentials.
- `egress/proxy.mjs` is zero-dependency Node.js ESM enforcing default-deny host rules, default port restriction (80/443 unless `:port`), DNS-first SSRF/rebinding checks (unwrapping `::ffff:` IPv4-mapped IPv6, blocking loopback/link-local/metadata always, blocking RFC1918/CGNAT/ULA unless `--allow-private`), Host-header normalization, and optional upstream corporate proxy chaining.
- Container proxy wiring injects `HTTP_PROXY`/`HTTPS_PROXY`, `NODE_USE_ENV_PROXY=1`, `GRADLE_OPTS`, `MAVEN_OPTS`, and `MAVEN_ARGS=-gs /tmp/egress-maven-settings.xml`.

### Workspace Guards (`workspace_guard.sh`)

- The mounted workspace is the sandbox's only write path to the host. `guard_check_mount_target` refuses `/`, `$HOME` and parents of `$HOME` (override: `--allow-unsafe-dir`) and asks for confirmation (aborting without a TTY) before a writable mount that contains `SCRIPT_DIR`.
- `guard_git_snapshot` runs before the session for writable mounts and `guard_git_report` runs from the `cleanup` trap once the container has started. It lists added/modified/removed `.git/config`, `config.worktree`, `commondir`, `hooks/*`, `info/attributes` and `.git` pointer files across nested repositories at any depth (no directories are skipped), plus every file in a `core.hooksPath` directory inside the workspace (values read with `git config --file` from each repo's config and from global/system config, never by running git in the workspace), the contents of symlinked `hooks/` directories that resolve into the workspace, and the content of a symlinked hook whose target resolves to a file inside the workspace. Symlinks are resolved with `_guard_resolve` (no `realpath`); targets outside the workspace are fingerprinted by link text only and never read, hashes with SHA-256 and records the executable bit (git only runs executable hooks). The baseline is kept in memory (a shell variable in `sealock`), never in a temp file: any temp directory may be inside the writable workspace (a workspace of `/tmp`, or `TMPDIR` pointing into it).
- Keep both Bash 3.2 compatible (no associative arrays, no `mapfile`).

### Herdr (`herdr/`)

- Preinstalled in all agent images; enabled interactively with `--herdr` or `SEALOCK_HERDR=1` (automatically bypassed for `-c`/`-p` when set via env; rejected if `--herdr` is passed explicitly with `-c`/`-p`).
- `herdr/herdr.sh` normalizes unknown `$TERM` values (e.g. `xterm-ghostty`) to `xterm-256color` and patches copied host `config.toml` (`--auth host`) with container-safe overrides (`onboarding = false`, `default_shell = "/bin/bash"`, `update.{version,manifest}_check = false`, `ui.sound.enabled = false`). Never copies `machines.toml` or sockets.

### Startup Splash (`splash/`)

- Between `splash_begin` and `splash_end`, `sealock` redirects its own stdout/stderr to a capture log (stdin to `/dev/null`) with the real stdio parked on fds 7/8/9. Anything that must reach the user during startup goes through `splash_stage` (progress), `splash_warn` (deferred warnings), or a non-zero exit (`splash_abort` in the `cleanup` trap replays the failing stage's log). `egress/egress.sh` uses the `_egress_stage`/`_egress_warn` hooks for this.
- Modes: `verbose` (`-v`/`--verbose`/`SEALOCK_VERBOSE`, nothing captured), `plain` (stderr not a TTY, `TERM=dumb`, or terminal too small: one line per stage on stdout), `anim` (sea lock animation on stderr, then a one-line `splash_summary`).
- New startup work must be counted in `STARTUP_STAGES` and announced with `splash_stage` so the gates track real progress. The animation only waits (bounded, about a second at most) in interactive sessions via `splash_end settle`; `-c`/`-p` must never be delayed.
- Keep the art pure ASCII, honor `NO_COLOR`, and keep `splash/splash.sh` Bash 3.2 compatible (fixed fd numbers, no `{var}>` redirections).

### Synced Files & Compatibility

- **`install.sh` == `docs/install.sh`**: Must remain byte-for-byte identical (enforced by `tests/test_cli.sh`).
- **Docs & Landing Page**: When changing CLI flags, agents, toolchains, or presets, update `sealock` (`_print_usage`), `README.md`, `docs/index.html`, `docs/main.js`, and `docs/llms.txt` as appropriate.
- **Landing page recordings**: The terminals on the landing page are videos of real Sealock output in `docs/media/` (`sealock-startup.*`, `sealock-egress.*`), each with a hidden text transcript next to its `<video>` in `docs/index.html`. When startup output, the splash art, the summary line, or the egress block summary changes, re-record them with `tools/record-demo/record-demo.sh` (needs Node with Playwright, Python 3 and ffmpeg; no container runtime) and update the transcripts; never hand-write terminal output there.
- **Shell portability**: `install.sh` is POSIX `sh` (`#!/bin/sh`, `set -eu`). `egress/egress.sh` and `splash/splash.sh` avoid Bash 4+ associative arrays for Bash 3.2 compatibility. Preserve legacy `AGENT_NET`/`AGENT_ALLOW`/`AGENT_AUTH` env fallbacks behind `SEALOCK_*`.

## Validation & Testing

Run all checks locally before finishing changes (matches `.github/workflows/smoketest.yml`):

```sh
# 1. ShellCheck (exact CI invocations)
shellcheck -x -P SCRIPTDIR sealock check_sensitive.sh workspace_guard.sh herdr/launch.sh herdr/agent-helper.sh tests/test_cli.sh
shellcheck -s sh install.sh docs/install.sh
shellcheck -s bash -e SC2034 agents/*.sh egress/egress.sh herdr/herdr.sh splash/splash.sh
shellcheck tools/record-demo/record-demo.sh tools/record-demo/sim-runtime

# 2. CLI, presets, sensitive-file scanner, workspace guards, plugin auth isolation, Herdr & install.sh tests
./tests/test_cli.sh

# 3. Egress proxy unit & live HTTP/CONNECT/SSRF integration tests
node --test tests/test_egress_proxy.mjs
```

For Dockerfile or runtime changes, smoke-test offline with `./sealock -a <agent> -t <toolchain> -d "$(mktemp -d)" --net none -c '<check>'` (and test with `RUNTIME=podman` when available).
