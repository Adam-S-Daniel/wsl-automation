# wsl-automation

PowerShell automation for a WSL2 Ubuntu distro on Windows:

- A daily live backup of the running distro with restic, copied one way into a
  OneDrive-synced folder. It never stops the distro, so running Claude Code
  sessions survive it. The older staged `wsl --export` backup (`tar` or
  `vhdx`, with retention) stays available as a manual command.
- A "keeper" that makes sure a Claude Code session with Remote Control
  enabled is running in the distro, coordinating with the backup via a lock
  file so the two never collide. It also resumes the Claude Code sessions
  that died with a Remote Control server, and keeps
  `codex remote-control start` (Codex's app-server daemon with remote
  control enabled) running.
- A scheduled-task installer that wires both of the above into Windows Task
  Scheduler. The Codex tasks are registered disabled unless it is given
  `-EnableCodexTasks`.
- A daily usage census publish (see "Usage census task" below).
- A daily session miner run that turns your own Claude Code transcripts into
  redacted lesson proposals (see "Session miner task" below).
- A daily memory curation run that tidies Claude Code's private memory notes
  in both Claude homes on this machine (see "Memory curation task" below).
- An every-minute feed of the Claude Code cloud sessions waiting on you (see
  "Waiting feed task" below).
- A daily publish of this machine's task health, counts and timestamps only,
  for the cloud fleet-health audit (see "Task health publish task" below).
- A Claude settings sync: every 15 minutes, Claude Code's `settings.json` is merged
  between Windows and WSL (a dry run until you turn writes on; see "Claude settings
  sync task" below).
- A memory log: every 5 minutes, one CSV row of Windows and WSL memory
  statistics, to show whether `.wslconfig`'s `memory=` limit is right (see
  "WSL memory log task" below).
