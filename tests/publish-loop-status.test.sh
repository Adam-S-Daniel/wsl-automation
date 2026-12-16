#!/usr/bin/env bash
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
script="$repository_root/scripts/publish-loop-status.sh"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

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

assert_no_match() {
    [[ ! $1 =~ $2 ]] || fail "$3: '$1' unexpectedly matches '$2'"
    pass
}

# --- Environment: a fixed clock, a private home and no real settings file ------
now=1790000000
export HOME="$test_root/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export XDG_RUNTIME_DIR="$test_root/run"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
export WSL_AUTOMATION_SETTINGS="$test_root/no-such-settings.env"
# The checkout bootstrap has its own test (update-task-checkout.test.sh); mark
# these runs as already re-executed so they test publishing only. The wiring
# check at the end clears this.
export WSL_AUTOMATION_TASK_REEXEC="$script"

# --- A throwaway skills-evals whose loop_status.py is a recording stand-in ------
# It records its arguments and the files beside its stdout target, then prints
# what the environment says: a schema-1 document by default.
fixture="$test_root/skills-evals-src"
mkdir -p "$fixture/scripts"
cat >"$fixture/scripts/loop_status.py" <<'EOF_PY'
import json
import os
import sys

with open(os.environ["STUB_CALLS"], "a", encoding="utf-8") as calls:
    calls.write(" ".join(sys.argv[1:]) + "\n")
with open(os.environ["STUB_ARGV"], "a", encoding="utf-8") as argv_log:
    argv_log.write(json.dumps(sys.argv[1:]) + "\n")
with open(os.environ["STUB_OUTPUT_DIR_LISTING"], "w", encoding="utf-8") as listing:
    listing.write("\n".join(sorted(os.listdir(os.environ["STUB_OUTPUT_DIR"]))) + "\n")
mode = os.environ.get("STUB_MODE", "ok")
if mode == "fail":
    sys.stderr.write("Traceback: /home/someone/secret/path\nloop status: gh auth token failed (1)\n")
    sys.exit(1)
if mode == "bad":
    sys.stdout.write('{"schema": 2}')
elif mode == "text":
    sys.stdout.write("not json")
elif mode == "big":
    sys.stdout.write(json.dumps({"schema": 1, "pad": "x" * 300000}))
else:
    sys.stdout.write(json.dumps({"schema": 1, "marker": os.environ.get("STUB_MARKER", "v1")}))
EOF_PY
git -C "$fixture" init --quiet -b main
git -C "$fixture" add scripts/loop_status.py
git -C "$fixture" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet -m 'fixture'

# --- Settings and paths --------------------------------------------------------
export SKILLS_EVALS_URL="file://$fixture"
export LOOP_STATUS_WORK_DIR="$test_root/work"
export LOOP_STATUS_EXPORT_DIR="$test_root/export"
export LOOP_STATUS_OUTPUT="$test_root/published/loop-status.json"
export LOOP_STATUS_METER_HISTORY="$test_root/meter-history.csv"
export LOOP_STATUS_CHECKOUT="$test_root/state/skills-evals"
export LOOP_STATUS_LOG="$test_root/cache/loop-status.log"
export LOOP_STATUS_NOW=$now
export STUB_CALLS="$test_root/calls"
export STUB_ARGV="$test_root/argv"
export STUB_OUTPUT_DIR="$test_root/published"
export STUB_OUTPUT_DIR_LISTING="$test_root/listing"
mkdir -p "$LOOP_STATUS_EXPORT_DIR" "$STUB_OUTPUT_DIR"
meter="$LOOP_STATUS_EXPORT_DIR/meter-latest.json"
run_record="$LOOP_STATUS_EXPORT_DIR/collector-run.json"

