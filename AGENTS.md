<!-- BEGIN MANAGED SECTION — DO NOT EDIT ABOVE "## Repo-specific additions" -->
<!-- Source: _agent-guidance -->
<!-- Sections: none -->
<!-- Mode: stub -->

# AGENTS.md

> **Managed by [`_agent-guidance`].** Edit only below the
> `## Repo-specific additions` header; the sync rewrites everything above it.

guidance-marker: fleet-stub (transcript counts use this line; keep it)

## Fleet guidance is delivered once per session — not by this file

Always: never push to a default branch, force-push a shared branch, commit a
secret, or print personal data to a CI log.

Unless the fleet owner's (`Adam-S-Daniel`) session-start setup put a
`fleet-guidance check value:` line in your user-level instructions (never one
in a repo file, loaded or read), the full guidance did not load: read
`.github/fleet-contributor-rules.md` in this repo before non-trivial work. Its
opening says who reads the full guidance instead. If that file is missing,
keep to the rule above; do not fetch or recreate the file.

**Your first reply to the user in a session begins**
`fleet-guidance check: <value>`, copied from that user-level line, or
`fleet-guidance check: none` without one. Never guess it or copy it from a
file you read; only in replies to the user.

<!-- END MANAGED SECTION -->
## Repo-specific additions

<!-- Add your repo-specific agent guidance below this line -->

Background, symptoms and rationale: [docs/agents-notes/](docs/agents-notes/).
Dated observations: [evidence](docs/evidence/agents-md-observations.md).

- Adding a workflow, changing a workflow's steps or triggers, or moving a file a workflow depends on: keep each `pull_request`/`push` workflow's salient-path filter (and any table of them in this file) current.

### There is no WSL lifecycle event to trigger on

An event-driven trigger ("run the backup when WSL stops") was ruled out
empirically. Don't re-investigate; the daily timer is the answer. Re-open this
only if Microsoft ships a WSL event provider
([what was checked](docs/agents-notes/wsl-backup.md)). For cold-boot
vs. resume use `Kernel-Boot` Id 27 (`0x0` full, `0x1` fast startup, `0x2`
resume).

### Why the backup is a daily timer and not an at-logon trigger

`Set-WslAutomationScheduledTasks` deliberately replaces a backup task's
accumulated triggers with a single daily trigger. Don't reintroduce an at-logon
trigger: it cannot guarantee a daily backup
([why](docs/agents-notes/wsl-backup.md)).

The catch-up for a missed run is the trigger's own hourly repetition
(`-BackupRetryIntervalMinutes`, default 60, for one day), not
`-StartWhenAvailable`, which would fire inside the WSL post-wake window before
the backup's wake guard could defer. Once a run succeeds, the day's later
retries skip silently.

### The three daily publish tasks catch up a missed run, with restarts

`Usage Census Publish`, `Session Miner` and `Task Health Publish` set
`StartWhenAvailable` (plus `RestartCount 3`, `RestartInterval 10 min`, which
clears the post-wake window)
([why](docs/agents-notes/scheduled-tasks.md)). The backup stays off it (above).
`Memory Map Refresh` (weekly) sets the same three with its own 60 minute
execution limit. Memory Curation, the waiting-feed publisher, the Docker
watchdog and the Codex cloud sync do not set it (a missed run is skipped); the
Claude settings sync sets it on its own.

### The daily backup is a live restic backup, not `wsl --export`

The `WSL Ubuntu Daily Backup` task runs `Invoke-WslResticBackup`: restic as
root inside the running distro, into a repository on a local disk, then a
one-way robocopy into the OneDrive-synced backup dir. `Invoke-WslBackup`
(`wsl --export`) is a manual-only command, because an export always stops the
distro and its Claude Code sessions. Don't look for an export mode that leaves
the distro running.

- **`/mnt/*` is excluded on purpose** (`/mnt/wslg/distro` bind-mounts `/`).
  Keep the line in `scripts/wsl-restic-excludes.txt`.
- **It takes no `backup.lock`**: the lock makes the keeper wait out an export,
  and restic stops nothing.
