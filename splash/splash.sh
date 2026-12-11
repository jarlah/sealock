# Startup splash for sealock: captures container build/startup output and, on
# an interactive terminal, shows an ASCII sea lock whose miter gates swing shut
# as startup stages complete.
#
# Modes (chosen by splash_begin):
#   verbose  Nothing is captured; stage lines and runtime output print as-is.
#   plain    No usable TTY on stderr: output is captured, stage lines print.
#   anim     Output is captured and the lock animation is drawn on stderr.
#
# While a splash is active, stdout/stderr of the calling shell point at a
# capture log (dumped by splash_abort if startup fails) and stdin is
# /dev/null so a hidden prompt can never hang startup. The original stdin,
# stdout and stderr are parked on fds 7, 8 and 9.
#
# Bash 3.2 compatible (no associative arrays, no {var}> redirections).

SPLASH_MODE="verbose"
SPLASH_ACTIVE=0
SPLASH_LOG=""
SPLASH_STATE=""
SPLASH_PID=""
SPLASH_TOTAL=0
SPLASH_STEP=0
SPLASH_LABEL=""
SPLASH_STDIN_SAVED=0
SPLASH_WARNINGS=()

# Geometry: channel interior is _SPLASH_W columns by 7 water rows; the gate
# hinges sit at column _SPLASH_HINGE of the top and bottom walls.
_SPLASH_W=44
_SPLASH_HINGE=15
_SPLASH_LINES=11
_SPLASH_GATE_MAX=4
# Timing: a frame every 75ms; the gate swings at most one step every
# _SPLASH_STEP_FRAMES frames (~150ms) and, when startup settles, the sealed
# lock stays up for _SPLASH_HOLD_FRAMES frames (~300ms).
_SPLASH_INTERVAL="0.075"
_SPLASH_STEP_FRAMES=2
_SPLASH_HOLD_FRAMES=4

_SPLASH_ESC=$'\033'
_SPLASH_CR=$'\r'
_SPLASH_NL=$'\n'

_SPLASH_WALL=""
_SPLASH_SEA=""
_SPLASH_CALM=""
_SPLASH_GCOL=()
_SPLASH_GSEG=()
_SPLASH_FRAME=""
_SPLASH_C_RST=""
_SPLASH_C_WALL=""
_SPLASH_C_SEA=""
_SPLASH_C_CALM=""
_SPLASH_C_GATE=""
_SPLASH_C_DIM=""
_SPLASH_C_OK=""

_splash_gate() {
    # _splash_gate <gate-frame> <row> <column> <segment>
    local idx=$(( $1 * 10 + $2 ))
    _SPLASH_GCOL[idx]=$3
    _SPLASH_GSEG[idx]=$4
}

