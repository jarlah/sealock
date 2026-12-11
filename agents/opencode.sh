# OpenCode CLI plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; log in or export API keys inside.
#   env  - forwards configured provider API key env vars (narrowing the default
#          egress allowlist to active providers + OpenCode's endpoints).
#   host - forwards env vars AND copies ONLY minimal config/auth files:
#            ~/.config/opencode/opencode.json, tui.json
#            ~/.local/share/opencode/auth.json
#          into 0700/0600 throwaway mounts removed on exit.

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(opencode --auto)

# Fallback host allowlist when no specific provider keys are set or when
# host config/auth may reference any provider.
AGENT_DEFAULT_HOSTS=(
    "opencode.ai"
    "api.opencode.ai"
    "models.dev"
    "api.anthropic.com"
    "api.openai.com"
    "generativelanguage.googleapis.com"
    "openrouter.ai"
    "api.deepseek.com"
    "api.groq.com"
    "api.mistral.ai"
)

TMP_AGENT_LOCAL=""

_opencode_host_for_var() {
    case "$1" in
        OPENCODE_API_KEY)   echo "api.opencode.ai" ;;
        ANTHROPIC_API_KEY)  echo "api.anthropic.com" ;;
        OPENAI_API_KEY)     echo "api.openai.com" ;;
        GEMINI_API_KEY)     echo "generativelanguage.googleapis.com" ;;
        OPENROUTER_API_KEY) echo "openrouter.ai" ;;
        DEEPSEEK_API_KEY)   echo "api.deepseek.com" ;;
        GROQ_API_KEY)       echo "api.groq.com" ;;
        MISTRAL_API_KEY)    echo "api.mistral.ai" ;;
    esac
}

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local active_hosts=("opencode.ai" "models.dev")
    local forwarded_env=0
    local has_host_files=0

    local var host
    for var in OPENCODE_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY \
               GEMINI_API_KEY OPENROUTER_API_KEY DEEPSEEK_API_KEY \
               GROQ_API_KEY MISTRAL_API_KEY; do
        if [ -n "${!var:-}" ]; then
            AGENT_DOCKER_ARGS+=(-e "$var")
            forwarded_env=1
            host=$(_opencode_host_for_var "$var")
            [ -n "$host" ] && active_hosts+=("$host")
        fi
    done

    if [ "$mode" = "host" ]; then
        local host_config_dir="${HOME}/.config/opencode"
        local host_auth="${HOME}/.local/share/opencode/auth.json"

        if [ -f "$host_config_dir/opencode.json" ] || [ -f "$host_config_dir/tui.json" ]; then
            TMP_AGENT_DIR=$(mktemp -d)
            chmod 700 "$TMP_AGENT_DIR"
            local f
            for f in opencode.json tui.json; do
                if [ -f "$host_config_dir/$f" ] && [ -r "$host_config_dir/$f" ]; then
                    cp "$host_config_dir/$f" "$TMP_AGENT_DIR/$f"
                    chmod 600 "$TMP_AGENT_DIR/$f"
                fi
            done
            mkdir -p \
                "$TMP_AGENT_DIR/agents" \
                "$TMP_AGENT_DIR/commands" \
                "$TMP_AGENT_DIR/plugins" \
                "$TMP_AGENT_DIR/themes"
            AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.config/opencode")
            has_host_files=1
        fi

        if [ -f "$host_auth" ] && [ -r "$host_auth" ]; then
            TMP_AGENT_LOCAL=$(mktemp -d)
            chmod 700 "$TMP_AGENT_LOCAL"
            mkdir -p "$TMP_AGENT_LOCAL/share/opencode" "$TMP_AGENT_LOCAL/state/opencode"
            cp "$host_auth" "$TMP_AGENT_LOCAL/share/opencode/auth.json"
            chmod 600 "$TMP_AGENT_LOCAL/share/opencode/auth.json"
            AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_LOCAL:$AGENT_CONTAINER_HOME/.local")
            has_host_files=1
        fi

        if [ "$has_host_files" -eq 1 ]; then
            echo "Auth (host): copying minimal OpenCode config/auth to throwaway mount."
        elif [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no OpenCode config/auth or API keys found — starting throwaway container."
        fi
    elif [ "$forwarded_env" -eq 0 ]; then
        echo "Auth (env): no provider API keys set — starting throwaway container (run 'opencode auth login' inside, or pass --auth host)."
    fi

    if [ "$forwarded_env" -eq 1 ] && [ "$has_host_files" -eq 0 ]; then
        AGENT_DEFAULT_HOSTS=("${active_hosts[@]}")
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_DIR:-}" ] && [ -d "$TMP_AGENT_DIR" ]; then
        rm -rf "$TMP_AGENT_DIR"
    fi
    if [ -n "${TMP_AGENT_LOCAL:-}" ] && [ -d "$TMP_AGENT_LOCAL" ]; then
        rm -rf "$TMP_AGENT_LOCAL"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(opencode run --auto "$1")
}
