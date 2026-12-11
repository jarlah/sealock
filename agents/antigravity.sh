# Google Antigravity CLI (agy) plugin.
#
# Auth modes (controlled by AGENT_AUTH_MODE: none | env | host):
#   none - fully throwaway container; sign in inside the container via `agy`.
#   env  - forwards GEMINI_API_KEY (and automatically enables modelProvider=gemini
#          via a throwaway settings.json so GEMINI_API_KEY works out of the box),
#          plus optional GCP ADC env vars (AGY_ADC_AUTH, GOOGLE_CLOUD_*).
#   host - copies ONLY minimal non-history files:
#            ~/.gemini/antigravity-cli/settings.json (never brain/, conversations/,
#            history.jsonl, logs, or databases)
#            and, when present, ADC credentials JSON (read-only).
#          Note: Antigravity's OAuth tokens live in the host OS keyring and are
#          not copied; for account OAuth inside the container, use `agy`'s
#          interactive URL login flow (or GEMINI_API_KEY / GCP ADC).

AGENT_CONTAINER_HOME="/home/node"
AGENT_CMD=(agy --dangerously-skip-permissions)

# Official Antigravity endpoints (personal OAuth, Gemini API, and Gemini Enterprise).
# Note: intentionally omits storage.googleapis.com and auto-updater endpoints to
# keep the container sandboxed and prevent arbitrary GCS uploads.
AGENT_DEFAULT_HOSTS=(
    "cloudcode-pa.googleapis.com"
    "cloudaicompanion.googleapis.com"
    "businessaicode.googleapis.com"
    "businessaicode.us.rep.googleapis.com"
    "businessaicode.eu.rep.googleapis.com"
    "aiplatform.googleapis.com"
    "aiplatform.us.rep.googleapis.com"
    "aiplatform.eu.rep.googleapis.com"
    "discoveryengine.googleapis.com"
    "us-discoveryengine.googleapis.com"
    "eu-discoveryengine.googleapis.com"
    "generativelanguage.googleapis.com"
    "oauth2.googleapis.com"
    "accounts.google.com"
    "www.googleapis.com"
)

TMP_AGY_ADC=""

agent_prepare_mounts() {
    local mode="${AGENT_AUTH_MODE:-env}"

    if [ "$mode" = "none" ]; then
        return 0
    fi

    local forwarded_any=0
    local var
    for var in GEMINI_API_KEY AGY_ADC_AUTH GOOGLE_CLOUD_QUOTA_PROJECT \
               GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_PROJECT; do
        if [ -n "${!var:-}" ]; then
            # Pass by name only (never VAR=VALUE) so secrets never appear in ps.
            AGENT_DOCKER_ARGS+=(-e "$var")
            forwarded_any=1
        fi
    done

    if [ "$mode" = "host" ]; then
        local host_settings="${HOME}/.gemini/antigravity-cli/settings.json"
        if [ -r "$host_settings" ]; then
            echo "Auth (host): copying minimal Antigravity settings.json to throwaway mount."
            TMP_AGENT_DIR=$(mktemp -d)
            chmod 700 "$TMP_AGENT_DIR"
            cp "$host_settings" "$TMP_AGENT_DIR/settings.json"
            chmod 600 "$TMP_AGENT_DIR/settings.json"
            AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.gemini/antigravity-cli")
            forwarded_any=1
        fi

        local adc_src="${GOOGLE_APPLICATION_CREDENTIALS:-${HOME}/.config/gcloud/application_default_credentials.json}"
        if [ -r "$adc_src" ]; then
            echo "Auth (host): copying GCP Application Default Credentials to read-only throwaway mount."
            TMP_AGY_ADC=$(mktemp)
            chmod 600 "$TMP_AGY_ADC"
            cp "$adc_src" "$TMP_AGY_ADC"
            AGENT_DOCKER_ARGS+=(
                -v "$TMP_AGY_ADC:$AGENT_CONTAINER_HOME/.config/gcloud/application_default_credentials.json:ro"
                -e "GOOGLE_APPLICATION_CREDENTIALS=$AGENT_CONTAINER_HOME/.config/gcloud/application_default_credentials.json"
            )
            if [ -z "${AGY_ADC_AUTH:-}" ]; then
                AGENT_DOCKER_ARGS+=(-e "AGY_ADC_AUTH=true")
            fi
            forwarded_any=1
        fi

        if [ "$forwarded_any" -eq 0 ]; then
            echo "Auth (host): no Antigravity settings or ADC file found (OS keyring tokens are not copied) — starting throwaway container."
        else
            echo "Note: Antigravity OS keyring tokens are not mounted into containers; sign in inside the container or use GEMINI_API_KEY / ADC."
        fi
    elif [ -n "${GEMINI_API_KEY:-}" ]; then
        # Antigravity CLI requires modelProvider="gemini" in settings.json for
        # GEMINI_API_KEY to take effect.
        TMP_AGENT_DIR=$(mktemp -d)
        chmod 700 "$TMP_AGENT_DIR"
        printf '{"modelProvider":"gemini"}\n' > "$TMP_AGENT_DIR/settings.json"
        chmod 600 "$TMP_AGENT_DIR/settings.json"
        AGENT_DOCKER_ARGS+=(-v "$TMP_AGENT_DIR:$AGENT_CONTAINER_HOME/.gemini/antigravity-cli")
    elif [ "$forwarded_any" -eq 0 ]; then
        echo "Auth (env): no GEMINI_API_KEY or ADC env vars set — starting throwaway container (sign in inside with 'agy', or pass --auth host)."
    fi
}

agent_cleanup() {
    if [ -n "${TMP_AGENT_DIR:-}" ] && [ -d "$TMP_AGENT_DIR" ]; then
        rm -rf "$TMP_AGENT_DIR"
    fi
    if [ -n "${TMP_AGY_ADC:-}" ] && [ -f "$TMP_AGY_ADC" ]; then
        rm -f "$TMP_AGY_ADC"
    fi
}

agent_prompt_argv() {
    AGENT_PROMPT_ARGV=(agy --dangerously-skip-permissions --print "$1")
}