set_meter_age() { # seconds old at the fixed clock
    printf '%s\n' '{"schema":1}' >"$meter"
    touch -d "@$((now - $1))" -- "$meter"
}
set_run_record() { # ran_at this many seconds before the fixed clock; content, not mtime
    printf '{"schema":1,"ran_at":"%s"}\n' "$(date -u -d "@$((now - $1))" +%Y-%m-%dT%H:%M:%SZ)" >"$run_record"
}
call_count() { if [[ -f $STUB_CALLS ]]; then wc -l <"$STUB_CALLS" | tr -d ' '; else echo 0; fi; }
log_count() { if [[ -f $LOOP_STATUS_LOG ]]; then wc -l <"$LOOP_STATUS_LOG" | tr -d ' '; else echo 0; fi; }
last_log() { tail -n 1 "$LOOP_STATUS_LOG"; }
published() { jq -r "$1" "$LOOP_STATUS_OUTPUT"; }

out=''
rc=0
run() {
    rc=0
    out=$(bash "$script" "$@" 2>&1) || rc=$?
}

# --- Each required setting is named when it is missing ---------------------------
set_meter_age 60
for key in LOOP_STATUS_WORK_DIR LOOP_STATUS_EXPORT_DIR LOOP_STATUS_OUTPUT LOOP_STATUS_METER_HISTORY SKILLS_EVALS_URL; do
    rc=0
    out=$(env -u "$key" bash "$script" 2>&1) || rc=$?
    assert_eq "$rc" 2 "a missing $key exits 2"
    assert_match "$out" "$key is not set; set it in ~/.config/wsl-automation/settings.env" "the error names $key and where to set it"
    assert_match "$(last_log)" " exit=2 loop status: setting $key is missing or invalid\$" "the failure for $key is logged with exit 2"
done
rc=0
out=$(env -u LOOP_STATUS_OUTPUT -u LOOP_STATUS_WORK_DIR bash "$script" 2>&1) || rc=$?
assert_match "$(last_log)" ' exit=2 loop status: setting LOOP_STATUS_WORK_DIR LOOP_STATUS_OUTPUT is missing or invalid$' 'every missing setting is named'
assert_eq "$(call_count)" 0 'a missing setting collects nothing'
[[ ! -e $LOOP_STATUS_CHECKOUT ]] || fail 'a missing setting clones nothing'
pass

# The settings file is read too (the task starts with no environment of its own).
cat >"$test_root/settings.env" <<EOF
LOOP_STATUS_WORK_DIR=~/work-from-file
EOF
rc=0
out=$(env -u LOOP_STATUS_WORK_DIR WSL_AUTOMATION_SETTINGS="$test_root/settings.env" bash "$script" 2>&1) || rc=$?
assert_eq "$rc" 0 'a setting from the settings file is used'
assert_eq "$(sed -n 1p "$STUB_CALLS" | sed -E 's/.*--work ([^ ]+) .*/\1/')" "$HOME/work-from-file" 'a ~/ value expands to the home directory'
rm -f -- "$STUB_CALLS" "$LOOP_STATUS_OUTPUT"
rm -rf -- "$LOOP_STATUS_CHECKOUT"

# --- A stale or missing meter-latest.json: exit 0 at once, nothing collected -----
rm -f -- "$meter"
run
assert_eq "$rc" 0 'no collector file at all exits 0'
assert_eq "$out" 'loop status: skipped: neither collector-run.json nor meter-latest.json exists, so the collector is not running' 'no file at all says why'
assert_match "$(last_log)" ' exit=0 loop status: skipped: neither collector-run.json nor meter-latest.json exists' 'the skip is logged'
set_meter_age 901
run
assert_eq "$rc" 0 'a meter-latest.json over 15 minutes old exits 0'
assert_eq "$out" 'loop status: skipped: meter-latest.json is 15 minutes old, so the collector is not running' 'an old meter-latest.json says its age'
set_meter_age 7200
run
assert_eq "$out" 'loop status: skipped: meter-latest.json is 120 minutes old, so the collector is not running' 'a much older file says its age'
assert_eq "$(call_count)" 0 'a skipped run collects nothing'
[[ ! -e $LOOP_STATUS_CHECKOUT && ! -e $LOOP_STATUS_OUTPUT ]] || fail 'a skipped run neither clones nor writes'
pass

