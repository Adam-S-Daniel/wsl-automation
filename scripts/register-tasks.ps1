#requires -Version 7.6
#requires -RunAsAdministrator
<#
.SYNOPSIS
    Wrapper script for Set-WslAutomationScheduledTasks; installs or updates the WSL backup,
    Claude Code session keeper, ccstatusline config sync, WSL memory log, Codex Cloud environment
    sync, and usage census publish, session miner, memory map refresh, memory curation, waiting feed, and task health
    scheduled tasks, and the Docker Desktop WSL integration watchdog.

.DESCRIPTION
    Thin wrapper that imports the WslAutomation module and calls
    Set-WslAutomationScheduledTasks with the given parameters. Must be run from an elevated
    (Administrator) PowerShell session. Supports -WhatIf, which is passed straight through to
    Set-WslAutomationScheduledTasks so nothing is actually registered, updated, or renamed
    during a dry run.

.PARAMETER ScriptsDir
    Directory containing wsl-restic-backup.ps1 (and the wsl-restic-backup.sh and
    wsl-restic-excludes.txt it runs), ensure-claude-session.ps1, and
    sync-ccstatusline-config.ps1, log-wsl-memory.ps1, sync-claude-settings.ps1, sync-codex-cloud-environments.ps1, ensure-docker-wsl-integration.ps1, publish-usage-census.sh, run-session-miner.sh, run-memory-map-refresh.sh, run-memory-curation.sh, and publish-task-health.sh.
    Defaults to the directory this script lives in.

.PARAMETER BackupDir
    The OneDrive-synced directory the backup task copies the restic repository into (its
    'restic' subdirectory) and writes its log to.

.PARAMETER ResticRepoDir
    The restic repository on a local Windows drive, for example 'D:\Backups\wsl-restic'. Must
    be a drive-letter path; the distro reaches it at /mnt/<drive>/... . See README.md for the
    one-time restic setup.

.PARAMETER DistroName
    Name of the WSL distro to back up and to keep a Claude Code session alive in. Defaults to
    'Ubuntu'.

.PARAMETER WakeBackupToRun
    Register the backup task with -WakeToRun so Windows wakes the machine from sleep to run it.
    Off by default: on Modern Standby (S0 low-power idle) laptops a scheduled wake can hang the
    machine in a half-woken state, so the backup instead catches up via the trigger's hourly
    retries (-BackupRetryIntervalMinutes) the next time the machine is awake. Enable only on
    hardware where scheduled wake is reliable (for example an S3-capable desktop).

.PARAMETER BackupTaskName
    Name of the scheduled task that runs the backup. Defaults to 'WSL Ubuntu Daily Backup'.

.PARAMETER KeeperTaskName
    Name of the scheduled task that runs the session keeper. Defaults to 'Claude Code Session
    Keeper'.

.PARAMETER BackupTime
    Time of day (HH:mm) the backup task's daily trigger fires. Defaults to '02:00'.

.PARAMETER BackupRetryIntervalMinutes
    How often, in minutes, the backup task's trigger repeats over the day following -BackupTime,
    so a run Invoke-WslResticBackup itself deferred (recent wake) - or one simply missed because
    the machine was asleep - gets retried without -StartWhenAvailable. Defaults to 60.

.PARAMETER KeeperIntervalMinutes
    How often, in minutes, the keeper task repeats indefinitely. Defaults to 5.

.PARAMETER CcstatuslineTaskName
    Name of the scheduled task that syncs the ccstatusline config from WSL. Defaults to
    'ccstatusline Config Sync'.

.PARAMETER CcstatuslineIntervalMinutes
    How often, in minutes, the ccstatusline config sync task repeats indefinitely. Defaults to 5.

.PARAMETER MemoryLogTaskName
    Name of the scheduled task that logs WSL and Windows memory statistics. Defaults to
    'WSL Memory Log'.

.PARAMETER MemoryLogIntervalMinutes
    How often, in minutes, the memory log task repeats indefinitely. Defaults to 5.

.PARAMETER MemoryLogDir
    Directory the memory log task writes samples.csv to. Defaults to
    %LOCALAPPDATA%\WslMemoryLog.