- A watchdog that repairs Docker Desktop's WSL integration when it breaks after a
  reboot, and alerts you when it cannot (see "Docker WSL integration watchdog
  task" below).

## What this is

`wsl-automation` is a small PowerShell 7.6+ module (`WslAutomation`) plus a
handful of thin wrapper scripts meant to be run directly or from Windows
Task Scheduler. It covers three jobs:

1. **Backup** - back up the running distro with restic every day, from inside
   it, into a repository on a local disk, then copy that repository into a
   OneDrive-synced folder. A full `wsl --export` (with staging, retention, and
   a log in the historical format) is still available on demand.
2. **Session keeper** - periodically check whether a Claude Code session with
   Remote Control enabled is running inside the distro, and launch one (in a
   Windows Terminal tab) if not - but only after waiting for any in-progress
   backup to clear. Remote Control is the point: it is what lets you pick the
   session up from claude.ai or the phone without being at the machine.
3. **Task registration** - create or update the two Scheduled Tasks above
   idempotently, and archive any legacy ad-hoc scripts they replace.

## Why staging

This applies to the manual `wsl --export` backup (`Invoke-WslBackup`); the
scheduled restic backup writes to a local repository and copies it into the
synced folder in a fixed order instead (see the backup task below).

Exporting a large distro (tens of GB) directly into a folder that a sync
client (OneDrive or similar) is watching causes the sync client to see the
destination file grow continuously and re-upload partial versions of it,
often for the entire duration of the export. That's a lot of wasted
bandwidth and churn for a file that is only valid once it's complete.

To avoid this, the export target is first written to a local staging
directory (by default under the system TEMP directory, which a sync client
is not watching). Once the export finishes successfully, the file is moved
into the real backup directory in two steps:

1. `Move-Item` the staged file to `<final-name>.partial` in the backup
   directory.
2. `Rename-Item` `<final-name>.partial` to `<final-name>`.

The rename is a fast, local metadata operation, so the sync client only
ever observes the final file appearing complete in one step - never a
partially-written file at the name it actually watches.

## Lock protocol

The manual export backup and the session keeper share a simple JSON lock file
so the keeper never launches a session while a backup export is in flight
(and vice versa, if you choose to gate the backup on session activity too).
The scheduled restic backup does **not** take this lock: it stops nothing, so
there is nothing for the keeper to wait out.

- **Default path**: `%LOCALAPPDATA%\wsl-automation\backup.lock`
  (override with `-LockPath` on any function that accepts it).
- **Shape**:

  ```json
  {
    "ProcessId": 12345,
    "StartedUtc": "2026-07-17T02:00:00.0000000Z",
    "DistroName": "Ubuntu"
  }
  ```

- **Lifecycle**: `Invoke-WslBackup` creates the lock right before calling
  `wsl --export` and removes it in a `finally` block, so it is cleaned up
  whether the export succeeds or throws.
- **Staleness**: a lock older than `-StaleMinutes` (default 240 minutes / 4
  hours) is considered stale - a backup that should have finished long ago,
  most likely left over from a crash or a machine sleep/resume in the
  middle of an export. `Invoke-ClaudeSessionKeeper` treats a stale lock as
  if there were no lock at all: it logs a note, removes the lock, and
  proceeds.
- **Waiting**: when the lock is present and fresh, the keeper polls (every
  `-PollSeconds`, default 30s) for up to `-MaxWaitMinutes` (default 60)
  before giving up on waiting and proceeding anyway (logging a warning).
  This bounds how long a stuck backup can delay session availability.

## Install

1. Clone this repository anywhere on the machine, for example:

   ```
   C:\Users\<you>\repos\wsl-automation
   ```

2. **Background-keeper prerequisites (once per machine).** The session
   keeper runs as a background (session 0) task so its frequent check never
   flashes a window on the desktop. That imposes two one-time requirements:

   - **PowerShell 7 installed via MSI** (not the Microsoft Store build). A
     Store-packaged pwsh cannot be activated in session 0, so the keeper
     task needs a non-packaged pwsh at `C:\Program Files\PowerShell\7\`.
     Install it with `winget install --id Microsoft.PowerShell --scope
     machine` or the MSI from the PowerShell releases page. `register-tasks`
     prefers this path automatically and warns if only a Store pwsh is found.
   - **The "Log on as a batch job" right** for your account, which a
     background (S4U) task needs. On a machine where you are a local admin
     this is *not* covered by the default Administrators grant (an S4U logon
     gets a UAC-filtered token in which Administrators is deny-only). Grant
     it to your own account from an elevated prompt:

     ```powershell
     .\scripts\grant-keeper-batch-logon.ps1
     ```

3. **restic (once per machine).** The daily backup runs restic as root
   inside the distro. In the distro:

   - Install a pinned restic release to `/usr/local/bin` (pick a release at
     least a week old; check it against the release's `SHA256SUMS`):

     ```bash
     ver=0.19.1
     base=https://github.com/restic/restic/releases/download/v$ver
     curl -fsSLO "$base/restic_${ver}_linux_amd64.bz2" -O "$base/SHA256SUMS"
     sha256sum --ignore-missing -c SHA256SUMS
     bunzip2 "restic_${ver}_linux_amd64.bz2"
     sudo install -m 0755 "restic_${ver}_linux_amd64" /usr/local/bin/restic
     restic version
     ```

   - Create the repository password file, readable by root only, and
     **escrow a copy in your password manager** - without it the backup
     cannot be restored:

     ```bash
     sudo install -d -m 0700 /root/.config/restic
     sudo sh -c 'umask 077; head -c 32 /dev/urandom | base64 > /root/.config/restic/password'
     sudo cat /root/.config/restic/password   # copy into the password manager
     ```

   - Initialize the repository on a **local** disk (not the OneDrive folder;
     the task copies it there):

     ```bash
     sudo restic init -r /mnt/d/Backups/wsl-restic --password-file /root/.config/restic/password
     ```

   - After the first run creates `<BackupDir>\restic`, right-click it in
     File Explorer and choose **Always keep on this device**, so OneDrive
     never turns the copy into download-on-demand placeholders.

4. Open an elevated PowerShell 7.6+ prompt (scheduled task registration
   needs administrator rights) and run the task installer, pointing it at
   the OneDrive-synced folder for the backup copy and log, and at the local
   restic repository:

   ```powershell
   cd C:\Users\<you>\repos\wsl-automation
   .\scripts\register-tasks.ps1 -BackupDir 'C:\Users\<you>\OneDrive\Backups\wsl' -ResticRepoDir 'D:\Backups\wsl-restic'
   ```

   This creates/updates the scheduled tasks described below. Re-running it is
   safe and idempotent - it will update the existing tasks in place rather
   than duplicating them.

   The two Codex tasks (`Codex Remote Control Launcher` and `Codex Cloud
   Environment Sync`) are registered but **disabled by default**, and the
   keeper is registered with `-NoCodexRemoteControl` so it does not try to
   start the disabled launcher. Add `-EnableCodexTasks` to enable both (and
   drop `-NoCodexRemoteControl` from the keeper); re-running without it
   disables them again.

   `register-tasks.ps1` never registers, updates or removes `Loop Status Publish`;
   that optional task has its own non-elevated registration script (see
   [Loop status publish task](#loop-status-publish-task-default-name-loop-status-publish)).

5. **Windows ccstatusline runtime (once per machine).** Run
   `.\scripts\install-ccstatusline.ps1` from a normal PowerShell 7 prompt; see
   [Windows runtime (one-time)](#windows-runtime-one-time).

6. **Linters for the commit check (once per machine, again after a pin
   bump).** The fleet commit check (`.githooks/agent-checks`) lints shell,
   Python and workflow files with `shellcheck`, `ruff` and `actionlint`, but
   only when they are on `PATH`: locally it never downloads a tool, and a
   missing one skips that whole language. In the distro, run:

   ```bash
   bash scripts/install-lint-tools.sh          # installs into ~/.local/bin
   bash scripts/install-lint-tools.sh --check  # exit 1 if any is missing or stale
   ```

   It installs the versions CI uses, reading each version and sha256 from
   `.githooks/agent-checks` (so the pins live in one place), checks every
   download against its digest, and leaves a tool already at the pinned
   version alone. `~/.local/bin` must be on `PATH`; the script says so when it
   is not.

## Task descriptions

### Checkout update before every scripted task

Every task action that runs a repo script (backup, keeper, ccstatusline sync,
memory log, Claude settings sync, Codex Cloud sync, usage census, session miner, memory map refresh, memory curation, waiting feed, task health, and the Docker watchdog) first updates that same
checkout through one updater, `Update-WslAutomationRepo`, before it loads any
task code. The two on-demand launcher actions invoke their CLIs directly and have
no repo script to update. All six run from the one Windows checkout; the Bash
tasks reach it through its `/mnt` path, so there is no second clone to keep
current. Whatever lands on `main` runs with the Claude login and the git
credential in reach, so keep `main` protected.

There are two entry shapes and one bootstrap for each, both calling the same
updater:

| Entry | Bootstrap | Tries | Bounded by |
| --- | --- | --- | --- |
| PowerShell (backup, keeper, ccstatusline, memory log, Claude settings sync, Codex Cloud, Docker watchdog) | `scripts/update-task-checkout.ps1` (`Initialize-WslAutomationTask`) | every run | 30 s per Git call |
| Bash in WSL: usage census (daily) | `scripts/update-task-checkout.sh` | every run | 300 s overall |
| Bash in WSL: session miner (daily) | `scripts/update-task-checkout.sh` | every run | 300 s overall |
| Bash in WSL: memory map refresh (weekly) | `scripts/update-task-checkout.sh` | every run | 300 s overall |
| Bash in WSL: memory curation (daily) | `scripts/update-task-checkout.sh` | every run | 300 s overall |
| Bash in WSL: task health (daily) | `scripts/update-task-checkout.sh` | every run | 300 s overall |
| Bash in WSL: waiting feed (every minute) | `scripts/update-task-checkout.sh` | at most every 5 minutes | 120 s overall |
| Bash in WSL: loop status (every 5 minutes, own registration script) | `scripts/update-task-checkout.sh` | at most every 4 minutes | 120 s overall |

The task actions themselves are unchanged, so **no re-registration is needed**
when the bootstrap changes; the next run of any task picks it up from the
checkout. A Pester test reads the installer's registered actions and fails if
any script action skips its bootstrap, so a new task cannot be added without it.

Each run fetches `origin`, switches to `main` if necessary and the working tree
is clean, then runs `git merge --ff-only origin/main`. The old 12-hour update
interval is removed. A per-checkout named mutex serializes updates across
Windows sessions, with a 5-second lock wait. Every Git call has a 30-second
timeout and authentication prompts are disabled. Changed HEADs and warnings go to
`%LOCALAPPDATA%\wsl-automation\repo-update.log` without raw Git output or
credential-bearing URLs. Unchanged successful updates are silent, so their short
intervals do not grow the log with no-op messages.

- Dirty tracked or untracked files: warn and leave the working tree and branch
  untouched; run the task using the current code.
- A clean checkout on another branch (or detached HEAD): switch to `main`.
- Local commits on `main`, including a checkout ahead of or diverged from the
  remote: warn and skip the fast-forward. No merge commit, reset, stash, clean,
  or force operation is used.
- Offline, failed or timed-out Git, or lock contention: warn and continue the
  task using the current code. The next run retries.

When HEAD changes, PowerShell entries run themselves once in a fresh
PowerShell host before loading task code, preserving parameters and exit status.
The Bash entries source `update-task-checkout.sh`, which calls the same updater
through PowerShell 7 (`pwsh.exe` on PATH, falling back to the standard MSI
install) as `update-task-checkout.ps1 -UpdateOnly`, then re-execs the entry from
disk once with its arguments (Bash reads a script as it runs, so the old copy
must not carry on). Coreutils `timeout` bounds that Windows update to the
entry's deadline, with a 5-second kill grace period; a timeout or a missing
utility warns and lets the task continue. The waiting feed's 5-minute throttle
is by attempt, recorded in `~/.local/state/wsl-automation/checkout-update.stamp`:
starting a Windows PowerShell host and fetching every minute would cost more
than the publish itself, and an offline machine then retries once per interval
rather than every minute. Its 120-second deadline leaves room inside the task's
5-minute limit. Environment guards keep every entry from looping.
`pull-repo.ps1` remains a separate, manual general-purpose pull tool; scheduled
self-updates do not call it.

**Trust:** tasks execute whatever code is on `main`. The default branch is
PR-only through the [repo-settings rulesets](https://github.com/Adam-S-Daniel/repo-settings/blob/main/fleet.yml).
Reviewing and merging a change therefore also authorizes it to run on the next
task invocation. Dirty, divergent, or unavailable checkouts can continue to run
older or local code until their warning is resolved.

### Settings file for the Bash tasks (`settings.env`)

A value that names one of your own resources (a repository or URL) is set in
one place and has **no fallback in code**. The Bash tasks start through
`wsl.exe` from Task Scheduler with no environment of their own, so those values
live in `~/.config/wsl-automation/settings.env` inside the distro. Copy
[`config/settings.env.example`](config/settings.env.example) there and replace
its placeholder values with yours.

| Key | Task that uses it |
| --- | --- |
| `MEMORY_MAP_URL` | Memory map refresh (the claude-memory-map repository to clone) |
| `SKILLS_EVALS_URL` | Usage census and Session miner (the skills-evals repository to clone; the census also dispatches its `explorer-data.yml`) |
| `ACCOUNT_EXPORT_DIR`, `ACCOUNT_FEED_NAME` | Usage census, both optional: with both set the census also publishes skills-evals' `checks/account.json` (the AI Usage export folder as a WSL path, and the export's feed name for this loop's eval runs); with either missing it says `account checks: skipped` and nothing else changes |
| `USAGE_EVENTS_URL`, `USAGE_EVENTS_MIRROR` | Usage census, both optional: with both set it keeps a no-prune bare mirror of the private usage-events repository's `persistent/*` branches (see the census task below) |
| `AGENT_GUIDANCE_URL` | Memory curation (the `_agent-guidance` repository to clone) |
| `WAITING_FEED_URL` | Waiting feed (the feed repository it pushes to) |
| `LOOP_STATUS_WORK_DIR`, `LOOP_STATUS_EXPORT_DIR`, `LOOP_STATUS_OUTPUT`, `LOOP_STATUS_METER_HISTORY` | Loop status publish, only if you register it with `register-loop-status-task.ps1` (its work folder, the folder holding `meter-latest.json`, the status file it writes, the meter history CSV); it also uses `SKILLS_EVALS_URL` |
| `TASK_HEALTH_URL` | Task health publish (the repository it pushes to) |
| `CODEX_CLOUD_GUIDANCE_REPOSITORY` | Codex Cloud environment sync (the guidance repository as `owner/name`) |
| `WSL_AUTOMATION_AGENT_OWNER_ROOTS` | Agent workspace trust scripts and git hook, off Windows only (`:`-separated clone folders; see [Pre-trusting workspaces](#pre-trusting-workspaces-for-claude-code-and-codex)); read by PowerShell, not by the Bash tasks |

- **The file is read as data, never sourced.** One `KEY=VALUE` per line; blank
  lines and `#` comments are skipped, only the key a task asks for is taken
  (the last occurrence wins), a value starting with `~/` expands to your home
  directory, and nothing else is expanded: no quotes are stripped and no
  variable is substituted. A line that is neither a comment nor `KEY=VALUE`
  is an error that names its line number (never the path, which holds your
  user name).
- **The environment wins.** A key already set and non-empty in the task's
  environment is used as is, and the file is not read for it.
  `WSL_AUTOMATION_SETTINGS` points at a different file (tests use this).
- **Missing means exit 2.** When a key is unset or empty everywhere, the task
  exits 2 with `<KEY> is not set; set it in ~/.config/wsl-automation/settings.env
  (WSL_AUTOMATION_SETTINGS; see config/settings.env.example) or the
  environment`. The tasks that keep a log also write a line naming the key
  (`... setting <KEY> is missing or invalid`, with `exit=2`); no path goes into
  it. The resolver is `scripts/task-settings.sh`
  (`wsl_automation_require_setting KEY`).

### Backup task (default name: `WSL Ubuntu Daily Backup`)

The daily backup is a **live restic backup** run inside the running distro
(`Invoke-WslResticBackup`). `wsl --export` always stops the distro it exports
(see AGENTS.md), which killed running Claude Code sessions every night; restic
reads the live filesystem and stops nothing. Re-running `register-tasks.ps1`
switches an existing task to it in place - the task keeps its name.

- Runs `scripts\wsl-restic-backup.ps1` daily at a fixed time (default 02:00),
  then **retries every `-BackupRetryIntervalMinutes` (default 60 minutes) for
  the following day** if that run didn't complete - any pre-existing logon or
  other triggers on the task are replaced with just this one. Once a run
  succeeds, the remaining retries that day return `Skipped` with **no log
  line at all** (the date of the last success is kept in
  `%LOCALAPPDATA%\wsl-automation\restic-last-success.txt`).
- Runs as a **background (S4U) task in session 0** for the current user, like
  the keeper, so it never opens a window. It needs the same MSI pwsh and
  batch-logon right (see the prerequisites above).
- Settings: **allowed on battery** and not stopped when unplugged (a daily
  restic run takes a minute or two; the old AC-only rule was for a 27-65 GB
  export), 2 hour execution time limit, one instance at a time
  (`-MultipleInstances IgnoreNew`), no `-StartWhenAvailable` (the hourly retry
  catches up a missed run instead of firing straight into WSL's post-wake
  transition window). Does **not** wake the machine to run unless you pass
  `-WakeBackupToRun` - on Modern Standby (S0 low-power idle) laptops a
  scheduled wake can hang the machine in a half-woken state, so enable it only
  on hardware where scheduled wake is reliable, such as an S3-capable desktop.
  Settings and principal are rebuilt on every run of the installer, for a new
  or an existing task.
- **Wake guard.** Fewer than `-MinMinutesSinceWake` (default 10) minutes after
  a boot or a resume from sleep, the run is deferred (`DeferredRecentWake`)
  with one log line, and the next hourly retry tries again.
- **The backup itself** runs `scripts/wsl-restic-backup.sh` as root in the
  distro:

  ```
  wsl.exe -d Ubuntu -u root --cd "<scripts dir>" --exec /bin/bash ./wsl-restic-backup.sh /mnt/d/Backups/wsl-restic /root/.config/restic/password ./wsl-restic-excludes.txt none
  ```

  It clears stale locks (`restic unlock`), backs up `/` with
  `--one-file-system --exclude-caches` and the patterns in
  `scripts/wsl-restic-excludes.txt` at the lowest CPU and I/O priority, then
  keeps 7 daily, 4 weekly and 3 monthly snapshots (`restic forget`) and checks
  the repository (`restic check`). On `-WeeklyMaintenanceDay` (default
  Sunday) it also prunes (`--prune`) and reads a 5% sample of the data
  (`--read-data-subset=5%`). `/mnt/*` is excluded explicitly because
  `/mnt/wslg/distro` is a bind mount of `/` on the same device, which
  `--one-file-system` does not skip.
- **Exit codes** (logged with their meaning): `0` OK; `10` partial - a
  snapshot was saved but some files were unreadable (the task still
  succeeds); `20` restic not installed; `21` password file or repository
  missing; `30` backup failed; `40` forget/prune failed; `50` check failed.
  Anything but `0` or `10` fails the run.
- **What is logged** to `wsl-<distro>-backup.log` in `-BackupDir`: the start
  line, the exit code, restic's two summary lines (`Added to the repository:
  ...`, `processed ... files ...`) and the count of unreadable files
  (`errors=<n>`). Never a file path, a user name or the password.
- **One-way copy into the OneDrive folder** (`<BackupDir>\restic`) with
  robocopy, in an order that never lets OneDrive see a snapshot whose data
  has not arrived yet:
  1. everything except `snapshots\` (`/E`, never deletes);
  2. `snapshots\` (`/MIR`, so forgotten snapshots go too);
  3. on the weekly maintenance run only, which pruned: `index\`, then
     `data\` (`/MIR`).

  A robocopy exit code of 8 or more fails the run (robocopy's own output is
  never logged).
- **No backup lock.** The keeper waits on `backup.lock` so it doesn't launch
  a session into a distro an export is about to stop. restic stops nothing,
  so this backup doesn't take the lock.
- **Restore.** The whole distro, as a new distro, from the latest snapshot:

  ```
  restic -r <repo> --password-file <file> dump latest / --archive tar | wsl --import <name> <dir> -
  ```

  Verified 2026-10-20: the imported distro booted with file ownership, setuid
  bits and file capabilities intact. Single files or directories come back
  with `restic restore`, for example
  `restic -r <repo> --password-file <file> restore latest --target /tmp/restore --include /home/<you>/<path>`.
  Either works against the local repository or its OneDrive copy.

### Manual full export (`Invoke-WslBackup`)

`scripts\wsl-ubuntu-backup.ps1` (`Invoke-WslBackup`) is no longer scheduled
but stays available to run by hand, for example to take a `wsl --export`
image before a risky upgrade:

```powershell
.\scripts\wsl-ubuntu-backup.ps1 -BackupDir 'D:\Backups\wsl'
```

`wsl --export` stops the distro it exports - tar or vhdx, in use or not (see
AGENTS.md's "wsl --export stops the running distro" section) - so this
command is built around not exporting out from under a live session.

- **Before every export**, `Invoke-WslBackup` runs three checks, in order:
  1. **Wake guard.** If fewer than `-MinMinutesSinceWake` (default 10)
     minutes have passed since the machine last booted or resumed from
     sleep, the run is deferred (`DeferredRecentWake`) and logs one line
     explaining why - `wsl --export` can otherwise fail outright while WSL is
     still transitioning (see AGENTS.md).
  2. **Force check.** Once the newest existing backup (any tag/format) is
     at least `-ForceAfterDays` (default 3; 0 disables this) whole days old,
     or none exists yet, the export is forced through regardless of activity -
     a persistently busy distro must not be allowed to postpone every backup
     forever. A forced export stops the distro and ends running agent
     sessions, so it only happens inside the quiet overnight force window,
     `-ForceWindowStartHour` (default 2, inclusive) to `-ForceWindowEndHour`
     (default 6, exclusive), local time; a start hour greater than the end
     hour wraps midnight, and equal hours mean no restriction. Overdue but
     outside the window, the run falls through to the activity gate: an idle
     distro still backs up at any hour, a busy one is deferred (the log line
     says it is overdue and waiting for the window).
  3. **Activity gate**, unless forced (overdue and inside the force window) or `-IgnoreActivity` is passed: if the
     distro looks actively used (`Test-WslActivity` - see below), the run is
     deferred (`DeferredBusy`) rather than kill live work, and logs one line
     naming how many interactive processes and which command names (never
     raw arguments) made it look busy.

  A run that finds today's backup file already present returns `Skipped`
  with **no log line at all** - unlike the deferrals above, which do log one
  line each.
- **What counts as activity** (`Test-WslActivity`, via `ps` inside the
  distro): a `pts/*` pty (a real console tty, `console`, and no-tty `?` are
  always infrastructure, never counted) that carries at least one process
  outside the shell/login set (`login`, `bash`, `sh`, `dash`, `zsh`, `fish`)
  - an idle prompt loses nothing meaningful if the backup interrupts it, so a
  pty holding only a login and/or shell process is not activity. The Claude
  Code Remote Control session's own pty(s), and any pty carrying a
  `docker-desktop*` process (the WSL integration's own always-present proxy),
  are excluded outright. A `tmux`/`screen` multiplexer session (which
  commonly has no tty at all) always counts. The Remote Control session
  itself - the keeper's always-on session, kept alive so it can be driven
  from claude.ai or the phone - does **not** count as activity by itself.
  The Codex remote-control daemon the keeper keeps running has no pty, so
  it does not count as activity by itself; any terminal tab still open on
  it counts like any other pty process.
  **Known limitation:** this only sees processes with a real pty; VS Code
  Remote - WSL and other tty-less work (for example a `nohup`'d dev server)
  are not detected as activity and will not defer a backup.
- **A Claude Code session only counts as activity while it is busy.** Every
  `claude` process that isn't the Remote Control session gets its own status
  read from `~/.claude/sessions/<pid>.json` (one `wsl --exec` call per pid) -
  a per-session file Claude Code itself writes, observed in Claude Code
  2.1.282, undocumented and Claude Code-internal. Its `status` field is
  `busy` while a turn is running; anything else this check recognises as
  `idle` is not counted, and it and everything it spawned (MCP servers,
  shells) is excluded before the pty rules above run - a pty holding only an
  idle Claude session and a login shell is idle. Because the file's shape is
  undocumented, this **fails safe to busy** on anything unexpected: a missing
  file, a read failure, a parse error, a pid that doesn't match, or any
  status other than exactly `idle`.
- **Immediately before the export**, once the lock is held, the backup records
  the Claude Code sessions the export is about to stop (`claude agents
  --json`, including which are mid-turn) in the keeper's snapshot file
  (`-SessionSnapshotPath`, default `%LOCALAPPDATA%\wsl-automation\agents-snapshot.json`),
  marked restore-pending, so the keeper resumes them afterwards. If the list
  can't be read, the keeper's last snapshot is kept and marked restore-pending
  instead. Best-effort - a failure only logs and never fails the backup - and
  only the count is logged.
- Right after that, the Claude Code
  Remote Control session is stopped with `SIGTERM` (best-effort - a failure
  only logs). It doesn't count as activity and the keeper relaunches it
  within its own polling interval, so nothing is preserved by leaving it
  running through an export that is about to stop the whole distro anyway.
  Every idle Claude session found above is stopped the same way at the same
  point - it's resumable afterwards with `claude --resume` (the keeper does
  that from the snapshot), and the export is
  about to stop the whole distro regardless. Only the count of sessions
  stopped is logged, never a pid or session id.

### Keeper task (default name: `Claude Code Session Keeper`)

- Runs `scripts\ensure-claude-session.ps1` on a repeating interval (default
  every 5 minutes), starting from midnight of the day it was registered.
- Runs as a **background (S4U) task in session 0** - "run whether the user
  is logged on or not", no stored password. This is what keeps the frequent
  check from ever flashing a console window on the desktop: session 0 has no
  interactive desktop to draw one on. (An interactive task with
  `-WindowStyle Hidden` still flashes briefly, because Task Scheduler creates
  the console window before pwsh can hide it.) See the prerequisites above -
  this mode needs an MSI pwsh and the batch-logon right.
- Settings: allowed to run on battery, won't stop if the machine switches
  to battery mid-run, 2 hour execution time limit, and will not start a
  second instance while one is already running.
- Because it runs in session 0 it cannot open a terminal itself; when no
  Remote Control session is running it triggers the launcher task below.
- Every run that finds the Remote Control session running writes one
  timestamped **Claude Remote Control session present** line to
  **%LOCALAPPDATA%\wsl-automation\keeper.log** using timestamp format
  **yyyy-MM-dd HH:mm:ss**. The log rotates above 10 MiB to one
  **keeper.log.1** archive, replacing the previous archive.
- **Session snapshot and restore.** Every run that finds the Remote Control
  server alive records the active Claude Code sessions (`claude agents
  --json`, run through `bash -l -c` so `~/.local/bin` is on PATH: session id,
  cwd, kind and whether it is mid-turn, never its name) in `%LOCALAPPDATA%\wsl-automation\agents-snapshot.json`
  (`-SessionSnapshotPath`), written atomically and never overwritten when the
  list could not be read. A run that finds the server dead - you quit it, or a
  manual export's `wsl --export` stopped the distro - launches a new one and then
  resumes every snapshotted session that is no longer listed, from its own
  cwd, with `claude --bg --resume <session-id>`, the same command that
  restores one by hand. A session that was mid-turn is resumed with a prompt
  telling it to continue the interrupted task; an idle one is resumed idle.
  Sessions still listed are skipped, so a repeated restore is harmless. If the list can't be read in that run (typically the
  distro is still stopped while the launcher boots it), the snapshot is marked
  `restorePending` and the next run restores before it refreshes anything.
  The manual export backup writes that same restore-pending snapshot itself,
  right before it stops the distro (see above), because the keeper's refresh fires at the same
  minute as the backup and can miss a session that was busy; the refresh never
  overwrites a restore-pending snapshot and skips its write while a fresh
  backup lock is held. The keeper log records session ids and counts, never a
  cwd or session name.
  `-NoSessionRestore` turns the restore off; `-DryRun` only logs the ids it
  would resume.
- **Known limitation:** for a stop that is not a backup (a crash), the snapshot
  is up to one keeper interval old, so a session you deliberately ended within
  the last interval before `claude rc` died is brought back.
- **Codex remote control.** After the Claude handling, if Codex's
  remote-control daemon is not running (`Test-CodexRemoteControl`, via
  `pgrep -af codex`), it triggers the Codex remote control launcher task
  below. `-NoCodexRemoteControl` turns this off, and `register-tasks.ps1`
  passes it to the keeper task unless you give it `-EnableCodexTasks`.
- **WSL user manager.** After the backup lock wait and before the session
  work, if the default user's systemd user manager (`user@<uid>.service`) has
  died - it takes `/run/user/<uid>` with it, which breaks new shells, snap apps
  and user timers - the keeper restarts it with `loginctl enable-linger`
  (`disable-linger` first when linger is already on), which needs no password
  (`Repair-WslUserRuntime`). Best effort: it never fails the run, never boots a
  stopped distro, and the common path is one cheap probe that logs nothing.
  Linger is intentionally enabled on this machine. Why it exists: the
  2026-10-04 `kill(-1, SIGKILL)` from
  [skills-evals#250](https://github.com/Adam-S-Daniel/skills-evals/pull/250).
- **Stub `.git` in `~/repos`.** Right after that, the keeper checks that
  `~/repos` holds no `.git` that is not a real git repository (no `HEAD` file
  or `objects` folder), and logs one warning line per run while one exists
  (`Test-ClaudeStubGitDir`). Such a stub makes Claude Code treat `~/repos` as a
  repository, so every claude.ai Project thread that asks for a worktree fails
  to start and reports the session dropped. The fix is
  `mv ~/repos/.git ~/repos/.git.stray`, then a restart of `claude rc`. The check
  only warns and changes nothing; see the AGENTS.md note on the stub `.git`.

### Launcher task (default name: `Claude Code Session Launcher`)

- Has **no trigger of its own** - it only ever runs on demand, started by
  the background keeper when no Remote Control session is found.
- Runs **interactively** as the current user, so the Windows Terminal window
  it opens is visible on the desktop. Its action is `wt.exe` directly (not
  pwsh), selecting the distro's Windows Terminal profile (`-p <DistroName>`,
  for the correct icon/colours) and running
  `wsl.exe -d <DistroName> --cd ~ -- bash -l -c "cd ~/repos || cd ~ && exec claude rc --spawn same-dir"`.
  The command is quoted so it reaches `bash -c` as one argument - unquoted,
  `rc` becomes bash's `$0` and you get a plain local session the
  keeper never recognizes, so it relaunches every interval.
  `--spawn same-dir` pins Remote Control's spawn mode, so a `worktree` mode
  saved for `~/repos` in `~/.claude.json` (`~/repos` is not itself a git
  repo) cannot break every spawned session.
  Because it is a separate GUI process, opening a session never flashes a pwsh
  console either. It only produces a usable session when a user is logged on
  interactively at the console; it is not meant to work headlessly.
- The session opens in **`~/repos`** inside the distro. The `cd` is bash's job,
  not `wsl.exe`'s: `wsl --cd` takes only the bare `~`, an absolute Linux path
  starting with `/`, or an absolute Windows path, so `--cd ~/repos` would be
  read as a Windows path - and the absolute Linux path can't be hardcoded here
  because the distro username isn't known when the argument list is built.
  `|| cd ~` means a missing `~/repos` costs you the working directory, not the
  session: without it the failed `cd` would short-circuit the `&&`, the tab
  would close before `claude` started, and the keeper would reopen it every
  interval forever.

### Codex remote control launcher task (default name: `Codex Remote Control Launcher`)

- **Disabled by default.** `register-tasks.ps1` registers or updates it and
  then disables it; pass `-EnableCodexTasks` to enable it (the keeper then
  runs without `-NoCodexRemoteControl`).
- Built exactly like the Claude Code launcher above - interactive, on demand,
  no trigger of its own, `wt.exe` as the action - but the tab is titled
  "Codex Remote Control" and runs
  `wsl.exe -d <DistroName> --cd ~ -- bash -l -c "cd ~/repos || cd ~ && exec codex remote-control start"`.
  The same quoting, `~/repos`, and `|| cd ~` reasoning applies.
- `codex remote-control start` (experimental in codex-cli 0.160.0) starts
  Codex's app-server daemon with remote control enabled. The daemon runs in
  its own session with no terminal (reparented to `/init`), and the command
  returns as soon as it has started it, so **the "Codex Remote Control" tab
  closes within seconds and there is normally no Codex tab to see**. That is
  the intended, headless steady state, not a failed launch. The keeper checks
  for the **daemon**, not the tab:
  a `codex app-server` process with both `--remote-control` and
  `--managed-daemon`, or a still-running `codex remote-control start`.
  So a closed tab is not relaunched while the daemon lives, and a daemon
  that some other Codex process already started counts too.
- **To confirm it is running**, look for the daemon inside the distro with
  `pgrep -af 'codex app-server.*--remote-control'`; `~/.codex/app-server-daemon/app-server.pid`
  records its pid and start time. Each keeper launch logs
  `Started codex remote-control start` in `keeper.log`; a run that finds the
  daemon alive logs nothing about Codex.
- **Two environments with this machine's name in the Codex app is expected** when
  the Codex desktop app is also open: it runs its own `codex app-server` inside
  WSL with `CODEX_HOME` pointing at the Windows `%USERPROFILE%\.codex`, so it
  registers for remote control under a different installation id but the same
  server name. The keeper's daemon is the one using the WSL `~/.codex`, and it
  stays up when the desktop app is closed.
- `codex remote-control pair`/`stop`, `codex exec`, `codex agents`, the
  `codex app-server daemon pid-update-loop` helper, a `codex app-server`
  without remote control, and an editor with those words in a file name do
  not count.
- Earlier versions registered this task as `Codex Agents Launcher`, running
  `codex agents`. Re-running `scripts\register-tasks.ps1` registers the new
  task but does not remove the old one; delete it with
  `Unregister-ScheduledTask -TaskName 'Codex Agents Launcher'`.

### ccstatusline config sync task (default name: `ccstatusline Config Sync`)

- Runs `scripts\sync-ccstatusline-config.ps1` every 5 minutes as a background
  S4U task for the current Windows user (same MSI PowerShell and batch-logon
  prerequisites as the keeper).
- Copies the WSL `~/.config/ccstatusline/settings.json` to
  `%USERPROFILE%\.config\ccstatusline\settings.json`. WSL is the source of
  truth: the Windows copy is kept read-only, and the task never writes back
  into WSL.
- A shut-down distro (or a source file that is not there) is a no-op that
  keeps the existing Windows copy rather than treating it as deleted.
- Logs outcomes to `%LOCALAPPDATA%\wsl-automation\ccstatusline-sync.log`. A run
  that finds the copy already in sync logs nothing.

#### Windows runtime (one-time)

The task copies only the layout. Windows Claude Code also needs its own
runtime (Bun plus the `ccstatusline` npm package) and its own `statusLine`
entry in `%USERPROFILE%\.claude\settings.json`, because `statusLine` is a
per-OS command: the WSL entry points at a Linux path, and the settings sync
skill deliberately never copies it. From a normal (non-elevated) PowerShell 7
prompt:

```powershell
.\scripts\install-ccstatusline.ps1
```

It is idempotent, installs Bun with winget when needed, pins the Bun and
ccstatusline versions, backs up `settings.json` before editing it, and refuses
to replace a different existing `statusLine` unless you pass `-Force`. Restart
Windows Terminal (and any Windows Claude Code sessions) afterwards so they pick
up the new PATH.

### WSL memory log task (default name: `WSL Memory Log`)

- Runs `scripts\log-wsl-memory.ps1` (`Write-WslMemorySample`) every 5 minutes
  (`-MemoryLogIntervalMinutes`) as a background S4U task for the current
  Windows user (same MSI PowerShell and batch-logon prerequisites as the
  keeper). It exists to show over time whether `.wslconfig`'s `memory=` limit is
  right: how much of the machine the WSL VM really uses, and how hard it is
  pressed.
- Appends one row to `%LOCALAPPDATA%\WslMemoryLog\samples.csv` (`-MemoryLogDir`;
  the path is resolved when you register the task and passed to it
  explicitly). The file is created with a header on the first run and only
  ever grows, by about 300 rows a day, so trim it or delete it when you have
  your answer.
- Columns, in this order, all sizes in GB to two decimals: `Time` (local),
  `Win_TotalGB`, `Win_AvailGB`, `Win_StandbyGB`, `Win_ModifiedGB`,
  `Win_CommitGB`, `Win_CommitLimitGB`, `Win_PagefilePct` (one decimal),
  `Win_CompressionGB`, `Chrome_PrivateGB`, `VmmemWSL_WSGB`, `VmmemWSL_PrivGB`,
  `OtherVmmem_WSGB`, `OtherVmmem_PrivGB`, `WSL_Running` (1 or 0), then from
  inside the distro `WSL_TotalGB`, `WSL_UsedGB` (total minus available),
  `WSL_AvailGB`, `WSL_CacheGB` (cached plus buffers), `WSL_AnonGB`,
  `WSL_SwapUsedGB`, `WSL_CommittedGB`, and `WSL_PSISome300` /
  `WSL_PSIFull300` (the 5-minute memory pressure averages).
- It never starts WSL. The distro is read only while the `vmmemWSL` process
  exists; otherwise `WSL_Running` is `0` and the `WSL_*` columns are empty. A
  failed read of the distro leaves them empty too, and the row is still
  written. The Windows counter names are English, so it needs an English
  Windows.
- To stop it, run `Disable-ScheduledTask -TaskName 'WSL Memory Log'` (or
  `Unregister-ScheduledTask` to remove it). Re-running `register-tasks.ps1`
  puts it back.

### Claude settings sync task (default name: `Claude Settings Sync`)

- Runs `scripts\sync-claude-settings.ps1` (`Invoke-ClaudeSettingsSync`) every 15
  minutes (`-ClaudeSettingsSyncIntervalMinutes`) as a background S4U task for the
  current Windows user (same MSI PowerShell and batch-logon prerequisites as the
  keeper), with `StartWhenAvailable` on so one run missed while the machine slept
  is caught up. It runs the `Sync-ClaudeSettings.ps1` script of the
  `sync-cc-settings-between-wsl-and-windows` skill from the `adam-agentskills`
  clone beside this repository (`D:\repos\<owner>\adam-agentskills`, kept current by the
  clone-sync task), unattended: a three-way merge of the Windows and WSL
  `settings.json` against a snapshot of its last result. A value only one side
  changed wins, a delete propagates, and a value both sides changed differently
  is left alone and counted.
- **It plans only until you turn writes on.** Registered as above (or by
  `register-tasks.ps1` with no extra switch), the task passes no `-Live`, so the
  script runs with `-DryRun` and writes no settings, backup or snapshot. Re-run
  `register-tasks.ps1 ... -ClaudeSettingsSyncLive` to switch the same task to
  live, and re-run it without the switch to go back to a dry run.
- **It never starts WSL.** It runs only while the distro is already running and
  logs `skipped` otherwise.
- **What it logs.** One line per run in
  `%LOCALAPPDATA%\wsl-automation\claude-settings-sync.log`, the script's own
  summary: `sync-claude-settings mode=dry-run outcome=planned snapshot=absent
  windows=write(N keys) wsl=nochange conflicts=C`. Counts and fixed words only;
  a failure logs the exit code and nothing the script printed. The key-level
  report (key names and same / changed / added / removed markers, never values)
  is written, replacing the last, to
  `%LOCALAPPDATA%\wsl-automation\claude-settings-sync-report.txt`: read it
  before turning writes on.
- **What stays per OS.** Keys that carry a command, an absolute path or an
  OS-specific choice (`hooks`, `statusLine`, `permissions.additionalDirectories`,
  the `adam-non-coding-local` plugin entries, and the rest of the skill's
  per-file list) are never copied across.
- **Conflicts with `setup.sh --owner-machine`.** `setup.sh` also writes
  `settings.json` (marketplaces and plugin enablement, in each home). Its
  per-OS decision, `adam-non-coding-local` off on Linux and on for Windows, is
  one of the per-file keys, and the rest it writes identically in both homes,
  so the two do not fight. Re-run `setup.sh --owner-machine` after a plugin
  change as before; the next sync run carries it across.
- To stop it, run `Disable-ScheduledTask -TaskName 'Claude Settings Sync'` (or
  `Unregister-ScheduledTask` to remove it).

### Codex Cloud environment sync task (default name: `Codex Cloud Environment Sync`)

- **Disabled by default.** `register-tasks.ps1` registers or updates it and
  then disables it; pass `-EnableCodexTasks` to enable it.
- Runs `scripts\sync-codex-cloud-environments.ps1` at exactly 00:00 and 12:00.
  A missed time remains missed; it does not use `-StartWhenAvailable` or wake
  the computer.
- Runs as a background S4U task for the current Windows user, is allowed on
  battery, has a 15 minute execution limit, and ignores a second overlapping
  instance. It uses the same MSI PowerShell and batch-logon prerequisites as
  the keeper.
- First checks that the selected WSL distro is already running. A stopped
  distro is skipped without invoking a distro command. When it is running, the
  task refreshes the authenticated Codex CLI state, pages through the Code
  Review repository inventory, and maps each repository to a connected GitHub
  connector by an exact repository-name lookup. It uses authenticated GitHub CLI
  metadata to skip forks, so only connected non-forks receive environments. Each
  environment has only its target repository selected, including the guidance
  repository's own environment. Automatic setup is disabled. Setup and
  maintenance use the same generated script, starting in the selected
  repository's checkout:

  ```bash
  set -euo pipefail
  cd /workspace/<target-repository>
  if [[ -f package-lock.json ]]; then npm ci; fi
  fleet_pin_commit=<pinned _agent-guidance commit>
  fleet_pin_sha256=<SHA-256 of fleet-memory.sh at that commit>
  fleet_guidance_install() ( ... )   # _agent-guidance's docs/codex-cloud.md recipe
  fleet_guidance_install || exit 1
  ```

  Fleet repositories no longer carry `.claude/hooks/fleet-memory.sh`
  ([_agent-guidance ADR 0043](https://github.com/Adam-S-Daniel/_agent-guidance/blob/main/docs/decisions/0043-the-owner-only-guidance-leaves-the-consumer-repos.md)),
  so the guidance step downloads that installer from `_agent-guidance` at a
  pinned commit, checks its SHA-256, and runs it with `--codex-cloud` and
  `base.md` from `_agent-guidance`'s `main` as the payload. A failed download,
  digest check or commit lookup fails setup. The function is
  [`docs/codex-cloud.md`](https://github.com/Adam-S-Daniel/_agent-guidance/blob/main/docs/codex-cloud.md)'s
  recipe; the pin is `fleet_pin_commit` and `fleet_pin_sha256` in
  `scripts/sync-codex-cloud-environments.sh`, bumped together.

  A repository without `skills.lock` reports a healthy skills skip. An enrolled repository
  must also contain its delivered `.claude/hooks/skills-bootstrap.sh`; a missing
  or invalid lock or hook fails setup. For an enrolled repository, the script
  downloads a reviewed [immutable bootstrap revision](https://github.com/Adam-S-Daniel/adam-agentskills/blob/1ecea2593bcbca6b6073eedf50bb4ffa90ee77e8/.claude/hooks/skills-bootstrap.sh), checks its SHA-256
  digest, and runs it with `CLAUDE_PROJECT_DIR` set to that repository and
  `--codex-cloud`. The bootstrap reads from `/dev/null` because Cloud keeps
  setup stdin open. The repository's own lock controls which skills install.
  The reconciler updates only setup, maintenance, the selected repository,
  and automatic setup when those fields drift; unrelated environment settings
  remain in place.

  The reconciler requires `codex`, `curl`, `jq`, `flock`, and `mktemp` inside
  the distro. Its status output is aggregate-only and excludes account,
  repository, environment, and response-body data.
- The synchronizer calls Codex's private ChatGPT web API. That contract is not
  a public stability guarantee, so this script may need an update if Codex
  changes the environment or repository-discovery endpoints.
- Logs outcomes, without response data, to
  `%LOCALAPPDATA%\wsl-automation\codex-cloud-sync.log`.

### Usage census task (default name: `Usage Census Publish`)

- Runs `scripts/publish-usage-census.sh` inside the distro once a day at
  12:37 (`-UsageCensusTime`). The wrapper shallow-clones skills-evals `main`
  and runs that copy's `scripts/publish_usage_census.sh`, which reads
  `~/.claude/projects` and pushes `usage/latest.json` to skills-evals'
  `persistent/eval-results` branch. It clones `main` rather than using a local checkout
  because the local checkout may be on any feature branch. See
  [CENSUS.md](https://github.com/Adam-S-Daniel/skills-evals/blob/main/evals/usage/CENSUS.md)
  for what the census records.
- After a run that pushed a changed census (the publisher's summary says
  `; published;`), it runs
  `gh workflow run explorer-data.yml` inside the clone it just made (so `gh`
  resolves the repository from the clone's origin; the workflow runs only on the
  default branch), so the
  [Evals Explorer data](https://github.com/Adam-S-Daniel/skills-evals/blob/main/.github/workflows/explorer-data.yml)
  rebuilds the same day instead of at its 09:41 UTC cron. Unchanged and
  `--dry-run` runs dispatch nothing. A failed or timed-out dispatch keeps the push, appends
  `explorer dispatch: failed (...)` to the log line and exits `5` (a publisher
  failure keeps its own code), so Task Health shows it. Needs `gh` logged in with a token that can
  dispatch workflows on that repository (classic token or OAuth login: `repo`;
  fine-grained: Actions write). It uses the owner's workstation login, like the
  census push itself, rather than a GitHub App, because this task already runs
  as the owner on this machine.
- Optional guard against losing the private usage-events branch: set both
  `USAGE_EVENTS_URL` (the private repository that holds `persistent/usage-events`)
  and `USAGE_EVENTS_MIRROR` (a path for a bare mirror, under `~/.local/state/`,
  not `~/.cache`, which the backup skips). Each run then fetches that
  repository's `+refs/heads/persistent/*:refs/heads/persistent/*` into the mirror
  (created with `git init --bare` on the first run, never pruned, so a branch
  deleted on the remote stays in the mirror) and passes both settings to
  `publish_usage_census.sh`, which stops with a named error instead of
  re-creating a branch the mirror still holds. A failed fetch only adds a
  warning line to the log and the run goes on. With either setting missing,
  nothing changes.
- Optional account checks: set `ACCOUNT_EXPORT_DIR` (the folder AI Usage's
  collector writes `usage-hourly.json` to, as a WSL path) and `ACCOUNT_FEED_NAME`
  (the export's feed name for this loop's eval runs). The wrapper exports each
  one that is set to `publish_usage_census.sh`, which then also publishes
  `checks/account.json` (numbers only; see CENSUS.md). With either missing the
  publisher's summary says `account checks: skipped (<name> not set)`; nothing
  else changes.
- The action is `wsl.exe` directly, with no pwsh in between:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./publish-usage-census.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0), so
  no console window ever appears. The WSL git authenticates through
  `gh auth git-credential` with a file-stored token, which works in an S4U
  logon.
- Allowed on battery, 15 minute execution limit, ignores a second overlapping
  instance. There is no `-StartWhenAvailable`: a missed day stays missed (the
  census's 14-day freshness window and 6-day re-publish absorb it), and a
  catch-up at wake would land in WSL's post-wake transition window. 12:37 keeps
  it well clear of the backup's `:00` hourly retries.
- Appends one line per run (UTC time, exit code, totals-only summary) to
  `~/.cache/usage-census.log` inside the distro.
- Run it now: `Start-ScheduledTask -TaskName 'Usage Census Publish'`.
- Check it:
  - `(Get-ScheduledTaskInfo -TaskName 'Usage Census Publish').LastTaskResult`
    is `0`.
  - In WSL, `tail ~/.cache/usage-census.log`.
  - `git ls-remote https://github.com/Adam-S-Daniel/skills-evals persistent/eval-results`
    shows the branch head moving after a publish.

### Session miner task (default name: `Session Miner`)

- Runs `scripts/run-session-miner.sh` inside the distro once a day at 12:47
  (`-SessionMinerTime`), ten minutes after the usage census. The wrapper
  shallow-clones skills-evals `main` and runs that copy's
  `scripts/run_session_miner.sh`, which mines your own Claude Code transcripts
  for lessons. It runs only on your own computer (skills-evals ADR 0015):
  transcripts never leave the machine, and only redacted proposal files are
  pushed, to the `persistent/lessons` branch of adam-agentskills-private.
- **It needs a denylist file.** The miner reads `PRIVACY_DENYLIST_FILE`, which
  the wrapper defaults to `~/.config/privacy-denylist.txt` inside the distro.
  Without that file the miner exits `2` and mines nothing, so the task shows a
  nonzero `LastTaskResult` until you create it.
- The action is `wsl.exe` directly, as for the census:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./run-session-miner.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0), with
  the same settings as the census: allowed on battery, 15 minute execution
  limit, ignores a second overlapping instance, no `-StartWhenAvailable`.
- Appends one line per run (UTC time, exit code, counts-only summary) to
  `~/.cache/session-miner.log` inside the distro.
- Run it now: `Start-ScheduledTask -TaskName 'Session Miner'`. To try it
  without pushing anything, run `bash scripts/run-session-miner.sh --dry-run`
  in WSL.
- Check it:
  - `(Get-ScheduledTaskInfo -TaskName 'Session Miner').LastTaskResult` is `0`.
  - In WSL, `tail ~/.cache/session-miner.log`.

### Memory map refresh task (default name: `Memory Map Refresh`)

- Runs `scripts/run-memory-map-refresh.sh` inside the distro once a week, on
  Sunday at 09:17 (`-MemoryMapRefreshDay`, `-MemoryMapRefreshTime`): away from
  the Monday noon to 2 PM ET window and the 12:37 to 12:47 daily census and
  miner slot. The wrapper shallow-clones claude-memory-map `main` and runs that
  copy's `scripts/weekly_refresh.py`, which fetches cloud sessions (read-only),
  reruns the collector, and when public files changed pushes a fresh branch and
  opens a pull request. It never pushes to `main`. No model is called, so the
  run spends no tokens and no plan allowance.
- **Settings.** `MEMORY_MAP_URL` (the repository to clone) is required and has
  no default; a missing value logs a line naming it and exits `2`. The optional
  `OBSERVE_MEMORY_TRANSCRIPTS`, `OBSERVE_MEMORY_CLOUD_EVENTS`,
  `OBSERVE_MEMORY_DESKTOP_APP_DATA` and `OBSERVE_MEMORY_CLAUDE_EXPORT` are
  passed to the collector only when set (see `config/settings.env.example`).
  The collector's private data lives in `~/.local/state/claude-memory-map`
  (`MEMORY_MAP_STATE`), outside any repository.
- The action is `wsl.exe` directly, as for the session miner:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./run-memory-map-refresh.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0), with
  its own settings: allowed on battery, `-StartWhenAvailable` with 3 restarts
  10 minutes apart, ignores a second overlapping instance, and a 60 minute
  execution limit (the fetch and the collector can outlast the 15 minute limit
  of the daily publish tasks).
- Appends one line per run (UTC time, exit code, the script's one count-free
  status line) to `~/.cache/memory-map-refresh.log` inside the distro.
- Run it now: `Start-ScheduledTask -TaskName 'Memory Map Refresh'`. To try it
  without pushing anything, run `bash scripts/run-memory-map-refresh.sh --dry-run`
  in WSL.
- Check it:
  - `(Get-ScheduledTaskInfo -TaskName 'Memory Map Refresh').LastTaskResult` is `0`.
    `4` means the run finished but the cloud fetch has ended `partial` (out of
    its time budget) for three or more runs in a row, so it is not keeping up;
    the daily task health snapshot lists this task, so the fleet-health audit
    sees that code.
  - In WSL, `tail ~/.cache/memory-map-refresh.log`.

### Memory curation task (default name: `Memory Curation`)

- Runs `scripts/run-memory-curation.sh` inside the distro once a day, at
  13:47 (`-MemoryCurationTime`), an hour after the session miner. It
  is the machine half of the routine in
  [_agent-guidance's `docs/routines/memory-curation.md`](https://github.com/Adam-S-Daniel/_agent-guidance/blob/main/docs/routines/memory-curation.md):
  the wrapper shallow-clones `_agent-guidance` `main` and starts a headless
  Claude session in that copy, with a short prompt that points at the doc.
- **It covers both Claude homes on this machine.** Claude Code keeps memory in
  the WSL home (`${CLAUDE_CONFIG_DIR:-~/.claude}`) and in the Windows home
  (`%USERPROFILE%\.claude`). The wrapper resolves the Windows home at run time
  (`cmd.exe` through WSL interop, then `wslpath`; override it with
  `WINDOWS_CLAUDE_HOME`), passes every `projects/*/memory/` directory of both
  homes to the session, and runs on the WSL home alone, with
  `windows_home=unresolved` in the log, if the Windows one cannot be resolved.
- **Memory is private.** Claude's final summary is written to
  `~/.cache/memory-curation/last-summary.md` (mode 600) and printed to stdout.
  The log, `~/.cache/memory-curation.log`, gets one line per run (UTC time, exit
  code, mode, and counts of homes, memory directories, notes and archived
  notes before and after) and never a path, note name, note text, or Claude
  output.
- The action is `wsl.exe` directly, as for the session miner:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./run-memory-curation.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0), with
  the session miner's settings except for a 3 hour execution limit: allowed on
  battery, ignores a second overlapping instance, no `-StartWhenAvailable`. The
  wrapper stops Claude itself after 2 hours (`MEMORY_CURATION_TIMEOUT`) and
  runs it on Sonnet, whatever the machine's default model is
  (`MEMORY_CURATION_MODEL`).
- Run it now: `Start-ScheduledTask -TaskName 'Memory Curation'`. To try it
  without starting Claude, run `bash scripts/run-memory-curation.sh --dry-run`
  in WSL: it runs the routine's `memory_audit.py` over every memory directory
  and exits `1` if any audit fails.
- Check it:
  - `(Get-ScheduledTaskInfo -TaskName 'Memory Curation').LastTaskResult` is `0`.
  - In WSL, `tail ~/.cache/memory-curation.log`.

### Waiting feed task (default name: `Claude Waiting Feed Publish`)

- Runs `scripts/publish-waiting-feed.sh` inside the distro every minute,
  indefinitely. It lists your Claude Code cloud sessions from
  `GET https://api.anthropic.com/v1/code/sessions` (up to three pages of 100,
  plus one call for the `hearth-thread`, `cowork-local` and `cowork-remote`
  tags), keeps the ones waiting on you, and pushes `feed.json` to the
  `persistent/waiting-feed` branch of the private
  [waiting-feed](https://github.com/Adam-S-Daniel/waiting-feed) repository.
  It never writes `main`: waiting-feed is a fleet repo, its `main` takes
  changes only through pull requests, and the agent-checks pre-push hook
  refuses a direct push there.
- The action is `wsl.exe` directly, as for the census:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./publish-waiting-feed.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0).
  Allowed on battery, 5 minute execution limit, ignores a second overlapping
  instance, no `-StartWhenAvailable` (a missed minute is just skipped). Like
  every task it updates its checkout from `main` first, but at most every 5
  minutes and within 120 seconds (see
  [Checkout update before every scripted task](#checkout-update-before-every-scripted-task)).
  `wsl.exe --exec` starts a non-login shell, so the script
  appends `~/.local/bin` to `PATH` itself to find a user-installed `jq`.
- **Linux and WSL only.** On macOS, Claude Code keeps its login in the
  Keychain and writes `~/.claude/.credentials.json` only as a fallback, and this
  script does not read the Keychain. Without that file it prints one line
  saying so, logs it and exits `1`.
- **It never refreshes the login.** The token comes from
  `.claudeAiOauth.accessToken` in `~/.claude/.credentials.json` (the
  organization from `~/.claude.json`) and is passed to curl through a private
  headers file, never on a command line; the file is deleted as soon as the
  API calls finish, and lives under `$XDG_RUNTIME_DIR` (else `/run/user/<uid>`,
  else `/tmp`). curl runs with `-q` (no `~/.curlrc`) and `--proto =https`, and
  identifies itself as `waiting-feed-publisher/1`. When the token has expired,
  the feed says so until Claude Code itself renews it.
- **The endpoint is undocumented.** It is the one the Claude Code CLI uses; it
  can change or be refused without notice.
- **What is kept.** Sessions whose `status_bucket` is `blocked` (bucket
  `wait`) or `review_ready` (bucket `review`); archived sessions and anything
  tagged `hearth-overview` are dropped; items are deduplicated by id and sorted
  newest first. Items whose id is not of the `cse_` form are dropped.
- **`feed.json`**:

  ```json
  {
    "generated_at": "2026-10-24T15:04:05Z",
    "ok": true,
    "error": null,
    "items": [
      {
        "id": "cse_...",
        "link": "https://claude.ai/code/session_...",
        "title": "...",
        "bucket": "wait",
        "kind": "Claude Code",
        "updated_at": "2026-10-24T15:00:00Z",
        "ask": "What the session is waiting for, or null",
        "unread": true
      }
    ]
  }
  ```

  `kind` is `Project thread` (tag `hearth-thread`, or origin `claude-in-hearth`),
  `Cowork` (tags `cowork-local` or `cowork-remote`), or from the origin
  `Claude Code`, `Desktop`, `iPhone`, `Android`, `Web`, else `Session`. `ask`
  is the session's `needs_action`, else its `status_detail`, capped at 400
  characters; `title` is capped at 200. Both are session text copied to
  GitHub, so obvious credential shapes in them (`sk-`, `ghp_`, `github_pat_`,
  `AKIA`, Slack tokens, `Bearer ...`) are replaced with `[redacted]` first. The API exposes no project or thread ids, so `link` is always the
  plain session page.
- **Failures** keep the previous items and set `ok` to `false` with an `error`
  code, and the script exits nonzero: `no_credentials` (credentials file
  missing or unreadable), `login_expired` (token past `expiresAt`, or any HTTP
  401), `http_<code>` (any other HTTP status), `network` (curl failed),
  `bad_response` (the body was not the expected JSON).
- **Publishing.** The clone is `~/.cache/waiting-feed` (`WAITING_FEED_DIR`),
  cloned from `WAITING_FEED_URL` (a [required setting](#settings-file-for-the-bash-tasks-settingsenv), no default) when missing; a clone whose `origin` is any
  other repository is refused. Each run first fetches (with `--prune`) and
  resets the clone to `origin/main`, which keeps the hooks it carries current;
  the previous feed is read from `origin/persistent/waiting-feed`, so a commit
  made there by hand can't block later pushes. Nothing is committed while
  `ok`, `error` and `items` equal the committed ones and the last commit is
  under 15 minutes old; after that an unchanged feed is committed anyway as a
  heartbeat so a reader can tell the publisher is alive. The feed branch keeps
  exactly one commit, whose tree holds only `feed.json`: each publish pushes a
  new parentless commit with `--force-with-lease`, built with `hash-object` and
  `mktree` rather than the clone's index, so the clone stays clean and fleet
  files on `main` never ride along. Earlier titles and asks are not kept in its history
  (GitHub may still hold replaced commits by hash for a while). Commits use the
  noreply identity and a UTC date. Clone, fetch and push each time out after 60
  seconds and never prompt for credentials. A failed push is logged and exits
  nonzero, and the next run tries again.
- Output is one aggregate line per run, for example
  `waiting feed: ok=true wait=2 review=5 published=yes`, never titles, ids or
  tokens. The same line with a UTC time and exit code is appended to
  `~/.cache/waiting-feed.log` (`WAITING_FEED_LOG`) only when a run published or
  failed; past 2,000 lines the log is cut to its newest 1,000.
- Dry run (fetch and report, but no write, commit or push) from inside the
  distro: `bash scripts/publish-waiting-feed.sh --dry-run`.
- Run it now: `Start-ScheduledTask -TaskName 'Claude Waiting Feed Publish'`;
  check `(Get-ScheduledTaskInfo -TaskName 'Claude Waiting Feed Publish').LastTaskResult`
  is `0` and `tail ~/.cache/waiting-feed.log` in WSL.

### Loop status publish task (default name: `Loop Status Publish`)

- **Opt-in, with its own registration script.** `register-tasks.ps1` does not
  know this task: it is not in the default set, and re-running the installer
  neither registers, updates nor removes it. It is for a machine that also runs
  the AI Usage dashboard's collector, which reads the status file this task
  writes. Register it, from a normal (non-elevated) PowerShell 7.6+ prompt in
  the Windows checkout, with:

  ```
  pwsh -NoProfile -File .\scripts\register-loop-status-task.ps1
  ```

  It creates the task, or updates it in place when it exists; `-WhatIf` shows
  what it would do, and `-Unregister` removes the task. It takes `-TaskName`,
  `-DistroName`, `-ScriptsDir`, `-WslExePath` and `-ConhostPath`.
- Runs `scripts/publish-loop-status.sh` inside the distro every 5 minutes,
  indefinitely. It runs `scripts/loop_status.py collect` from a persistent
  depth-1 checkout of skills-evals (`SKILLS_EVALS_URL`, kept under
  `~/.local/state/wsl-automation/loop-status/skills-evals` and refreshed at
  most every 15 minutes) with a work folder of its own (`LOOP_STATUS_WORK_DIR`),
  and writes the schema-1 document it prints to `LOOP_STATUS_OUTPUT`: to a
  temporary file in the same folder, then renamed over the output, and only
  after the document parses as schema 1 and is within the reader's 256 KB limit.
  A failed run leaves the previous file in place.
- **It exits 0 at once** (logging why) when the collector is not running, so
  nobody reads the card: the newest sign of life in `LOOP_STATUS_EXPORT_DIR` is
  more than 15 minutes old, or there is none. The signs are `ran_at` in
  `collector-run.json`, which the collector writes on every run, and the
  modification time of `meter-latest.json`, which it writes only when its usage
  reading succeeded (a collector that predates `collector-run.json` writes only
  that). `meter-latest.json` alone would skip every run for the hours the usage
  endpoint holds the collector off, although the collector runs every 5 minutes;
  such a run collects on the old reading, which the status document marks as too
  old to trust. No setting is involved: both files sit in the folder
  `LOOP_STATUS_EXPORT_DIR` already names.
- **Required settings, no defaults:** `LOOP_STATUS_WORK_DIR`,
  `LOOP_STATUS_EXPORT_DIR`, `LOOP_STATUS_OUTPUT`, `LOOP_STATUS_METER_HISTORY`
  and `SKILLS_EVALS_URL`, from the
  [settings file](#settings-file-for-the-bash-tasks-settingsenv) or the
  environment. A missing one makes the run exit `2` and log a line naming it.
- **Optional settings, no defaults:** `LOOP_STATUS_CLAUDE_SETTINGS` and
  `LOOP_STATUS_CLAUDE_PROJECTS`. Each is passed to `loop_status.py` only when it
  is set (as `--claude-settings` and `--claude-projects`, one argument each),
  and with neither set the command is unchanged and nothing new is logged.
  `--claude-settings` makes `loop_status.py` **write** that Claude Code
  `settings.json` (it sets `subagentPromptCacheTtl` and nothing else, through a
  temporary file and a rename), and only one process may write that file: set
  `LOOP_STATUS_CLAUDE_SETTINGS` only after the AI Usage collector's own
  `loopStatus` command has been switched off, so one writer remains.
  `--claude-projects` only reads transcripts (it tallies cache writes), so it is
  safe at any time. Both are WSL paths: `~/` is the distro's home, so a Claude
  Code home on Windows is `/mnt/c/Users/<name>/.claude/...`.
- The action is `conhost.exe --headless` around `wsl.exe`, the way the AI Usage
  collector registers itself, so no console window flashes every 5 minutes:

  ```
  C:\Windows\System32\conhost.exe --headless "C:\Windows\System32\wsl.exe" --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./publish-loop-status.sh
  ```

- Runs as the current Windows user, only while that user is logged on (the
  same time the collector runs and the card is read): no S4U, no stored
  password, no elevated prompt. Allowed on battery, 5 minute execution limit,
  ignores a second overlapping instance, no `-StartWhenAvailable` (a missed run
  is skipped). Exit `0`
  published or skipped, `1` the checkout, the collection or the document
  failed, `2` a required setting is missing. Task Health lists it while it is
  registered and leaves it out while it is not.
- Output is one fixed line per run, for example `loop status: published
  bytes=18211`, and the same line with a UTC time and exit code is appended to
  `~/.cache/loop-status.log` (past 6,000 lines the log is cut to its newest
  3,000).
- Run it now: `Start-ScheduledTask -TaskName 'Loop Status Publish'`; check
  `(Get-ScheduledTaskInfo -TaskName 'Loop Status Publish').LastTaskResult` is
  `0` and `tail ~/.cache/loop-status.log` in WSL.

### Task health publish task (default name: `Task Health Publish`)

- Runs `scripts/publish-task-health.sh` inside the distro once a day at 23:47
  (`-TaskHealthTime`). Cloud checks cannot see Windows Task Scheduler, so this
  publishes a small snapshot of this machine's task health that the weekly
  fleet-health audit in `_agent-guidance` can read.
- It pushes `task-health.json` (at the tree root) to the `persistent/task-health`
  branch of the private
  [waiting-feed](https://github.com/Adam-S-Daniel/waiting-feed) repository,
  with the same mechanics as the waiting feed: a persistent clone
  (`~/.cache/task-health`, `TASK_HEALTH_DIR`), a push only to the configured
  URL (`TASK_HEALTH_URL`, a [required setting](#settings-file-for-the-bash-tasks-settingsenv) with no default), and one parentless commit that replaces the branch
  with `--force-with-lease`, so the branch only ever holds the newest snapshot.
  It never writes `main`. It always publishes: `generated_utc` is the heartbeat.
- A task registered only by an opt-in switch (`Loop Status Publish`) is listed
  while it is registered and left out of the snapshot while it is missing, so a
  machine that never enabled it does not read as a missing-task finding.
- **Counts, states, numbers and timestamps only.** No path, user name, host
  name, log text or session name is ever read into the file. Each log is
  reduced to a timestamp (and, for a WSL task log, the integer after `exit=` on
  its last line).
- The action is `wsl.exe` directly, as for the census:

  ```
  C:\Windows\System32\wsl.exe --distribution Ubuntu --cd "<scripts dir>" --exec /bin/bash ./publish-task-health.sh
  ```

- Runs as a background S4U task for the current Windows user (session 0):
  allowed on battery, 15 minute execution limit, ignores a second overlapping
  instance, no `-StartWhenAvailable` (a missed day stays missed; the next
  snapshot's `generated_utc` shows the gap).
- **`task-health.json`** (keys are sorted):

  ```json
  {
    "generated_utc": "2026-11-03T04:47:05Z",
    "outputs": {
      "keeper_last_line_utc": "2026-11-03T04:45:02Z",
      "memory_curation_last_exit": 0,
      "memory_curation_last_run_utc": "2026-11-02T18:47:00Z",
      "restic_latest_snapshot_utc": "2026-11-03T07:00:12Z",
      "session_miner_last_exit": 0,
      "session_miner_last_run_utc": "2026-11-03T17:47:00Z",
      "usage_census_last_exit": 0,
      "usage_census_last_run_utc": "2026-11-03T17:37:40Z",
      "waiting_feed_last_exit": 0,
      "waiting_feed_last_run_utc": "2026-11-03T04:40:01Z"
    },
    "schema": 1,
    "tasks": [
      {
        "last_result": 0,
        "last_result_hex": "0x0",
        "last_run_utc": "2026-11-03T07:00:00Z",
        "name": "WSL Ubuntu Daily Backup",
        "next_run_utc": "2026-11-04T07:00:00Z",
        "state": "Ready"
      }
    ]
  }
  ```

  - `schema`: always `1`. `generated_utc`: when the snapshot was made (UTC).
  - `tasks`: one entry per registered task, in a fixed order (all fourteen
    wsl-automation tasks, this one included). `state` is the Task Scheduler
    state (`Ready`, `Running`, `Disabled`, ...) or `missing` when the task is
    not registered, in which case every other field is `null`. `last_result`
    is the task's last result code (`last_result_hex` is the same in hex;
    `0x41303` means it has not run yet), `last_run_utc` and `next_run_utc` are
    UTC or `null` (never run, or no next run). They come from one Windows
    PowerShell call that reads Task Scheduler unelevated; the task names reach
    it as data (base64 in an environment variable), never in the command text.
  - `tasks_error`: `"unavailable"`, present only when that PowerShell call
    failed; `tasks` is then empty, the rest is still published, and the run
    exits `1`.
  - `outputs`: `restic_latest_snapshot_utc` is the newest file mtime in the
    restic repository's `snapshots` directory (restic is never run: its
    password is root-only); `keeper_last_line_utc` is the timestamp of the last
    line of `%LOCALAPPDATA%\wsl-automation\keeper.log` (local time, converted to
    UTC; the path is resolved at run time with `cmd.exe` and `wslpath`);
    `<name>_last_run_utc` and `<name>_last_exit` come from the last line of
    `~/.cache/session-miner.log`, `memory-curation.log`, `usage-census.log` and
    `waiting-feed.log`. Anything unavailable is `null`.
- Output is one counts-only line per run, for example
  `task health: tasks=13 missing=0 nonzero_results=0 outputs_known=10 published=yes`
  (`nonzero_results` counts enabled tasks whose last result is not `0`, leaving
  out `0x41301` (running) and `0x41303` (has not run yet), as the weekly
  fleet-health audit does, and any `Disabled` task, whose last result is history
  (the Codex tasks are disabled by default); `outputs_known` counts non-null
  `outputs` fields). The same
  line with a UTC time and exit code is appended to `~/.cache/task-health.log`
  (`TASK_HEALTH_LOG`); a `--dry-run` line is printed but not logged. Exit `0` on
  success, `1` on a PowerShell, clone or push failure.
- Run it now: `Start-ScheduledTask -TaskName 'Task Health Publish'`. Dry run
  (reads everything and prints the line, but clones, writes, commits and pushes
  nothing) from inside the distro: `bash scripts/publish-task-health.sh --dry-run`.
- Check it:
  - `(Get-ScheduledTaskInfo -TaskName 'Task Health Publish').LastTaskResult` is `0`.
  - In WSL, `tail ~/.cache/task-health.log`.
  - `git ls-remote https://github.com/Adam-S-Daniel/waiting-feed persistent/task-health`
    shows the branch head moving after a publish.

### Docker WSL integration watchdog task (default name: `Docker WSL Integration Watchdog`)

- Runs `scripts\ensure-docker-wsl-integration.ps1` (`Invoke-DockerWslIntegrationWatchdog`) 12
  minutes after you log on and then every 30 minutes, indefinitely. It never
  boots a stopped distro and never prompts. The logon delay (and the function's
  own check that the machine booted or resumed at least 10 minutes ago) keeps it
  clear of WSL's post-boot init window and Docker Desktop's own start at login.
- **Why it exists.** After a reboot, Docker Desktop's WSL integration with the
  distro intermittently fails. Docker's pre-bootstrap force-unmounts its
  shared-socket mounts under `/mnt/wsl` (a mount peer group shared across
  distros), the distro can power off moments later, and its shutdown unmounts
  `/mnt/wsl/docker-desktop/shared-sockets/host-services`, so integration fails
  with `connect: no such file or directory` on `backend.sock`. Clicking "Skip WSL
  distro integration" in Docker's error dialog then removes the distro from
  Docker's integration list. A Docker Desktop restart re-creates the mounts and
  recovers the first case. See the AGENTS.md section on this and
  [docker/desktop-feedback#678](https://github.com/docker/desktop-feedback/issues/678).
- **What it checks, in order**, with one log line per step:
  1. Wake guard: less than 10 minutes since boot or resume is `DeferredRecentWake`.
  2. Docker Desktop must report `running` (`docker desktop status --format json`);
     otherwise `DockerNotRunning`, with no alert and no restart.
  3. `IntegratedWslDistros` in `%APPDATA%\Docker\settings-store.json` must include
     the distro (case-insensitive). If it does not, that is `IntegrationNotConfigured`:
     an alert telling you to turn it back on under Docker Desktop > Settings >
     Resources > WSL integration and Apply & restart. A restart cannot fix it, so
     Docker is **not** restarted. An unreadable settings file is `SettingsUnreadable`
     (log only).
  4. The distro must already be running; otherwise `DistroNotRunning`.
  5. A probe inside the distro: the shared socket exists and `docker version` answers.
     Passing is `Healthy`.
  6. Otherwise up to 2 `docker desktop restart` attempts (`-MaxRestarts`), each waiting
     up to 180 s for the engine and then up to 120 s for the probe. Passing is
     `Recovered`.
  7. Still broken is `Unrecovered`: an alert suggesting Quit Docker Desktop,
     `wsl --shutdown`, start Docker Desktop again.
- **Alerts** are a Windows toast plus an email through a `send-self-alert.yml` workflow
  (the one in [`fastmail-actions`](https://github.com/Adam-S-Daniel/fastmail-actions) is an
  example), dispatched with `gh workflow run`. Name its repository, as owner/name, in the
  Windows user environment variable `WSL_AUTOMATION_ALERT_REPO`, for example
  `[Environment]::SetEnvironmentVariable('WSL_AUTOMATION_ALERT_REPO', '<owner>/fastmail-actions', 'User')`;
  there is no built-in value, and while it is unset the email is skipped and the log
  line names the variable. The email also needs `gh` authenticated for your user and the
  repository secrets `SELF_ALERT_FROM` and `SELF_ALERT_TO` in that repository. That repository is public, so subjects and bodies are
  fixed text plus the distro name, never a host name, user name or log text, and the
  `gh` output is never logged. Each email subject ends with
  `, via "Docker WSL Integration Watchdog" <link to the script>`. An alert is sent
  once per status: the state file remembers the last alerted status and a repeat sends
  nothing until a `Healthy` or `Recovered` run clears it.
- **Logs and state**, under `%LOCALAPPDATA%\wsl-automation\`: `docker-wsl-watchdog.log`
  (outcomes only; no user name, host name or profile path) and
  `docker-wsl-watchdog-state.json` (`{ "lastAlert": "<Status>", "at": "<ISO 8601>" }`;
  a corrupt file counts as no state).
- Exit code: `0` for `Healthy`, `Recovered`, `DockerNotRunning`, `DistroNotRunning`,
  `DeferredRecentWake` and `SettingsUnreadable`; `1` for `Unrecovered`,
  `IntegrationNotConfigured` or an error. `-DryRun` logs what it would restart and alert
  without doing either.
- **Interactive, through `conhost.exe --headless`, on purpose.** Unlike the other pwsh tasks
  this one is not S4U: `docker desktop restart` relaunches the Docker Desktop GUI, which must
  land in your session rather than session 0, and the toast needs your desktop. A bare
  interactive pwsh would flash a console window every 30 minutes, so the action is
  `conhost.exe --headless pwsh.exe -NoProfile -File ...`, which runs it without one. It still
  runs as you, never SYSTEM. It has an execution limit of 20 minutes, runs on battery, and
  ignores a second overlapping instance.
- Run it now: `Start-ScheduledTask -TaskName 'Docker WSL Integration Watchdog'`, or a dry run
  with `pwsh -NoProfile -File scripts\ensure-docker-wsl-integration.ps1 -DryRun`.
### Legacy scripts

Any paths passed via `-LegacyScriptsToArchive` are renamed in place to
`<name>.superseded-<yyyyMMdd>` rather than deleted, so old ad-hoc scripts
this module replaces are preserved for reference but no longer picked up
by anything.

## Keeping WSL boot fast: the `/tmp` override

Ubuntu empties `/tmp` during boot, and systemd starts D-Bus, logind and your
user manager only after that finishes. With a large `/tmp` this takes minutes,
and every new shell meanwhile reports that `XDG_RUNTIME_DIR` is not a
directory. [`config/wsl/tmpfiles.d/tmp.conf`](config/wsl/tmpfiles.d/tmp.conf)
turns off the boot-time wipe and instead removes files unused for 10 days, once
a day, after boot. Install it once per distro, from the repository root:

```powershell
wsl.exe -u root -- install -m 0644 config/wsl/tmpfiles.d/tmp.conf /etc/tmpfiles.d/tmp.conf
```

No restart is needed; it applies from the next boot. `/tmp` then survives a
restart. To undo it, delete `/etc/tmpfiles.d/tmp.conf`.

## Pre-trusting workspaces for Claude Code and Codex

Both agents ask for trust once per git working tree, and trusting a parent
folder does not extend to nested repositories. Two optional scripts remove
the prompts for the repos under your owner roots. There is no built-in
value: name your roots once, or pass `-OwnerRoot` each time. **Windows:** the
user environment variable `WSL_AUTOMATION_AGENT_OWNER_ROOTS` (separated by
`;`). **Linux, WSL and macOS:** the key `WSL_AUTOMATION_AGENT_OWNER_ROOTS`
(separated by `:`) in `~/.config/wsl-automation/settings.env`, or the
environment variable, which wins. With none of them, the scripts fail with an
error that names `-OwnerRoot`, the variable and the settings file.

```powershell
[Environment]::SetEnvironmentVariable('WSL_AUTOMATION_AGENT_OWNER_ROOTS', 'C:\src\<owner>', 'User')   # once; then open a new terminal
.\scripts\trust-agent-workspaces.ps1                  # each owner root + its direct git children
.\scripts\trust-agent-workspaces.ps1 -Path C:\src\<owner>\new-repo
.\scripts\install-agent-trust-hook.ps1                # trust every future clone and worktree
```

- `trust-agent-workspaces.ps1` marks each owner root and every direct child
  with a `.git` directory or file (worktrees included) as trusted. With
  `-Path`, only those directories are trusted, and any path outside the owner
  roots is skipped with a warning that names the path and the roots in force. It writes `projects[<path>].hasTrustDialogAccepted` in
  `~/.claude.json` (forward-slash keys; that file is never created) and a
  `[projects.'<path>']` `trust_level = "trusted"` table in
  `~/.codex/config.toml` for both the Windows path and the WSL `/mnt/<drive>/`
  path. The `projects` format in `~/.claude.json` is undocumented and
  internal to Claude Code, so it may change without notice.
- Before a config file is changed it is copied to `<file>.bak-agent-trust`
  (one backup, overwritten each time). Nothing is written when everything is
  already trusted. Neither script prompts; the installer supports `-WhatIf`
  (for a dry run of the trust step, call `Set-AgentWorkspaceTrust -WhatIf`).
- **Who answers Codex approval requests.** By the source at Codex's
  `rust-v0.180.0` tag (not measured on a machine), from 0.180.0 a trusted
  folder with no `approvals_reviewer` set gets automatic approval review when
  the model provider is OpenAI, the sandbox is workspace-write and the approval
  policy is `on-request` (a trusted folder's default): a model, not you, may
  approve a request such as running outside the sandbox. To keep a person as
  the reviewer, add `approvals_reviewer = "user"` to `config.toml`, above the
  first `[table]` line, in each home you use (WSL and Windows). These scripts
  do not write that key.
- `install-agent-trust-hook.ps1` writes a `post-checkout` hook into a git
  template directory (default `~/.git-templates/agent-trust`) and sets the
  global `init.templateDir` to it. The hook fires only on a fresh clone or
  `git worktree add`, and it needs no global `core.hooksPath` (if one is set,
  git ignores template hooks and the installer warns). It refuses to replace a
  different `init.templateDir` or a foreign hook unless you pass `-Force`.
- **On Linux / inside WSL** both scripts also run under the Linux pwsh
  (`pwsh` on `PATH`). Add `WSL_AUTOMATION_AGENT_OWNER_ROOTS=~/src` to
  `~/.config/wsl-automation/settings.env` (there is no `~/repos` default, and
  not a shell profile: the git hook runs in whatever process runs git, and a
  non-interactive or long-running process never reads a profile). The file is
  the same one the Bash tasks use (`WSL_AUTOMATION_SETTINGS` overrides its
  path), read as data: `#` comments and blank lines are skipped, the last
  assignment wins, one pair of surrounding quotes is removed, a leading `~/`
  expands to your home directory, other values must be absolute, and a
  missing, unreadable or malformed file counts as unset. The environment
  variable still wins. The config files are `/home/<user>/.claude.json` and
  `/home/<user>/.codex/config.toml`, and Codex keys are the plain Linux path,
  for example `[projects."/home/<user>/repos/x"]`; no `/mnt/<drive>/` key is
  written. Path containment is case-sensitive there (case-insensitive on
  Windows). The hook resolves the roots the same way in whatever process runs git, and
  its errors stay visible on stderr. The hook runs the Linux `pwsh` (the installer prefers a stable path such as
  `/usr/bin/pwsh` or `/snap/bin/pwsh` over a version-pinned snap path, which vanishes on
  the next snap refresh, and warns if it has to fall back to one; pass `-PwshPath` to
  override), and the installer sets the hook
  file to mode 0755, because git silently ignores a non-executable hook; a
  current hook that lost its executable bit is fixed on the next run.
- Git copies template hooks only at `git init` or `git clone`, so clones that
  existed before you installed the template never get the hook. Pass
  `-IncludeExistingClones` (with `-OwnerRoot` to override the roots) to
  install it into them too:

  ```powershell
  .\scripts\install-agent-trust-hook.ps1 -IncludeExistingClones
  ```

  It touches each direct child of an owner root whose `.git` is a directory
  and writes `.git/hooks/post-checkout` (same bytes as the template hook, 0755
  on Linux). It skips, without error: a `.git` file (a linked worktree, which
  shares its main repo's hooks), a child that is not a git repo, a repo with a
  local `core.hooksPath` that points elsewhere (git would ignore the hook; a warning names it;
  a value equal to the repo's own `.git/hooks` is fine and gets the hook), and
  a repo whose existing `post-checkout` was not written by this installer (a
  warning names it; never overwritten, not even with `-Force`). `-WhatIf`
  writes nothing. The returned object lists the repos it changed in
  `ExistingClones`.

## Task history

Windows ships with the Task Scheduler operational log
(`Microsoft-Windows-TaskScheduler/Operational`, the "History" tab in Task
Scheduler) **disabled**. Without it, a scheduled task leaves only its last
result code behind - no start or finish times, no per-run exit codes, and no
record of a run that was terminated at its execution time limit. That gap is
exactly what made a failed Codex Cloud sync run on a new machine hard to
diagnose: the only evidence was a single result code, with no way to tell
when it ran or what it did before failing.

The installer (`scripts\register-tasks.ps1`, via
`Set-WslAutomationScheduledTasks`) enables this log once per run if it is
currently disabled. Pass `-SkipTaskHistory` to opt out. A failure to enable
it only warns - it never aborts task registration.

To read it, once enabled:

```powershell
Get-WinEvent -LogName Microsoft-Windows-TaskScheduler/Operational |
    Where-Object Message -match '<task name>'
```

Event IDs worth knowing:

- **100** - task instance started.
- **102** - task instance finished.
- **201** - action completed, with its return code.
- **329** - task terminated at its execution time limit (see AGENTS.md's
  "Never leave an interactive prompt in a scheduled-task code path" section -
  this is the signature of a hung `Read-Host` or other unattended prompt, not
  a slow run).

To enable it by hand, from an elevated prompt, without running the
installer:

```powershell
wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true
```

## Keeper semantics

- A "Claude session" is a running `claude` process **whose command line
  carries the `rc` (or `remote-control`) subcommand** - or the older
  `--remote-control` flag, so a session started before the switch is still
  recognized - checked with `pgrep -af claude` inside the
  distro. Infrastructure helper processes - `claude daemon run`,
  `claude bg-pty-host`, `claude bg-spare` - are explicitly excluded from the
  count, since their presence does not mean an interactive session exists.
- A plain `claude` session you opened by hand does **not** satisfy the keeper.
  It cannot be driven remotely, which is the only reason the keeper exists, so
  the keeper opens a Remote Control session alongside it. Expect a second tab
  in that case; that is the intended behavior, not a duplicate-launch bug.
- The check reads the process command line, so a session where Remote Control
  was turned on from *inside* it (the `/remote-control` command rather than the
  subcommand or flag) is not detected. That costs an extra session, never a missing one.
- The keeper **never boots a stopped distro** just to check or launch a
  session - if the distro isn't already `Running`, it does nothing.
- The launch is performed by the interactive launcher task (see above),
  which uses Windows Terminal (`wt.exe`) to open a new tab, so it only
  produces a usable, visible session when a user is logged on interactively
  at the console; it is not meant to work headlessly.
- If a backup lock is present and fresh, the keeper waits (see "Lock
  protocol" above) rather than launching a session immediately, so a
  freshly-launched `claude` process never competes with an in-progress
  `wsl --export` for distro resources. After the configured maximum wait
  it proceeds anyway rather than waiting forever.
- When the Remote Control server is found dead, the sessions it was running
  are resumed from the snapshot (see the keeper task above). A session you
  ended on purpose within one keeper interval before the server died comes
  back too; end it again and it stays gone, since the next live run refreshes
  the snapshot.
- Codex's remote-control daemon is checked, and started if missing, on every
  run, after the Claude handling, through its own launcher task. (Skipped when
  the keeper runs with `-NoCodexRemoteControl`, which is how
  `register-tasks.ps1` registers it unless `-EnableCodexTasks` is passed.)

## Testing

Tests are written in Pester v5 syntax and are compatible with both Pester
5.7.1 and 6.0.0 (the whole suite passes under each: 669 passed, 8 skipped, 0
failed). From the repository root:

```powershell
Invoke-Pester ./tests
```

Running from a `\\wsl.localhost\...` path works too; the Pester version, not
the path, is what matters.

If **every** test fails at once with no error text (`Failed: N` and `Passed: 0`
for each file, even a one-line test), suspect a damaged Pester install, not the
tests. Pester 6 runs each file through its own `Pester.ScriptScope.ps1`; if that
file in the module folder was overwritten, nothing in the file executes and no
message is printed. Check it with
`Get-Content (Join-Path (Get-Module Pester -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1).ModuleBase Pester.ScriptScope.ps1) -TotalCount 3`:
it should start with Pester's own header, not a test or module script. Repair
by reinstalling that version, `Install-Module Pester -RequiredVersion 6.0.0
-Force -Scope CurrentUser`, or import another one explicitly with
`Import-Module Pester -RequiredVersion 5.7.1`.

No test invokes real `wsl.exe`, `robocopy.exe`, `docker.exe`, `gh.exe` or
`powershell.exe` - every test mocks the module's `Invoke-WslExe`,
`Invoke-RobocopyExe`, `Invoke-DockerDesktopCli`, `Invoke-GhExe` and
`Invoke-WindowsPowerShellExe` seams - and all filesystem
paths used by the tests live under Pester's `TestDrive:`. The bash scripts have
their own tests (`bash tests/<name>.test.sh`), which put stubs on `PATH`
instead of running `restic`, `git` or Windows programs.

## Requirements

- PowerShell 7.6 or later. For the background keeper specifically, an **MSI**
  install of PowerShell 7 (`C:\Program Files\PowerShell\7\`) - a Store-packaged
  pwsh cannot run in the session 0 the keeper uses.
- Windows (Task Scheduler integration and `wt.exe` launch are
  Windows-only; the module's non-scheduling functions are otherwise plain
  PowerShell 7.6+).
- The "Log on as a batch job" right for the account running the keeper (see
  `scripts\grant-keeper-batch-logon.ps1`).
- WSL2 with the distro you want to back up / keep alive already installed.
- For the daily backup: restic in that distro, its password file and an
  initialized repository on a local drive (see "Install" step 3).
- `winget` (for the one-time ccstatusline runtime install).
- For Codex Cloud synchronization: authenticated Codex and GitHub CLIs, plus
  `curl`, `jq`, `flock`, and `mktemp` in that distro.
