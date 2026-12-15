#!/usr/bin/env bash
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
script="$repository_root/scripts/run-memory-map-refresh.sh"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

# Stub only the Windows bootstrap; no real checkout or Windows process is touched.
mkdir -p "$test_root/bin"
export BOOTSTRAP_CALLS="$test_root/bootstrap-calls"
export TIMEOUT_CALLS="$test_root/timeout-calls"
cat >"$test_root/bin/wslpath" <<'EOF_STUB'
#!/usr/bin/env bash
printf '%s\n' "$2"
EOF_STUB
cat >"$test_root/bin/pwsh.exe" <<'EOF_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$BOOTSTRAP_CALLS"
exit "${BOOTSTRAP_EXIT:-0}"
EOF_STUB
cat >"$test_root/bin/timeout" <<'EOF_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TIMEOUT_CALLS"
if [[ ${TIMEOUT_EXIT:-0} != 0 ]]; then exit "$TIMEOUT_EXIT"; fi
shift 2
exec "$@"
EOF_STUB
chmod +x "$test_root/bin/"*
export PATH="$test_root/bin:$PATH"

# Never read the real settings file: point it at one that does not exist.
export WSL_AUTOMATION_SETTINGS="$test_root/no-such-settings.env"
# Keep the bootstrap's attempt stamp out of the real home directory.
export WSL_AUTOMATION_UPDATE_STAMP="$test_root/state/checkout-update.stamp"

# The assertions must not inherit values from the caller.
unset OBSERVE_MEMORY_TRANSCRIPTS OBSERVE_MEMORY_CLOUD_EVENTS \
    OBSERVE_MEMORY_DESKTOP_APP_DATA OBSERVE_MEMORY_CLAUDE_EXPORT MEMORY_MAP_STATE
export HOME="$test_root/home"
mkdir -p "$HOME"

passed=0

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

pass() {
    passed=$((passed + 1))
}

assert_eq() {
    [[ $1 == "$2" ]] || fail "$3: expected '$2', got '$1'"
    pass
}

assert_match() {
    [[ $1 =~ $2 ]] || fail "$3: '$1' does not match '$2'"
    pass
}

# A throwaway claude-memory-map whose refresh script prints one line, records its
# argv and the OBSERVE_MEMORY_* environment it saw, and exits with an env-controlled code.
fixture="$test_root/claude-memory-map-src"
mkdir -p "$fixture/scripts"
cat >"$fixture/scripts/weekly_refresh.py" <<'EOF'
import os
import sys

with open(os.environ["STUB_RECORD"], "w") as record:
    record.write("args:" + " ".join(sys.argv[1:]) + "\n")
    for key in (
        "OBSERVE_MEMORY_TRANSCRIPTS",
        "OBSERVE_MEMORY_CLOUD_EVENTS",
        "OBSERVE_MEMORY_DESKTOP_APP_DATA",
        "OBSERVE_MEMORY_CLAUDE_EXPORT",
    ):
        record.write(key + ":" + os.environ.get(key, "UNSET") + "\n")
print(os.environ.get("STUB_OUTPUT", "stub ok").replace("\\n", "\n"))
sys.exit(int(os.environ.get("STUB_EXIT", "0")))
EOF
git -C "$fixture" init --quiet
git -C "$fixture" add scripts/weekly_refresh.py
git -C "$fixture" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet -m 'fixture'

export MEMORY_MAP_URL="file://$fixture"
log_file="$test_root/cache/memory-map-refresh.log"
export MEMORY_MAP_REFRESH_LOG="$log_file"
export STUB_RECORD="$test_root/record"

line_count() {
    if [[ -f $log_file ]]; then wc -l <"$log_file" | tr -d ' '; else echo 0; fi
}

# Success: --dry-run and --state reach the script, optional settings stay unset, one log line.
rc=0
out=$(bash "$script" --dry-run 2>&1) || rc=$?
assert_eq "$rc" 0 'exit code on success'
assert_eq "$out" 'stub ok' 'stdout is exactly the status line'
record=$(<"$STUB_RECORD")
assert_match "$record" "args:--state $HOME/.local/state/claude-memory-map --dry-run"$'\n' '--state defaults under ~/.local/state and --dry-run passes through'
for key in OBSERVE_MEMORY_TRANSCRIPTS OBSERVE_MEMORY_CLOUD_EVENTS OBSERVE_MEMORY_DESKTOP_APP_DATA OBSERVE_MEMORY_CLAUDE_EXPORT; do
    assert_match "$record" "$key:UNSET" "$key is not exported when unset"
done
assert_eq "$(line_count)" 1 'one log line after the first run'
assert_match "$(sed -n 1p "$log_file")" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z exit=0 stub ok$' 'success log line format'

# MEMORY_MAP_STATE overrides the state folder.
rc=0
MEMORY_MAP_STATE="$test_root/custom-state" bash "$script" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" 0 'exit code with a custom state folder'
assert_match "$(<"$STUB_RECORD")" "args:--state $test_root/custom-state"$'\n' 'MEMORY_MAP_STATE is passed as --state'
assert_eq "$(line_count)" 2 'custom-state run adds one log line'