.PARAMETER ClaudeSettingsSyncTaskName
    Name of the scheduled task that syncs Claude Code settings.json between Windows and WSL.
    Defaults to 'Claude Settings Sync'.

.PARAMETER ClaudeSettingsSyncIntervalMinutes
    How often, in minutes, the Claude settings sync task repeats indefinitely. Defaults to 15.

.PARAMETER ClaudeSettingsSyncLive
    Let the Claude settings sync task write. Without it the task only plans (a dry run) and
    logs one outcome line per run. Re-run this script with the switch once the dry-run logs
    look right.

.PARAMETER CodexCloudEnvironmentSyncTaskName
    Name of the scheduled task that reconciles Codex Cloud environments at midnight and noon.
    Defaults to 'Codex Cloud Environment Sync'.

.PARAMETER EnableCodexTasks
    Enables the two Codex tasks (the Codex remote control launcher and the Codex Cloud environment
    sync). Off by default: both are still registered or updated, then disabled, and the keeper task
    is given -NoCodexRemoteControl so it does not try to start the disabled launcher. With this
    switch both tasks are enabled (even if currently disabled) and the keeper runs without
    -NoCodexRemoteControl. Re-running without it disables them again.

.PARAMETER UsageCensusTaskName
    Name of the scheduled task that publishes the daily usage census from WSL. Defaults to
    'Usage Census Publish'.

.PARAMETER UsageCensusTime
    Time of day (HH:mm) the usage census task's daily trigger fires. Defaults to '12:37'.

.PARAMETER SessionMinerTaskName
    Name of the scheduled task that runs the daily session miner from WSL. Defaults to
    'Session Miner'.

.PARAMETER SessionMinerTime
    Time of day (HH:mm) the session miner task's daily trigger fires. Defaults to '12:47'.

.PARAMETER MemoryMapRefreshTaskName
    Name of the scheduled task that runs the weekly memory map refresh from WSL. Defaults to
    'Memory Map Refresh'.

.PARAMETER MemoryMapRefreshDay
    Day of the week the memory map refresh task's weekly trigger fires. Defaults to 'Sunday'.

.PARAMETER MemoryMapRefreshTime
    Time of day (HH:mm) the memory map refresh task's weekly trigger fires. Defaults to '09:17',
    away from the Monday noon to 2 PM ET window and the 12:37 to 12:47 daily census and miner slot.

.PARAMETER MemoryCurationTaskName
    Name of the scheduled task that runs the daily memory curation from WSL. Defaults to
    'Memory Curation'.

.PARAMETER MemoryCurationTime
    Time of day (HH:mm) the memory curation task's daily trigger fires. Defaults to
    '13:47'.

.PARAMETER TaskHealthTaskName
    Name of the scheduled task that publishes the daily task health snapshot from WSL. Defaults to
    'Task Health Publish'.

.PARAMETER TaskHealthTime
    Time of day (HH:mm) the task health task's daily trigger fires. Defaults to '23:47'.

.PARAMETER DockerWatchdogTaskName
    Name of the scheduled task that runs the Docker Desktop WSL integration watchdog. Defaults to
    'Docker WSL Integration Watchdog'.

.PARAMETER DockerWatchdogIntervalMinutes
    How often, in minutes, the watchdog task repeats indefinitely. Defaults to 30.

.PARAMETER DockerWatchdogLogonDelayMinutes
    Delay, in minutes, after logon before the watchdog's at-logon trigger fires. Defaults to 12.

.PARAMETER WslExePath
    Path to wsl.exe used as the usage census, session miner, memory map refresh, memory curation, and task health tasks' action. Defaults to
    %SystemRoot%\System32\wsl.exe.

.PARAMETER ConhostPath
    Path to conhost.exe used as the watchdog task's action executable (with --headless, so its
    interactive run shows no console window). Defaults to %SystemRoot%\System32\conhost.exe.

.PARAMETER PwshPath
    Path to pwsh.exe used as the action executable for all the tasks. Defaults to an MSI install
    of PowerShell 7 (C:\Program Files\PowerShell\7\pwsh.exe) when present - required for the S4U
    background backup, keeper and ccstatusline tasks, which run in session 0 where a Store-packaged pwsh
    cannot launch - then the per-user WindowsApps alias, then the pwsh.exe found on PATH.

