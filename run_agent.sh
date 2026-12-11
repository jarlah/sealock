#!/bin/bash

set -euo pipefail

TARGET_DIR=$(pwd)
READONLY=""
AGENT="claude"
TOOLCHAIN="base"
COMMAND=""
PROMPT=""
NET_MODE="${AGENT_NET:-restricted}"
AUTH_MODE="${AGENT_AUTH:-}"
AUTH_EXPLICIT=0
ALLOW_ARGS=()
ALLOW_FILES=()
ALLOW_PRIVATE=0
NO_AGENT_HOSTS=0
LOG_EGRESS=0
NO_BUILD=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_DIR="$SCRIPT_DIR/agents"
AGENT_DOCKERFILES_DIR="$SCRIPT_DIR/dockerfiles/agents"
TOOLCHAINS_DIR="$SCRIPT_DIR/dockerfiles/toolchains"
RUNTIME="${RUNTIME:-docker}"

# shellcheck source=check_sensitive.sh
source "$SCRIPT_DIR/check_sensitive.sh"
# shellcheck source=egress/egress.sh
source "$SCRIPT_DIR/egress/egress.sh"

list_values() {
    local dir="$1"
    local ext="$2"
    local f name
    for f in "$dir"/*."$ext"; do
        [ -e "$f" ] || continue
        name=$(basename "$f" ".$ext")
        echo "          - $name"
    done
}

_print_usage() {
    echo "Usage: $0 [options]"
    echo
    echo "Core options:"
    echo "  -a, --agent <name>       Agent to run (default: claude). Available:"
    list_values "$AGENT_DOCKERFILES_DIR" "Dockerfile"
    echo "  -d, --dir <path>         Directory to mount at /app (default: current directory)"
    echo "  -r, --readonly           Mount working directory read-only"
    echo "  -t, --toolchain <name>   Language toolchain (default: base). Available:"
    echo "          - base"
    list_values "$TOOLCHAINS_DIR" "Dockerfile"
    echo "  -c, --command <cmd>      Run a shell command non-interactively (overrides agent CMD)"
    echo "  -p, --prompt <text>      Send a single prompt to the agent non-interactively"
    echo
    echo "Outbound network limits:"
    echo "  -n, --net <mode>         Outbound policy: restricted (default), none, unrestricted"
    echo "  -o, --allow <item[,..]>  Allow outbound host, wildcard (*.example.com), host:port,"
    echo "                           or preset name (e.g. maven, hexpm, npm, cargo, github)."
    echo "                           Repeatable and comma-separated."
    echo "      --allow-file <path>  Load allowed hosts/presets from a file (repeatable)"
    echo "      --allow-private      Permit allowed hostnames to resolve to private RFC1918 IPs"
    echo "                           (e.g. internal Nexus/Artifactory mirrors)"
    echo "      --no-agent-hosts     Do not auto-allow the selected agent's default API hosts"
    echo "      --log-egress         Print full egress proxy allow/deny log on exit"
    echo "      --list-presets       List built-in outbound host presets and exit"
    echo
    echo "Credentials & build:"
    echo "      --auth <mode>        Credential mode: env (default for agent/-p), none (default"
    echo "                           for -c), or host (opt-in minimal host config/auth copy)"
    echo "      --no-build           Skip image builds (use already-built local images)"
    echo "  -h, --help               Show this help and exit"
    echo
    echo "Environment:"
    echo "  RUNTIME       Container runtime binary (default: docker; works with Docker & Podman)"
    echo "  AGENT_NET     Default outbound network mode (overridden by --net)"
    echo "  AGENT_ALLOW   Comma-separated extra outbound hosts/presets (combined with --allow)"
    echo "  AGENT_AUTH    Default credential mode (overridden by --auth)"
}

usage() {
    local exit_code="${1:-0}"
    if [ "$exit_code" -ne 0 ]; then
        _print_usage >&2
    else
        _print_usage
    fi
    exit "$exit_code"
}

resolve_dir() {
    local input="$1"
    if [ ! -d "$input" ]; then
        echo "Error: directory does not exist: $input" >&2
        exit 1
    fi
    (cd "$input" && pwd -P)
}

require_arg() {
    local flag="$1"
    if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
        echo "Error: option '$flag' requires an argument" >&2
        usage 1
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -a|--agent)
            require_arg "$1" "${2:-}"
            AGENT="$2"
            shift 2
            ;;
        --agent=*)
            AGENT="${1#*=}"
            shift
            ;;
        -d|--dir)
            require_arg "$1" "${2:-}"
            TARGET_DIR=$(resolve_dir "$2")
            shift 2
            ;;
        --dir=*)
            TARGET_DIR=$(resolve_dir "${1#*=}")
            shift
            ;;
        -r|--readonly)
            READONLY=":ro"
            shift
            ;;
        -t|--toolchain)
            require_arg "$1" "${2:-}"
            TOOLCHAIN="$2"
            shift 2
            ;;
        --toolchain=*)
            TOOLCHAIN="${1#*=}"
            shift
            ;;
        -c|--command)
            require_arg "$1" "${2:-}"
            COMMAND="$2"
            shift 2
            ;;
        --command=*)
            COMMAND="${1#*=}"
            shift
            ;;
        -p|--prompt)
            require_arg "$1" "${2:-}"
            PROMPT="$2"
            shift 2
            ;;
        --prompt=*)
            PROMPT="${1#*=}"
            shift
            ;;
        -n|--net)
            require_arg "$1" "${2:-}"
            NET_MODE="$2"
            shift 2
            ;;
        --net=*)
            NET_MODE="${1#*=}"
            shift
            ;;
        -o|--allow)
            require_arg "$1" "${2:-}"
            ALLOW_ARGS+=("$2")
            shift 2
            ;;
        --allow=*)
            ALLOW_ARGS+=("${1#*=}")
            shift
            ;;
        --allow-file)
            require_arg "$1" "${2:-}"
            ALLOW_FILES+=("$2")
            shift 2
            ;;
        --allow-file=*)
            ALLOW_FILES+=("${1#*=}")
            shift
            ;;
        --allow-private)
            ALLOW_PRIVATE=1
            shift
            ;;
        --no-agent-hosts)
            NO_AGENT_HOSTS=1
            shift
            ;;
        --log-egress)
            LOG_EGRESS=1
            shift
            ;;
        --list-presets)
            egress_list_presets
            exit 0
            ;;
        --auth)
            require_arg "$1" "${2:-}"
            AUTH_MODE="$2"
            AUTH_EXPLICIT=1
            shift 2
            ;;
        --auth=*)
            AUTH_MODE="${1#*=}"
            AUTH_EXPLICIT=1
            shift
            ;;
        --no-build)
            NO_BUILD=1
            shift
            ;;
        -h|--help)
            usage 0
            ;;
        -*)
            echo "Error: unknown option '$1'" >&2
            usage 1
            ;;
        *)
            echo "Error: unexpected positional argument '$1'" >&2
            usage 1
            ;;
    esac
done

if [ -n "$COMMAND" ] && [ -n "$PROMPT" ]; then
    echo "Error: -c/--command and -p/--prompt cannot be used together" >&2
    usage 1
fi

case "$NET_MODE" in
    restricted|none|unrestricted) ;;
    *)
        echo "Error: invalid --net mode '$NET_MODE' (expected: restricted, none, or unrestricted)" >&2
        usage 1
        ;;
esac

if [ "$NET_MODE" != "restricted" ]; then
    if [ ${#ALLOW_ARGS[@]} -gt 0 ] || [ ${#ALLOW_FILES[@]} -gt 0 ] || [ "$ALLOW_PRIVATE" -eq 1 ] || [ "$NO_AGENT_HOSTS" -eq 1 ] || [ "$LOG_EGRESS" -eq 1 ]; then
        echo "Error: --allow, --allow-file, --allow-private, --no-agent-hosts, and --log-egress require --net restricted" >&2
        exit 1
    fi
fi

# Default credential mode: none in -c shell command mode (unless explicitly
# requested via --auth or AGENT_AUTH), env in agent / -p prompt mode.
if [ -z "$AUTH_MODE" ]; then
    if [ -n "$COMMAND" ] && [ "$AUTH_EXPLICIT" -eq 0 ]; then
        AUTH_MODE="none"
    else
        AUTH_MODE="env"
    fi
fi

case "$AUTH_MODE" in
    none|env|host) ;;
    *)
        echo "Error: invalid --auth mode '$AUTH_MODE' (expected: none, env, or host)" >&2
        usage 1
        ;;
esac

AGENT_PLUGIN="$AGENTS_DIR/${AGENT}.sh"
AGENT_DOCKERFILE="$AGENT_DOCKERFILES_DIR/${AGENT}.Dockerfile"
if [ ! -f "$AGENT_PLUGIN" ] || [ ! -f "$AGENT_DOCKERFILE" ]; then
    echo "Error: unknown agent '$AGENT'" >&2
    usage 1
fi

if [ "$TOOLCHAIN" != "base" ]; then
    TOOLCHAIN_DOCKERFILE="$TOOLCHAINS_DIR/${TOOLCHAIN}.Dockerfile"
    if [ ! -f "$TOOLCHAIN_DOCKERFILE" ]; then
        echo "Error: unknown toolchain '$TOOLCHAIN' (missing $TOOLCHAIN_DOCKERFILE)" >&2
        usage 1
    fi
fi

check_sensitive_files "$TARGET_DIR" "$AGENT" || exit 1

# Agent plugin contract:
#   - Sets AGENT_CONTAINER_HOME and AGENT_DEFAULT_HOSTS=(...)
#   - Defines agent_prepare_mounts (reads AGENT_AUTH_MODE, populates AGENT_DOCKER_ARGS)
#   - Defines agent_cleanup
#   - Optionally defines agent_prompt_argv "$prompt" (populates AGENT_PROMPT_ARGV)
AGENT_CONTAINER_HOME="/home/node"
# shellcheck disable=SC2034 # Used by sourced agent plugins
AGENT_AUTH_MODE="$AUTH_MODE"
AGENT_DOCKER_ARGS=()
AGENT_PROMPT_ARGV=()
AGENT_DEFAULT_HOSTS=()
# shellcheck disable=SC2034 # Managed by sourced agent plugins
TMP_AGENT_DIR=""
# shellcheck disable=SC2034 # Managed by sourced agent plugins
TMP_AGENT_CONFIG=""

# shellcheck source=/dev/null
source "$AGENT_PLUGIN"

cleanup() {
    local rc=$?
    egress_cleanup "$LOG_EGRESS" || true
    if declare -F agent_cleanup >/dev/null; then
        agent_cleanup || true
    fi
    return "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

agent_prepare_mounts

# Resolve and validate the outbound allowlist before building/running anything
# so invalid hostnames or missing allow-files fail fast.
if [ "$NET_MODE" = "restricted" ]; then
    if [ "$NO_AGENT_HOSTS" -eq 0 ]; then
        for _h in ${AGENT_DEFAULT_HOSTS[@]+"${AGENT_DEFAULT_HOSTS[@]}"}; do
            egress_add_tokens "$_h" || exit 1
        done
    fi
    if [ -n "${AGENT_ALLOW:-}" ]; then
        egress_add_tokens "$AGENT_ALLOW" || exit 1
    fi
    for _arg in ${ALLOW_ARGS[@]+"${ALLOW_ARGS[@]}"}; do
        egress_add_tokens "$_arg" || exit 1
    done
    for _file in ${ALLOW_FILES[@]+"${ALLOW_FILES[@]}"}; do
        egress_add_allow_file "$_file" || exit 1
    done
fi

AGENT_BASE_IMAGE="agent-runner-${AGENT}"
IMAGE_TAG="$AGENT_BASE_IMAGE"
if [ "$TOOLCHAIN" != "base" ]; then
    IMAGE_TAG="${AGENT_BASE_IMAGE}-${TOOLCHAIN}"
fi

if [ "$NO_BUILD" -eq 0 ]; then
    echo "Building $AGENT_BASE_IMAGE..."
    "$RUNTIME" build -t "$AGENT_BASE_IMAGE" -f "$AGENT_DOCKERFILE" "$AGENT_DOCKERFILES_DIR"

    if [ "$TOOLCHAIN" != "base" ]; then
        echo "Building $IMAGE_TAG..."
        "$RUNTIME" build \
            -t "$IMAGE_TAG" \
            --build-arg "BASE_IMAGE=$AGENT_BASE_IMAGE" \
            -f "$TOOLCHAIN_DOCKERFILE" \
            "$TOOLCHAINS_DIR"
    fi
fi

NET_DOCKER_ARGS=()
case "$NET_MODE" in
    restricted)
        egress_start "$ALLOW_PRIVATE" "$LOG_EGRESS" "$NO_BUILD"
        NET_DOCKER_ARGS=("${EGRESS_DOCKER_ARGS[@]}")
        ;;
    none)
        echo "Outbound egress: none (offline)"
        NET_DOCKER_ARGS=(--network none)
        ;;
    unrestricted)
        echo "Outbound egress: unrestricted"
        ;;
esac

echo "Starting $AGENT ($TOOLCHAIN) in: $TARGET_DIR (readonly: ${READONLY:+true}${READONLY:-false}, auth: $AUTH_MODE, net: $NET_MODE)"

USER_ARGS=(--user "$(id -u):$(id -g)")
RUNTIME_VERSION_OUTPUT=$("$RUNTIME" --version 2>&1 || true)
if [[ "$RUNTIME_VERSION_OUTPUT" == *[Pp]odman* ]]; then
    # Rootless podman: map container uid/gid 1000 to host user so bind-mounted
    # files keep host ownership. Passing --user with host IDs breaks setgroups
    # in the user namespace.
    #
    # --group-add keep-groups skips setgroups() in crun (via the
    # run.oci.keep_original_groups=1 annotation). Needed on LDAP/AD-joined
    # hosts where the user has supplementary GIDs outside the /etc/subgid
    # range — otherwise crun fails with `setgroups: Invalid argument`.
    USER_ARGS=("--userns=keep-id:uid=1000,gid=1000" --group-add keep-groups)
fi

# Mode-dependent argv: interactive (default) attaches TTY when available and
# runs the image's CMD; -c runs a shell command via sh; -p invokes the agent's
# non-interactive prompt argv. Both non-interactive modes drop the TTY.
TTY_ARGS=()
RUN_OVERRIDE=("$IMAGE_TAG")
if [ -n "$COMMAND" ]; then
    RUN_OVERRIDE=(--entrypoint sh "$IMAGE_TAG" -c "$COMMAND")
elif [ -n "$PROMPT" ]; then
    if ! declare -F agent_prompt_argv >/dev/null; then
        echo "Error: agent '$AGENT' does not support -p/--prompt mode" >&2
        exit 1
    fi
    agent_prompt_argv "$PROMPT"
    RUN_OVERRIDE=("$IMAGE_TAG" "${AGENT_PROMPT_ARGV[@]}")
else
    if [ -t 0 ] && [ -t 1 ]; then
        TTY_ARGS=(-it)
    elif [ -t 0 ]; then
        TTY_ARGS=(-i)
    fi
fi

"$RUNTIME" run \
    ${TTY_ARGS[@]+"${TTY_ARGS[@]}"} \
    --rm \
    --init \
    --cap-drop=ALL \
    --security-opt=no-new-privileges:true \
    "${USER_ARGS[@]}" \
    -e "HOME=$AGENT_CONTAINER_HOME" \
    ${NET_DOCKER_ARGS[@]+"${NET_DOCKER_ARGS[@]}"} \
    -v "$TARGET_DIR:/app$READONLY" \
    ${AGENT_DOCKER_ARGS[@]+"${AGENT_DOCKER_ARGS[@]}"} \
    --workdir /app \
    "${RUN_OVERRIDE[@]}"