# --- The collector's run record: the collector can run with no fresh reading -------
# During a hold on the usage endpoint the collector runs every 5 minutes but
# meter-latest.json stands still (2026-12-10: 126 of 515 runs skipped while it ran).
# collector-run.json is written on every run; the newest of the two signs counts.
# A skip must leave nothing behind, so each case checks the collector was not called.
skips() { # a skipped run: exit 0, the collector not called, and the message given
    run
    assert_eq "$rc" 0 "$2: exits 0"
    assert_eq "$out" "$1" "$2: message"
    assert_eq "$(call_count)" 0 "$2: collects nothing"
}
collects() { # a collecting run: published once; then reset for the next case
    run
    assert_eq "$rc" 0 "$1: exits 0"
    assert_eq "$out" 'loop status: published bytes=29' "$1: publishes"
    assert_eq "$(call_count)" 1 "$1: the collector runs once"
    assert_eq "$(sed -n 1p "$STUB_CALLS")" "collect --work $LOOP_STATUS_WORK_DIR --meter-history $LOOP_STATUS_METER_HISTORY --meter-latest $meter" "$1: the collector gets the same arguments"
    rm -f -- "$STUB_CALLS" "$LOOP_STATUS_OUTPUT"
}
# The defect: a stale meter file with a collector that ran a minute ago.
set_meter_age 7200
set_run_record 60
collects 'a stale meter-latest.json with a fresh run record'
set_run_record 900
collects 'a run record exactly 15 minutes old'
set_run_record 901
skips 'loop status: skipped: collector-run.json is 15 minutes old, so the collector is not running' 'a stale meter and a run record 901 s old'
# The record's CONTENT is the time, never its modification time.
touch -d "@$now" -- "$run_record"
skips 'loop status: skipped: collector-run.json is 15 minutes old, so the collector is not running' 'a run record with a fresh mtime but an old ran_at'
set_run_record 7300
skips 'loop status: skipped: meter-latest.json is 120 minutes old, so the collector is not running' 'both stale: the newer sign is named, here the meter file'
# The newest sign wins in both directions.
set_meter_age 60
set_run_record 7200
collects 'a fresh meter-latest.json with a stale run record'
rm -f -- "$meter"
set_run_record 120
collects 'a run record and no meter-latest.json yet (no reading since the collector began)'
# A record that cannot be trusted counts for nothing: the meter file decides.
set_meter_age 7200
for bad in '{"schema":2,"ran_at":"2026-09-21T14:13:00Z"}' '{"schema":true,"ran_at":"2026-09-21T14:13:00Z"}' \
    '{"schema":1}' '{"schema":1,"ran_at":"2026-09-21T14:13:00"}' '{"schema":1,"ran_at":1790000000}' \
    '{"schema":1,"ran_at":"2026-13-45T99:99:99Z"}' '[1]' 'not json' ''; do
    printf '%s\n' "$bad" >"$run_record"
    skips 'loop status: skipped: meter-latest.json is 120 minutes old, so the collector is not running' "an invalid run record ($bad) with a stale meter"
done
printf '{"schema":1,"ran_at":"%s"}\n' "$(date -u -d "@$((now + 901))" +%Y-%m-%dT%H:%M:%SZ)" >"$run_record"
skips 'loop status: skipped: meter-latest.json is 120 minutes old, so the collector is not running' 'a run record dated over 15 minutes ahead of the clock is no evidence'
printf '{"schema":1,"ran_at":"%s"}\n' "$(date -u -d "@$((now + 900))" +%Y-%m-%dT%H:%M:%SZ)" >"$run_record"
collects 'a run record up to 15 minutes ahead of the clock (clock skew between the two sides)'
rm -f -- "$run_record"
set_meter_age 900
printf '%s\n' 'not json' >"$run_record"
collects 'a fresh meter-latest.json with an invalid run record'
rm -f -- "$run_record" "$STUB_CALLS" "$LOOP_STATUS_OUTPUT"
rm -rf -- "$LOOP_STATUS_CHECKOUT"
# A folder for a record is no record.
mkdir -- "$run_record"
set_meter_age 7200
skips 'loop status: skipped: meter-latest.json is 120 minutes old, so the collector is not running' 'a directory where the run record should be'
rmdir -- "$run_record"
[[ ! -e $LOOP_STATUS_CHECKOUT && ! -e $LOOP_STATUS_OUTPUT ]] || fail 'the skips neither clone nor write'
pass

