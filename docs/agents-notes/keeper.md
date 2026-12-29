# Keeper notes

Background moved out of [`AGENTS.md`](../../AGENTS.md), copied verbatim (only relative links are adjusted). The rules live there.

## The keeper restores lost Claude sessions from a snapshot

When `claude rc` dies - quit by hand, or stopped with the whole distro by a
backup's `wsl --export` - the sessions running under it stop too and vanish
from `claude agents`. They are restorable: from each one's cwd,
`claude --bg --resume <full-session-uuid>` exits 0 and the session reappears,
idle, history intact. `Invoke-ClaudeSessionKeeper` automates exactly that:

- **Snapshot on every live run.** While the Remote Control server is alive,
  each run stores `claude agents --json` (via `wsl --exec bash -l -c`; both
  `claude` and `codex` live in `~/.local/bin`) as id/cwd/kind in
  `%LOCALAPPDATA%\wsl-automation\agents-snapshot.json`, atomically. A list
  that could not be read (`$null`) never overwrites it; an empty list does.
- **Restore on a dead run.** After launching a new server it resumes each
  snapshotted id that is not currently listed. The cwd and id reach bash as
  positional arguments (`bash -c 'cd -- "$1" && exec claude --bg --resume "$2"'
  bash <cwd> <id>`), never spliced into the command, and an id that is not a
  UUID is skipped.
- **Trust precondition (Claude Code 2.1.341+).** A background session asks for
  folder trust, which would leave a restore waiting. The same bash call first sets
  `projects["<cwd>"].hasTrustDialogAccepted` to true in `~/.claude.json` for that exact
  cwd, only when the file already has an entry for it (never creating one), and the
  resume runs either way. The `projects` format is internal and undocumented; how an
  untrusted restore shows in `claude agents --json` is not measured.
- **The `restorePending` mark is load-bearing - don't remove it.** In the
  backup case the distro is still stopped on the dead run, so the live list
  can't be read and nothing is resumed. The next run then finds the new
  server alive, and without the mark it would refresh the snapshot from the
  post-crash list and forget every lost session. With it, that run restores
  first and only then clears the mark.
- **The backup records the sessions itself.** The keeper and the backup both
  fire at :00, and the keeper's last refresh raced the backup's teardown, so a
  session that was busy mid-turn was never snapshotted ([evidence](../evidence/agents-md-observations.md)).
  `Invoke-WslBackup` writes the live list, restore-pending, right before it
  stops anything (best-effort; if the list is unreadable it re-marks the
  keeper's last snapshot), and the keeper's refresh re-checks the lock and the
  mark immediately before writing, so it never overwrites that file.
- **Interrupted sessions are asked to continue.** The snapshot carries a
  per-session `working` flag (`status` `busy` or `state` `working`). A
  `working` session is resumed with a fixed prompt as a third positional
  argument (`... --resume "$2" "$3"`); an idle one is resumed bare.
- **Known limitation:** for a stop that is not a backup (a crash), a session
  deliberately ended within the last keeper interval before `claude rc` died is
  brought back.
- Only session ids and counts go to the keeper log (LOCALAPPDATA, not the
  shared OneDrive backup log) - never a cwd or a session name.

The same keeper also keeps `codex remote-control start` running through a
second interactive launcher task (`Codex Remote Control Launcher`).
`Test-CodexRemoteControl` keys liveness to the daemon process
(`codex app-server ... --remote-control ... --managed-daemon`), never to the
launcher's tab: the daemon runs in its own session with no terminal and can
outlive the tab (or the command can return and close it), so a check on the
tab could relaunch it every interval. Keep it that way. The daemon has no pty, so
`Test-WslActivity` does not count it as activity.

## The keeper restarts a dead WSL user manager, and linger stays on

A test once ran `kill(-1, SIGKILL)` as the WSL user ([evidence](../evidence/agents-md-observations.md)).
That killed `user@1000.service`; systemd then removed `/run/user/1000` and does
not start the manager again by itself. Every new shell warned
`XDG_RUNTIME_DIR ... is not a directory`, snap apps failed with `cannot create
XDG_RUNTIME_DIR`, and user timers stopped. `sudo systemctl start user@1000`
needs a password; `loginctl enable-linger` does not (polkit allows a user to
change their own linger) and starts the manager.

- **`Repair-WslUserRuntime` does that on every keeper run**, after the backup
  lock wait and before the session work: manager not running and linger off ->
  `enable-linger`; linger on -> `disable-linger` then `enable-linger`. It never
  throws, never boots a stopped distro, and logs one line that carries no uid or
  user name. The disable-then-enable order is inferred from `loginctl(1)` and
  was never run against a dead manager with linger already on; verify it the
  next time that happens before trusting it.
- **Linger is intentionally enabled on this machine.** Do not turn it off to
  "clean up"; the keeper's repair and the user's own recovery both rely on it.
- The manager is addressed by numeric uid, so no user name reaches a log.

## A large `/tmp` stalls WSL boot

New shells warning `XDG_RUNTIME_DIR ... is not a directory` right after a
restart, with `systemctl` unable to reach the bus, is not the dead user manager
above: boot is still running. Check `systemctl list-jobs`, or
`systemd-analyze blame` once it finishes. Ubuntu's `D /tmp` makes
`systemd-tmpfiles-setup.service` delete all of `/tmp` before D-Bus and logind
start; it once took over 8 minutes. Waiting fixes that boot;
`config/wsl/tmpfiles.d/tmp.conf` (installed by hand, see README) prevents it.
Do not restart WSL to cure it: that restarts the deletion.

## A stub `~/repos/.git` breaks every worktree Project thread

`~/repos` is the folder of clones that `claude rc` runs in, and it is not
itself a git repository. Claude Code can write `.git/info/exclude` into it
anyway, leaving a `.git` directory that holds only `info/exclude` — no `HEAD`
file, no `objects` folder. While that stub exists, Claude Code treats `~/repos`
as a git repository.

- **Symptom.** claude.ai Project "Work locally" threads with Worktree on never
  start. `claude rc` prints `Failed to create worktree ... Failed to resolve
  base branch HEAD`, and the thread shows no output and reports the session
  dropped after about 2 minutes.
- **Fix.** `mv ~/repos/.git ~/repos/.git.stray`, then restart `claude rc`. The
  restart is not optional: a running `claude rc` caches the git-root answer
  and keeps believing the folder is a repository until it restarts.
- **Guard.** `Test-ClaudeStubGitDir` runs on every keeper run, after
  `Repair-WslUserRuntime`. It probes with one `sh -c` call and logs one warning
  line per run while the stub exists. It uses the same test Claude Code does
  before trusting a `.git` (a directory holding a `HEAD` file and an `objects`
  folder); a `.git` file or symlink counts as a stub too, since `~/repos`
  should hold no `.git` at all. It never throws and never boots a stopped
  distro.
- **It deliberately does not move the folder itself.** The keeper only warns:
  moving a `.git` is a change to the user's files, and the restart that makes
  the fix take effect would stop every session under `claude rc`.