# Optional settings from the environment are exported.
rc=0
OBSERVE_MEMORY_TRANSCRIPTS='wsl=/a:windows=/b' OBSERVE_MEMORY_CLAUDE_EXPORT='/c' bash "$script" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" 0 'exit code with optional settings'
record=$(<"$STUB_RECORD")
assert_match "$record" 'OBSERVE_MEMORY_TRANSCRIPTS:wsl=/a:windows=/b' 'transcripts setting is exported'
assert_match "$record" 'OBSERVE_MEMORY_CLAUDE_EXPORT:/c' 'export setting is exported'
assert_match "$record" 'OBSERVE_MEMORY_CLOUD_EVENTS:UNSET' 'unset cloud events stays unset'
assert_match "$record" 'OBSERVE_MEMORY_DESKTOP_APP_DATA:UNSET' 'unset desktop data stays unset'

# Optional settings from the settings file are exported too; ~/ at the start expands.
printf 'MEMORY_MAP_URL=file://%s\nOBSERVE_MEMORY_CLOUD_EVENTS=~/events\nOBSERVE_MEMORY_DESKTOP_APP_DATA=wsl=~/x:windows=/y\n' "$fixture" >"$test_root/settings.env"
rc=0
env -u MEMORY_MAP_URL WSL_AUTOMATION_SETTINGS="$test_root/settings.env" bash "$script" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" 0 'settings file supplies the URL and optional keys'
record=$(<"$STUB_RECORD")
assert_match "$record" "OBSERVE_MEMORY_CLOUD_EVENTS:$HOME/events" 'a leading ~/ expands'
assert_match "$record" 'OBSERVE_MEMORY_DESKTOP_APP_DATA:wsl=~/x:windows=/y' 'only a leading ~/ expands'
assert_match "$record" 'OBSERVE_MEMORY_TRANSCRIPTS:UNSET' 'a key absent from the file stays unset'

# A nonzero exit propagates and is logged.
before=$(line_count)
rc=0
STUB_EXIT=3 bash "$script" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" 3 'nonzero exit propagates'
assert_match "$(tail -n 1 "$log_file")" ' exit=3 ' 'nonzero exit is logged'
assert_eq "$(line_count)" $((before + 1)) 'a failing run adds exactly one log line'

# Multi-line output is logged on one line.
before=$(line_count)
STUB_OUTPUT='first\nsecond\nthird' bash "$script" >/dev/null 2>&1 || true
assert_eq "$(line_count)" $((before + 1)) 'multi-line output adds exactly one log line'
assert_match "$(tail -n 1 "$log_file")" 'first \| second \| third$' 'multi-line output is collapsed with |'

# An unreachable URL gives exit 1 and a logged message.
rc=0
out=$(MEMORY_MAP_URL="file://$test_root/does-not-exist" bash "$script" 2>&1) || rc=$?
assert_eq "$rc" 1 'clone failure exits 1'
assert_eq "$out" 'memory map refresh: could not clone claude-memory-map' 'clone failure message on stdout'
assert_match "$(tail -n 1 "$log_file")" ' exit=1 memory map refresh: could not clone claude-memory-map$' 'clone failure is logged'

# One bootstrap per run, with the always-try interval and 300 s deadline.
runs=$(line_count)
assert_eq "$(wc -l <"$BOOTSTRAP_CALLS" | tr -d ' ')" "$runs" 'bootstrap executes once per run'
assert_eq "$(sed -n 1p "$TIMEOUT_CALLS")" "--kill-after=5s 300s $test_root/bin/pwsh.exe -NoProfile -File $repository_root/scripts/update-task-checkout.ps1 -UpdateOnly" 'bootstrap deadline and arguments'

# A failed bootstrap still runs the refresh and preserves its status.
rc=0
out=$(BOOTSTRAP_EXIT=1 STUB_EXIT=3 bash "$script" 2>&1) || rc=$?
assert_eq "$rc" 3 'bootstrap failure preserves refresh exit'
assert_match "$out" 'WARNING: checkout bootstrap unavailable' 'bootstrap failure warns'

# --- MEMORY_MAP_URL is a required setting with no fallback --------------------------------
before=$(line_count)
rc=0
out=$(env -u MEMORY_MAP_URL bash "$script" --dry-run 2>&1) || rc=$?
assert_eq "$rc" 2 'a missing MEMORY_MAP_URL exits 2'
assert_match "$out" 'MEMORY_MAP_URL is not set; set it in ~/.config/wsl-automation/settings.env' 'the error names the key and where to set it'
assert_match "$out" 'memory map refresh: setting MEMORY_MAP_URL is missing or invalid' 'the failure is reported on stdout'
[[ $out != *'could not clone'* ]] || fail 'a missing MEMORY_MAP_URL must not reach the clone'
pass
assert_match "$(tail -n 1 "$log_file")" ' exit=2 memory map refresh: setting MEMORY_MAP_URL is missing or invalid$' 'the failure is logged with exit 2 and names the key'
assert_eq "$(line_count)" $((before + 1)) 'the failure adds exactly one log line'
[[ $(tail -n 1 "$log_file") != *"$test_root"* ]] || fail 'the log line must not hold a path'
pass

printf 'PASS: %s assertions\n' "$passed"
