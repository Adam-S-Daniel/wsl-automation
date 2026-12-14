#!/usr/bin/env bash
# Decides whether a CI job has anything to do, for the three required jobs in
# .github/workflows/ci.yml. A required check cannot be skipped with on.paths,
# so each job runs this first and gates every later step on its output.
#
# Reads EVENT_NAME, BASE_SHA and HEAD_SHA, and appends run=true or run=false
# to the file named by GITHUB_OUTPUT.
#
# pull_request and push compare BASE_SHA with HEAD_SHA. Any other event, and
# any case where the changed files cannot be determined (a missing, malformed
# or all-zero SHA, a commit that is not in the checkout, a failed diff), runs
# the job in full: run=false is only ever the answer to a diff that was read.
set -euo pipefail

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT must name the step output file}"

decide() {
    echo "run=$1" >>"$GITHUB_OUTPUT"
    echo "salient: run=$1 ($2)"
    exit 0
}

case "${EVENT_NAME:-}" in
    pull_request | push) ;;
    *) decide true "event is not pull_request or push" ;;
esac

sha_re='^[0-9a-f]{40}$'
if ! [[ "${BASE_SHA:-}" =~ $sha_re && "${HEAD_SHA:-}" =~ $sha_re ]]; then
    decide true "base or head SHA is missing or malformed"
fi
# A push that creates a branch reports an all-zero "before".
zero_re='^0{40}$'
if [[ "$BASE_SHA" =~ $zero_re || "$HEAD_SHA" =~ $zero_re ]]; then
    decide true "base or head SHA is all zeros"
fi
if ! git cat-file -e "$BASE_SHA^{commit}" 2>/dev/null || ! git cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null; then
    decide true "base or head commit is not available locally"
fi

changed=$(mktemp)
trap 'rm -f "$changed"' EXIT
if ! git diff --no-renames --name-only -z "$BASE_SHA" "$HEAD_SHA" >"$changed"; then
    decide true "git diff failed"
fi

# A case pattern's * also matches "/", so src/* covers the whole tree and
# *.sh matches at any depth. The extension patterns are there because
# PSScriptAnalyzer and tests/LineEndings.Tests.ps1 read every tracked script,
# wherever it lives; .gitattributes because that test reads eol through it;
# every workflow file because tests/CiWorkflow.Tests.ps1 parses them all.
while IFS= read -r -d '' path; do
    case "$path" in
        src/* | scripts/* | tests/* | config/* | .github/workflows/* | .github/scripts/* | .gitattributes | PSScriptAnalyzerSettings.psd1 | *.sh | *.ps1 | *.psm1 | *.psd1)
            decide true "a salient path changed"
            ;;
    esac
done <"$changed"
decide false "no salient path changed"