# --- A fresh meter-latest.json: clone, collect, publish ---------------------------
set_meter_age 900
run
assert_eq "$rc" 0 'a meter-latest.json exactly 15 minutes old still collects'
assert_eq "$out" 'loop status: published bytes=29' 'the run prints one fixed line'
assert_eq "$(published '.schema')" 1 'the output is the schema-1 document'
assert_eq "$(published '.marker')" v1 'the output is what the collector printed'
assert_eq "$(call_count)" 1 'the collector runs once'
assert_eq "$(sed -n 1p "$STUB_CALLS")" "collect --work $LOOP_STATUS_WORK_DIR --meter-history $LOOP_STATUS_METER_HISTORY --meter-latest $meter" 'the collector gets its work folder, the meter history and the meter-latest file'
assert_no_match "$(cat "$STUB_CALLS")" 'claude-settings|claude-projects' 'with neither optional setting set, no Claude flag is passed'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(jq -nc --arg w "$LOOP_STATUS_WORK_DIR" --arg h "$LOOP_STATUS_METER_HISTORY" --arg m "$meter" '["collect","--work",$w,"--meter-history",$h,"--meter-latest",$m]')" 'the argument vector is exactly the three flags with their values'
assert_match "$(cat "$STUB_OUTPUT_DIR_LISTING")" '^\.loop-status\.' 'the document is written to a temporary file beside the output while it runs'
assert_eq "$(ls -A "$STUB_OUTPUT_DIR")" 'loop-status.json' 'no temporary file is left beside the output'
assert_match "$(last_log)" '^2026-09-21T14:13:20Z exit=0 loop status: published bytes=29$' 'the published run is logged with the UTC time'
assert_eq "$([[ -d $LOOP_STATUS_WORK_DIR ]] && echo yes)" yes 'the work folder is created'
[[ -d $LOOP_STATUS_CHECKOUT/.git && -f $LOOP_STATUS_CHECKOUT/scripts/loop_status.py ]] || fail 'the skills-evals checkout is cloned'
pass

# --- Every run is logged, and a missing output folder is created ------------------
assert_eq "$(log_count)" "$(wc -l <"$LOOP_STATUS_LOG" | tr -d ' ')" 'the log is a plain line per run'
rm -rf -- "$STUB_OUTPUT_DIR"
run
assert_eq "$rc" 0 'a missing output folder is created'
assert_eq "$(published '.marker')" v1 'the document lands in the new folder'

# --- The optional Claude flags: each only when its setting is set ------------------
# --claude-settings makes loop_status.py write the Claude Code settings file, so
# it is passed only on the owner's explicit setting; neither has a default. Values
# reach the collector as single arguments (the vector is compared as JSON).
base_vector() {
    jq -nc --arg w "$LOOP_STATUS_WORK_DIR" --arg h "$LOOP_STATUS_METER_HISTORY" --arg m "$meter" \
        '["collect","--work",$w,"--meter-history",$h,"--meter-latest",$m]'
}
vector_with() { # extra arguments (as JSON strings) appended to the base vector
    base_vector | jq -c ". + \$ARGS.positional" --jsonargs "$@"
}
settings_path="$test_root/claude home/it's \$HOME \"q\" ; touch pwned/settings.json"
projects_path="$test_root/claude home/projects \`id\` *"
reset_runs() {
    rm -f -- "$STUB_CALLS" "$STUB_ARGV" "$LOOP_STATUS_OUTPUT"
    set_meter_age 0
}
logged_before=$(log_count)