.PARAMETER LegacyScriptsToArchive
    Paths to legacy scripts that should be renamed out of the way because this module
    supersedes them. Workaround included for invocation via `pwsh -File ... -LegacyScriptsToArchive
    "C:\a.ps1","C:\b.ps1"` from another shell (notably Windows PowerShell 5.1): -File mode
    never re-parses commas, so the two paths can arrive flattened into one literal string
    "C:\a.ps1,C:\b.ps1". Any element that is a comma-joined list of rooted Windows paths (each
    looking like `C:\...` or `\\server\share\...`) is automatically expanded back into separate
    paths before archiving.

.PARAMETER SkipTaskHistory
    Skips enabling the Microsoft-Windows-TaskScheduler/Operational event log (the "History" tab
    in Task Scheduler), which this installer otherwise enables once per run if it is currently
    disabled. A failure to enable it only warns; it never aborts task registration. See
    README.md's "Task history" section for what the log records and how to read it.

.EXAMPLE
    ./register-tasks.ps1 -BackupDir 'C:\Users\<you>\OneDrive\Backups\WSL' -ResticRepoDir 'D:\Backups\wsl-restic'

    Registers (or updates) all the scheduled tasks from an elevated prompt, using default names,
    backup time, and intervals. The Codex tasks are left disabled; add -EnableCodexTasks to
    enable them.

