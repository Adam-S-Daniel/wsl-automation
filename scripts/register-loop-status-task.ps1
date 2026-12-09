#requires -Version 7.6
<#
.SYNOPSIS
    Registers (or removes) the optional 'Loop Status Publish' scheduled task for the current user.

.DESCRIPTION
    The task runs publish-loop-status.sh inside the WSL distro every 5 minutes, so the AI Usage
    dashboard's collector can read the eval loop's status file instead of running the loop's code
    itself. It is for a machine that also runs that collector; register-tasks.ps1 does not know
    about it and the default task set is unchanged.

    No elevated prompt: the task belongs to the current user, runs only while that user is logged
    on (the same time the collector runs and the card is read), and uses no stored password and
    no S4U logon. The action starts wsl.exe through 'conhost.exe --headless', the way the AI
    Usage collector registers itself, so no console window flashes every 5 minutes. A missed run
    is skipped, and IgnoreNew keeps a slow collection from stacking up behind itself.

    Idempotent: a task that already exists is updated in place, one that does not is created. The
    script's own settings (the work folder, the export folder, the output file, the meter history
    and the skills-evals address) are read by publish-loop-status.sh from the settings file; see
    config/settings.env.example.

.PARAMETER TaskName
    Name of the scheduled task. Defaults to 'Loop Status Publish'.

.PARAMETER DistroName
    The WSL distribution that runs the script. Defaults to 'Ubuntu'.

.PARAMETER ScriptsDir
    Directory containing publish-loop-status.sh. Defaults to the directory this script lives in.

.PARAMETER WslExePath
    Path to wsl.exe. Defaults to System32\wsl.exe.

.PARAMETER ConhostPath
    Path to conhost.exe, the task's action executable. Defaults to System32\conhost.exe.

.PARAMETER Unregister
    Removes the task instead of registering it. Removing a task that is not registered is a no-op.

.EXAMPLE
    pwsh -NoProfile -File .\scripts\register-loop-status-task.ps1

    Registers or updates the task for the current user, from a normal (non-elevated) prompt.

.EXAMPLE
    pwsh -NoProfile -File .\scripts\register-loop-status-task.ps1 -WhatIf

    Shows what would be registered without changing anything.

.EXAMPLE
    pwsh -NoProfile -File .\scripts\register-loop-status-task.ps1 -Unregister

    Removes the task.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskName = 'Loop Status Publish',

    [string]$DistroName = 'Ubuntu',

    [string]$ScriptsDir = $PSScriptRoot,

    [string]$WslExePath = (Join-Path $env:SystemRoot 'System32\wsl.exe'),

    [string]$ConhostPath = (Join-Path $env:SystemRoot 'System32\conhost.exe'),

    [switch]$Unregister
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $IsWindows) {
    throw 'register-loop-status-task.ps1 can only run on Windows.'
}

$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

if ($Unregister) {
    if (-not $existingTask) {
        Write-Information -MessageData "Loop status task '$TaskName' is not registered; nothing to remove." -InformationAction Continue
    }
    elseif ($PSCmdlet.ShouldProcess($TaskName, 'Unregister scheduled task')) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Information -MessageData "Removed loop status task '$TaskName'." -InformationAction Continue
    }
    return
}

$ScriptsDir = $ScriptsDir.TrimEnd('\')
$WslExePath = $WslExePath.TrimEnd('\')

# conhost --headless wraps wsl.exe, which then runs the Bash script in the distro. The script
# updates the shared task checkout itself before it does any work (update-task-checkout.sh).
$taskArguments = "--headless `"$WslExePath`" --distribution $DistroName --cd `"$ScriptsDir`" --exec /bin/bash ./publish-loop-status.sh"
$taskAction = New-ScheduledTaskAction -Execute $ConhostPath -Argument $taskArguments
$taskTrigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).Date) -RepetitionInterval (New-TimeSpan -Minutes 5)
# pwsh 7 writes StartBoundary in UTC, which Task Scheduler stores with an offset and fires at a
# fixed UTC instant. Write the same local midnight with no offset, like every other trigger here.
$taskTrigger.StartBoundary = ([datetime]::Today).ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
$taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
$taskPrincipal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

if ($existingTask) {
    if ($PSCmdlet.ShouldProcess($TaskName, 'Update scheduled task')) {
        Set-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger $taskTrigger -Settings $taskSettings -Principal $taskPrincipal | Out-Null
        Write-Information -MessageData "Updated loop status task '$TaskName'." -InformationAction Continue
    }
}
elseif ($PSCmdlet.ShouldProcess($TaskName, 'Register scheduled task')) {
    Register-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger $taskTrigger -Settings $taskSettings -Principal $taskPrincipal | Out-Null
    Write-Information -MessageData "Registered loop status task '$TaskName'." -InformationAction Continue
}

Write-Information -MessageData "Loop status task '$TaskName' (current user, no elevation): $ConhostPath $taskArguments (repeats every 5 min, indefinitely)" -InformationAction Continue
