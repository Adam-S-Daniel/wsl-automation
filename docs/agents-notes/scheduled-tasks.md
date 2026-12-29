# Scheduled task notes

Background moved out of [`AGENTS.md`](../../AGENTS.md), copied verbatim (only relative links are adjusted). The rules live there.

## The three daily publish tasks catch up a missed run, with restarts

`Usage Census Publish`, `Session Miner` and `Task Health Publish` set
`StartWhenAvailable` (plus `RestartCount 3`, `RestartInterval 10 min`); a
laptop asleep at their minute otherwise skipped the day (result 2147946720,
`0x800710E0`; [evidence](../evidence/agents-md-observations.md)). The backup stays
off it (above) because `wsl --export` dies in the post-wake window; these
scripts only need a working `wsl.exe`, and the restart interval clears that
window if a catch-up lands in it. `Memory Map Refresh` (weekly) sets the same
three with its own 60 minute execution limit. Memory Curation, the waiting-feed
publisher, the Docker watchdog and the Codex cloud sync do not set it (a missed
run is skipped); the Claude settings sync sets it on its own.

## Never leave an interactive prompt in a scheduled-task code path

`Read-Host`, `pause`, and any `-Confirm` prompt must be unreachable when a
script runs unattended. A scheduled task has no console to answer them, so the
run does not fail — it **hangs until `ExecutionTimeLimit` kills it**.

This is why `wsl-restic-backup.ps1`, the script the registered backup task runs,
keeps its `Read-Host` behind `-NoPause` and why the registered action must always
pass it. Every new script wired into a
task needs the same treatment — and the short-interval tasks (keeper,
ccstatusline sync, both `-MultipleInstances IgnoreNew`) are where it bites
hardest: one hung instance suppresses every subsequent interval for the whole
execution-time limit, not just the next one.

**Recognizing it:** the run starts on time, the log stops a few seconds in, and
Task Scheduler Id 329 terminates it at *exactly* `ExecutionTimeLimit` later (2h
for the backup and the keeper, 5 min for ccstatusline).
`LastTaskResult=267014` (`0x41306`, `SCHED_S_TASK_TERMINATED`) is the signature
— a stuck prompt, not a slow export. Note it is a *terminated* result, not an
error one, so failure-only alerting will not see it.

The backup lock is not the tell: `Invoke-WslBackup` releases it in its own
`finally`, which runs before the wrapper's prompt. A hung task holds no lock.

## Keep the PowerShell sources ASCII-only

Every tracked `.ps1` / `.psm1` / `.psd1` here is pure ASCII and carries no BOM.
Keep it that way — in comments, comment-based help, and log strings alike. Use
`-` rather than an em dash and `->` rather than an arrow character.

Windows PowerShell 5.1 reads a BOM-less file as the active ANSI code page
(Windows-1252 on a US-English install), not UTF-8. A predecessor of
`wsl-ubuntu-backup.ps1` contained non-ASCII punctuation, and under 5.1 the three
bytes of `->` as an arrow (`E2 86 92`) decode to three cp1252 characters ending
in a smart quote — which 5.1 treats as a **string delimiter**, so the whole file
fails to parse.

What makes this latent rather than loud: pwsh 7 reads BOM-less UTF-8 correctly,
and CI runs `shell: pwsh` on `windows-latest` — so CI will never catch it. The
exposure is a human running `scripts\register-tasks.ps1` (or pasting it) from a
5.1 prompt, which is a normal thing to do on Windows.

A UTF-8 BOM also fixes it, but editors and tooling strip BOMs silently, so
staying ASCII is the invariant that actually holds. Check with:

```
LC_ALL=C git grep -nP '[\x80-\xff]' -- '*.ps1' '*.psm1' '*.psd1'
```

It must find nothing. (Scope the pathspec — the Markdown files legitimately use
em dashes.)

## Task principal is the owning user

Every task builds its principal from `$env:USERDOMAIN\$env:USERNAME`. Do
not switch one to `NT AUTHORITY\SYSTEM` to dodge an elevation or
stored-password problem — the S4U tasks in particular make it look tempting.