reset_runs
LOOP_STATUS_CLAUDE_SETTINGS=$settings_path run
assert_eq "$rc" 0 'only LOOP_STATUS_CLAUDE_SETTINGS set: publishes'
assert_eq "$out" 'loop status: published bytes=29' 'only LOOP_STATUS_CLAUDE_SETTINGS set: the output line is unchanged'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(vector_with '"--claude-settings"' "$(jq -nc --arg v "$settings_path" '$v')")" 'only LOOP_STATUS_CLAUDE_SETTINGS set: just --claude-settings, the path as one argument'

reset_runs
LOOP_STATUS_CLAUDE_PROJECTS=$projects_path run
assert_eq "$rc" 0 'only LOOP_STATUS_CLAUDE_PROJECTS set: publishes'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(vector_with '"--claude-projects"' "$(jq -nc --arg v "$projects_path" '$v')")" 'only LOOP_STATUS_CLAUDE_PROJECTS set: just --claude-projects, the path as one argument'

reset_runs
LOOP_STATUS_CLAUDE_SETTINGS=$settings_path LOOP_STATUS_CLAUDE_PROJECTS=$projects_path run
assert_eq "$rc" 0 'both set: publishes'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(vector_with '"--claude-settings"' "$(jq -nc --arg v "$settings_path" '$v')" '"--claude-projects"' "$(jq -nc --arg v "$projects_path" '$v')")" 'both set: both flags with their paths, after the three flags'
[[ ! -e $test_root/pwned ]] || fail 'a value is never run as shell'
assert_eq "$(call_count)" 1 'both set: the collector runs once'
assert_eq "$(log_count)" $((logged_before + 3)) 'each of the three runs logs one line and the settings add none'
assert_match "$(last_log)" ' exit=0 loop status: published bytes=29$' 'the log line of a run with both set is the usual one'

# The settings file supplies them too, with ~/ expanded (the task has no environment).
reset_runs
cat >"$test_root/optional.env" <<'EOF_ENV'
LOOP_STATUS_CLAUDE_SETTINGS=~/.claude/settings.json
LOOP_STATUS_CLAUDE_PROJECTS=~/.claude/projects
EOF_ENV
WSL_AUTOMATION_SETTINGS="$test_root/optional.env" run
assert_eq "$rc" 0 'both set in the settings file: publishes'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(vector_with '"--claude-settings"' "$(jq -nc --arg v "$HOME/.claude/settings.json" '$v')" '"--claude-projects"' "$(jq -nc --arg v "$HOME/.claude/projects" '$v')")" 'a ~/ value from the settings file expands to the home directory'

# Unset (and empty) is today's behavior: no flag, no new output, no new log text.
reset_runs
LOOP_STATUS_CLAUDE_SETTINGS='' LOOP_STATUS_CLAUDE_PROJECTS='' run
assert_eq "$rc" 0 'both empty: publishes'
assert_eq "$out" 'loop status: published bytes=29' 'both empty: the output is the usual one line'
assert_eq "$(tail -n 1 "$STUB_ARGV" | jq -c .)" "$(base_vector)" 'both empty: no Claude flag'
assert_no_match "$(cat "$LOOP_STATUS_LOG")" 'claude|CLAUDE' 'no log line ever names the optional settings'
reset_runs

# --- The checkout is refreshed at most every 15 minutes --------------------------
printf '%s\n' '# changed' >>"$fixture/scripts/loop_status.py"
git -C "$fixture" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet -am 'second'
second=$(git -C "$fixture" rev-parse HEAD)
head_of_checkout() { git -C "$LOOP_STATUS_CHECKOUT" rev-parse HEAD; }
t=$((now + 899))
set_meter_age 0
touch -d "@$t" -- "$meter"
LOOP_STATUS_NOW=$t run
assert_eq "$rc" 0 'a run inside the refresh window publishes'
assert_eq "$(head_of_checkout | cut -c1-7)" "$(git -C "$fixture" rev-parse HEAD~1 | cut -c1-7)" 'no fetch within 15 minutes of the last refresh'
t=$((now + 900))
touch -d "@$t" -- "$meter"
LOOP_STATUS_NOW=$t run
assert_eq "$rc" 0 'a run after the refresh window publishes'
assert_eq "$(head_of_checkout)" "$second" 'the checkout is fast-forwarded after 15 minutes'

