#!/bin/bash
# Re-records the landing page terminal videos in docs/media/.
#
# Runs the real ./sealock in a pseudo-terminal against a simulated container
# runtime (sim-runtime: builds are sleeps, the egress proxy is the real
# egress/proxy.mjs), then renders each recording to MP4 + WebM + poster PNG.
# See README.md for requirements and what to update afterwards.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="$HERE/.work"
MEDIA="$REPO/docs/media"
WORKSPACE="$WORK/billing-api"
SHOWN_WORKSPACE="/home/dev/billing-api"

# Hero video: an interactive startup, ending when the agent would take over.
STARTUP_COLS=56
STARTUP_ROWS=13
STARTUP_ARGS=(-a claude -t java --herdr --allow maven)
STARTUP_TYPED="sealock -a claude -t java --herdr --allow maven"

# Architecture video: one allowed and two blocked requests through the proxy.
EGRESS_COLS=80
EGRESS_ROWS=14
EGRESS_PROBE='curl -sSfo /dev/null https://repo1.maven.org/maven2/ && echo maven ok; curl -sS https://example.com; curl -sS http://169.254.169.254/'
EGRESS_ARGS=(-t java --allow maven -c "$EGRESS_PROBE")
EGRESS_TYPED="sealock -t java --allow maven -c '$EGRESS_PROBE'"

die() {
    echo "record-demo: $1" >&2
    exit 1
}

for tool in python3 node ffmpeg curl; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done
[ -d "$HERE/node_modules/@xterm/xterm" ] || die "run 'npm install' in $HERE first"
(cd "$HERE" && node -e "require('playwright')" 2>/dev/null) \
    || die "Playwright is not available to Node (see README.md)"

# record <name> <cols> <rows> <sealock args...>
record() {
    local name="$1" cols="$2" rows="$3"
    shift 3
    # sealock itself must not see the host's proxy variables (it would warn
    # about localhost proxies); the simulated runtime chains to it instead.
    (
        cd "$REPO"
        env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
            -u NO_COLOR -u SEALOCK_VERBOSE -u SEALOCK_HERDR -u SEALOCK_NET -u SEALOCK_ALLOW -u SEALOCK_AUTH \
            -u AGENT_NET -u AGENT_ALLOW -u AGENT_AUTH \
            TERM=xterm-256color \
            ANTHROPIC_API_KEY=placeholder-for-recording \
            RUNTIME="$HERE/sim-runtime" \
            SIM_STATE="$WORK/state" SIM_REPO="$REPO" SIM_WORKDIR="$WORKSPACE" \
            SIM_UPSTREAM_PROXY="${HTTPS_PROXY:-${https_proxy:-}}" \
            python3 "$HERE/record.py" "$WORK/$name.json" "$cols" "$rows" ./sealock -d "$WORKSPACE" "$@"
    ) || die "recording '$name' failed (sealock exited non-zero)"
}

# render <name> <typed command> <render.js options...>
render() {
    local name="$1" typed="$2"
    shift 2
    (
        cd "$HERE"
        node render.js --recording "$WORK/$name.json" --out "$WORK/$name" --typed "$typed" \
            --replace "$WORKSPACE=$SHOWN_WORKSPACE" "$@"
    )
    cp "$WORK/$name.mp4" "$WORK/$name.webm" "$WORK/$name.png" "$MEDIA/"
}

rm -rf "$WORK"
mkdir -p "$WORK/state" "$WORKSPACE" "$MEDIA"

record sealock-startup "$STARTUP_COLS" "$STARTUP_ROWS" "${STARTUP_ARGS[@]}"
record sealock-egress "$EGRESS_COLS" "$EGRESS_ROWS" "${EGRESS_ARGS[@]}"

render sealock-startup "$STARTUP_TYPED" --poster sealed
render sealock-egress "$EGRESS_TYPED" --poster last --end-prompt

echo
echo "Updated $MEDIA/sealock-startup.* and sealock-egress.*"
echo "Final screens (keep the hidden transcripts and the <video> width/height"
echo "in docs/index.html in step with these):"
for name in sealock-startup sealock-egress; do
    echo
    echo "--- $name ---"
    cat "$WORK/$name.txt"
done
