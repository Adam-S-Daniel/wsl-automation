#!/usr/bin/env bash
# Behavior test for .github/scripts/ci-salient.sh, the gate every ci.yml job
# runs first. It builds a throwaway repository (no network, no user or system
# git configuration, fixed commit dates) and checks the decision for each
# event, each way the diff can be unreadable, and each salient pattern.
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
script="$repository_root/.github/scripts/ci-salient.sh"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE || true
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_AUTHOR_DATE='2000-01-01T00:00:00Z' GIT_COMMITTER_DATE='2000-01-01T00:00:00Z'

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

assert_contains() {
    [[ $1 == *"$2"* ]] || fail "$3: '$1' does not contain '$2'"
    pass
}

repo="$test_root/repo"
git init -q -b main "$repo"
git -C "$repo" config core.autocrlf false

# The base commit holds one file of every kind, so a case can change or
# delete it.
mkdir -p "$repo/src" "$repo/docs" "$repo/.githooks"
printf 'base\n' >"$repo/README.md"
printf 'base\n' >"$repo/docs/notes.md"
printf 'base\n' >"$repo/src/Module.psm1"
printf 'base\n' >"$repo/.githooks/agent-checks"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base=$(git -C "$repo" rev-parse HEAD)

# commit_changing <path>...: a commit on top of base that writes each path.
# Prints its SHA.
commit_changing() {
    local path
    git -C "$repo" checkout -q --detach "$base"
    for path in "$@"; do
        mkdir -p "$repo/$(dirname "$path")"
        printf 'changed\n' >>"$repo/$path"
    done
    git -C "$repo" add -A
    git -C "$repo" commit -q -m "change $*"
    git -C "$repo" rev-parse HEAD
}

# commit_deleting <path>: a commit on top of base that removes the path.
commit_deleting() {
    git -C "$repo" checkout -q --detach "$base"
    git -C "$repo" rm -q -- "$1"
    git -C "$repo" commit -q -m "delete $1"
    git -C "$repo" rev-parse HEAD
}

# decide <event> <base sha> <head sha>: runs the gate in the repository and
# sets rc, log (stdout and stderr) and output (the GITHUB_OUTPUT file).
rc=0
log=''
output=''
decide() {
    local output_file="$test_root/github-output"
    : >"$output_file"
    rc=0
    log=$(cd "$repo" && EVENT_NAME=$1 BASE_SHA=$2 HEAD_SHA=$3 GITHUB_OUTPUT=$output_file bash "$script" 2>&1) || rc=$?
    output=$(<"$output_file")
}

# expect <run value> <reason fragment> <label> <event> <base sha> <head sha>
expect() {
    decide "$4" "$5" "$6"
    assert_eq "$rc" 0 "$3: exit code"
    assert_eq "$output" "run=$1" "$3: step output"
    assert_contains "$log" "salient: run=$1 ($2" "$3: log line"
}

docs_only=$(commit_changing README.md docs/notes.md)
synced_only=$(commit_changing AGENTS.md skills.lock .githooks/agent-checks .github/dependabot.yml .github/fleet-contributor-rules.md)
source_change=$(commit_changing src/Module.psm1)
mixed=$(commit_changing README.md scripts/new.sh)
deleted_source=$(commit_deleting src/Module.psm1)
zero=0000000000000000000000000000000000000000
unknown=1111111111111111111111111111111111111111

# pull_request and push both read the diff.
for event in pull_request push; do
    expect false 'no salient path changed' "$event, docs only" "$event" "$base" "$docs_only"
    expect false 'no salient path changed' "$event, synced files only" "$event" "$base" "$synced_only"
    expect false 'no salient path changed' "$event, identical commits" "$event" "$base" "$base"
    expect true 'a salient path changed' "$event, source change" "$event" "$base" "$source_change"
    expect true 'a salient path changed' "$event, salient and docs together" "$event" "$base" "$mixed"
    expect true 'a salient path changed' "$event, deleted source file" "$event" "$base" "$deleted_source"
    # The diff is symmetric: a base that is ahead of the head counts too.
    expect true 'a salient path changed' "$event, reversed" "$event" "$source_change" "$base"
done

# Any other event runs in full, even when the SHAs name a docs-only diff.
for event in workflow_dispatch schedule merge_group pull_request_target ''; do
    expect true 'event is not pull_request or push' "event '$event'" "$event" "$base" "$docs_only"
done

