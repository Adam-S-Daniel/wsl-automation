#!/usr/bin/env bash
# Install the linters the fleet commit check runs, at the versions CI pins.
#
# The commit check (.githooks/agent-checks, delivered by _agent-guidance's sync)
# lints shell with shellcheck, Python with ruff and workflows with actionlint.
# Locally it never downloads a tool: a tool missing from PATH skips that whole
# language. CI downloads a pinned copy. This script gives the laptop the same
# pinned copies, so a local commit is linted the way CI lints it.
#
# The versions and sha256 digests are read from the agent-checks runner itself
# (its LINT_<TOOL>_VERSION and LINT_<TOOL>_SHA256_<ARCH> lines), so the pins live
# in one place and a fleet pin bump reaches the laptop by re-running this.
#
# Usage: install-lint-tools.sh [--source <agent-checks>] [--dest <dir>] [--check]
#   --source  the runner to read pins from (default: this repo's .githooks/agent-checks)
#   --dest    where the binaries go (default: ~/.local/bin, which must be on PATH)
#   --check   install nothing; exit 1 if any tool is missing or at another version
#
# A tool already in --dest at the pinned version is left alone. A download whose
# digest does not match the pin is discarded and the script exits non-zero.
# LINT_TOOLS_FETCH names a command run as `<command> <url> <dest>` instead of
# curl (the tests set it).
set -euo pipefail

repository_root=$(cd "$(dirname "$0")/.." && pwd)
source_file=$repository_root/.githooks/agent-checks
dest=${HOME:?HOME is not set}/.local/bin
check_only=false
tools=(ruff shellcheck actionlint)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source) source_file=${2:?--source needs a path}; shift 2 ;;
        --dest) dest=${2:?--dest needs a directory}; shift 2 ;;
        --check) check_only=true; shift ;;
        *) printf 'install-lint-tools: unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

[[ -f $source_file ]] || { printf 'install-lint-tools: no agent-checks runner at %s\n' "$source_file" >&2; exit 2; }

case "$(uname -s)/$(uname -m)" in
    Linux/x86_64 | Linux/amd64) arch=x86_64 ;;
    Linux/aarch64 | Linux/arm64) arch=aarch64 ;;
    *) printf 'install-lint-tools: no pinned binaries for %s %s\n' "$(uname -s)" "$(uname -m)" >&2; exit 2 ;;
esac

# pin <name> — the value of `<name>=<value>` in the runner, comment stripped.
# The runner is read as data, never sourced.
pin() {
    local line
    line=$(grep -m1 -E "^$1=" -- "$source_file") || { printf 'install-lint-tools: %s not found in %s\n' "$1" "$source_file" >&2; return 1; }
    line=${line#*=}
    line=${line%%#*}
    line=${line//[[:space:]]/}
    [[ $line =~ ^[0-9A-Za-z.]+$ ]] || { printf 'install-lint-tools: %s has an unexpected value\n' "$1" >&2; return 1; }
    printf '%s' "$line"
}

# resolve <tool> — set version, sha, url and member for this platform.
resolve() {
    local goarch=amd64
    [[ $arch == aarch64 ]] && goarch=arm64
    case "$1" in
        ruff)
            version=$(pin LINT_RUFF_VERSION)
            sha=$(pin "LINT_RUFF_SHA256_${arch^^}")
            url=https://github.com/astral-sh/ruff/releases/download/$version/ruff-$arch-unknown-linux-gnu.tar.gz
            member=ruff-$arch-unknown-linux-gnu/ruff ;;
        shellcheck)
            version=$(pin LINT_SHELLCHECK_VERSION)
            sha=$(pin "LINT_SHELLCHECK_SHA256_${arch^^}")
            url=https://github.com/koalaman/shellcheck/releases/download/v$version/shellcheck-v$version.linux.$arch.tar.gz
            member=shellcheck-v$version/shellcheck ;;
        actionlint)
            version=$(pin LINT_ACTIONLINT_VERSION)
            sha=$(pin "LINT_ACTIONLINT_SHA256_${goarch^^}")
            url=https://github.com/rhysd/actionlint/releases/download/v$version/actionlint_${version}_linux_$goarch.tar.gz
            member=actionlint ;;
    esac
}

# current <path> <version> — the binary exists and reports that version.
current() {
    [[ -x $1 ]] || return 1
    local out
    out=$("$1" --version 2>/dev/null) || return 1
    [[ $out == *"$2"* ]]
}

fetch() {
    if [[ -n ${LINT_TOOLS_FETCH:-} ]]; then
        "$LINT_TOOLS_FETCH" "$1" "$2"
    else
        curl --fail --silent --show-error --location --retry 2 --proto '=https' --output "$2" -- "$1"
    fi
}

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
rc=0

for tool in "${tools[@]}"; do
    resolve "$tool"
    target=$dest/$tool
    if current "$target" "$version"; then
        printf '%s %s: already installed at %s\n' "$tool" "$version" "$target"
        continue
    fi
    if [[ $check_only == true ]]; then
        printf '%s %s: NOT installed at %s\n' "$tool" "$version" "$target"
        rc=1
        continue
    fi
    archive=$work/$tool.tar.gz
    if ! fetch "$url" "$archive"; then
        printf '%s %s: download failed from %s\n' "$tool" "$version" "$url" >&2
        rc=1
        continue
    fi
    if ! printf '%s  %s\n' "$sha" "$archive" | sha256sum -c --quiet - >/dev/null 2>&1; then
        printf '%s %s: sha256 does not match the pin %s; discarded, not installed\n' "$tool" "$version" "$sha" >&2
        rc=1
        continue
    fi
    mkdir -p -- "$work/$tool" "$dest"
    if ! tar -xzf "$archive" -C "$work/$tool" -- "$member" 2>/dev/null || [[ ! -f $work/$tool/$member ]]; then
        printf '%s %s: archive has no %s; not installed\n' "$tool" "$version" "$member" >&2
        rc=1
        continue
    fi
    install -m 0755 -- "$work/$tool/$member" "$target"
    printf '%s %s: installed at %s\n' "$tool" "$version" "$target"
done

case ":$PATH:" in
    *":$dest:"*) ;;
    *) printf 'install-lint-tools: %s is not on PATH, so the commit check will not find these tools. Add it to PATH in ~/.profile.\n' "$dest" >&2 ;;
esac
exit "$rc"
