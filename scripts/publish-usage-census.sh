#!/usr/bin/env bash
# Publish the daily usage census from inside WSL.
#
# Run by the 'Usage Census Publish' scheduled task, which calls wsl.exe directly
# (no pwsh in between) with this script as the entry point. Arguments are passed
# through to skills-evals' scripts/publish_usage_census.sh, so --dry-run works.
#
# It shallow-clones skills-evals `main` and runs that copy instead of a local
# checkout: the owner's local skills-evals checkout sits on arbitrary feature
# branches, and the scheduled run must always execute the reviewed main version.
#
# One line per run is appended to the log (UTC timestamp, exit code, output
# collapsed onto one line). The publish script's output is totals only; nothing
# is added to it here, so no path or personal data reaches the log or stdout.
#
# Required setting, with no default: SKILLS_EVALS_URL, the repository to clone.
# Set it in ~/.config/wsl-automation/settings.env or the environment (see
# task-settings.sh and config/settings.env.example); when it is missing the run
# logs a line naming it and exits 2.
#
# After a publish that pushed a changed census, it dispatches skills-evals'
# explorer-data.yml on main (`gh workflow run`), so the Evals Explorer and the
# dashboard rebuild from the new census the same day instead of at the
# workflow's next 09:41 UTC cron. "Pushed a changed census" is the publisher's
# summary line carrying the public note `; published;` (skills-evals
# scripts/publish_usage_census.sh sets public_note="published" only after a
# verified push; unchanged and --dry-run runs print other notes). The dispatch
# runs inside the clone, so gh resolves the repository from its origin. A
# failed or timed-out dispatch does not undo the push: it adds
# one status phrase to the log line and makes the exit code 5 (unless the
# publisher already failed, whose code is kept), so Task Health shows it.
#
# Optional guard against losing the private usage-events branch (skills-evals#1265,
# phase 0.1). With BOTH USAGE_EVENTS_URL (the private repository that holds
# persistent/usage-events) and USAGE_EVENTS_MIRROR (a path for a bare mirror,
# expected under ~/.local/state/, never ~/.cache, which the backup skips) set in
# the settings file or the environment, each run first fetches that repository's
# `+refs/heads/persistent/*:refs/heads/persistent/*` into the mirror (created
# with `git init --bare` on first run, never pruned, so a branch deleted on the
# remote stays in the mirror) and passes both to publish_usage_census.sh, which
# then refuses to re-create a branch the mirror still holds. A failed fetch
# prints one status line and the run goes on: the mirror is a guard, not a
# dependency. With either one unset nothing changes.
#
# Optional account checks (skills-evals#1265 phase 4). ACCOUNT_EXPORT_DIR (the
# folder AI Usage's collector writes usage-hourly.json to, as a WSL path) and
# ACCOUNT_FEED_NAME (the name of the export's feed that holds this loop's eval
# runs), each from the settings file or the environment, are exported to the
# publisher when set. The publisher runs its account checks only with both and
# says `account checks: skipped (<name> not set)` otherwise, so with neither
# set, or a lone one, nothing else changes. No default for either.
#
# Environment seams (for tests):
#   USAGE_CENSUS_LOG   log file (default: ~/.cache/usage-census.log)
set -euo pipefail

# Update the checkout from main and re-exec this entry first; see
# update-task-checkout.sh. A daily run always tries (interval 0).
scripts_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/update-task-checkout.sh
. "$scripts_dir/update-task-checkout.sh"
wsl_automation_task_bootstrap "$scripts_dir/publish-usage-census.sh" 0 300 "$@"
# shellcheck source=scripts/task-settings.sh
. "$scripts_dir/task-settings.sh"

log=${USAGE_CENSUS_LOG:-$HOME/.cache/usage-census.log}
mkdir -p -- "$(dirname -- "$log")"

