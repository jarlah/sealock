# Outbound egress allowlist & sidecar proxy lifecycle for sealock.
#
# Architecture (when NET_MODE=restricted):
#   1. Creates a per-session isolated internal network (--internal) with no
#      external route, no external DNS and (Docker Engine 28+) no route to the
#      host's own services, plus a per-session external bridge
#      network so the proxy gets proper DNS resolution on both Docker
#      (including systemd-resolved / corporate DNS) and rootless Podman.
#   2. Starts a hardened, read-only, non-root Node.js HTTP/HTTPS CONNECT
#      allowlisting proxy container attached to both networks.
#   3. Attaches the agent container ONLY to the internal network and injects
#      HTTP_PROXY / HTTPS_PROXY (and Maven/Gradle/Node proxy settings) pointing
#      at the proxy's internal IP address.
#   4. On exit, prints a concise summary of any blocked outbound attempts (or
#      the full proxy log when --log-egress is enabled) and tears down the
#      proxy container, networks, and temp files.

SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
RUNTIME="${RUNTIME:-docker}"
EGRESS_DIR="${SCRIPT_DIR}/egress"
EGRESS_PRESETS_FILE="${EGRESS_DIR}/presets.conf"
EGRESS_PROXY_DOCKERFILE="${SCRIPT_DIR}/dockerfiles/proxy.Dockerfile"
EGRESS_PROXY_IMAGE="sealock-egress-proxy"
EGRESS_PROXY_PORT="3128"

# Runtime state (cleaned up by egress_cleanup).
EGRESS_INT_NET=""
EGRESS_EXT_NET=""
EGRESS_PROXY_CONTAINER=""
EGRESS_MAVEN_SETTINGS=""
EGRESS_DOCKER_ARGS=()
EGRESS_RESOLVED_RULES=()
EGRESS_CLEANED_UP=0

