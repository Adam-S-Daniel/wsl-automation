#!/usr/bin/env bash
# Keeps the WSL Claude Code login from expiring. Claude Code renews its access
# token (8 hours) on its first API call after expiry and rewrites
# ~/.claude/.credentials.json; nothing else on this machine does, and the AI
# usage collector reads that file and only reports "Claude Code login expired"
# when it is stale. When the token has less than 5 hours left, this makes one
# tiny `claude -p` call so the renewal happens without anyone opening Claude.
#
# Run every 2 hours by the 'Claude Login Keepalive' scheduled task, which calls
# wsl.exe directly. It reads only expiresAt (an epoch-milliseconds number) from
# the credentials file and never prints, copies or sends a token.
#
# Exit codes: 0 fresh, or renewed; 1 no readable credentials or the call did not
# renew the login (an interactive `claude` login is needed); 2 claude is missing.
# One line per run, with no token, goes to stdout and the log.
#
# Usage: keep-claude-login-fresh.sh
#
# Environment seams (for tests):
#   KEEPALIVE_CREDENTIALS  default ~/.claude/.credentials.json
#   KEEPALIVE_CLAUDE       default claude
#   KEEPALIVE_NOW          epoch seconds (default: now)
#   KEEPALIVE_THRESHOLD    seconds of life left below which to renew (default 18000)
#   KEEPALIVE_LOG          default ~/.cache/claude-login-keepalive.log
set -euo pipefail

scripts_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/update-task-checkout.sh
. "$scripts_dir/update-task-checkout.sh"
wsl_automation_task_bootstrap "$scripts_dir/keep-claude-login-fresh.sh" 300 120 "$@"

# The task starts a non-login shell (wsl.exe --exec), whose PATH lacks
# ~/.local/bin, where claude and jq are installed. Append it so system tools win.
PATH="$PATH:$HOME/.local/bin"

credentials=${KEEPALIVE_CREDENTIALS:-$HOME/.claude/.credentials.json}
claude_command=${KEEPALIVE_CLAUDE:-claude}
now=${KEEPALIVE_NOW:-$(date +%s)}
threshold=${KEEPALIVE_THRESHOLD:-18000}
log_file=${KEEPALIVE_LOG:-$HOME/.cache/claude-login-keepalive.log}
log_max_lines=200

finish() {
    local line=$1 code=$2
    printf '%s\n' "$line"
    mkdir -p -- "$(dirname -- "$log_file")"
    printf '%s exit=%s %s\n' "$(wsl_automation_epoch_format "$now" %Y-%m-%dT%H:%M:%SZ)" "$code" "$line" >>"$log_file"
    if (($(wc -l <"$log_file") > log_max_lines)); then
        tail -n "$((log_max_lines / 2))" -- "$log_file" >"$log_file.tmp" && mv -f -- "$log_file.tmp" "$log_file"
    fi
    exit "$code"
}

# expiresAt in epoch seconds, or empty when it cannot be read.
read_expiry() {
    local ms
    ms=$(jq -r '.claudeAiOauth.expiresAt | numbers | floor' "$credentials" 2>/dev/null || true)
    if [[ $ms =~ ^[0-9]+$ ]]; then printf '%s' "$((ms / 1000))"; fi
}

before=$(read_expiry)
if [[ -z $before ]]; then
    finish 'claude login keepalive: no readable login; run claude interactively once' 1
fi
if ((before - now >= threshold)); then
    finish 'claude login keepalive: login still fresh' 0
fi
if ! command -v "$claude_command" >/dev/null 2>&1; then
    finish 'claude login keepalive: claude not found' 2
fi

timeout 120 "$claude_command" -p 'reply ok' --max-turns 1 >/dev/null 2>&1 || true
after=$(read_expiry)
if [[ -n $after ]] && ((after > before)); then
    finish 'claude login keepalive: renewed' 0
fi
finish 'claude login keepalive: call did not renew the login; run claude interactively once' 1
