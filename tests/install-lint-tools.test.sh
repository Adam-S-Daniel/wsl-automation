#!/usr/bin/env bash
# Behavior test for scripts/install-lint-tools.sh: pins come from the runner,
# a digest mismatch installs nothing, a current tool is left alone, --check
# reports without installing. Downloads are served from local fake archives.
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
script=$repository_root/scripts/install-lint-tools.sh
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

passed=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { passed=$((passed + 1)); }
assert_contains() { [[ $1 == *"$2"* ]] || fail "$3: '$1' does not contain '$2'"; pass; }

case "$(uname -m)" in
    x86_64 | amd64) arch=x86_64 goarch=amd64 ;;
    aarch64 | arm64) arch=aarch64 goarch=arm64 ;;
    *) echo "skip: no pins for $(uname -m)"; exit 0 ;;
esac

# Fake release archives, each holding a binary that prints its version.
pkgs=$test_root/pkgs
make_pkg() { # <archive name> <member path> <version line>
    local dir=$pkgs/${1%.tar.gz}
    mkdir -p -- "$dir/$(dirname "$2")"
    printf '#!/bin/sh\necho "%s"\n' "$3" > "$dir/$2"
    chmod +x -- "$dir/$2"
    tar -czf "$pkgs/$1" -C "$dir" -- "$2"
    sha256sum "$pkgs/$1" | cut -d' ' -f1
}
mkdir -p "$pkgs"
ruff_sha=$(make_pkg "ruff-$arch-unknown-linux-gnu.tar.gz" "ruff-$arch-unknown-linux-gnu/ruff" "ruff 9.8.7")
sc_sha=$(make_pkg "shellcheck-v1.2.3.linux.$arch.tar.gz" shellcheck-v1.2.3/shellcheck "version: 1.2.3")
al_sha=$(make_pkg "actionlint_4.5.6_linux_$goarch.tar.gz" actionlint "4.5.6")

write_runner() { # <ruff sha>
    local up=${arch^^} gup=${goarch^^}
    cat > "$test_root/agent-checks" <<RUNNER
#!/usr/bin/env bash
LINT_SHELLCHECK_VERSION=1.2.3    # comment
LINT_SHELLCHECK_SHA256_$up=$sc_sha
LINT_ACTIONLINT_VERSION=4.5.6
LINT_ACTIONLINT_SHA256_$gup=$al_sha
LINT_RUFF_VERSION=9.8.7          # astral-sh/ruff
LINT_RUFF_SHA256_$up=$1
RUNNER
}

# The fetch stub serves the archive named by the URL's last segment and logs it.
cat > "$test_root/fetch" <<STUB
#!/usr/bin/env bash
echo "\$1" >> "$test_root/fetch.log"
cp -- "$pkgs/\${1##*/}" "\$2"
STUB
chmod +x "$test_root/fetch"

run() { # sets rc and out
    rc=0
    out=$(LINT_TOOLS_FETCH=$test_root/fetch PATH="$dest:$PATH" bash "$script" --source "$test_root/agent-checks" --dest "$dest" "$@" 2>&1) || rc=$?
}

# 1. A fresh install puts all three pinned tools in dest, from the pinned URLs.
dest=$test_root/bin1
write_runner "$ruff_sha"
run
[[ $rc -eq 0 ]] || fail "fresh install exit $rc: $out"; pass
[[ "$("$dest/ruff" --version)" == "ruff 9.8.7" ]] || fail "ruff not installed"; pass
[[ -x $dest/shellcheck && -x $dest/actionlint ]] || fail "shellcheck/actionlint not installed"; pass
assert_contains "$(cat "$test_root/fetch.log")" "https://github.com/astral-sh/ruff/releases/download/9.8.7/ruff-$arch-unknown-linux-gnu.tar.gz" "ruff URL"
assert_contains "$(cat "$test_root/fetch.log")" "https://github.com/rhysd/actionlint/releases/download/v4.5.6/actionlint_4.5.6_linux_$goarch.tar.gz" "actionlint URL"

# 2. A second run leaves current tools alone and downloads nothing.
: > "$test_root/fetch.log"
run
[[ $rc -eq 0 && ! -s $test_root/fetch.log ]] || fail "re-run downloaded again (rc $rc)"; pass
assert_contains "$out" "ruff 9.8.7: already installed" "re-run message"

# 3. --check passes when current, fails and installs nothing when missing.
run --check
[[ $rc -eq 0 ]] || fail "--check on current tools exit $rc"; pass
dest=$test_root/bin2
run --check
[[ $rc -eq 1 && ! -e $dest/ruff ]] || fail "--check on missing tools: rc $rc"; pass
assert_contains "$out" "ruff 9.8.7: NOT installed" "--check message"

# 4. A digest mismatch installs nothing for that tool and exits non-zero.
dest=$test_root/bin3
write_runner 0000000000000000000000000000000000000000000000000000000000000000
run
[[ $rc -eq 1 && ! -e $dest/ruff && -x $dest/shellcheck ]] || fail "bad digest: rc $rc, out $out"; pass
assert_contains "$out" "sha256 does not match the pin" "bad digest message"

# 5. A dest not on PATH is called out.
dest=$test_root/bin4
write_runner "$ruff_sha"
rc=0
out=$(LINT_TOOLS_FETCH=$test_root/fetch bash "$script" --source "$test_root/agent-checks" --dest "$dest" 2>&1) || rc=$?
assert_contains "$out" "is not on PATH" "PATH warning"

# 6. The repo's own delivered runner carries every pin the script reads.
rc=0
out=$(bash "$script" --check --dest "$test_root/empty" 2>&1) || rc=$?
[[ $rc -eq 1 ]] || fail "--check against the repo runner: rc $rc, out $out"; pass
assert_contains "$out" "ruff " "repo runner pins"

echo "install-lint-tools: $passed checks passed"
