# CI notes

Background moved out of [`AGENTS.md`](../../AGENTS.md), copied verbatim (only relative links are adjusted). The rules live there.

## CI: three required checks that always run

`.github/workflows/ci.yml` has three jobs, `shell` (ubuntu), `test` (windows)
and `test-linux` (ubuntu). repo-settings' `fleet.yml` requires all three, plus
`agent-checks`. A required check
cannot use `on.paths` (a skipped check blocks the merge), so all three run on
every pull request and every push to `main` and skip early instead: each job's
`salient` step runs `.github/scripts/ci-salient.sh`, which diffs the pull
request's base and head (or the push's before and after commits) and gates
every later step; a final step reports success when nothing salient changed.

| Workflow | Trigger | Salient paths |
|---|---|---|
| `ci.yml` | `pull_request`, `push` to `main` | `src/**`, `scripts/**`, `tests/**`, `config/**`, `.github/workflows/**`, `.github/scripts/**`, `.gitattributes`, `PSScriptAnalyzerSettings.psd1`, any `*.sh`, `*.ps1`, `*.psm1`, `*.psd1` |
| `agent-checks.yml` | same | none by design (it checks commits and the pull request text); synced, change it in `_agent-guidance` |

- The extension patterns are needed: PSScriptAnalyzer and
  `tests/LineEndings.Tests.ps1` read every tracked script, and
  `tests/CiWorkflow.Tests.ps1` every workflow file.
- Any other event, or a diff that cannot be read, runs in full. Change the
  list in the script, with a case in `tests/ci-salient.test.sh`, and here.

Keep the job ids, give each STEP `timeout-minutes: 15` (never the job: these
jobs are required checks, and a job its own limit stops reports cancelled,
which blocks the merge; agent-checks' required-check rule), and add no
`name:`, `matrix` or `concurrency:`;
`tests/CiWorkflow.Tests.ps1` enforces that shape. `test-linux` runs the whole
Pester suite (Windows-only tests skip there) inside a PID namespace, because
some suites signal processes; the runner has no unprivileged user namespaces,
so `sudo unshare` creates it and `setpriv` drops back to the runner user.
`tests/CiWorkflow.Tests.ps1` needs `powershell-yaml`, which only `test-linux`
installs, so the Windows `test` job excludes it. Both test
jobs lint with `.github/scripts/ci-lint.ps1`, which annotates each finding's
file and line; Pester runs even after it fails, so one run reports both.
Linux reports about a minute sooner, but Windows stays the authority: Linux
defines fewer aliases, so it passes some alias findings Windows rejects. Both Pester
steps run `.github/scripts/ci-pester.ps1`, which writes a one-line result to
the job summary, annotates each failed test, block and container on its file
and line, and fails the step on any of them or when Invoke-Pester returns no
result. It loads the newest Pester 5.x the runner image has and installs a
fixed 5.x (`$ciPesterFallbackVersion`) only when there is none, since Pester 6
is a breaking major; bump that pin by hand. `tests/CiPester.Tests.ps1` proves
each case and runs in `test-linux` only (each case starts a child pwsh). Run
the lint script with `pwsh` to lint locally, with the same Linux caveat.