# A refresh that fails keeps the old checkout and still publishes; the URL is not guessed.
git -C "$fixture" mv scripts/loop_status.py scripts/loop_status.moved
git -C "$fixture" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet -am 'third'
t=$((now + 1800))
touch -d "@$t" -- "$meter"
LOOP_STATUS_NOW=$t SKILLS_EVALS_URL="file://$test_root/does-not-exist" run
assert_eq "$rc" 0 'a failed refresh keeps the existing checkout and publishes'
assert_eq "$(head_of_checkout)" "$second" 'a failed refresh leaves the checkout alone'
# Refreshed from the fixture's new head, the collector is gone: that fails by name.
t=$((now + 2700))
touch -d "@$t" -- "$meter"
LOOP_STATUS_NOW=$t run
assert_eq "$rc" 1 'a checkout without loop_status.py fails'
assert_eq "$out" 'loop status: the skills-evals checkout has no scripts/loop_status.py' 'the missing collector is named'
git -C "$fixture" reset --quiet --hard HEAD~1
t=$((now + 3600))
touch -d "@$t" -- "$meter"
LOOP_STATUS_NOW=$t run
assert_eq "$rc" 0 'the next refresh recovers'

# --- A clone that cannot happen fails with a fixed message ------------------------
rm -rf -- "$LOOP_STATUS_CHECKOUT"
touch -d "@$now" -- "$meter"
SKILLS_EVALS_URL="file://$test_root/does-not-exist" run
assert_eq "$rc" 1 'a failed clone exits 1'
assert_eq "$out" 'loop status: could not clone skills-evals' 'a failed clone says so'
[[ ! -e $LOOP_STATUS_CHECKOUT ]] || fail 'a failed clone leaves no half checkout'
pass

# --- A failed or invalid collection keeps the previous file ---------------------
run
assert_eq "$rc" 0 'the checkout is cloned again'
before=$(cat "$LOOP_STATUS_OUTPUT")
STUB_MODE=fail run
assert_eq "$rc" 1 'a failed collection exits 1'
assert_eq "$out" 'loop status: collection failed (exit 1): gh auth token failed (1)' 'only the collector fixed message is reported'
assert_no_match "$(cat "$LOOP_STATUS_LOG")" 'someone|Traceback' 'nothing but the fixed message reaches the log'
assert_eq "$(cat "$LOOP_STATUS_OUTPUT")" "$before" 'a failed collection keeps the previous file'
STUB_MODE=bad run
assert_eq "$rc" 1 'a document that is not schema 1 exits 1'
assert_eq "$out" 'loop status: the collection is not a schema 1 document' 'the schema failure is named'
STUB_MODE=text run
assert_eq "$rc" 1 'text that is not JSON exits 1'
STUB_MODE=big run
assert_eq "$rc" 1 'a document over 256 KB exits 1'
assert_match "$out" "^loop status: the document is [0-9]+ bytes, over the reader's limit of 262144\$" 'the size limit is named'
assert_eq "$(cat "$LOOP_STATUS_OUTPUT")" "$before" 'an invalid document keeps the previous file'
assert_eq "$(ls -A "$STUB_OUTPUT_DIR")" 'loop-status.json' 'no temporary file is left after a failure'

# --- The output is renamed into place from its own folder -------------------------
real_mv=$(command -v mv)
mkdir -p "$test_root/mv-bin"
cat >"$test_root/mv-bin/mv" <<EOF_STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>"$test_root/mv-calls"
exec $real_mv "\$@"
EOF_STUB
chmod +x "$test_root/mv-bin/mv"
PATH="$test_root/mv-bin:$PATH" run
assert_eq "$rc" 0 'a run with a recording mv publishes'
mv_call=$(tail -n 1 "$test_root/mv-calls")
assert_match "$mv_call" "^-f -- $STUB_OUTPUT_DIR/\\.loop-status\\.[A-Za-z0-9]+ $LOOP_STATUS_OUTPUT\$" 'the temporary file sits in the output folder and is renamed over the output'