# Bash 3.2-compatible preset lookup (no associative arrays).
_egress_preset_hosts() {
    local name="$1"
    [ -f "$EGRESS_PRESETS_FILE" ] || return 1
    awk -v key="$name" '
        /^[[:space:]]*(#|$)/ { next }
        {
            k = tolower($1)
            if (k == key) {
                for (i = 2; i <= NF; i++) printf "%s%s", (i > 2 ? " " : ""), $i
                printf "\n"
                found = 1
                exit
            }
        }
        END { exit(found ? 0 : 1) }
    ' "$EGRESS_PRESETS_FILE"
}

egress_list_presets() {
    if [ ! -f "$EGRESS_PRESETS_FILE" ]; then
        echo "No presets file found at $EGRESS_PRESETS_FILE" >&2
        return 1
    fi
    echo "Built-in outbound host presets (from egress/presets.conf):"
    local line name hosts
    while IFS= read -r line; do
        # Skip comments and blank lines.
        case "$line" in
            ""|\#*) continue ;;
        esac
        # Trim leading spaces.
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//')
        case "$line" in
            ""|\#*) continue ;;
        esac
        name=$(printf '%s' "$line" | awk '{print $1}')
        EGRESS_RESOLVED_RULES=()
        _egress_expand_token_recursive "$name" 0
        hosts=$(IFS=', '; printf '%s' "${EGRESS_RESOLVED_RULES[*]}")
        printf "  %-10s %s\n" "$name" "$hosts"
    done < "$EGRESS_PRESETS_FILE"
    EGRESS_RESOLVED_RULES=()
}

_egress_to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

_egress_trim() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

_egress_validate_rule() {
    local rule="$1"
    case "$rule" in
        *://*)
            echo "Error: invalid outbound allowlist rule '$rule' (pass hostnames without scheme, e.g. repo1.maven.org)" >&2
            return 1
            ;;
        ""|"*"|"*."|"."|*[[:space:]]*|*/*|*@*)
            echo "Error: invalid outbound allowlist rule '$rule'" >&2
            return 1
            ;;
    esac

    # Split optional :port (handling bracketed IPv6 [addr]:port).
    local host_part="$rule"
    local port_part=""
    case "$rule" in
        \[*\]*)
            local after="${rule#*\]}"
            host_part="${rule#\[}"
            host_part="${host_part%%\]*}"
            if [ -n "$after" ]; then
                case "$after" in
                    :*) port_part="${after#:}" ;;
                    *)
                        echo "Error: invalid IPv6 allowlist rule '$rule'" >&2
                        return 1
                        ;;
                esac
            fi
            ;;
        *:*)
            # Single colon means host:port; multiple colons means bare IPv6.
            local stripped="${rule#*:}"
            if [ "${stripped#*:}" = "$stripped" ]; then
                host_part="${rule%:*}"
                port_part="${rule##*:}"
            fi
            ;;
    esac

    if [ -n "$port_part" ]; then
        case "$port_part" in
            *[!0-9]*|"")
                echo "Error: invalid port in allowlist rule '$rule'" >&2
                return 1
                ;;
        esac
        if [ "$port_part" -lt 1 ] || [ "$port_part" -gt 65535 ]; then
            echo "Error: port out of range (1-65535) in allowlist rule '$rule'" >&2
            return 1
        fi
    fi

    # Strip trailing dots for validation.
    while [ "${host_part%.}" != "$host_part" ]; do
        host_part="${host_part%.}"
    done
    if [ -z "$host_part" ] || [ "$host_part" = "*" ] || [ "$host_part" = "*." ] || [ "$host_part" = "." ]; then
        echo "Error: overly broad or empty allowlist rule '$rule'" >&2
        return 1
    fi
    return 0
}

_egress_add_unique_rule() {
    local candidate="$1"
    local existing
    for existing in ${EGRESS_RESOLVED_RULES[@]+"${EGRESS_RESOLVED_RULES[@]}"}; do
        if [ "$existing" = "$candidate" ]; then
            return 0
        fi
    done
    EGRESS_RESOLVED_RULES+=("$candidate")
}

_egress_expand_token_recursive() {
    local raw="$1"
    local depth="${2:-0}"

    if [ "$depth" -gt 8 ]; then
        echo "Error: preset alias cycle detected while expanding '$raw'" >&2
        return 1
    fi

    local token
    token=$(_egress_to_lower "$(_egress_trim "$raw")")
    [ -z "$token" ] && return 0

    local preset_key="$token"
    local must_be_preset=0
    case "$token" in
        @*)
            preset_key="${token#@}"
            must_be_preset=1
            ;;
    esac

    local preset_line
    if preset_line=$(_egress_preset_hosts "$preset_key"); then
        local preset_items=()
        local item
        read -r -a preset_items <<< "$preset_line"
        for item in "${preset_items[@]}"; do
            _egress_expand_token_recursive "$item" $((depth + 1)) || return 1
        done
        return 0
    fi

    if [ "$must_be_preset" -eq 1 ]; then
        echo "Error: unknown preset '@$preset_key' in $EGRESS_PRESETS_FILE" >&2
        return 1
    fi

    _egress_validate_rule "$token" || return 1
    _egress_add_unique_rule "$token"
}

egress_add_tokens() {
    local raw_list="$1"
    local tokens=()
    local item
    IFS=',' read -r -a tokens <<< "$raw_list"
    for item in ${tokens[@]+"${tokens[@]}"}; do
        _egress_expand_token_recursive "$item" 0 || return 1
    done
}

egress_add_allow_file() {
    local file="$1"
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        echo "Error: cannot read allowlist file '$file'" >&2
        return 1
    fi
    local line stripped item
    local line_items=()
    while IFS= read -r line || [ -n "$line" ]; do
        # Strip inline # comments and trim whitespace.
        stripped=$(printf '%s' "$line" | sed 's/#.*$//')
        stripped=$(_egress_trim "$stripped")
        [ -z "$stripped" ] && continue
        # Allow comma- or whitespace-separated entries on each line.
        stripped=$(printf '%s' "$stripped" | tr ',' ' ')
        read -r -a line_items <<< "$stripped"
        for item in ${line_items[@]+"${line_items[@]}"}; do
            _egress_expand_token_recursive "$item" 0 || return 1
        done
    done < "$file"
}

_egress_write_maven_settings() {
    local proxy_ip="$1"
    local proxy_port="$2"
    EGRESS_MAVEN_SETTINGS=$(mktemp)
    chmod 644 "$EGRESS_MAVEN_SETTINGS"
    cat > "$EGRESS_MAVEN_SETTINGS" <<EOF
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 https://maven.apache.org/xsd/settings-1.2.0.xsd">
  <proxies>
    <proxy>
      <id>sealock-egress-https</id>
      <active>true</active>
      <protocol>https</protocol>
      <host>${proxy_ip}</host>
      <port>${proxy_port}</port>
      <nonProxyHosts>localhost|127.0.0.1</nonProxyHosts>
    </proxy>
    <proxy>
      <id>sealock-egress-http</id>
      <active>true</active>
      <protocol>http</protocol>
      <host>${proxy_ip}</host>
      <port>${proxy_port}</port>
      <nonProxyHosts>localhost|127.0.0.1</nonProxyHosts>
    </proxy>
  </proxies>
</settings>
EOF
}

# Progress and warning hooks: sealock routes these through its startup splash
# (splash/splash.sh); fall back to plain output when used standalone.
_egress_stage() {
    if declare -F splash_stage >/dev/null; then
        splash_stage "$@"
    elif [ -z "${2:-}" ]; then
        echo "$1..."
    fi
}

_egress_warn() {
    if declare -F splash_warn >/dev/null; then
        splash_warn "$1"
    else
        echo "$1" >&2
    fi
}

# Create the agent's --internal network.
#
# On Docker the bridge of an internal network normally still gets a host-side
# address, so a container on it can reach every host service listening on
# 0.0.0.0/:: (or on that bridge address) without going through the proxy.
# Docker Engine 28+ closes this with the "isolated" gateway mode, which leaves
# the bridge without a host address. Older engines only get a warning.
# Rootless Podman keeps the bridge inside its own network namespace, away from
# the host's services, so it needs no extra option.
_egress_create_internal_net() {
    local name="$1"
    if [ "${IS_PODMAN:-0}" -eq 1 ]; then
        "$RUNTIME" network create --internal "$name" >/dev/null
        return
    fi

    local server_version major
    server_version=$("$RUNTIME" version -f '{{.Server.Version}}' 2>/dev/null || true)
    major="${server_version%%.*}"
    case "$major" in
        ""|*[!0-9]*) major=0 ;;
    esac

    if [ "$major" -ge 28 ] && "$RUNTIME" network create --internal \
            -o com.docker.network.bridge.gateway_mode_ipv4=isolated \
            -o com.docker.network.bridge.gateway_mode_ipv6=isolated \
            "$name" >/dev/null; then
        return 0
    fi

    "$RUNTIME" network create --internal "$name" >/dev/null
    _egress_warn "Warning: this container runtime cannot isolate the sandbox network from the host (needs Docker Engine 28+). Host services listening on 0.0.0.0 are reachable from the sandbox without passing the egress proxy."
}

egress_start() {
    local allow_private="$1"
    local log_egress="$2"
    local no_build="$3"

    if [ "$no_build" -eq 0 ]; then
        _egress_stage "Building $EGRESS_PROXY_IMAGE"
        "$RUNTIME" build -t "$EGRESS_PROXY_IMAGE" -f "$EGRESS_PROXY_DOCKERFILE" "$EGRESS_DIR"
    fi

    _egress_stage "Starting egress proxy" anim-only

    local session_id
    session_id="sealock-egress-$$-$(date +%s)-$RANDOM"
    EGRESS_EXT_NET="${session_id}-ext"
    EGRESS_INT_NET="${session_id}-int"
    EGRESS_PROXY_CONTAINER="${session_id}-proxy"

    # External bridge gives the proxy container working DNS (including
    # systemd-resolved / corporate split DNS on Docker) and outbound internet.
    # Internal bridge (--internal) gives the agent container zero direct egress.
    "$RUNTIME" network create "$EGRESS_EXT_NET" >/dev/null
    _egress_create_internal_net "$EGRESS_INT_NET"

    local allowlist_csv=""
    if [ ${#EGRESS_RESOLVED_RULES[@]} -gt 0 ]; then
        allowlist_csv=$(IFS=','; printf '%s' "${EGRESS_RESOLVED_RULES[*]}")
    fi

    local proxy_env=(
        -e "EGRESS_LISTEN_HOST=0.0.0.0"
        -e "EGRESS_LISTEN_PORT=$EGRESS_PROXY_PORT"
        -e "EGRESS_ALLOWLIST=$allowlist_csv"
        -e "EGRESS_ALLOW_PRIVATE=$allow_private"
        -e "EGRESS_LOG_ALLOWED=$log_egress"
    )

    # Chain to host corporate proxy if set (skip localhost-only host proxies
    # that wouldn't be reachable from inside the bridge container). The URL may
    # carry credentials, so it is forwarded by name only and never appears in
    # the runtime's argv.
    local upstream_http="" upstream_https=""
    local host_http_proxy="${HTTP_PROXY:-${http_proxy:-}}"
    local host_https_proxy="${HTTPS_PROXY:-${https_proxy:-}}"
    if [ -n "$host_http_proxy" ]; then
        case "$host_http_proxy" in
            *://localhost*|*://127.0.0.1*|*://\[::1\]*)
                _egress_warn "Warning: host HTTP_PROXY points to localhost and cannot be reached from the egress proxy container."
                ;;
            *)
                proxy_env+=(-e UPSTREAM_HTTP_PROXY)
                upstream_http="$host_http_proxy"
                ;;
        esac
    fi
    if [ -n "$host_https_proxy" ]; then
        case "$host_https_proxy" in
            *://localhost*|*://127.0.0.1*|*://\[::1\]*)
                _egress_warn "Warning: host HTTPS_PROXY points to localhost and cannot be reached from the egress proxy container."
                ;;
            *)
                proxy_env+=(-e UPSTREAM_HTTPS_PROXY)
                upstream_https="$host_https_proxy"
                ;;
        esac
    fi

    # Use create -> network connect -> start so both interfaces exist before
    # PID 1 launches on both Docker Engine and Podman (CNI & Netavark).
    (
        export UPSTREAM_HTTP_PROXY="$upstream_http" UPSTREAM_HTTPS_PROXY="$upstream_https"
        "$RUNTIME" create \
            --name "$EGRESS_PROXY_CONTAINER" \
            --network "$EGRESS_EXT_NET" \
            --read-only \
            --cap-drop=ALL \
            --security-opt=no-new-privileges:true \
            --memory=128m \
            --pids-limit=64 \
            "${proxy_env[@]}" \
            "$EGRESS_PROXY_IMAGE" >/dev/null
    )

    "$RUNTIME" network connect "$EGRESS_INT_NET" "$EGRESS_PROXY_CONTAINER" >/dev/null
    "$RUNTIME" start "$EGRESS_PROXY_CONTAINER" >/dev/null

    # Wait for the proxy to bind its listener (fail fast if it exits).
    local ready=0
    local attempts=0
    local running
    while [ "$attempts" -lt 50 ]; do
        attempts=$((attempts + 1))
        if "$RUNTIME" logs "$EGRESS_PROXY_CONTAINER" 2>&1 | grep -q 'EGRESS_PROXY_READY'; then
            ready=1
            break
        fi
        running=$("$RUNTIME" inspect -f '{{.State.Running}}' "$EGRESS_PROXY_CONTAINER" 2>/dev/null || echo "false")
        if [ "$running" != "true" ]; then
            echo "Error: egress proxy container exited unexpectedly:" >&2
            "$RUNTIME" logs "$EGRESS_PROXY_CONTAINER" >&2 || true
            return 1
        fi
        sleep 0.1
    done

    if [ "$ready" -ne 1 ]; then
        echo "Error: timed out waiting for egress proxy readiness:" >&2
        "$RUNTIME" logs "$EGRESS_PROXY_CONTAINER" >&2 || true
        return 1
    fi

    local proxy_ip
    proxy_ip=$("$RUNTIME" inspect -f "{{(index .NetworkSettings.Networks \"$EGRESS_INT_NET\").IPAddress}}" "$EGRESS_PROXY_CONTAINER")
    if [ -z "$proxy_ip" ]; then
        echo "Error: failed to determine egress proxy IP on internal network '$EGRESS_INT_NET'" >&2
        return 1
    fi

    local proxy_url="http://${proxy_ip}:${EGRESS_PROXY_PORT}"
    local jvm_proxy_opts="-Dhttp.proxyHost=${proxy_ip} -Dhttp.proxyPort=${EGRESS_PROXY_PORT} -Dhttps.proxyHost=${proxy_ip} -Dhttps.proxyPort=${EGRESS_PROXY_PORT} -Dhttp.nonProxyHosts=localhost|127.0.0.1"

    # Portable Maven 3.9+ global settings via MAVEN_ARGS=-gs (works regardless
    # of where Maven or ./mvnw is installed, and merges with user settings.xml).
    _egress_write_maven_settings "$proxy_ip" "$EGRESS_PROXY_PORT"

    # The agent only ever talks to the proxy by IP. Point its upstream DNS at
    # the proxy (which serves no DNS) so the runtime's resolver has nowhere to
    # forward external lookups: that closes DNS tunnelling out of the internal
    # network on runtimes that forward such queries from the host side
    # (Docker before 26.0 / CVE-2024-29018, older Podman DNS plugins).
    EGRESS_DOCKER_ARGS=(
        --network "$EGRESS_INT_NET"
        --dns "$proxy_ip"
        -e "HTTP_PROXY=$proxy_url"
        -e "HTTPS_PROXY=$proxy_url"
        -e "http_proxy=$proxy_url"
        -e "https_proxy=$proxy_url"
        -e "NO_PROXY=localhost,127.0.0.1,::1"
        -e "no_proxy=localhost,127.0.0.1,::1"
        -e "NODE_USE_ENV_PROXY=1"
        -e "MAVEN_OPTS=$jvm_proxy_opts"
        -e "MAVEN_ARGS=-gs /tmp/egress-maven-settings.xml"
        -e "GRADLE_OPTS=$jvm_proxy_opts"
        -v "$EGRESS_MAVEN_SETTINGS:/tmp/egress-maven-settings.xml:ro"
    )
}

# Print the restricted-mode egress policy (and, with --log-egress, the
# resolved allowlist).
egress_describe() {
    local log_egress="${1:-0}"
    if [ ${#EGRESS_RESOLVED_RULES[@]} -eq 0 ]; then
        echo "Outbound egress: restricted (0 allowed hosts — all outbound blocked)"
    else
        echo "Outbound egress: restricted (${#EGRESS_RESOLVED_RULES[@]} allowed host rules)"
        if [ "$log_egress" -eq 1 ]; then
            local allowlist_csv
            allowlist_csv=$(IFS=','; printf '%s' "${EGRESS_RESOLVED_RULES[*]}")
            echo "  Allowed: $allowlist_csv"
        fi
    fi
}

egress_cleanup() {
    local log_egress="${1:-0}"
    if [ "$EGRESS_CLEANED_UP" -eq 1 ]; then
        return 0
    fi
    EGRESS_CLEANED_UP=1

    if [ -n "$EGRESS_PROXY_CONTAINER" ]; then
        local proxy_logs=""
        # Request targets come from inside the sandbox: drop control bytes
        # before any of the log reaches the user's terminal.
        proxy_logs=$("$RUNTIME" logs "$EGRESS_PROXY_CONTAINER" 2>&1 | LC_ALL=C tr -d '\000-\010\013-\037\177' || true)

        if [ "$log_egress" -eq 1 ] && [ -n "$proxy_logs" ]; then
            echo >&2
            echo "=== Egress proxy log ===" >&2
            printf '%s\n' "$proxy_logs" | grep -v '^Emulate Docker CLI using podman' >&2 || true
        else
            local blocked_lines=""
            blocked_lines=$(printf '%s\n' "$proxy_logs" | grep '^EGRESS_BLOCKED ' || true)
            if [ -n "$blocked_lines" ]; then
                local blocked_count
                blocked_count=$(printf '%s\n' "$blocked_lines" | wc -l | tr -d ' ')
                local unique_targets
                unique_targets=$(printf '%s\n' "$blocked_lines" \
                    | awk '{print $3 " (" $4 ")"}' \
                    | sort -u \
                    | paste -sd ',' - \
                    | sed 's/,/, /g')
                echo >&2
                echo "Egress proxy blocked ${blocked_count} outbound request(s): ${unique_targets}" >&2
                echo "Tip: allow a host or preset with --allow <host|preset> (see --list-presets)." >&2
            fi
        fi

        "$RUNTIME" rm -f "$EGRESS_PROXY_CONTAINER" >/dev/null 2>&1 || true
        EGRESS_PROXY_CONTAINER=""
    fi

    if [ -n "$EGRESS_INT_NET" ]; then
        "$RUNTIME" network rm "$EGRESS_INT_NET" >/dev/null 2>&1 || true
        EGRESS_INT_NET=""
    fi

    if [ -n "$EGRESS_EXT_NET" ]; then
        "$RUNTIME" network rm "$EGRESS_EXT_NET" >/dev/null 2>&1 || true
        EGRESS_EXT_NET=""
    fi

    if [ -n "$EGRESS_MAVEN_SETTINGS" ]; then
        rm -f "$EGRESS_MAVEN_SETTINGS"
        EGRESS_MAVEN_SETTINGS=""
    fi
}
