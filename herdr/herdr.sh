# Herdr multiplexer build, config preparation, and cleanup helpers for sealock.

SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
RUNTIME="${RUNTIME:-docker}"
HERDR_DIR="${SCRIPT_DIR}/herdr"
HERDR_DOCKERFILE="${SCRIPT_DIR}/dockerfiles/herdr.Dockerfile"
HERDR_IMAGE="sealock-herdr"

# Runtime state (cleaned up by herdr_cleanup).
HERDR_DOCKER_ARGS=()
TMP_HERDR_CONFIG=""

herdr_parse_bool() {
    local raw="$1"
    local source_name="$2"
    local normalized
    normalized=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
    case "$normalized" in
        ""|0|false|no)
            echo "0"
            ;;
        1|true|yes)
            echo "1"
            ;;
        *)
            echo "Error: invalid boolean value '$raw' for $source_name (expected: 0, 1, true, or false)" >&2
            return 1
            ;;
    esac
}

herdr_build_image() {
    echo "Building $HERDR_IMAGE..."
    "$RUNTIME" build -t "$HERDR_IMAGE" -f "$HERDR_DOCKERFILE" "$HERDR_DIR"
}

# Copy a host ~/.config/herdr/config.toml while enforcing container-safe
# overrides (no onboarding prompt, bash shell, no background herdr.dev checks,
# no host audio playback). User theme, keybindings, and UI layout are preserved.
herdr_patch_host_config() {
    local src="$1"
    local dst="$2"
    awk '
        BEGIN {
            section = ""
            saw_terminal = 0
            saw_update = 0
            saw_ui_sound = 0
            print "onboarding = false"
        }
        NR == 1 {
            sub(/^\xef\xbb\xbf/, "")
        }
        {
            sub(/\r$/, "")
        }
        /^[[:space:]]*\[\[[^\[\]]+\]\][[:space:]]*(#.*)?$/ {
            section = "__array__"
            print
            next
        }
        /^[[:space:]]*\[[^\[\]]+\][[:space:]]*(#.*)?$/ {
            hdr = $0
            sub(/^[[:space:]]*\[[[:space:]]*/, "", hdr)
            sub(/[[:space:]]*\][[:space:]]*(#.*)?$/, "", hdr)
            gsub(/[[:space:]]*\.[[:space:]]*/, ".", hdr)
            section = hdr
            print
            if (section == "terminal" && !saw_terminal) {
                print "default_shell = \"/bin/bash\""
                saw_terminal = 1
            } else if (section == "update" && !saw_update) {
                print "version_check = false"
                print "manifest_check = false"
                saw_update = 1
            } else if (section == "ui.sound" && !saw_ui_sound) {
                print "enabled = false"
                saw_ui_sound = 1
            }
            next
        }
        section == "" && /^[[:space:]]*(onboarding|terminal\.default_shell|update\.version_check|update\.manifest_check|ui\.sound\.enabled)[[:space:]]*=/ { next }
        section == "terminal" && /^[[:space:]]*default_shell[[:space:]]*=/ { next }
        section == "update" && /^[[:space:]]*(version_check|manifest_check)[[:space:]]*=/ { next }
        section == "ui" && /^[[:space:]]*sound\.enabled[[:space:]]*=/ { next }
        section == "ui.sound" && /^[[:space:]]*enabled[[:space:]]*=/ { next }
        { print }
        END {
            if (!saw_terminal) {
                print ""
                print "[terminal]"
                print "default_shell = \"/bin/bash\""
            }
            if (!saw_update) {
                print ""
                print "[update]"
                print "version_check = false"
                print "manifest_check = false"
            }
            if (!saw_ui_sound) {
                print ""
                print "[ui.sound]"
                print "enabled = false"
            }
        }
    ' "$src" > "$dst"
}

herdr_prepare_mounts() {
    local auth_mode="${1:-env}"
    local container_home="${2:-/home/node}"

    # Ensure Herdr gets a known terminfo entry inside Debian slim images (e.g.
    # hosts using xterm-ghostty/xterm-kitty won't fail ncurses lookups) plus
    # truecolor support and bash as the interactive shell.
    local container_term="xterm-256color"
    case "${TERM:-}" in
        xterm|xterm-256color|screen-256color|tmux-256color|linux|vt100|dumb)
            container_term="$TERM"
            ;;
    esac

    HERDR_DOCKER_ARGS+=(
        -e "SHELL=/bin/bash"
        -e "TERM=$container_term"
        -e "COLORTERM=${COLORTERM:-truecolor}"
    )

    if [ "$auth_mode" != "host" ]; then
        return 0
    fi

    local host_cfg="${HOME}/.config/herdr/config.toml"
    if [ ! -f "$host_cfg" ] || [ ! -r "$host_cfg" ]; then
        return 0
    fi

    echo "Herdr (host): copying $host_cfg to throwaway mount (container overrides applied)."
    TMP_HERDR_CONFIG=$(mktemp)
    chmod 600 "$TMP_HERDR_CONFIG"
    herdr_patch_host_config "$host_cfg" "$TMP_HERDR_CONFIG"
    HERDR_DOCKER_ARGS+=(-v "$TMP_HERDR_CONFIG:$container_home/.config/herdr/config.toml")
}

herdr_cleanup() {
    if [ -n "${TMP_HERDR_CONFIG:-}" ] && [ -f "$TMP_HERDR_CONFIG" ]; then
        rm -f "$TMP_HERDR_CONFIG"
        TMP_HERDR_CONFIG=""
    fi
}