- **The OneDrive copy order is load-bearing.** Everything but `snapshots\`
  first (`/E`, no deletes), then `snapshots\` (`/MIR`), and only on the weekly
  prune run `index\` then `data\` (`/MIR`)
  ([why](docs/agents-notes/wsl-backup.md)).
- **The copy never carries attributes** (`/COPY:DT /DCOPY:T`), which would
  clear the OneDrive folder's "Always keep on this device" pin.

### `wsl --export` stops the running distro

**No flag or config avoids this**: an export kills the distro's running shells
as `wsl --shutdown` would, tar or vhdx, in use or not. So `Invoke-WslBackup`
gates on `Test-WslActivity` before exporting: it defers while the distro looks
actively used, and forces through once the newest backup is at least
`-ForceAfterDays` whole days old (default 3), only inside the
`-ForceWindowStartHour`/`-ForceWindowEndHour` window (default 02:00-06:00
local). A vhdx export can also fail with `ERROR_SHARING_VIOLATION` while any
other distro (e.g. `docker-desktop`) is attached to the shared utility VM
([details](docs/agents-notes/wsl-backup.md)).

### `wsl --export` fails on a *transitioning* WSL, not (only) a busy one

Don't schedule an export to land right after a boot or a resume. The WSL-init
window runs up to roughly 270 seconds after boot, so anything triggered off
boot or logon needs a delay of ten minutes, not five. `Invoke-WslBackup`'s
wake guard (`-MinMinutesSinceWake`, via `Get-LastWakeTime`) makes any run,
scheduled or manual, defer (`DeferredRecentWake`) inside that window. Any other
work that adds a boot/resume-adjacent trigger owes the same delay.

### Idle Claude Code sessions do not count as backup activity

Don't re-treat a `claude` process as activity on sight. `Test-WslActivity`
reads each non-Remote-Control `claude` process's `~/.claude/sessions/<pid>.json`
(one `wsl --exec` call per pid, `status` `busy` vs `idle`) and excludes an idle
session, and everything it spawned, before the pty rules run. It must **fail
safe to busy** (the file is undocumented): a missing file, non-zero exit, parse
error, pid mismatch, or any status other than exactly `idle` counts as busy.
`Invoke-WslBackup` also `SIGTERM`s the idle sessions just before the export, as
it does the Remote Control session (resumable with `claude --resume`). A session
run as its versioned binary counts as Claude only if its `comm` is the version
(e.g. `2.1.285`) and its argv0 ends in `claude/versions/<version>`.

### The keeper restores lost Claude sessions from a snapshot

Sessions under a dead `claude rc` vanish from `claude agents`;
`Invoke-ClaudeSessionKeeper` restores them with
`claude --bg --resume <full-session-uuid>`
([details](docs/agents-notes/keeper.md)).

- **Snapshot on every live run**: `claude agents --json` (via
  `wsl --exec bash -l -c`; `claude` and `codex` live in `~/.local/bin`) as
  id/cwd/kind in `%LOCALAPPDATA%\wsl-automation\agents-snapshot.json`,
  atomically. A list that could not be read (`$null`) never overwrites it; an
  empty list does.
- **Restore on a dead run**: after launching a new server, resume each
  snapshotted id not currently listed. Cwd and id reach bash as positional
  arguments (`bash -c 'cd -- "$1" && exec claude --bg --resume "$2"' bash <cwd>
  <id>`), never spliced into the command; a non-UUID id is skipped.
- **Trust precondition (Claude Code 2.1.341+)**: the same bash call first sets
  `projects["<cwd>"].hasTrustDialogAccepted` to true in `~/.claude.json` for
  that exact cwd, only when the file already has an entry for it (never creating
  one); the resume runs either way. The format is undocumented.
- **The `restorePending` mark is load-bearing - don't remove it.** While the
  distro is stopped nothing can be resumed; without the mark the next run would
  refresh the snapshot from the post-crash list and forget every lost session.
  That run restores first and only then clears the mark.
- **The backup records the sessions itself**: `Invoke-WslBackup` writes the
  live list, restore-pending, right before it stops anything (best-effort; if
  unreadable it re-marks the keeper's last snapshot), and the keeper's refresh
  re-checks the lock and the mark immediately before writing, so it never
  overwrites that file.
- **Interrupted sessions are asked to continue**: a per-session `working` flag
  (`status` `busy` or `state` `working`); a `working` session is resumed with a
  fixed prompt as a third positional argument (`... --resume "$2" "$3"`), an
  idle one bare.
- Only session ids and counts go to the keeper log (LOCALAPPDATA, not the
  shared OneDrive backup log) - never a cwd or a session name.

The same keeper keeps `codex remote-control start` running through a second
interactive launcher task (`Codex Remote Control Launcher`).
`Test-CodexRemoteControl` keys liveness to the daemon process
(`codex app-server ... --remote-control ... --managed-daemon`), never to the
launcher's tab, which the daemon can outlive. Keep it that way. The daemon has
no pty, so `Test-WslActivity` does not count it as activity.

Both Codex tasks (that launcher and `Codex Cloud Environment Sync`) are
registered **disabled** unless `register-tasks.ps1` gets `-EnableCodexTasks`,
and then the keeper task's action carries `-NoCodexRemoteControl`. Keep the two
together, or the keeper fails every interval trying to start a disabled
launcher.

### Never leave an interactive prompt in a scheduled-task code path

`Read-Host`, `pause`, and any `-Confirm` prompt must be unreachable when a
script runs unattended: the run **hangs until `ExecutionTimeLimit` kills it**.
So `wsl-restic-backup.ps1` keeps its `Read-Host` behind `-NoPause`, the
registered action must always pass it, and every new script wired into a task
needs the same treatment (worst on the short-interval `IgnoreNew` tasks, where
one hung instance suppresses every later interval). The signature is
`LastTaskResult=267014` (`0x41306`, terminated, so failure-only alerting misses
it) ([recognizing it](docs/agents-notes/scheduled-tasks.md)).

### Keep the PowerShell sources ASCII-only

Every tracked `.ps1` / `.psm1` / `.psd1` is pure ASCII with no BOM, in
comments, help and log strings alike: use `-` rather than an em dash and `->`
rather than an arrow character. Windows PowerShell 5.1 can fail to parse the
file otherwise, and CI (pwsh 7) will never catch it; don't rely on a BOM
([why](docs/agents-notes/scheduled-tasks.md)). This check must find nothing:

```
LC_ALL=C git grep -nP '[\x80-\xff]' -- '*.ps1' '*.psm1' '*.psd1'
```

### Task principal is the owning user — never SYSTEM

Every task builds its principal from `$env:USERDOMAIN\$env:USERNAME`. Do
not switch one to `NT AUTHORITY\SYSTEM` to dodge an elevation or
stored-password problem: WSL distros are registered per Windows user, so a
SYSTEM task runs cleanly and backs up nothing. Interactive tasks cannot run
before logon (expected); S4U tasks, the backup among them, run either way.

### `wsl --export --vhd` and throwaway distros

A freshly `--import`ed, never-booted distro fails `wsl --export --vhd` with
`ERROR_SHARING_VIOLATION`, so it is **not a valid test of the vhdx path**
(`-Format tar` succeeds on it; real, booted distros export to vhdx fine).
No test exercises the shipped vhdx path for real
([more](docs/agents-notes/wsl-backup.md)).

### PowerShell invoked from WSL is never elevated

The rule and the hand-over procedure live in
`/adam-coding-local:windows-elevation-from-wsl` (the
**`windows-elevation-from-wsl`** skill in `adam-agentskills`). Specific to this
repo:

- **Both writes this repo makes need elevation**:
  `scripts\register-tasks.ps1` (`#requires -RunAsAdministrator`, so even
  `-WhatIf` needs the elevated prompt) and
  `scripts\grant-keeper-batch-logon.ps1` (an LSA rights grant).