# --- A new document replaces the old one -----------------------------------------
STUB_MARKER=v2 run
assert_eq "$(published '.marker')" v2 'the next good run replaces the file'

# --- One run at a time -------------------------------------------------------------
lock="$XDG_RUNTIME_DIR/loop-status-publish-${UID}.lock"
before=$(call_count)
(
    exec 8>"$lock"
    flock -n 8
    run
    assert_eq "$rc" 1 'a run while another holds the lock exits 1'
    assert_eq "$out" 'loop status: another loop status publish is already running' 'the held lock is named'
    assert_eq "$(call_count)" "$before" 'a locked-out run collects nothing'
)
pass

# --- A missing dependency is named ------------------------------------------------
nogit="$test_root/nogit"
mkdir -p "$nogit"
for tool in bash dirname date stat mkdir wc tail printf cat; do
    path=$(command -v "$tool" || true)
    if [[ -n $path ]]; then ln -sf "$path" "$nogit/$tool"; fi
done
rc=0
out=$(PATH="$nogit" bash "$script" 2>&1) || rc=$?
assert_eq "$rc" 1 'no git exits 1'
assert_eq "$out" 'loop status: missing dependency git' 'the missing dependency is named'

# --- An argument is refused ---------------------------------------------------------
run --dry-run
assert_eq "$rc" 2 'an argument exits 2'
assert_match "$out" '^usage: publish-loop-status\.sh$' 'the usage line is printed'

# --- The entry updates its checkout first: every 240 s, within 120 s ----------------
mkdir -p "$test_root/bootstrap-bin"
export BOOTSTRAP_CALLS="$test_root/bootstrap-calls"
cat >"$test_root/bootstrap-bin/wslpath" <<'EOF_STUB'
#!/usr/bin/env bash
printf '%s\n' "$2"
EOF_STUB
# Record only the bootstrap; the publisher's own timeout calls run for real.
real_timeout=$(command -v timeout)
cat >"$test_root/bootstrap-bin/timeout" <<EOF_STUB
#!/usr/bin/env bash
if [[ \${*: -1} == -UpdateOnly ]]; then
    printf '%s\\n' "\$*" >>"\$BOOTSTRAP_CALLS"
    exit 0
fi
exec $real_timeout "\$@"
EOF_STUB
chmod +x "$test_root/bootstrap-bin/"*
t=$((now + 4000))
touch -d "@$t" -- "$meter"
bootstrap_run() {
    rc=0
    out=$(env -u WSL_AUTOMATION_TASK_REEXEC PATH="$test_root/bootstrap-bin:$PATH" \
        WSL_AUTOMATION_UPDATE_STAMP="$test_root/state/stamp" WSL_AUTOMATION_NOW="$1" \
        LOOP_STATUS_NOW=$t bash "$script" 2>&1) || rc=$?
}
bootstrap_run "$t"
assert_eq "$rc" 0 'a bootstrapped run still publishes'
assert_match "$out" '^loop status: published' 'the bootstrapped run reaches the publisher'
assert_match "$(sed -n 1p "$BOOTSTRAP_CALLS")" '^--kill-after=5s 120s .*pwsh\.exe -NoProfile -File .*/scripts/update-task-checkout\.ps1 -UpdateOnly$' 'the job updates through the shared updater within 120 s'
bootstrap_run $((t + 239))
assert_eq "$(wc -l <"$BOOTSTRAP_CALLS" | tr -d ' ')" 1 'the job skips the update within 240 s of the last attempt'
bootstrap_run $((t + 240))
assert_eq "$(wc -l <"$BOOTSTRAP_CALLS" | tr -d ' ')" 2 'the job updates again after 240 s'

printf 'PASS: %s assertions\n' "$passed"