.EXAMPLE
    ./register-tasks.ps1 -BackupDir 'C:\Backups\WSL' -ResticRepoDir 'D:\Backups\wsl-restic' -WhatIf

    Shows what would change without actually registering, updating, or renaming anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ScriptsDir = $PSScriptRoot,

    [Parameter(Mandatory)]
    [string]$BackupDir,

    [Parameter(Mandatory)]
    [string]$ResticRepoDir,

    [string]$DistroName = 'Ubuntu',

    [switch]$WakeBackupToRun,

    [string]$BackupTaskName = 'WSL Ubuntu Daily Backup',

    [string]$KeeperTaskName = 'Claude Code Session Keeper',

    [string]$BackupTime = '02:00',

    [int]$BackupRetryIntervalMinutes = 60,

    [int]$KeeperIntervalMinutes = 5,

    [string]$CcstatuslineTaskName = 'ccstatusline Config Sync',

    [int]$CcstatuslineIntervalMinutes = 5,

    [string]$MemoryLogTaskName = 'WSL Memory Log',

    [int]$MemoryLogIntervalMinutes = 5,

    [string]$MemoryLogDir = (Join-Path $env:LOCALAPPDATA 'WslMemoryLog'),

    [string]$ClaudeSettingsSyncTaskName = 'Claude Settings Sync',

    [int]$ClaudeSettingsSyncIntervalMinutes = 15,

    [switch]$ClaudeSettingsSyncLive,

    [string]$CodexCloudEnvironmentSyncTaskName = 'Codex Cloud Environment Sync',

    [switch]$EnableCodexTasks,

    [string]$UsageCensusTaskName = 'Usage Census Publish',

    [string]$UsageCensusTime = '12:37',

    [string]$SessionMinerTaskName = 'Session Miner',

    [string]$SessionMinerTime = '12:47',

    [string]$MemoryMapRefreshTaskName = 'Memory Map Refresh',

    [ValidateSet('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday')]
    [string]$MemoryMapRefreshDay = 'Sunday',

    [string]$MemoryMapRefreshTime = '09:17',

    [string]$MemoryCurationTaskName = 'Memory Curation',

    [string]$MemoryCurationTime = '13:47',

    [string]$TaskHealthTaskName = 'Task Health Publish',

    [string]$TaskHealthTime = '23:47',

    [string]$DockerWatchdogTaskName = 'Docker WSL Integration Watchdog',

    [int]$DockerWatchdogIntervalMinutes = 30,

    [int]$DockerWatchdogLogonDelayMinutes = 12,

    [string]$WslExePath = (Join-Path $env:SystemRoot 'System32\wsl.exe'),

    [string]$ConhostPath = (Join-Path $env:SystemRoot 'System32\conhost.exe'),

    # This script runs before Import-Module (the module isn't loaded until the body below), so
    # it cannot call the module's private Get-WslAutomationDefaultPwshPath helper and instead
    # inlines the same MSI-preferring logic. An MSI PowerShell 7 (C:\Program Files\PowerShell\7)
    # is both stable across updates and launchable from the non-interactive session 0 the S4U
    # keeper task runs in; a Store pwsh (per-user WindowsApps alias, or a version-pinned
    # "C:\Program Files\WindowsApps\Microsoft.PowerShell_<ver>_..." path that is removed on the
    # next package update) cannot be activated in session 0, so it is only a fallback.
    [string]$PwshPath = $(
        $msiInstallPath = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
        $stableAliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'
        if (Test-Path -LiteralPath $msiInstallPath) {
            $msiInstallPath
        }
        elseif (Test-Path -LiteralPath $stableAliasPath) {
            $stableAliasPath
        }
        else {
            $resolvedPath = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
            $versionPinnedRoot = Join-Path $env:ProgramFiles 'WindowsApps'
            if ($resolvedPath -and $resolvedPath.StartsWith($versionPinnedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                Write-Warning -Message ("Resolved pwsh.exe path '$resolvedPath' is a version-pinned Microsoft Store " +
                    'package path and will break on the next PowerShell update. Pass -PwshPath explicitly with a ' +
                    'stable MSI install path under C:\Program Files\PowerShell\7.')
            }
            $resolvedPath
        }
    ),

    [string[]]$LegacyScriptsToArchive = @(),

    [switch]$SkipTaskHistory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..' 'src' 'WslAutomation') -Force

try {
    Set-WslAutomationScheduledTasks -ScriptsDir $ScriptsDir -BackupDir $BackupDir -ResticRepoDir $ResticRepoDir `
        -DistroName $DistroName -WakeBackupToRun:$WakeBackupToRun -BackupTaskName $BackupTaskName `
        -KeeperTaskName $KeeperTaskName -BackupTime $BackupTime `
        -BackupRetryIntervalMinutes $BackupRetryIntervalMinutes `
        -KeeperIntervalMinutes $KeeperIntervalMinutes -CcstatuslineTaskName $CcstatuslineTaskName `
        -CcstatuslineIntervalMinutes $CcstatuslineIntervalMinutes -PwshPath $PwshPath `
        -MemoryLogTaskName $MemoryLogTaskName -MemoryLogIntervalMinutes $MemoryLogIntervalMinutes `
        -MemoryLogDir $MemoryLogDir `
        -ClaudeSettingsSyncTaskName $ClaudeSettingsSyncTaskName `
        -ClaudeSettingsSyncIntervalMinutes $ClaudeSettingsSyncIntervalMinutes `
        -ClaudeSettingsSyncLive:$ClaudeSettingsSyncLive `
        -CodexCloudEnvironmentSyncTaskName $CodexCloudEnvironmentSyncTaskName -EnableCodexTasks:$EnableCodexTasks `
        -UsageCensusTaskName $UsageCensusTaskName -UsageCensusTime $UsageCensusTime `
        -SessionMinerTaskName $SessionMinerTaskName -SessionMinerTime $SessionMinerTime `
        -MemoryMapRefreshTaskName $MemoryMapRefreshTaskName -MemoryMapRefreshDay $MemoryMapRefreshDay `
        -MemoryMapRefreshTime $MemoryMapRefreshTime `
        -MemoryCurationTaskName $MemoryCurationTaskName -MemoryCurationTime $MemoryCurationTime `
        -TaskHealthTaskName $TaskHealthTaskName -TaskHealthTime $TaskHealthTime `
        -DockerWatchdogTaskName $DockerWatchdogTaskName -DockerWatchdogIntervalMinutes $DockerWatchdogIntervalMinutes `
        -DockerWatchdogLogonDelayMinutes $DockerWatchdogLogonDelayMinutes -WslExePath $WslExePath -ConhostPath $ConhostPath `
        -LegacyScriptsToArchive $LegacyScriptsToArchive -SkipTaskHistory:$SkipTaskHistory -WhatIf:$WhatIfPreference

    exit 0
}
catch {
    Write-Error -ErrorRecord $_
    exit 1
}