_splash_init_art() {
    local i h="$_SPLASH_HINGE"

    _SPLASH_WALL=""
    for ((i = 0; i < _SPLASH_W; i++)); do
        if [ "$i" -eq "$h" ]; then
            _SPLASH_WALL+="o"
        else
            _SPLASH_WALL+="="
        fi
    done

    # Wave pattern (period 16) and calm chamber water (period 4), repeated so
    # any offset still yields a full-width row.
    _SPLASH_SEA=""
    _SPLASH_CALM=""
    for ((i = 0; i < 5; i++)); do
        _SPLASH_SEA+="~ ~  ~   ~~  ~  "
    done
    for ((i = 0; i < 14; i++)); do
        _SPLASH_CALM+=".   "
    done

    # Gate leaves per frame: 0 = open (folded against the walls) through
    # _SPLASH_GATE_MAX = sealed (mitered shut). Rows 1-3 hold the top leaf,
    # rows 5-7 its mirror image, row 4 the miter point.
    _SPLASH_GCOL=()
    _SPLASH_GSEG=()
    # shellcheck disable=SC2016 # Backticks are literal gate art, not expansions
    {
        _splash_gate 0 1 "$h" '`-------'
        _splash_gate 0 7 "$h" ',-------'

        _splash_gate 1 1 "$h" '`--..'
        _splash_gate 1 2 $((h + 5)) '`--'
        _splash_gate 1 6 $((h + 5)) ',--'
        _splash_gate 1 7 "$h" ",--''"

        _splash_gate 2 1 "$h" '`.'
        _splash_gate 2 2 $((h + 2)) '`-.'
        _splash_gate 2 3 $((h + 5)) '`.'
        _splash_gate 2 5 $((h + 5)) ",'"
        _splash_gate 2 6 $((h + 2)) ",-'"
        _splash_gate 2 7 "$h" ",'"

        _splash_gate 3 1 "$h" "\\"
        _splash_gate 3 2 $((h + 1)) '`.'
        _splash_gate 3 3 $((h + 3)) '`.'
        _splash_gate 3 5 $((h + 3)) ",'"
        _splash_gate 3 6 $((h + 1)) ",'"
        _splash_gate 3 7 "$h" '/'

        _splash_gate 4 1 "$h" "\\"
        _splash_gate 4 2 $((h + 1)) "\\"
        _splash_gate 4 3 $((h + 2)) "\\"
        _splash_gate 4 4 $((h + 3)) '>'
        _splash_gate 4 5 $((h + 2)) '/'
        _splash_gate 4 6 $((h + 1)) '/'
        _splash_gate 4 7 "$h" '/'
    }
}

_splash_init_colors() {
    _SPLASH_C_RST=""
    _SPLASH_C_WALL=""
    _SPLASH_C_SEA=""
    _SPLASH_C_CALM=""
    _SPLASH_C_GATE=""
    _SPLASH_C_DIM=""
    _SPLASH_C_OK=""
    if [ -n "${NO_COLOR:-}" ]; then
        return 0
    fi
    _SPLASH_C_RST="${_SPLASH_ESC}[0m"
    _SPLASH_C_WALL="${_SPLASH_ESC}[2m"
    _SPLASH_C_SEA="${_SPLASH_ESC}[36m"
    _SPLASH_C_CALM="${_SPLASH_ESC}[34m"
    _SPLASH_C_GATE="${_SPLASH_ESC}[1;33m"
    _SPLASH_C_DIM="${_SPLASH_ESC}[2m"
    _SPLASH_C_OK="${_SPLASH_ESC}[32m"
}