- **Reads are the WSL-side tool**: `Get-ScheduledTask`, `Get-ScheduledTaskInfo`
  and `Export-ScheduledTask` work from WSL; use them to investigate and to
  export what a re-registration will replace.
- **The line to hand over is the installer (README step 4)**, from an elevated
  PowerShell 7.6+ prompt in the Windows checkout
  (`<drive>:\repos\<owner>\wsl-automation`):
  `.\scripts\register-tasks.ps1 -BackupDir '<dir>' -ResticRepoDir '<dir>'`;
  re-running it updates the tasks in place.

### The keeper restarts a dead WSL user manager, and linger stays on

If `user@<uid>.service` dies (shells warn `XDG_RUNTIME_DIR ... is not a
directory`, user timers stop), systemd does not restart it;
`Repair-WslUserRuntime` does, on every keeper run, after the backup lock wait
and before the session work: manager not running and linger off ->
`enable-linger`; linger on -> `disable-linger` then `enable-linger`. It never
throws, never boots a stopped distro, and logs one line with no uid or user
name (the manager is addressed by numeric uid). The disable-then-enable order
was never run against a dead manager with linger on; verify it the next time
that happens before trusting it
([details](docs/agents-notes/keeper.md)).

**Linger is intentionally enabled on this machine.** Do not turn it off to
"clean up"; the keeper's repair and the user's own recovery rely on it.