# An unreadable diff runs in full.
for event in pull_request push; do
    expect true 'base or head SHA is all zeros' "$event, zero base" "$event" "$zero" "$docs_only"
    expect true 'base or head SHA is all zeros' "$event, zero head" "$event" "$base" "$zero"
    expect true 'base or head SHA is missing or malformed' "$event, empty base" "$event" '' "$docs_only"
    expect true 'base or head SHA is missing or malformed' "$event, empty head" "$event" "$base" ''
    expect true 'base or head SHA is missing or malformed' "$event, short SHA" "$event" "${base:0:12}" "$docs_only"
    expect true 'base or head SHA is missing or malformed' "$event, branch name" "$event" main "$docs_only"
    expect true 'base or head SHA is missing or malformed' "$event, uppercase SHA" "$event" "${base^^}" "$docs_only"
    expect true 'base or head SHA is missing or malformed' "$event, option-shaped base" "$event" '--output=/dev/null' "$docs_only"
    expect true 'base or head commit is not available locally' "$event, unknown base" "$event" "$unknown" "$docs_only"
    expect true 'base or head commit is not available locally' "$event, unknown head" "$event" "$base" "$unknown"
done

# A SHA that names a tree, not a commit, is not a commit to diff.
tree=$(git -C "$repo" rev-parse "$base^{tree}")
expect true 'base or head commit is not available locally' 'tree SHA as base' push "$tree" "$docs_only"

# Every salient pattern, one path each.
salient_paths=(
    src/WslAutomation.psd1
    src/Private/Deep/File.txt
    scripts/register-tasks.ps1
    scripts/wsl-restic-excludes.txt
    tests/Tasks.Tests.ps1
    tests/fixtures/sample.json
    config/wsl/tmpfiles.d/tmp.conf
    .github/workflows/ci.yml
    .github/workflows/actions.lock
    .github/workflows/agent-checks.yml
    .github/scripts/ci-salient.sh
    .github/scripts/data.txt
    .gitattributes
    PSScriptAnalyzerSettings.psd1
    install.sh
    .claude/hooks/skills-bootstrap.sh
    tools/Helper.ps1
    tools/Helper.psm1
    tools/Helper.psd1
)
for path in "${salient_paths[@]}"; do
    head=$(commit_changing "$path")
    expect true 'a salient path changed' "salient path $path" push "$base" "$head"
done

# Near misses stay non-salient: the directory patterns are anchored at the
# repository root, and the extension patterns at the end of the path.
quiet_paths=(
    docs/src/notes.md
    docs/tests/notes.md
    docs/scripts.md
    .github/dependabot.yml
    .github/workflows.md
    .githooks/agent-checks
    docs/.gitattributes
    docs/PSScriptAnalyzerSettings.psd1.md
    notes.sh.md
    docs/example.ps1.txt
    skills.lock
    LICENSE
)
for path in "${quiet_paths[@]}"; do
    head=$(commit_changing "$path")
    expect false 'no salient path changed' "non-salient path $path" push "$base" "$head"
done

# A path with a space or a newline is still one path (the diff is NUL-separated).
odd=$(commit_changing 'docs/a file.md' $'docs/two\nlines.md')
expect false 'no salient path changed' 'odd file names, docs only' pull_request "$base" "$odd"
odd_salient=$(commit_changing $'docs/x\nsrc/y.md')
expect false 'no salient path changed' 'a newline does not fake a root-level src/ path' pull_request "$base" "$odd_salient"
spaced=$(commit_changing 'src/a file.txt')
expect true 'a salient path changed' 'salient path with a space' pull_request "$base" "$spaced"

# Without GITHUB_OUTPUT the gate fails loudly; it never guesses.
rc=0
log=$(cd "$repo" && env -u GITHUB_OUTPUT EVENT_NAME=push BASE_SHA="$base" HEAD_SHA="$docs_only" bash "$script" 2>&1) || rc=$?
[[ $rc != 0 ]] || fail 'a missing GITHUB_OUTPUT must fail the step'
pass
assert_contains "$log" 'GITHUB_OUTPUT' 'the failure names GITHUB_OUTPUT'

# Outside a repository the commits cannot be found, so the job runs in full.
outside="$test_root/outside"
mkdir -p "$outside"
output_file="$test_root/github-output"
: >"$output_file"
rc=0
log=$(cd "$outside" && GIT_CEILING_DIRECTORIES="$test_root" EVENT_NAME=push BASE_SHA="$base" HEAD_SHA="$docs_only" GITHUB_OUTPUT="$output_file" bash "$script" 2>&1) || rc=$?
assert_eq "$rc" 0 'outside a repository: exit code'
assert_eq "$(<"$output_file")" 'run=true' 'outside a repository: step output'

printf 'PASS: %s assertions\n' "$passed"
