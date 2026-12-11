#!/bin/bash

set -euo pipefail

# Spawn another autonomous instance of this Sealock session's agent in any
# Herdr pane, tab, or git worktree. Extra arguments are forwarded to the agent.

if [ -z "${SEALOCK_AGENT_ARGV_FILE:-}" ] || [ ! -r "$SEALOCK_AGENT_ARGV_FILE" ]; then
    echo "Error: sealock-agent must be run inside a 'sealock --herdr' session" >&2
    exit 1
fi

cmd=()
while IFS= read -r -d '' arg; do
    cmd+=("$arg")
done < "$SEALOCK_AGENT_ARGV_FILE"

if [ "${#cmd[@]}" -eq 0 ]; then
    echo "Error: no default agent command configured for this session" >&2
    exit 1
fi

exec "${cmd[@]}" "$@"