### A large `/tmp` stalls WSL boot

The same warning right after a restart, with `systemctl` unable to reach the
bus, means boot is still running: check `systemctl list-jobs` (or
`systemd-analyze blame` afterwards). It is Ubuntu deleting `/tmp`; wait, and do
not restart WSL to cure it, which restarts the deletion.
`config/wsl/tmpfiles.d/tmp.conf` (installed by hand, see README) prevents it.

### CI: three required checks that always run

`.github/workflows/ci.yml` has jobs `shell` (ubuntu), `test` (windows) and
`test-linux` (ubuntu); repo-settings' `fleet.yml` requires all three plus
`agent-checks`. A required check cannot use `on.paths`, so all three run on
every pull request and push to `main` and skip early: each job's `salient` step
runs `.github/scripts/ci-salient.sh`, which gates every later step; a final step
reports success when nothing salient changed.

| Workflow | Trigger | Salient paths |
|---|---|---|
| `ci.yml` | `pull_request`, `push` to `main` | `src/**`, `scripts/**`, `tests/**`, `config/**`, `.github/workflows/**`, `.github/scripts/**`, `.gitattributes`, `PSScriptAnalyzerSettings.psd1`, any `*.sh`, `*.ps1`, `*.psm1`, `*.psd1` |
| `agent-checks.yml` | same | none by design (it checks commits and the pull request text); synced, change it in `_agent-guidance` |

- Any other event, or a diff that cannot be read, runs in full. Change the
  list in the script, with a case in `tests/ci-salient.test.sh`, and here
  (the extension patterns are [needed](docs/agents-notes/ci.md)).
- Keep the job ids, give each STEP `timeout-minutes: 15` (never the job: a
  timed-out required job reports cancelled and blocks the merge), and add no
  `name:`, `matrix` or `concurrency:`; `tests/CiWorkflow.Tests.ps1` enforces it.
- `test-linux` runs the whole Pester suite in a PID namespace (some suites
  signal processes). `tests/CiWorkflow.Tests.ps1` needs `powershell-yaml`, which
  only `test-linux` installs, so `test` excludes it; `tests/CiPester.Tests.ps1`
  also runs only there.
- Both test jobs lint with `.github/scripts/ci-lint.ps1` (run it with `pwsh` to
  lint locally) and run Pester via `.github/scripts/ci-pester.ps1`. Windows is
  the authority: Linux passes some alias findings Windows rejects.
- `ci-pester.ps1` installs a fixed Pester 5.x (`$ciPesterFallbackVersion`) only
  when the runner has none (Pester 6 is a breaking major); bump that pin by hand
  ([details](docs/agents-notes/ci.md)).

