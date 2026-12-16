#!/usr/bin/env bash
# Publishes the eval loop's status file: runs skills-evals' scripts/loop_status.py
# `collect` and writes the schema-1 document it prints to one file, which the
# AI Usage dashboard's collector reads (its `loopStatus.file`) instead of running
# that script itself.
#
# Run every 5 minutes by the 'Loop Status Publish' scheduled task, which starts
# wsl.exe through conhost --headless. The task is registered only by its own
# script, register-loop-status-task.ps1 (per user, no elevated prompt), never by
# register-tasks.ps1: it is for a machine that also runs the AI Usage
# collector, and every other install is unaffected by this file.
#
# It first updates the shared task checkout from main and re-execs itself
# (update-task-checkout.sh), at most once every 4 minutes and within 120
# seconds, like every task entry. It then keeps a persistent checkout of
# skills-evals (a depth-1 clone under ~/.local/state, refreshed at most every 15
# minutes) and runs loop_status.py from it, with a work folder of its own, so
# the scheduled run executes the reviewed main version and never a feature
# branch of a local checkout.
#
# The collector tells this job it is running by two files in LOOP_STATUS_EXPORT_DIR:
# collector-run.json, written on EVERY run ({"schema": 1, "ran_at": <UTC time>};
# ai-usage-dashboard docs/ports/collector-run.md), and meter-latest.json (the
# account's usage meters), written only on a run that got a reading. The newest
# sign of life counts: ran_at from the content of collector-run.json, and the
# modification time of meter-latest.json (a collector that predates the run record
# writes only that one). When even the newest is more than 15 minutes old, or both
# are missing, the collector is not running, nobody reads the card, and the run
# exits 0 at once without collecting. meter-latest.json alone is not enough: while
# the usage endpoint holds the collector off for hours, the collector runs every
# 5 minutes and that file stands still (2026-12-10: 126 of 515 runs were skipped
# while it ran). The collection still runs then, on a meter reading the status
# document marks as too old to trust.
#
# The output is written to a temporary file in the output file's own folder and
# renamed over it, so a reader never sees a half-written file, and only after
# the document parses as schema 1 and fits the reader's 256 KB limit. A failed
# run leaves the previous file in place; the page marks it stale on its own.
#
# Two optional settings carry loop_status.py's remaining flags (skills-evals#1265
# phase 2 step 6): LOOP_STATUS_CLAUDE_SETTINGS (a Claude Code settings.json, passed
# as --claude-settings) and LOOP_STATUS_CLAUDE_PROJECTS (the ~/.claude/projects
# folder, passed as --claude-projects). Each is passed only when set, and each
# alone; with neither set the command is what it was and nothing new is logged.
# --claude-settings makes loop_status.py WRITE that file (it sets one key,
# subagentPromptCacheTtl, atomically), and only one process may write Claude
# Code's settings.json. So set LOOP_STATUS_CLAUDE_SETTINGS only once the AI Usage
# collector's own loopStatus command no longer runs; while both run, leave it
# unset. --claude-projects only reads transcripts, so it is safe at any time.
# There is no default for either: the paths name the owner's own files.
#
# Time budget (the task's limit is 5 minutes): the checkout update at most 125
# seconds, a depth-1 clone or fetch 45, the collection 115.
#
# One line per run is appended to the log (UTC time, exit code and a fixed
# status phrase): numbers and fixed text only, so nothing from the status
# document reaches a log or stdout.
#
# Required settings, none with a default: LOOP_STATUS_WORK_DIR (the collector's
# work folder), LOOP_STATUS_EXPORT_DIR (the folder the AI Usage collector exports
# meter-latest.json to), LOOP_STATUS_OUTPUT (the status file to write),
# LOOP_STATUS_METER_HISTORY (the meter history CSV the forecast reads) and
# SKILLS_EVALS_URL (the skills-evals repository). Set them in
# ~/.config/wsl-automation/settings.env or the environment (see task-settings.sh
# and config/settings.env.example); when any is missing the run logs a line
# naming it and exits 2.
#
# Exit codes: 0 published, or skipped because the collector is not running;
# 1 the checkout or the collection failed or produced an invalid document;
# 2 a required setting is missing.
#
# Environment seams (for tests):
#   LOOP_STATUS_CHECKOUT  skills-evals checkout (default ~/.local/state/wsl-automation/loop-status/skills-evals)
#   LOOP_STATUS_LOG       log file (default ~/.cache/loop-status.log)
#   LOOP_STATUS_NOW       epoch seconds (default: now); ages and the log time
set -euo pipefail