if ! wsl_automation_require_setting SKILLS_EVALS_URL; then
    out='usage census: setting SKILLS_EVALS_URL is missing or invalid'
    printf '%s exit=2 %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$out" >>"$log"
    printf '%s\n' "$out"
    exit 2
fi
url=$SKILLS_EVALS_URL

# The explorer dispatch needs the GitHub CLI; say so before any work instead of
# ending as "failed (gh exit 127)" after the publish.
if ! command -v gh >/dev/null 2>&1; then
    out='usage census: the GitHub CLI (gh) is not installed; install it from https://cli.github.com and sign in with gh auth login'
    printf '%s exit=1 %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$out" >>"$log"
    printf '%s\n' "$out"
    exit 1
fi

# The optional mirror settings. wsl_automation_require_setting prints an error
# and returns 2 for a missing key; here a missing key just means "not enabled".
events_url=''
events_mirror=''
# Read in subshells so that a lone setting is never exported to the publisher.
if u=$(wsl_automation_require_setting USAGE_EVENTS_URL 2>/dev/null && printf '%s' "$USAGE_EVENTS_URL") \
    && m=$(wsl_automation_require_setting USAGE_EVENTS_MIRROR 2>/dev/null && printf '%s' "$USAGE_EVENTS_MIRROR"); then
    events_url=$u
    events_mirror=$m
fi

# The optional account-check settings. A missing key just means "not enabled";
# each is exported on its own and the publisher names a missing one.
for account_key in ACCOUNT_EXPORT_DIR ACCOUNT_FEED_NAME; do
    if account_value=$(wsl_automation_require_setting "$account_key" 2>/dev/null && printf '%s' "${!account_key}"); then
        export "$account_key=$account_value"
    fi
done

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

rc=0
mirror_note=''
if git clone --quiet --depth 1 -- "$url" "$tmp/skills-evals" >/dev/null 2>&1; then
    if [[ -n $events_mirror ]]; then
        # With both set they go to the publisher whatever the fetch does: a
        # mirror that could not be updated still guards with what it holds.
        export USAGE_EVENTS_URL=$events_url USAGE_EVENTS_MIRROR=$events_mirror
        # Output and errors are discarded: they could name the repository or a path.
        if ! { [[ -e $events_mirror/HEAD ]] || { mkdir -p -- "$events_mirror" \
                && git init --bare --quiet -- "$events_mirror"; }; } >/dev/null 2>&1 \
            || ! timeout --kill-after=5s 120s git --git-dir="$events_mirror" fetch --quiet --no-tags \
                -- "$events_url" '+refs/heads/persistent/*:refs/heads/persistent/*' >/dev/null 2>&1; then
            # Not a reason to skip the census (the mirror is a guard, not a dependency).
            mirror_note='usage census: warning: the usage events mirror could not be updated; the guard uses the copy it already has'
        fi
    fi
    out=$(bash "$tmp/skills-evals/scripts/publish_usage_census.sh" "$@" 2>&1) || rc=$?
    if [[ -n $mirror_note ]]; then out+=$'\n'"$mirror_note"; fi
else
    out='usage census: could not clone skills-evals'
    rc=1
fi

# Rebuild the explorer data after a real publish (see the header).
if [[ $out == *'; published;'* ]]; then
    # Run inside the clone: gh resolves the repository from its origin, and
    # the workflow only runs on the default branch, so no --ref.
    if (cd "$tmp/skills-evals" && timeout --kill-after=5s 60s gh workflow run explorer-data.yml >/dev/null 2>&1); then
        status='requested'
    else
        status="failed (gh exit $?)"
    fi
    out+=$'\n'"explorer dispatch: $status"
    if [[ $status == failed* && $rc == 0 ]]; then rc=5; fi
fi

# Collapse newlines (dropping a trailing one) so each run is exactly one log line.
one_line=${out//$'\n'/ | }
printf '%s exit=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc" "$one_line" >>"$log"
printf '%s\n' "$out"
exit "$rc"
