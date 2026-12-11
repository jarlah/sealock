# Google Gemini CLI plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; log in or set API keys inside.
#   env  - forwards GEMINI_API_KEY / GOOGLE_API_KEY / GOOGLE_CLOUD_* if set.
#   host - forwards env vars AND copies ONLY Gemini CLI's minimal auth/config
#          files from ~/.gemini/ (never subdirectories like antigravity-cli/,
#          tmp/, or history/) into a 0700/0600 throwaway mount removed on exit.

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(gemini --yolo)

AGENT_DEFAULT_HOSTS=(
    "generativelanguage.googleapis.com"
    "cloudcode-pa.googleapis.com"
    "cloudaicompanion.googleapis.com"
    "aiplatform.googleapis.com"
    "oauth2.googleapis.com"
    "accounts.google.com"
)

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local forwarded_env=0
    local var
    for var in GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION; do
        if [ -n "${!var:-}" ]; then
            AGENT_DOCKER_ARGS+=(-e "$var")
            forwarded_env=1
        fi
    done

    if [ "$mode" != "host" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (env): no GEMINI_API_KEY/GOOGLE_API_KEY set — starting throwaway container (log in inside, or pass --auth host to reuse ~/.gemini)."
        fi
        return 0
    fi

    local host_dir="${HOME}/.gemini"
    if [ ! -d "$host_dir" ] || [ ! -r "$host_dir" ]; then
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no Gemini config found in $host_dir — starting throwaway container."
        fi
        return 0
    fi

    # Strictly allowlist Gemini CLI files only — ~/.gemini/ may also hold
    # unrelated data such as antigravity-cli/ transcripts and history.
    local copied=0
    TMP_AGENT_DIR=$(mktemp -d)
    chmod 700 "$TMP_AGENT_DIR"

    local f
    for f in oauth_creds.json google_accounts.json settings.json mcp-oauth-tokens.json; do
        if [ -f "$host_dir/$f" ] && [ -r "$host_dir/$f" ]; then
            cp "$host_dir/$f" "$TMP_AGENT_DIR/$f"
            chmod 600 "$TMP_AGENT_DIR/$f"
            copied=1
        fi
    done

    if [ "$copied" -eq 1 ]; then
        echo "Auth (host): copying minimal Gemini CLI files from $host_dir to throwaway mount."
        AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.gemini")
    else
        rm -rf "$TMP_AGENT_DIR"
        TMP_AGENT_DIR=""
        if [ "$forwarded_env" -eq 0 ]; then
            echo "Auth (host): no Gemini CLI auth files found in $host_dir — starting throwaway container."
        fi
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_DIR:-}" ] && [ -d "$TMP_AGENT_DIR" ]; then
        rm -rf "$TMP_AGENT_DIR"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(gemini --yolo --prompt "$1")
}