# Compose one animation frame into _SPLASH_FRAME. The frame starts by
# restoring the cursor position saved by _splash_reserve, so it overwrites the
# previous frame in place; every line ends with erase-to-EOL.
# _splash_render <frame-no> <gate 0..max> <done> <total> <label> <elapsed-s>
_splash_render() {
    local frame="$1" gate="$2" stages_done="$3" total="$4" label="$5" elapsed="$6"
    local el="${_SPLASH_ESC}[K${_SPLASH_NL}"
    local sealed=0 out="" r idx seg col end off sea calm left right right_color

    if [ "$gate" -ge "$_SPLASH_GATE_MAX" ]; then
        sealed=1
    fi

    out+="${_SPLASH_ESC}8"
    out+="${_SPLASH_CR}  ${_SPLASH_C_WALL}${_SPLASH_WALL}${_SPLASH_C_RST}${el}"
    for ((r = 1; r <= 7; r++)); do
        # Waves drift toward the chamber, one column every other frame.
        off=$(( (r * 5 + 16 - (frame / 2) % 16) % 16 ))
        sea="${_SPLASH_SEA:off:_SPLASH_W}"
        idx=$((gate * 10 + r))
        seg="${_SPLASH_GSEG[idx]:-}"
        if [ -z "$seg" ]; then
            out+="${_SPLASH_CR}  ${_SPLASH_C_SEA}${sea}${_SPLASH_C_RST}${el}"
            continue
        fi
        col="${_SPLASH_GCOL[idx]}"
        end=$((col + ${#seg}))
        if [ "$sealed" -eq 1 ]; then
            calm="${_SPLASH_CALM:$(( (r % 2) * 2 )):_SPLASH_W}"
            right="${calm:end}"
            right_color="$_SPLASH_C_CALM"
        else
            right="${sea:end}"
            right_color="$_SPLASH_C_SEA"
        fi
        # Keep a column of clear water on both sides of the leaf.
        left="${sea:0:col-1} "
        right=" ${right:1}"
        out+="${_SPLASH_CR}  ${_SPLASH_C_SEA}${left}${_SPLASH_C_RST}${_SPLASH_C_GATE}${seg}${_SPLASH_C_RST}${right_color}${right}${_SPLASH_C_RST}${el}"
    done
    out+="${_SPLASH_CR}  ${_SPLASH_C_WALL}${_SPLASH_WALL}${_SPLASH_C_RST}${el}"

    if [ "$sealed" -eq 1 ]; then
        out+="${_SPLASH_CR}  ${_SPLASH_C_DIM}   open sea               ${_SPLASH_C_RST}${_SPLASH_C_OK}[ chamber sealed ]${_SPLASH_C_RST}${el}"
    else
        out+="${_SPLASH_CR}  ${_SPLASH_C_DIM}   open sea                    chamber${_SPLASH_C_RST}${el}"
    fi

    local spinner="|/-\\" step status
    step=$((stages_done + 1))
    if [ "$step" -gt "$total" ]; then
        step="$total"
    fi
    if [ "${#label}" -gt 30 ]; then
        label="${label:0:27}..."
    fi
    status="${spinner:$((frame % 4)):1} [${step}/${total}] ${label}"
    # No newline after the last line: the cursor must stay inside the
    # reserved area so drawing never scrolls the terminal.
    out+="${_SPLASH_CR}  ${status} ${_SPLASH_C_DIM}${elapsed}s${_SPLASH_C_RST}${_SPLASH_ESC}[K"
    _SPLASH_FRAME="$out"
}

_splash_write_state() {
    # Truncate-and-write is not atomic; the animator ignores unreadable or
    # partial states and keeps drawing the previous one.
    printf '%s %s %s\n' "$1" "$SPLASH_TOTAL" "$SPLASH_LABEL" > "$SPLASH_STATE"
}

# Animation loop, run as a background child that draws on fd 9 (the real
# stderr). It exits when signalled by _splash_stop_anim, once every stage is
# done and the sealed lock has been held on screen (see splash_end settle),
# or, as a safety net, when the launching shell disappears.
_splash_animate() {
    local frame=0 gate=0 target=0 held=0
    local stages_done=0 total="$SPLASH_TOTAL" label=""
    local s_done s_total s_label sleeper

    trap - EXIT
    trap 'exit 0' TERM
    SECONDS=0

    while kill -0 "$$" 2>/dev/null; do
        s_done=""
        s_total=""
        s_label=""
        { read -r s_done s_total s_label < "$SPLASH_STATE"; } 2>/dev/null || true
        case "${s_done}:${s_total}" in
            *[!0-9:]*|:*|*:) ;;
            *)
                stages_done="$s_done"
                total="$s_total"
                label="$s_label"
                ;;
        esac

        target=0
        if [ "$total" -gt 0 ]; then
            target=$((stages_done * _SPLASH_GATE_MAX / total))
        fi
        if [ "$gate" -lt "$target" ] && [ $((frame % _SPLASH_STEP_FRAMES)) -eq 0 ]; then
            gate=$((gate + 1))
        fi

        _splash_render "$frame" "$gate" "$stages_done" "$total" "$label" "$SECONDS"
        printf '%s' "$_SPLASH_FRAME" >&9
        frame=$((frame + 1))

        if [ "$gate" -ge "$_SPLASH_GATE_MAX" ]; then
            held=$((held + 1))
            if [ "$held" -gt "$_SPLASH_HOLD_FRAMES" ]; then
                exit 0
            fi
        fi

        # Sleep in the background so the TERM trap fires without waiting
        # for the frame interval to elapse.
        sleep "$_SPLASH_INTERVAL" &
        sleeper=$!
        wait "$sleeper" 2>/dev/null || true
    done
}

_splash_stop_anim() {
    if [ -z "$SPLASH_PID" ]; then
        return 0
    fi
    kill "$SPLASH_PID" 2>/dev/null || true
    wait "$SPLASH_PID" 2>/dev/null || true
    SPLASH_PID=""
    # Jump back to the saved top-left corner rather than trusting the current
    # cursor position: Ctrl-C makes the terminal discard queued output, which
    # can cut a frame short. Then erase the art and show the cursor again.
    printf '%s' "${_SPLASH_ESC}8${_SPLASH_CR}${_SPLASH_ESC}[J${_SPLASH_ESC}[?25h" >&9
}

# Reserve the screen area for the animation on fd 9: scroll the terminal (if
# needed) to make room, save the top-left corner of that area (DECSC) and
# hide the cursor.
_splash_reserve() {
    local i pad=""
    for ((i = 1; i < _SPLASH_LINES; i++)); do
        pad+="$_SPLASH_NL"
    done
    printf '%s' "${_SPLASH_CR}${pad}${_SPLASH_ESC}[$((_SPLASH_LINES - 1))A${_SPLASH_ESC}7${_SPLASH_ESC}[?25l" >&9
}

# True when stderr is a terminal the animation can be drawn on.
_splash_tty_ok() {
    [ -t 2 ] || return 1
    case "${TERM:-dumb}" in
        dumb|"") return 1 ;;
    esac
    local size rows cols
    size=$(stty size <&2 2>/dev/null || true)
    rows="${size%% *}"
    cols="${size##* }"
    case "${rows}:${cols}" in
        *[!0-9:]*|:*|*:) return 0 ;;
    esac
    # A 0x0 size means "unknown" (e.g. a fresh pty); assume it is big enough.
    if [ "$cols" -gt 0 ] && [ "$cols" -lt $((_SPLASH_W + 4)) ]; then
        return 1
    fi
    if [ "$rows" -gt 0 ] && [ "$rows" -lt $((_SPLASH_LINES + 2)) ]; then
        return 1
    fi
    return 0
}

