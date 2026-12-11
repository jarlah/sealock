# Aider plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; export API keys inside.
#   env  - forwards configured provider API key env vars (narrowing the default
#          egress allowlist to only the active providers).
#   host - forwards env vars AND mounts a read-only 0600 temp copy of
#          ~/.aider.conf.yml if present.

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(aider --yes-always)

# Default fallback when no specific provider key env vars are set (or when
# ~/.aider.conf.yml may select any provider).
AGENT_DEFAULT_HOSTS=(
    "api.openai.com"
    "api.anthropic.com"
    "api.deepseek.com"
    "openrouter.ai"
    "generativelanguage.googleapis.com"
    "api.groq.com"
    "api.mistral.ai"
    "api.cohere.com"
)

_aider_host_for_var() {
    case "$1" in
        OPENAI_API_KEY)     echo "api.openai.com" ;;
        ANTHROPIC_API_KEY)  echo "api.anthropic.com" ;;
        DEEPSEEK_API_KEY)   echo "api.deepseek.com" ;;
        OPENROUTER_API_KEY) echo "openrouter.ai" ;;
        GEMINI_API_KEY)     echo "generativelanguage.googleapis.com" ;;
        GROQ_API_KEY)       echo "api.groq.com" ;;
        MISTRAL_API_KEY)    echo "api.mistral.ai" ;;
        COHERE_API_KEY)     echo "api.cohere.com" ;;
    esac
}

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local active_hosts=()
    local has_host_conf=0

    if [ "$mode" = "host" ]; then
        local host_conf="${HOME}/.aider.conf.yml"
        if [ -r "$host_conf" ]; then
            echo "Auth (host): copying $host_conf to read-only throwaway mount."
            TMP_AGENT_CONFIG=$(mktemp)
            chmod 600 "$TMP_AGENT_CONFIG"
            cp "$host_conf" "$TMP_AGENT_CONFIG"
            AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_CONFIG:$AGENT_CONTAINER_HOME/.aider.conf.yml:ro")
            has_host_conf=1
        fi
    fi

    local var host
    for var in OPENAI_API_KEY ANTHROPIC_API_KEY DEEPSEEK_API_KEY \
               OPENROUTER_API_KEY GEMINI_API_KEY GROQ_API_KEY \
               MISTRAL_API_KEY COHERE_API_KEY; do
        if [ -n "${!var:-}" ]; then
            AGENT_DOCKER_ARGS+=(-e "$var")
            host=$(_aider_host_for_var "$var")
            [ -n "$host" ] && active_hosts+=("$host")
        fi
    done

    # When specific API keys were forwarded (and no arbitrary host conf file is
    # loaded), tighten default egress hosts to only those active providers.
    if [ ${#active_hosts[@]} -gt 0 ] && [ "$has_host_conf" -eq 0 ]; then
        AGENT_DEFAULT_HOSTS=("${active_hosts[@]}")
    fi

    if [ ${#AGENT_DOCKER_ARGS[@]} -eq 0 ]; then
        echo "Auth ($mode): no Aider API keys found — export e.g. OPENAI_API_KEY before running (or inside the container)."
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_CONFIG:-}" ] && [ -f "$TMP_AGENT_CONFIG" ]; then
        rm -f "$TMP_AGENT_CONFIG"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(aider --yes-always --no-pretty --message "$1")
}
