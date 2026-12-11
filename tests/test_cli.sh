#!/bin/bash

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    echo "PASS: $1"
}

fail() {
    FAIL=$((FAIL + 1))
    echo "FAIL: $1" >&2
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [ "$expected" = "$actual" ]; then
        pass "$msg"
    else
        fail "$msg (expected '$expected', got '$actual')"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if grep -Fq -- "$needle" <<< "$haystack"; then
        pass "$msg"
    else
        fail "$msg (missing '$needle')"
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if ! grep -Fq -- "$needle" <<< "$haystack"; then
        pass "$msg"
    else
        fail "$msg (unexpectedly found '$needle')"
    fi
}

# 1. Bash syntax check for all shell scripts
for f in "$REPO_DIR/sealock" "$REPO_DIR"/*.sh "$REPO_DIR"/egress/*.sh "$REPO_DIR"/agents/*.sh "$REPO_DIR"/tests/*.sh; do
    if bash -n "$f"; then
        pass "bash -n $(basename "$f")"
    else
        fail "bash -n $f"
    fi
done

# 2. CLI help, symlink invocation & presets listing
out=$("$REPO_DIR/sealock" --help)
assert_contains "$out" "--allow" "--help documents --allow"
assert_contains "$out" "--auth" "--help documents --auth"
assert_contains "$out" "SEALOCK_NET" "--help documents SEALOCK_NET"
assert_contains "$out" "SEALOCK_ALLOW" "--help documents SEALOCK_ALLOW"
assert_contains "$out" "SEALOCK_AUTH" "--help documents SEALOCK_AUTH"
assert_contains "$out" "antigravity" "--help lists antigravity agent"
assert_contains "$out" "opencode" "--help lists opencode agent"

out=$("$REPO_DIR/sealock" -h)
assert_contains "$out" "Usage:" "-h exits 0 and prints Usage"

presets_out=$("$REPO_DIR/sealock" --list-presets)
assert_contains "$presets_out" "repo1.maven.org" "--list-presets expands maven"
assert_contains "$presets_out" "repo.hex.pm" "--list-presets expands hexpm"
assert_contains "$presets_out" "index.crates.io" "--list-presets expands cargo"
assert_contains "$presets_out" "registry.npmjs.org" "--list-presets expands npm"

tmp_bin=$(mktemp -d)
ln -s "$REPO_DIR/sealock" "$tmp_bin/sealock"
symlink_out=$("$tmp_bin/sealock" --list-presets)
rm -rf "$tmp_bin"
assert_contains "$symlink_out" "repo1.maven.org" "symlinked sealock resolves repo directory"

# 3. CLI error handling & env var precedence
expect_fail() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$desc (expected failure, got exit 0)"
    else
        pass "$desc"
    fi
}

expect_fail "rejects -c and -p together" "$REPO_DIR/sealock" -c "echo hi" -p "hello"
expect_fail "rejects unknown option" "$REPO_DIR/sealock" --does-not-exist
expect_fail "rejects positional argument" "$REPO_DIR/sealock" stray-arg
expect_fail "rejects invalid --net mode" "$REPO_DIR/sealock" --net bogus
expect_fail "rejects invalid SEALOCK_NET" env SEALOCK_NET=bogus "$REPO_DIR/sealock" -c "true"
expect_fail "rejects invalid legacy AGENT_NET" env AGENT_NET=bogus "$REPO_DIR/sealock" -c "true"
expect_fail "rejects invalid --auth mode" "$REPO_DIR/sealock" --auth bogus
expect_fail "rejects invalid SEALOCK_AUTH" env SEALOCK_AUTH=bogus "$REPO_DIR/sealock" -c "true"
expect_fail "rejects invalid legacy AGENT_AUTH" env AGENT_AUTH=bogus "$REPO_DIR/sealock" -c "true"
prec_out=$(env SEALOCK_NET=none AGENT_NET=bogus "$REPO_DIR/sealock" --allow maven -c "true" 2>&1 || true)
assert_contains "$prec_out" "require --net restricted" "SEALOCK_NET takes precedence over legacy AGENT_NET"
expect_fail "rejects --allow with --net none" "$REPO_DIR/sealock" --net none --allow maven
expect_fail "rejects --allow with --net unrestricted" "$REPO_DIR/sealock" --net unrestricted --allow maven
expect_fail "rejects unknown agent" "$REPO_DIR/sealock" -a nonexistent
expect_fail "rejects unknown toolchain" "$REPO_DIR/sealock" -t nonexistent
expect_fail "rejects non-existent directory" "$REPO_DIR/sealock" -d /nonexistent-dir-xyz-12345
expect_fail "rejects URL with scheme in --allow" "$REPO_DIR/sealock" -d "$(mktemp -d)" --allow "https://repo1.maven.org" -c "true"
expect_fail "rejects bare wildcard in --allow" "$REPO_DIR/sealock" -d "$(mktemp -d)" --allow "*" -c "true"
expect_fail "rejects invalid rule in SEALOCK_ALLOW" env SEALOCK_ALLOW="https://bad.example" "$REPO_DIR/sealock" -d "$(mktemp -d)" -c "true"
expect_fail "rejects invalid rule in legacy AGENT_ALLOW" env AGENT_ALLOW="https://bad.example" "$REPO_DIR/sealock" -d "$(mktemp -d)" -c "true"

# 4. Egress preset & allow-file expansion
SCRIPT_DIR="$REPO_DIR"
# shellcheck source=../egress/egress.sh
source "$REPO_DIR/egress/egress.sh"

EGRESS_RESOLVED_RULES=()
egress_add_tokens "maven,hex,custom.example.com:8443,MAVEN"
joined=$(IFS=','; printf '%s' "${EGRESS_RESOLVED_RULES[*]}")
assert_contains "$joined" "repo1.maven.org" "preset maven expanded"
assert_contains "$joined" "repo.hex.pm" "alias preset hex expanded"
assert_contains "$joined" "custom.example.com:8443" "explicit host:port preserved"
# Deduplication check: repo1.maven.org appears once despite maven + MAVEN
count=$(printf '%s\n' "${EGRESS_RESOLVED_RULES[@]}" | grep -cx 'repo1.maven.org')
assert_eq "1" "$count" "egress_add_tokens deduplicates rules"

allow_file=$(mktemp)
trap 'rm -f "$allow_file"' EXIT
cat > "$allow_file" <<'EOF'
# Comment line
pypi
*.internal.example, nexus.example:8081 # inline comment
EOF
EGRESS_RESOLVED_RULES=()
egress_add_allow_file "$allow_file"
joined=$(IFS=','; printf '%s' "${EGRESS_RESOLVED_RULES[*]}")
assert_contains "$joined" "files.pythonhosted.org" "allow-file expands pypi preset"
assert_contains "$joined" "*.internal.example" "allow-file loads wildcard"
assert_contains "$joined" "nexus.example:8081" "allow-file strips inline comments"

# 5. check_sensitive.sh tests
# shellcheck source=../check_sensitive.sh
source "$REPO_DIR/check_sensitive.sh"

tmp_scan=$(mktemp -d)
trap 'rm -rf "$tmp_scan" "$allow_file"' EXIT

touch "$tmp_scan/README.md" "$tmp_scan/.env.example"
mkdir -p "$tmp_scan/_build" "$tmp_scan/node_modules"
touch "$tmp_scan/_build/.env" "$tmp_scan/node_modules/id_rsa"
if check_sensitive_files "$tmp_scan" "codex" </dev/null 2>/dev/null; then
    pass "check_sensitive_files passes clean dir (ignoring .env.example and pruned dirs)"
else
    fail "check_sensitive_files rejected clean dir"
fi

touch "$tmp_scan/.env"
sens_out=$(check_sensitive_files "$tmp_scan" "antigravity" </dev/null 2>&1 || true)
if check_sensitive_files "$tmp_scan" "antigravity" </dev/null >/dev/null 2>&1; then
    fail "check_sensitive_files should fail on .env without TTY"
else
    pass "check_sensitive_files blocks .env without TTY"
fi
assert_contains "$sens_out" "antigravity" "check_sensitive_files mentions actual agent name"
assert_not_contains "$sens_out" "Claude" "check_sensitive_files does not hardcode Claude"

rm "$tmp_scan/.env"
touch "$tmp_scan/prod.tfvars"
if check_sensitive_files "$tmp_scan" "claude" </dev/null >/dev/null 2>&1; then
    fail "check_sensitive_files should detect *.tfvars"
else
    pass "check_sensitive_files detects *.tfvars"
fi

# 6. Agent plugin auth-mode isolation tests
fake_home=$(mktemp -d)
trap 'rm -rf "$tmp_scan" "$allow_file" "$fake_home"' EXIT

# Populate fake host dirs with both auth files and sensitive/unrelated data
mkdir -p "$fake_home/.claude/sessions" "$fake_home/.codex/sessions" \
         "$fake_home/.gemini/antigravity-cli/brain" \
         "$fake_home/.config/gcloud" \
         "$fake_home/.config/opencode" \
         "$fake_home/.local/share/opencode"
echo '{"token":"secret"}' > "$fake_home/.claude/.credentials.json"
echo '{"secret":"session"}' > "$fake_home/.claude/sessions/old.json"
echo '{"user":"x"}' > "$fake_home/.claude.json"
echo '{"auth":"secret"}' > "$fake_home/.codex/auth.json"
echo 'history line' > "$fake_home/.codex/history.jsonl"
echo '{"oauth":"secret"}' > "$fake_home/.gemini/oauth_creds.json"
echo '{"theme":"dark"}' > "$fake_home/.gemini/antigravity-cli/settings.json"
echo 'private transcript' > "$fake_home/.gemini/antigravity-cli/brain/secret.md"
echo 'prompt history' > "$fake_home/.gemini/antigravity-cli/history.jsonl"
echo '{"type":"authorized_user"}' > "$fake_home/.config/gcloud/application_default_credentials.json"
echo 'model: gpt-4o' > "$fake_home/.aider.conf.yml"
echo '{"model":"anthropic/claude"}' > "$fake_home/.config/opencode/opencode.json"
echo '{"provider":"secret"}' > "$fake_home/.local/share/opencode/auth.json"
echo 'private db' > "$fake_home/.local/share/opencode/opencode.db"

run_isolated() {
    local desc="$1"
    shift
    local rc=0
    set +e
    (
        set -euo pipefail
        "$@"
    )
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

test_agent_env_mode() {
    local ag="$1"
    export HOME="$fake_home"
    export ANTHROPIC_API_KEY="sk-ant-super-secret"
    export OPENAI_API_KEY="sk-openai-super-secret"
    export GEMINI_API_KEY="gemini-super-secret"
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="env"
    AGENT_DOCKER_ARGS=()
    AGENT_DEFAULT_HOSTS=()
    TMP_AGENT_DIR=""
    TMP_AGENT_CONFIG=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/${ag}.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    local args_str="${AGENT_DOCKER_ARGS[*]}"
    if grep -Fq "super-secret" <<< "$args_str"; then
        echo "LEAKED_SECRET"
        return 1
    fi
    # Ensure host credentials were NOT copied in env mode
    if [ -n "$TMP_AGENT_DIR" ] && { [ -e "$TMP_AGENT_DIR/.credentials.json" ] || [ -e "$TMP_AGENT_DIR/auth.json" ] || [ -e "$TMP_AGENT_DIR/oauth_creds.json" ]; }; then
        echo "COPIED_HOST_CREDS_IN_ENV_MODE"
        return 1
    fi
    agent_cleanup
    [ -z "$TMP_AGENT_DIR" ] || [ ! -e "$TMP_AGENT_DIR" ]
    [ -z "$TMP_AGENT_CONFIG" ] || [ ! -e "$TMP_AGENT_CONFIG" ]
}

# Verify default env mode NEVER mounts host files and NEVER puts secret values in argv
for ag in claude codex gemini aider antigravity opencode; do
    run_isolated "agent '$ag' env mode forwards keys safely without copying host creds" test_agent_env_mode "$ag"
done

test_gemini_host_mode() {
    export HOME="$fake_home"
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="host"
    AGENT_DOCKER_ARGS=()
    TMP_AGENT_DIR=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/gemini.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    [ -f "$TMP_AGENT_DIR/oauth_creds.json" ]
    [ ! -e "$TMP_AGENT_DIR/antigravity-cli" ]
    agent_cleanup
    [ ! -e "$TMP_AGENT_DIR" ]
}

# Verify gemini host mode NEVER copies ~/.gemini/antigravity-cli
run_isolated "gemini --auth host copies oauth_creds.json only (excludes antigravity-cli/)" test_gemini_host_mode

test_codex_host_mode() {
    export HOME="$fake_home"
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="host"
    AGENT_DOCKER_ARGS=()
    TMP_AGENT_DIR=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/codex.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    [ -f "$TMP_AGENT_DIR/auth.json" ]
    [ ! -e "$TMP_AGENT_DIR/history.jsonl" ]
    [ ! -e "$TMP_AGENT_DIR/sessions" ]
    agent_cleanup
    [ ! -e "$TMP_AGENT_DIR" ]
}

# Verify codex host mode copies auth.json only (excludes history.jsonl / sessions)
run_isolated "codex --auth host copies auth.json only (excludes history/sessions)" test_codex_host_mode

test_antigravity_host_mode() {
    export HOME="$fake_home"
    unset GOOGLE_APPLICATION_CREDENTIALS
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="host"
    AGENT_DOCKER_ARGS=()
    TMP_AGENT_DIR=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/antigravity.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    [ -f "$TMP_AGENT_DIR/settings.json" ]
    [ ! -e "$TMP_AGENT_DIR/brain" ]
    [ ! -e "$TMP_AGENT_DIR/history.jsonl" ]
    [ -n "$TMP_AGY_ADC" ] && [ -f "$TMP_AGY_ADC" ]
    agent_cleanup
    [ ! -e "$TMP_AGENT_DIR" ]
    [ ! -e "$TMP_AGY_ADC" ]
}

# Verify antigravity host mode copies settings.json + ADC only (excludes brain/ and history.jsonl)
run_isolated "antigravity --auth host copies settings.json + ADC only (excludes brain/history)" test_antigravity_host_mode

test_opencode_host_mode() {
    export HOME="$fake_home"
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="host"
    AGENT_DOCKER_ARGS=()
    TMP_AGENT_DIR=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/opencode.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    [ -f "$TMP_AGENT_DIR/opencode.json" ]
    [ -f "$TMP_AGENT_LOCAL/share/opencode/auth.json" ]
    [ ! -e "$TMP_AGENT_LOCAL/share/opencode/opencode.db" ]
    agent_cleanup
    [ ! -e "$TMP_AGENT_DIR" ]
    [ ! -e "$TMP_AGENT_LOCAL" ]
}

# Verify opencode host mode copies opencode.json + auth.json only (excludes opencode.db)
run_isolated "opencode --auth host copies opencode.json + auth.json only (excludes opencode.db)" test_opencode_host_mode

test_aider_host_narrowing() {
    export HOME="$fake_home"
    unset OPENAI_API_KEY ANTHROPIC_API_KEY DEEPSEEK_API_KEY OPENROUTER_API_KEY \
          GEMINI_API_KEY GROQ_API_KEY MISTRAL_API_KEY COHERE_API_KEY
    export ANTHROPIC_API_KEY="sk-ant-test"
    # shellcheck disable=SC2034
    AGENT_AUTH_MODE="env"
    AGENT_DOCKER_ARGS=()
    AGENT_DEFAULT_HOSTS=()
    TMP_AGENT_CONFIG=""
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/aider.sh"
    trap agent_cleanup EXIT
    agent_prepare_mounts >/dev/null
    [ "${#AGENT_DEFAULT_HOSTS[@]}" -eq 1 ]
    [ "${AGENT_DEFAULT_HOSTS[0]}" = "api.anthropic.com" ]
    agent_cleanup
}

# Verify aider narrows AGENT_DEFAULT_HOSTS to active API keys
run_isolated "aider narrows AGENT_DEFAULT_HOSTS to active API key provider" test_aider_host_narrowing

echo
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