_splash_restore_fds() {
    exec 1>&8 2>&9 8>&- 9>&-
    if [ "$SPLASH_STDIN_SAVED" -eq 1 ]; then
        exec 0<&7 7<&-
        SPLASH_STDIN_SAVED=0
    fi
}

_splash_flush_warnings() {
    local w
    for w in ${SPLASH_WARNINGS[@]+"${SPLASH_WARNINGS[@]}"}; do
        echo "$w" >&2
    done
    SPLASH_WARNINGS=()
}

_splash_remove_files() {
    if [ -n "$SPLASH_LOG" ]; then
        rm -f "$SPLASH_LOG"
        SPLASH_LOG=""
    fi
    if [ -n "$SPLASH_STATE" ]; then
        rm -f "$SPLASH_STATE"
        SPLASH_STATE=""
    fi
}

# splash_begin <verbose 0|1> <total-stages>
# Picks the mode and, unless verbose (or there is nothing to wait for),
# starts capturing output and drawing the animation.
splash_begin() {
    local verbose="$1"
    SPLASH_TOTAL="$2"
    SPLASH_STEP=0
    SPLASH_LABEL=""
    SPLASH_WARNINGS=()

    if [ "$verbose" -eq 1 ]; then
        SPLASH_MODE="verbose"
        return 0
    fi
    SPLASH_MODE="plain"
    if _splash_tty_ok; then
        SPLASH_MODE="anim"
        _splash_init_colors
    fi
    if [ "$SPLASH_TOTAL" -le 0 ]; then
        return 0
    fi

    SPLASH_LOG=$(mktemp)
    if [ "$SPLASH_MODE" = "anim" ]; then
        SPLASH_STATE=$(mktemp)
        _splash_init_art
        _splash_write_state 0
    fi

    exec 8>&1 9>&2
    if { exec 7<&0; } 2>/dev/null; then
        SPLASH_STDIN_SAVED=1
        exec < /dev/null
    fi
    exec >> "$SPLASH_LOG" 2>&1
    SPLASH_ACTIVE=1

    if [ "$SPLASH_MODE" = "anim" ]; then
        _splash_reserve
        _splash_animate &
        SPLASH_PID=$!
    fi
}

