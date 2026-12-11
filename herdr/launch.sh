#!/bin/bash

set -euo pipefail

# Launch Herdr inside a Sealock container, auto-starting the given agent
# command (if any) in the initial workspace pane at $PWD (/app).

ARGV_FILE=""
SERVER_PID=""
HERDR_CONFIG_DIR="${HOME:-/home/node}/.config/herdr"

cleanup() {
    local rc=$?
    herdr server stop >/dev/null 2>&1 || true
    if [ -n "$SERVER_PID" ]; then
        local waited=0
        while kill -0 "$SERVER_PID" 2>/dev/null && [ "$waited" -lt 20 ]; do
            sleep 0.05
            waited=$((waited + 1))
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill "$SERVER_PID" 2>/dev/null || true
        fi
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    if [ -n "$ARGV_FILE" ] && [ -f "$ARGV_FILE" ]; then
        rm -f "$ARGV_FILE"
    fi
    return "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$HERDR_CONFIG_DIR"

cmd_str=""
if [ "$#" -gt 0 ]; then
    ARGV_FILE=$(mktemp /tmp/sealock-agent-argv.XXXXXX)
    printf '%s\0' "$@" > "$ARGV_FILE"
    export SEALOCK_AGENT_ARGV_FILE="$ARGV_FILE"

    # Build a shell-safe command string for `herdr pane run`.
    local_parts=()
    for arg in "$@"; do
        local_parts+=("$(printf '%q' "$arg")")
    done
    cmd_str="${local_parts[*]}"
fi

herdr server >/dev/null 2>&1 &
SERVER_PID=$!

ready=0
attempts=0
while [ "$attempts" -lt 100 ]; do
    attempts=$((attempts + 1))
    if herdr workspace list >/dev/null 2>&1; then
        ready=1
        break
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "Error: herdr server exited unexpectedly." >&2
        if [ -f "$HERDR_CONFIG_DIR/herdr-server.log" ]; then
            cat "$HERDR_CONFIG_DIR/herdr-server.log" >&2
        fi
        exit 1
    fi
    sleep 0.05
done

if [ "$ready" -ne 1 ]; then
    echo "Error: timed out waiting for herdr server readiness." >&2
    if [ -f "$HERDR_CONFIG_DIR/herdr-server.log" ]; then
        cat "$HERDR_CONFIG_DIR/herdr-server.log" >&2
    fi
    exit 1
fi

ws_json=$(herdr workspace create --cwd "$PWD")
pane_id=$(printf '%s' "$ws_json" | grep -oE '"pane_id":"[^"]+"' | head -n 1 | sed 's/.*"pane_id":"//; s/"$//')

if [ -n "$cmd_str" ] && [ -n "$pane_id" ]; then
    herdr pane run "$pane_id" "$cmd_str" >/dev/null
fi

herdr