**Action pins.** Workflows name actions by release tag, locked to a commit in
`.github/workflows/actions.lock`
([ADR 0024](https://github.com/Adam-S-Daniel/_agent-guidance/blob/main/docs/decisions/0024-actions-pin-through-lockfiles.md)).

- The `shell` job runs
  [`Adam-S-Daniel/verify-actions-lock`](https://github.com/Adam-S-Daniel/verify-actions-lock)
  (it verifies only when a pull request touches workflow dependencies).
- After changing a `uses:`, regenerate with `gh actions-lock --no-narrow`.
- A moved or unreachable pin: find out why first, then recover with
  `gh actions-lock --accept-moved`.
- `reachability-unknown` means GitHub's API was unreachable; re-run the job.
- Cross-repo reusable workflows (`jobs.<id>.uses`) are not covered by the
  lockfile and take a full 40-character commit SHA.

### A stub `~/repos/.git` breaks every worktree Project thread

`~/repos` is not a git repository, but Claude Code can leave a stub `.git`
there (only `info/exclude`), and then claude.ai Project "Work locally" threads
with Worktree on never start (`Failed to resolve base branch HEAD`).

- **Fix:** `mv ~/repos/.git ~/repos/.git.stray`, then restart `claude rc`. The
  restart is not optional: a running `claude rc` caches the git-root answer.
- **Guard:** `Test-ClaudeStubGitDir` runs on every keeper run, after
  `Repair-WslUserRuntime`, with one `sh -c` probe and one warning line per run
  while the stub exists. A `.git` without both a `HEAD` file and an `objects`
  folder, or a `.git` file or symlink, counts as a stub. It never throws and
  never boots a stopped distro.
- **The keeper only warns, deliberately**: moving `.git` changes the user's
  files, and the restart would stop every session under `claude rc`
  ([details](docs/agents-notes/keeper.md)).

### Memory curation covers both Claude homes on this machine

Claude Code memory lives in two homes: WSL (`~/.claude`) and Windows
(`%USERPROFILE%\.claude`). The routine spec (`_agent-guidance`
`docs/routines/memory-curation.md`) names only one, so
`scripts/run-memory-curation.sh` resolves the Windows home at run time (never a
hardcoded user name) and passes both to the headless session.

- **The log is counts-only and the summary is a local file.** Memory is private:
  the log gets directory and note counts, never a path, note name or note text,
  and Claude's summary goes to a mode-600 file
  (`~/.cache/memory-curation/last-summary.md`), not to the log.
- **An unresolvable Windows home is not a failure.** The run continues on the
  WSL home and logs `windows_home=unresolved`.

### Task health is published for the cloud audit

The daily `Task Health Publish` task (`scripts/publish-task-health.sh`)
publishes this machine's task health, which `_agent-guidance`'s weekly
fleet-health audit reads (cloud checks cannot see Task Scheduler).

- **Where.** `task-health.json` on the `persistent/task-health` branch of
  `Adam-S-Daniel/waiting-feed`: one parentless commit, replaced on every
  publish (force-with-lease), never `main`. Never delete the branch.
- **Counts, states, numbers and timestamps only.** No path, user name, host
  name, log text or session name goes into the file, the log line or stdout.
  Add a field only if it is one of those kinds of values.
- **restic is read through file mtimes, not restic.** The repository password
  is root-only, so the script takes the newest mtime in the repository's
  `snapshots` directory and never runs restic.

### Task start times are local, with no UTC offset

Every task trigger, new ones too, goes through the private
`ConvertTo-WslLocalTimeTrigger`, which writes the boundary as local time with
no offset (pwsh 7 otherwise stores a UTC offset, and the task runs an hour off
after a clock change). `tests/Tasks.Tests.ps1` fails otherwise.

### Docker Desktop WSL integration breaks after reboot; the watchdog repairs it

The `Docker WSL Integration Watchdog` task exists for it (README has the
statuses and alerts; symptom and cause in
[notes](docs/agents-notes/scheduled-tasks.md)).

- A Docker Desktop restart re-creates the shared-socket mounts, so it is the
  repair. A missing integration entry (`IntegratedWslDistros`) needs the owner,
  so that case alerts and never restarts.
- **Interactive, not S4U** (hence `conhost.exe --headless`): the restart
  relaunches the Docker GUI in the user's session. Still the user, never SYSTEM.
- **Docker's start-at-login stays ON.**