# Update the checkout from main and re-exec this entry first: at most every
# 240 seconds, bounded to 120 seconds. See update-task-checkout.sh.
scripts_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/update-task-checkout.sh
. "$scripts_dir/update-task-checkout.sh"
wsl_automation_task_bootstrap "$scripts_dir/publish-loop-status.sh" 240 120 "$@"
# shellcheck source=scripts/task-settings.sh
. "$scripts_dir/task-settings.sh"

# The task starts a non-login shell (wsl.exe --exec), whose PATH lacks
# ~/.local/bin, where gh may be installed. Append it so system tools still win.
PATH="$PATH:$HOME/.local/bin"

# Never wait on a credential prompt: the task runs with no one to answer it.
export GIT_TERMINAL_PROMPT=0

readonly collector_max_age=900
readonly refresh_every=900
readonly refresh_timeout=45
readonly collect_timeout=115
readonly max_output_bytes=262144
readonly log_max_lines=6000

if (($#)); then
    printf '%s\n' 'usage: publish-loop-status.sh' >&2
    exit 2
fi

checkout=${LOOP_STATUS_CHECKOUT:-$HOME/.local/state/wsl-automation/loop-status/skills-evals}
log_file=${LOOP_STATUS_LOG:-$HOME/.cache/loop-status.log}
now=${LOOP_STATUS_NOW:-$(date +%s)}
timestamp=$(wsl_automation_epoch_format "$now" %Y-%m-%dT%H:%M:%SZ)

log_line() {
    mkdir -p -- "$(dirname -- "$log_file")"
    printf '%s exit=%s %s\n' "$timestamp" "$2" "$1" >>"$log_file"
    # Keep only the most recent lines (about ten days at one line per run).
    if (($(wc -l <"$log_file") > log_max_lines)); then
        tail -n "$((log_max_lines / 2))" -- "$log_file" >"$log_file.tmp" && mv -f -- "$log_file.tmp" "$log_file"
    fi
}

# Print one status line and log it, then exit with the code ($1 = line, $2 = code).
finish() {
    printf '%s\n' "$1"
    log_line "$1" "$2"
    exit "$2"
}

# Every required setting is checked, and each one that is missing is named.
missing=()
for key in LOOP_STATUS_WORK_DIR LOOP_STATUS_EXPORT_DIR LOOP_STATUS_OUTPUT LOOP_STATUS_METER_HISTORY SKILLS_EVALS_URL; do
    wsl_automation_require_setting "$key" || missing+=("$key")
done
if ((${#missing[@]})); then
    finish "loop status: setting ${missing[*]} is missing or invalid" 2
fi
# The optional settings (see the header). A missing one means "not enabled" and
# is not an error; they are read in subshells so a lone one never leaks. Each
# value reaches the collector as one argument of an array, never in a shell string.
optional_flags=()
for optional in 'LOOP_STATUS_CLAUDE_SETTINGS --claude-settings' 'LOOP_STATUS_CLAUDE_PROJECTS --claude-projects'; do
    read -r optional_key optional_flag <<<"$optional"
    if optional_value=$(wsl_automation_require_setting "$optional_key" 2>/dev/null && printf '%s' "${!optional_key}"); then
        optional_flags+=("$optional_flag" "$optional_value")
    fi
done
work_dir=$LOOP_STATUS_WORK_DIR
meter_latest=${LOOP_STATUS_EXPORT_DIR%/}/meter-latest.json
collector_run=${LOOP_STATUS_EXPORT_DIR%/}/collector-run.json
output=$LOOP_STATUS_OUTPUT
meter_history=$LOOP_STATUS_METER_HISTORY
url=$SKILLS_EVALS_URL
output_dir=$(dirname -- "$output")

for dependency in git flock python3 mktemp timeout; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        finish "loop status: missing dependency $dependency" 1
    fi
done

# Print the epoch seconds of ran_at in the collector's run record ($1), or fail when
# the file is missing, unreadable or not a schema 1 record.
collector_run_epoch() {
    python3 -c '
import calendar
import json
import re
import sys
import time

try:
    with open(sys.argv[1], "rb") as handle:
        document = json.loads(handle.read(4096).decode("utf-8"))
    ran_at = document["ran_at"]
    schema = document["schema"]
    if type(schema) is not int or schema != 1:
        sys.exit(1)
    if not isinstance(ran_at, str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", ran_at):
        sys.exit(1)
    print(calendar.timegm(time.strptime(ran_at, "%Y-%m-%dT%H:%M:%SZ")))
except (OSError, ValueError, KeyError, TypeError):
    sys.exit(1)
' "$1"
}

# Skip at once when the collector is not running: nobody reads the card. The newest
# of two signs counts, so a hold on the collector's usage reading (which freezes
# meter-latest.json) does not read as a stopped collector.
meter_time=$(wsl_automation_file_mtime "$meter_latest" 2>/dev/null) || meter_time=''
run_time=$(collector_run_epoch "$collector_run" 2>/dev/null) || run_time=''
# A record dated more than the allowed age ahead of this clock is no evidence.
if [[ -n $run_time ]] && ((run_time > now + collector_max_age)); then
    run_time=''
fi
if [[ -z $meter_time && -z $run_time ]]; then
    finish 'loop status: skipped: neither collector-run.json nor meter-latest.json exists, so the collector is not running' 0
fi
alive_time=$meter_time
alive_file=meter-latest.json
if [[ -n $run_time ]] && { [[ -z $alive_time ]] || ((run_time > alive_time)); }; then
    alive_time=$run_time
    alive_file='collector-run.json'
fi
alive_age=$((now - alive_time))
if ((alive_age > collector_max_age)); then
    finish "loop status: skipped: $alive_file is $((alive_age / 60)) minutes old, so the collector is not running" 0
fi

# One run at a time. A held lock means the previous run is still going: say so
# and let it finish, without stacking a second collection behind it.
runtime_dir="${XDG_RUNTIME_DIR:-}"
if [[ -z $runtime_dir && -d /run/user/$UID && -w /run/user/$UID ]]; then
    runtime_dir="/run/user/$UID"
fi
runtime_dir="${runtime_dir:-/tmp}"
if [[ ! -d $runtime_dir || ! -w $runtime_dir ]]; then
    finish 'loop status: no writable per-user runtime directory' 1
fi
exec 9>"$runtime_dir/loop-status-publish-${UID}.lock"
if ! flock -n 9; then
    finish 'loop status: another loop status publish is already running' 1
fi

# --- The skills-evals checkout: clone once, refresh at most every 15 minutes ---
marker="$checkout/.git/loop-status-refreshed"
if [[ ! -d $checkout/.git ]]; then
    mkdir -p -- "$(dirname -- "$checkout")"
    if ! timeout --kill-after=5 "$refresh_timeout" git clone --quiet --depth 1 -- "$url" "$checkout" >/dev/null 2>&1; then
        rm -rf -- "$checkout"
        finish 'loop status: could not clone skills-evals' 1
    fi
    : >"$marker"
    wsl_automation_touch_epoch "$now" "$marker"
else
    marker_time=0
    marker_time=$(wsl_automation_file_mtime "$marker") || marker_time=0
    if ((now - marker_time >= refresh_every || now < marker_time)); then
        # A failed refresh keeps the checkout as it is; the next run tries again.
        git -C "$checkout" remote set-url origin "$url" >/dev/null 2>&1 || true
        if timeout --kill-after=5 "$refresh_timeout" git -C "$checkout" fetch --quiet --depth 1 origin HEAD >/dev/null 2>&1 &&
            git -C "$checkout" reset --quiet --hard FETCH_HEAD >/dev/null 2>&1; then
            : >"$marker"
            wsl_automation_touch_epoch "$now" "$marker"
        fi
    fi
fi
collector="$checkout/scripts/loop_status.py"
if [[ ! -f $collector ]]; then
    finish 'loop status: the skills-evals checkout has no scripts/loop_status.py' 1
fi

# --- Collect into a temporary file next to the output, then rename ---------------
mkdir -p -- "$output_dir" "$work_dir"
temporary=$(mktemp "$output_dir/.loop-status.XXXXXX")
errors=$(mktemp "${runtime_dir%/}/loop-status-errors.XXXXXX")
trap 'rm -f -- "$temporary" "$errors"' EXIT

rc=0
timeout --kill-after=5 "$collect_timeout" python3 "$collector" collect \
    --work "$work_dir" --meter-history "$meter_history" --meter-latest "$meter_latest" \
    ${optional_flags[@]+"${optional_flags[@]}"} \
    >"$temporary" 2>"$errors" || rc=$?
if ((rc != 0)); then
    # loop_status.py's own messages are fixed text ("loop status: ..."); nothing else is logged.
    reason=$(grep -m1 '^loop status: ' "$errors" || true)
    reason=${reason#loop status: }
    finish "loop status: collection failed (exit $rc)${reason:+: ${reason:0:200}}" 1
fi

size=$(wc -c <"$temporary" | tr -d ' ')
if ((size > max_output_bytes)); then
    finish "loop status: the document is $size bytes, over the reader's limit of $max_output_bytes" 1
fi
if ! python3 -c 'import json, sys; d = json.load(open(sys.argv[1], encoding="utf-8")); sys.exit(0 if isinstance(d, dict) and d.get("schema") == 1 else 1)' "$temporary" >/dev/null 2>&1; then
    finish 'loop status: the collection is not a schema 1 document' 1
fi

# mktemp makes the file private; the reader may be another account's process.
chmod 644 -- "$temporary"
mv -f -- "$temporary" "$output"
finish "loop status: published bytes=$size" 0
