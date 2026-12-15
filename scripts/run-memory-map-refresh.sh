#!/usr/bin/env bash
# Run the weekly memory map refresh from inside WSL.
#
# Run by the 'Memory Map Refresh' scheduled task, which calls wsl.exe directly (no pwsh
# in between) with this script as the entry point. Arguments are passed through to
# claude-memory-map's scripts/weekly_refresh.py, so --dry-run works.
#
# weekly_refresh.py fetches cloud sessions (read-only), reruns the collector, and when
# public files changed pushes a fresh branch and opens a pull request. It never pushes
# to main. No model is called, so the run spends no tokens and no plan allowance.
#
# The private data the collector reads and writes lives in a state folder outside any
# repository (MEMORY_MAP_STATE, default ~/.local/state/claude-memory-map). Counts and
# ids never reach the log: weekly_refresh.py prints exactly one count-free status line
# and nothing is added to it here.
#
# It shallow-clones claude-memory-map `main` and runs that copy instead of a local
# checkout, so the scheduled run always executes the reviewed main version.
#
# One line per run is appended to the log (UTC timestamp, exit code, output collapsed
# onto one line).
#
# Required setting, with no default: MEMORY_MAP_URL, the repository to clone. Set it in
# ~/.config/wsl-automation/settings.env or the environment (see task-settings.sh and
# config/settings.env.example); when it is missing the run logs a line naming it and
# exits 2.
#
# Optional settings, exported to the collector only when set (it reads them directly):
#   OBSERVE_MEMORY_TRANSCRIPTS, OBSERVE_MEMORY_CLOUD_EVENTS,
#   OBSERVE_MEMORY_DESKTOP_APP_DATA, OBSERVE_MEMORY_CLAUDE_EXPORT
# Each value is SIDE=PATH entries separated by ':'; only a leading ~/ expands.
#
# Environment seams (for tests):
#   MEMORY_MAP_STATE        state folder (default: ~/.local/state/claude-memory-map)
#   MEMORY_MAP_REFRESH_LOG  log file (default: ~/.cache/memory-map-refresh.log)
set -euo pipefail

# Update the checkout from main and re-exec this entry first; see
# update-task-checkout.sh. A weekly run always tries (interval 0).
scripts_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/update-task-checkout.sh
. "$scripts_dir/update-task-checkout.sh"
wsl_automation_task_bootstrap "$scripts_dir/run-memory-map-refresh.sh" 0 300 "$@"
# shellcheck source=scripts/task-settings.sh
. "$scripts_dir/task-settings.sh"

log=${MEMORY_MAP_REFRESH_LOG:-$HOME/.cache/memory-map-refresh.log}
mkdir -p -- "$(dirname -- "$log")"

if ! wsl_automation_require_setting MEMORY_MAP_URL; then
    out='memory map refresh: setting MEMORY_MAP_URL is missing or invalid'
    printf '%s exit=2 %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$out" >>"$log"
    printf '%s\n' "$out"
    exit 2
fi
url=$MEMORY_MAP_URL

# Optional collector settings: read each in a subshell and export only when set.
if v=$(wsl_automation_require_setting OBSERVE_MEMORY_TRANSCRIPTS 2>/dev/null && printf '%s' "$OBSERVE_MEMORY_TRANSCRIPTS"); then
    export OBSERVE_MEMORY_TRANSCRIPTS=$v
fi
if v=$(wsl_automation_require_setting OBSERVE_MEMORY_CLOUD_EVENTS 2>/dev/null && printf '%s' "$OBSERVE_MEMORY_CLOUD_EVENTS"); then
    export OBSERVE_MEMORY_CLOUD_EVENTS=$v
fi
if v=$(wsl_automation_require_setting OBSERVE_MEMORY_DESKTOP_APP_DATA 2>/dev/null && printf '%s' "$OBSERVE_MEMORY_DESKTOP_APP_DATA"); then
    export OBSERVE_MEMORY_DESKTOP_APP_DATA=$v
fi
if v=$(wsl_automation_require_setting OBSERVE_MEMORY_CLAUDE_EXPORT 2>/dev/null && printf '%s' "$OBSERVE_MEMORY_CLAUDE_EXPORT"); then
    export OBSERVE_MEMORY_CLAUDE_EXPORT=$v
fi

state=${MEMORY_MAP_STATE:-$HOME/.local/state/claude-memory-map}
export GIT_TERMINAL_PROMPT=0

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

rc=0
if git clone --quiet --depth 1 -- "$url" "$tmp/claude-memory-map" >/dev/null 2>&1; then
    out=$(python3 -I "$tmp/claude-memory-map/scripts/weekly_refresh.py" --state "$state" "$@" 2>&1) || rc=$?
else
    out='memory map refresh: could not clone claude-memory-map'
    rc=1
fi

# Collapse newlines (dropping a trailing one) so each run is exactly one log line.
one_line=${out//$'\n'/ | }
printf '%s exit=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc" "$one_line" >>"$log"
printf '%s\n' "$out"
exit "$rc"
