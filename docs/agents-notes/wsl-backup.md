# WSL backup notes

Background moved out of [`AGENTS.md`](../../AGENTS.md), copied verbatim (only relative links are adjusted). The rules live there.

## There is no WSL lifecycle event to trigger on

An event-driven trigger ("run the backup when WSL stops") was ruled out
empirically against the modern MSI WSL package. Don't re-investigate; the daily
timer is the answer.

- **There is no WSL event log or provider at all.**
  `Get-WinEvent -ListLog *Lxss*,*WSL*,*Subsystem*` returns nothing.
- **There is no `LxssManager` service to watch.** Modern WSL's `WSLService`
  (`C:\Program Files\WSL\wslservice.exe`) stays `Running` while the utility VM
  comes and goes underneath it, so it never emits the SCM 7036 start/stop pair.
  Expect a handful of WSL-related SCM events per *quarter*, not one per session.
- **The only VM-lifecycle signal is the wrong VM.**
  `Microsoft-Windows-Hyper-V-VmSwitch-Operational` Id 66 (switch delete) and Id
  124/125 (restart) track the shared utility VM, not the distro — and any other
  Hyper-V consumer on the box keeps that VM alive independently of WSL. The
  classic Hyper-V-Worker / VMMS / Compute logs are not present.
- **If you ever need cold-boot vs. resume**, the discriminator that does work is
  `Kernel-Boot` Id 27: `0x0` full boot, `0x1` fast startup, `0x2` resume. With
  Fast Startup enabled (`HiberbootEnabled=1`) most "shutdowns" are a hybrid
  hibernate and surface as `0x1`, never `0x0`.

## Why the backup is a daily timer and not an at-logon trigger

`Set-WslAutomationScheduledTasks` deliberately replaces whatever triggers a
backup task has accumulated with a single daily trigger (repeating hourly
for the following day — see below). The at-logon alternative was measured and
rejected — don't reintroduce it.

- **An at-logon trigger fires only on a real logon.** Not on unlock (that is a
  separate `SessionStateChangeTrigger` with `StateChange=SessionUnlock`) and not
  on resume from sleep.
- **Real logons are far rarer than daily on a laptop that mostly sleeps.**
  Measured over a multi-week window from
  `TerminalServices-LocalSessionManager/Operational` Id 21, logons clustered
  onto under half the days, including one stretch of nearly two weeks with none
  at all.

So an at-logon trigger alone cannot guarantee a daily backup. A fixed daily
time is still the mechanism.

**The catch-up for a missed run is the trigger's own hourly repetition
(`-BackupRetryIntervalMinutes`, default 60, for one day), not
`-StartWhenAvailable`.** `-StartWhenAvailable` would fire a missed run the
instant the machine came back — which is exactly the wrong moment twice over:
it lands inside the WSL post-wake transition window (see below), and it gives
the backup's own wake guard (`Invoke-WslResticBackup`, and the manual
`Invoke-WslBackup`'s activity gate too) no chance to defer first. An hourly
retry still catches up a missed day within the same day, without racing the
wake; once a run succeeds, the rest of the day's retries skip silently.

## The daily backup is a live restic backup, not `wsl --export`

- **Why.** `wsl --export` always stops the distro (next section), so an
  export-based nightly backup would kill the running Claude Code sessions.
  That is not a flag away: in the WSL source, `ExportDistribution` calls `_ConversionBegin`, which
  calls `_TerminateInstanceInternal`. Don't look for an export mode that
  leaves the distro running.

- **The OneDrive copy order is load-bearing.** Everything but `snapshots\`
  first (`/E`, no deletes), then `snapshots\` (`/MIR`), and only on the weekly
  prune run `index\` then `data\` (`/MIR`). OneDrive can upload at any instant;
  in this order it never holds a snapshot whose packs have not arrived, and
  never loses a pack a surviving snapshot still needs.

## `wsl --export` stops the running distro

**No flag or config avoids this** — `wsl --export` always stops the distro it
exports, tar or vhdx, in use or not. This is why `Invoke-WslBackup` gates on
`Test-WslActivity` before exporting (deferring while the distro looks
actively used, forcing through anyway once the newest backup is at least
`-ForceAfterDays` whole days old, default 3, and only inside the overnight
`-ForceWindowStartHour`/`-ForceWindowEndHour` window, default 02:00-06:00 local,
so a forced stop lands when nobody is working) rather than trying to export
around a live session.

`--vhd` needs the vhdx detached from the WSL utility VM to export, which does
not happen while any *other* distro is still attached to that same shared VM
(for example `docker-desktop`, which most machines keep running) — a second,
independent reason a vhdx export can fail with `ERROR_SHARING_VIOLATION` even
against an idle target distro, on top of the freshly-`--import`ed-and-never-
booted case below.

## `wsl --export` fails on a *transitioning* WSL, not (only) a busy one

Don't schedule an export to land right after a boot or a resume. Concurrent
use is not itself a Windows-side failure mode for the export call — a
full-size export completed cleanly while the distro was actively being
worked in — but the export still stops the distro either way (see above), so
`Invoke-WslBackup`'s activity gate exists independently of this transition
issue.

This is the gap `Invoke-WslBackup`'s own wake guard (`-MinMinutesSinceWake`,
via the private `Get-LastWakeTime`) closes, whatever the
scheduled task's own timing: any run — the daily trigger, an hourly
retry, or a manual invocation — checks minutes-since-boot-or-resume itself
and defers (`DeferredRecentWake`) rather than attempt the export inside the
transition window. Any other work that adds a boot/resume-adjacent trigger
owes the same delay.

## Idle Claude Code sessions do not count as backup activity

A second interactive Claude Code session left open in a terminal, with its
npm/node MCP child processes, deferred the backup every day with
`Deferred: WSL in use (... claude, npm, node)`; only the `-ForceAfterDays`
override (default 3, in-window only) would ever have let a backup through.
People routinely leave Claude sessions open, so this defeated the activity
gate's whole point ([evidence](../evidence/agents-md-observations.md)). Don't re-treat a `claude` process as activity on
sight; it isn't one.

`Test-WslActivity` reads each non-Remote-Control `claude` process's own
`~/.claude/sessions/<pid>.json` (one `wsl --exec` call per pid, `status`
`busy` vs `idle`) and excludes an idle session, and everything it spawned,
before the pty rules run. This **fails safe to busy** on anything it doesn't
recognize — the file is Claude Code-internal and undocumented and may
change in any release, so a missing file, a non-zero exit, a parse error,
a pid mismatch, or any status other than exactly `idle` all count as busy.
`Invoke-WslBackup` also `SIGTERM`s the idle sessions it finds,
immediately before the export, the same way it does for the Remote
Control session — they're resumable afterwards with `claude --resume`.

## `wsl --export --vhd` and throwaway distros

Against a distro that was freshly `--import`ed and never booted,
`wsl --export --vhd` fails with `ERROR_SHARING_VIOLATION`. A scratch distro spun
up purely to exercise the vhdx path is therefore **not a valid test of it** —
the failure is the scratch distro's state, not a bug in the export. `-Format
tar` on the same distro succeeds.

This matters because the vhdx path ships (`Invoke-WslBackup` appends `--vhd`
when `-Format vhdx`) and no test exercises it for real — every test mocks the
`Invoke-WslExe` seam. Real, previously-booted distros export to vhdx fine.

Expect the vhdx to run roughly twice the size of the tar for the same distro,
and the export to take proportionally longer — worth planning for before running a
manual `-Format vhdx` export; no scheduled task runs it (the daily backup task has a
2h `ExecutionTimeLimit` and runs restic).
