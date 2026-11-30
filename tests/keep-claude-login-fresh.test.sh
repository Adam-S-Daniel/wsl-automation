#!/usr/bin/env bash
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
script="$repository_root/scripts/keep-claude-login-fresh.sh"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

passed=0
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}
assert_eq() {
    [[ $1 == "$2" ]] || fail "$3: expected '$2', got '$1'"
    passed=$((passed + 1))
}

export HOME="$test_root/home"
mkdir -p "$HOME"
# The checkout bootstrap has its own test; mark this entry as already re-executed.
export WSL_AUTOMATION_TASK_REEXEC="$script"
export KEEPALIVE_NOW=1790000000
export KEEPALIVE_CREDENTIALS="$test_root/credentials.json"
export KEEPALIVE_LOG="$test_root/keepalive.log"
export KEEPALIVE_CLAUDE="$test_root/fake-claude"
calls="$test_root/calls"

write_credentials() { # expiresAt in epoch seconds
    printf '{"claudeAiOauth":{"accessToken":"secret-token-value","expiresAt":%s}}\n' "$(($1 * 1000))" >"$KEEPALIVE_CREDENTIALS"
}
# Fake claude: records the call and, when told to, extends expiresAt by 8 hours.
cat >"$KEEPALIVE_CLAUDE" <<'EOF_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CALLS_FILE"
if [[ ${FAKE_RENEWS:-1} == 1 ]]; then
    printf '{"claudeAiOauth":{"accessToken":"secret-token-value","expiresAt":%s}}\n' "$(((KEEPALIVE_NOW + 28800) * 1000))" >"$KEEPALIVE_CREDENTIALS"
fi
EOF_STUB
chmod +x "$KEEPALIVE_CLAUDE"
export CALLS_FILE="$calls"

run() {
    set +e
    out=$(bash "$script" 2>&1)
    code=$?
    set -e
}

# Fresh token: no call.
write_credentials $((KEEPALIVE_NOW + 6 * 3600))
: >"$calls"
run
assert_eq "$code" 0 'fresh exit'
assert_eq "$(wc -l <"$calls")" 0 'fresh makes no call'
assert_eq "$out" 'claude login keepalive: login still fresh' 'fresh message'

# Token with under 5 hours left: one call, renewed.
write_credentials $((KEEPALIVE_NOW + 3600))
: >"$calls"
run
assert_eq "$code" 0 'renew exit'
assert_eq "$(cat "$calls")" '-p reply ok --max-turns 1' 'renew call arguments'
assert_eq "$out" 'claude login keepalive: renewed' 'renew message'

# Expired token is renewed too.
write_credentials $((KEEPALIVE_NOW - 7200))
: >"$calls"
run
assert_eq "$code" 0 'expired exit'
assert_eq "$(wc -l <"$calls")" 1 'expired makes one call'

# A call that does not renew fails.
write_credentials $((KEEPALIVE_NOW - 7200))
FAKE_RENEWS=0 run
assert_eq "$code" 1 'not renewed exit'

# No credentials file.
rm -f -- "$KEEPALIVE_CREDENTIALS"
run
assert_eq "$code" 1 'missing credentials exit'

# claude missing.
write_credentials $((KEEPALIVE_NOW - 7200))
KEEPALIVE_CLAUDE="$test_root/no-such-claude" run
assert_eq "$code" 2 'missing claude exit'

# Nothing sensitive reaches stdout or the log.
if grep -q 'secret-token-value' "$KEEPALIVE_LOG"; then fail 'token in log'; fi
passed=$((passed + 1))
assert_eq "$(sed -n 's/^[^ ]* exit=\([0-9]\) .*/\1/p' "$KEEPALIVE_LOG" | head -1)" 0 'log line format'

printf 'keep-claude-login-fresh: %s assertions passed\n' "$passed"