**Why it is not merely wrong but dangerous:** WSL distros are registered *per
Windows user account*. A task running as SYSTEM sees no distro at all, so every
`wsl.exe` call against it is meaningless. It registers cleanly, runs on
schedule, exits, and backs up nothing — no error to notice.

The accepted cost of a user principal is that the interactive tasks cannot run
before someone has logged on. That is expected. The S4U tasks, the backup among
them, run either way, and the backup's hourly retry covers a missed run.

## PowerShell invoked from WSL is never elevated

The rule itself — `powershell.exe` / `pwsh.exe` launched from WSL holds a
filtered token, so reads succeed while elevation-requiring writes fail with
"Access is denied", and no flag, retry or downgraded principal fixes it — and
the hand-over procedure live in the **`windows-elevation-from-wsl`** skill
(`adam-coding-local` plugin in `adam-agentskills`;
`/adam-coding-local:windows-elevation-from-wsl`). This section keeps only what
is specific to this repo:

- **Both writes this repo makes need elevation.** `scripts\register-tasks.ps1`
  carries `#requires -RunAsAdministrator`, so from WSL it refuses before the
  first line runs ("The script cannot be run because it contains a '#requires'
  statement for running as Administrator") rather than failing part-way with
  "Access is denied" — and that holds for `-WhatIf` too, so even a dry run
  needs the elevated prompt. `scripts\grant-keeper-batch-logon.ps1` is an LSA
  rights grant (`SeBatchLogonRight`), the other denied shape.
- **Reads are the WSL-side tool.** `Get-ScheduledTask`, `Get-ScheduledTaskInfo`
  and `Export-ScheduledTask` against the tasks work from WSL; use them to
  investigate and to export what a re-registration will replace.
- **The line to hand over is the installer, as the README's step 4 gives it:**
  from an elevated PowerShell 7.6+ prompt in the Windows checkout
  (`<drive>:\repos\<owner>\wsl-automation`),
  `.\scripts\register-tasks.ps1 -BackupDir '<dir>' -ResticRepoDir '<dir>'` —
  re-running it updates the existing tasks in place.

## Task start times are local, with no UTC offset

`New-ScheduledTaskTrigger` in pwsh 7 writes `StartBoundary` in UTC, and Task
Scheduler stores it with the offset in effect at registration
(`...-04:00`). Such a trigger fires at a fixed UTC instant, so every daily task
registered during daylight time ran an hour early once standard time
began. Every trigger therefore goes through the private
`ConvertTo-WslLocalTimeTrigger`, which writes the boundary back as local time
with no offset; Task Scheduler then keeps the wall-clock time across the
clock change. A new trigger must go through it too; `tests/Tasks.Tests.ps1` fails
otherwise.

## Docker Desktop WSL integration breaks after reboot

The `Docker WSL Integration Watchdog` task exists for it (README has the
statuses and alerts; diagnosis history in [evidence](../evidence/agents-md-observations.md)).

- **Symptom.** Every attempt failed with `dial unix /mnt/wsl/docker-desktop/shared-sockets/host-services/backend.sock: connect: no such file or directory`.
- **Cause.** Docker's `wsl-bootstrap` pre-bootstrap force-unmounts its
  shared-socket mounts under `/mnt/wsl`, a mount peer group shared across
  distros. Ubuntu's systemd shutdown then unmounted `host-services` for good
  (upstream issue and timing in [evidence](../evidence/agents-md-observations.md)).
- **"Skip WSL distro integration" removes the distro** from `IntegratedWslDistros`
  in `%APPDATA%\Docker\settings-store.json`.
- **A Docker Desktop restart re-creates the mounts, so it is the repair.**
  A missing integration entry needs the owner, so that case alerts and never restarts.
- **Interactive, not S4U:** the restart relaunches the Docker GUI, which must
  land in the user's session (and the toast needs the desktop). Hence
  `conhost.exe --headless`. Still the user, never SYSTEM.
- **Docker's start-at-login stays ON.** Starting Docker later makes it likelier
  Ubuntu is already running with sessions when the race fires.
