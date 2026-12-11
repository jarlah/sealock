# OpenAI Codex CLI plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; log in or set API keys inside.
#   env  - forwards OPENAI_API_KEY if set.
#   host - forwards OPENAI_API_KEY AND copies ONLY auth.json and config.toml
#          from ~/.codex/ (never sessions, history, or logs) into a 0700/0600
#          throwaway mount removed on exit.

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(codex --dangerously-bypass-approvals-and-sandbox)

AGENT_DEFAULT_HOSTS=(
    "api.openai.com"
    "chatgpt.com"
    "auth.openai.com"
    "auth0.openai.com"
)

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local forwarded_env=0
    if [ -n "${OPENAI_API_KEY:-}" ]; then
        AGENT_DOCKER_ARGS+=(-e "OPENAI_API_KEY")
        forwarded_env=1
    fi

    if [ "$mode" != "host" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (env): no OPENAI_API_KEY set — starting throwaway container (log in inside, or pass --auth host to reuse ~/.codex)."
        fi
        return 0
    fi

    local host_dir="${HOME}/.codex"
    if [ ! -d "$host_dir" ] || [ ! -r "$host_dir" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no Codex config found in $host_dir — starting throwaway container."
        fi
        return 0
    fi

    local copied=0
    TMP_AGENT_DIR=$(mktemp -d)
    chmod 700 "$TMP_AGENT_DIR"

    local f
    for f in auth.json config.toml; do
        if [ -f "$host_dir/$f" ] && [ -r "$host_dir/$f" ]; then
            cp "$host_dir/$f" "$TMP_AGENT_DIR/$f"
            chmod 600 "$TMP_AGENT_DIR/$f"
            copied=1
        fi
    done

    if [ "$copied" -eq 1 ]; then
        echo "Auth (host): copying minimal Codex config (auth.json/config.toml) from $host_dir to throwaway mount."
        AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.codex")
    else
        rm -rf "$TMP_AGENT_DIR"
        TMP_AGENT_DIR=""
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no auth.json or config.toml in $host_dir — starting throwaway container."
        fi
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_DIR:-}" ] && [ -d "$TMP_AGENT_DIR" ]; then
        rm -rf "$TMP_AGENT_DIR"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(codex exec --dangerously-bypass-approvals-and-sandbox "$1")
}
