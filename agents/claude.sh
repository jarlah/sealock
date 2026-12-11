# Claude Code plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; log in or set API keys inside.
#   env  - forwards ANTHROPIC_API_KEY / CLAUDE_CODE_OAUTH_TOKEN if set.
#   host - forwards env vars AND copies minimal host files (~/.claude/.credentials.json,
#          settings.json, optional plugins/, and ~/.claude.json) into a 0700/0600
#          throwaway mount removed on exit.

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(claude --dangerously-skip-permissions)

AGENT_DEFAULT_HOSTS=(
    "api.anthropic.com"
    "claude.ai"
    "platform.claude.com"
    "console.anthropic.com"
)

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local forwarded_env=0
    local var
    for var in ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN; do
        if [ -n "${!var:-}" ]; then
            AGENT_DOCKER_ARGS+=(-e "$var")
            forwarded_env=1
        fi
    done

    if [ "$mode" != "host" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (env): no ANTHROPIC_API_KEY set — starting throwaway container (log in inside, or pass --auth host to reuse ~/.claude)."
        fi
        return 0
    fi

    local host_dir="${HOME}/.claude"
    local host_config="${HOME}/.claude.json"
    local creds="$host_dir/.credentials.json"

    if [ ! -r "$creds" ] || [ ! -r "$host_dir" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no Claude credentials found in $host_dir — starting throwaway container."
        fi
        return 0
    fi

    echo "Auth (host): copying minimal Claude credentials from $host_dir to throwaway mount."
    TMP_AGENT_DIR=$(mktemp -d)
    chmod 700 "$TMP_AGENT_DIR"

    cp "$creds" "$TMP_AGENT_DIR/.credentials.json"
    chmod 600 "$TMP_AGENT_DIR/.credentials.json"
    if [ -f "$host_dir/settings.json" ]; then
        cp "$host_dir/settings.json" "$TMP_AGENT_DIR/"
    fi
    if [ -d "$host_dir/plugins" ]; then
        cp -a "$host_dir/plugins" "$TMP_AGENT_DIR/"
    fi

    mkdir -p \
        "$TMP_AGENT_DIR/session-env" \
        "$TMP_AGENT_DIR/sessions" \
        "$TMP_AGENT_DIR/shell-snapshots" \
        "$TMP_AGENT_DIR/todos" \
        "$TMP_AGENT_DIR/file-history" \
        "$TMP_AGENT_DIR/statsig" \
        "$TMP_AGENT_DIR/telemetry" \
        "$TMP_AGENT_DIR/projects"

    AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.claude")

    if [ -r "$host_config" ]; then
        TMP_AGENT_CONFIG=$(mktemp)
        chmod 600 "$TMP_AGENT_CONFIG"
        cp "$host_config" "$TMP_AGENT_CONFIG"
        AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_CONFIG:$AGENT_CONTAINER_HOME/.claude.json")
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_DIR:-}" ] && [ -d "$TMP_AGENT_DIR" ]; then
        rm -rf "$TMP_AGENT_DIR"
    fi
    if [ -n "${TMP_AGENT_CONFIG:-}" ] && [ -f "$TMP_AGENT_CONFIG" ]; then
        rm -f "$TMP_AGENT_CONFIG"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(claude --dangerously-skip-permissions --print "$1")
}