# splash_stage <label> [anim-only]
# Marks the previous stage as done and announces the next one. With a second
# argument the stage only advances the animation and prints nothing in
# verbose/plain modes.
splash_stage() {
    SPLASH_LABEL="$1"
    local anim_only="${2:-}"
    SPLASH_STEP=$((SPLASH_STEP + 1))
    if [ "$SPLASH_ACTIVE" -eq 1 ]; then
        # Keep only the current stage's output so a failure replays just the
        # step that broke (the log is opened in append mode, so truncating
        # it under the redirect is safe).
        : > "$SPLASH_LOG"
    fi
    case "$SPLASH_MODE" in
        anim)
            if [ "$SPLASH_ACTIVE" -eq 1 ]; then
                _splash_write_state $((SPLASH_STEP - 1))
            fi
            ;;
        plain)
            if [ -z "$anim_only" ]; then
                if [ "$SPLASH_ACTIVE" -eq 1 ]; then
                    echo "$1..." >&8
                else
                    echo "$1..."
                fi
            fi
            ;;
        *)
            if [ -z "$anim_only" ]; then
                echo "$1..."
            fi
            ;;
    esac
}

# splash_warn <message>
# Prints a warning on stderr, deferring it until the splash is gone so it is
# neither painted over nor lost in the capture log.
splash_warn() {
    if [ "$SPLASH_ACTIVE" -eq 1 ]; then
        SPLASH_WARNINGS+=("$1")
    else
        echo "$1" >&2
    fi
}

# splash_end [settle]: startup succeeded. Removes the animation, restores the
# real stdio and discards the captured output. With "settle" the gates are
# first allowed to finish swinging shut (bounded: at most one step per
# _SPLASH_STEP_FRAMES for each remaining step plus the sealed hold, about a
# second in the worst case); without it the animation is cut immediately so
# scripted runs never wait on it.
splash_end() {
    if [ "$SPLASH_ACTIVE" -ne 1 ]; then
        return 0
    fi
    if [ "${1:-}" = "settle" ] && [ -n "$SPLASH_PID" ]; then
        SPLASH_LABEL="Sealed"
        _splash_write_state "$SPLASH_TOTAL"
        wait "$SPLASH_PID" 2>/dev/null || true
    fi
    _splash_stop_anim
    _splash_restore_fds
    SPLASH_ACTIVE=0
    _splash_remove_files
    _splash_flush_warnings
}

# splash_abort <exit-code>: the script is exiting while a splash is still
# active. Removes the animation, restores the real stdio and, unless the user
# interrupted startup, replays the captured output so failures stay
# debuggable. Safe to call when no splash is active.
splash_abort() {
    local rc="${1:-1}"
    if [ "$SPLASH_ACTIVE" -ne 1 ]; then
        return 0
    fi
    _splash_stop_anim
    _splash_restore_fds
    SPLASH_ACTIVE=0
    _splash_flush_warnings
    case "$rc" in
        0|130|143) ;;
        *)
            if [ -n "$SPLASH_LOG" ] && [ -s "$SPLASH_LOG" ]; then
                echo "sealock: startup failed (exit $rc) during: ${SPLASH_LABEL:-startup}. Captured output:" >&2
                cat "$SPLASH_LOG" >&2
            else
                echo "sealock: startup failed (exit $rc) during: ${SPLASH_LABEL:-startup}." >&2
            fi
            ;;
    esac
    _splash_remove_files
}

# splash_summary <text>: one-line recap left behind by the animation.
splash_summary() {
    if [ "$SPLASH_MODE" = "anim" ]; then
        echo "${_SPLASH_C_GATE}>|<${_SPLASH_C_RST} ${_SPLASH_C_DIM}$1${_SPLASH_C_RST}" >&2
    else
        echo "$1" >&2
    fi
}
