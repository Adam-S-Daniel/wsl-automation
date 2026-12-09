#requires -Version 7.6

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'src' 'WslAutomation') -Force
}

Describe 'Set-WslAutomationScheduledTasks' -Skip:(-not $IsWindows) {

    BeforeEach {
        # Absolute safety net: no test in this file may ever reach a real wsl.exe.
        Mock -ModuleName WslAutomation Invoke-WslExe {
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        $script:scriptsDir = Join-Path $TestDrive 'scripts'
        $script:backupDir = Join-Path $TestDrive 'backups'
        $script:resticRepoDir = 'D:\Backups\wsl-restic'
        New-Item -ItemType Directory -Path $script:scriptsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $script:backupDir -Force | Out-Null

        $script:capturedActions = @()
        $script:capturedTriggers = @()

        # None of these real Task Scheduler / rename cmdlets may ever execute for real from
        # this test file: every one of them is mocked at module scope so nothing here can
        # touch the actual Windows Task Scheduler, no matter what the implementation does.
        Mock -ModuleName WslAutomation New-ScheduledTaskAction {
            $action = [pscustomobject]@{ Execute = $Execute; Argument = $Argument }
            $script:capturedActions += $action
            return $action
        }

        Mock -ModuleName WslAutomation New-ScheduledTaskTrigger {
            # Mirror the real ScheduledTasks contract: a trigger's Repetition property is $null
            # unless -RepetitionInterval was actually passed to New-ScheduledTaskTrigger (a
            # -Once trigger created without it has Repetition = $null, and mutating .Interval on
            # a null Repetition throws). Only -RepetitionInterval-based construction is
            # supported now - the implementation no longer mutates .Repetition after creation.
            $repetition = $null
            if ($RepetitionInterval) {
                $repetition = [pscustomobject]@{
                    Interval = "PT$([int]$RepetitionInterval.TotalMinutes)M"
                    Duration = if ($RepetitionDuration) { "PT$([int]$RepetitionDuration.TotalMinutes)M" } else { $null }
                }
            }
            $trigger = [pscustomobject]@{
                IsDaily    = [bool]$Daily
                IsWeekly   = [bool]$Weekly
                DaysOfWeek = $DaysOfWeek
                IsOnce     = [bool]$Once
                IsAtLogOn  = [bool]$AtLogOn
                User       = $User
                Delay      = $null
                At         = $At
                Repetition = $repetition
                # The real cmdlet writes StartBoundary in UTC with a 'Z' suffix (pwsh 7.6), the
                # form that makes Task Scheduler store a fixed offset and drift at DST changes.
                # An at-logon trigger has no start time at all.
                StartBoundary = if ($At) { ([datetime]$At).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) } else { $null }
            }
            $script:capturedTriggers += $trigger
            return $trigger
        }

        Mock -ModuleName WslAutomation New-ScheduledTaskSettingsSet {
            # Mirrors the real contract for the battery flags: DisallowStartIfOnBatteries and
            # StopIfGoingOnBatteries default to $true and only -AllowStartIfOnBatteries /
            # -DontStopIfGoingOnBatteries turn them off, so a task's battery behavior is
            # observable on the Settings object it is registered with.
            [pscustomobject]@{
                FakeSettings               = $true
                DisallowStartIfOnBatteries = -not $AllowStartIfOnBatteries
                StopIfGoingOnBatteries     = -not $DontStopIfGoingOnBatteries
                StartWhenAvailable         = [bool]$StartWhenAvailable
                ExecutionTimeLimit         = $ExecutionTimeLimit
                MultipleInstances          = $MultipleInstances
                WakeToRun                  = [bool]$WakeToRun
                RestartCount               = $RestartCount
                RestartInterval            = $RestartInterval
            }
        }

        Mock -ModuleName WslAutomation New-ScheduledTaskPrincipal {
            [pscustomobject]@{ FakePrincipal = $true; UserId = $UserId; LogonType = $LogonType }
        }

        # Register-/Set-ScheduledTask are real cmdletization (CDXML) functions on Windows whose
        # -Action/-Trigger/-Settings/-Principal parameters are strongly typed to CimInstance;
        # their dynamic-parameter binding does not mock reliably under Pester 5.7.1 even with
        # -RemoveParameterType (it works under 6.0.0 only). The module instead calls private
        # Register-WslScheduledTask / Set-WslScheduledTask wrapper functions (plain, untyped
        # PowerShell functions - see src/WslAutomation/Private) so those can be mocked directly,
        # consistently, under both Pester versions. The real CDXML cmdlets are still mocked here
        # too, purely as a defensive backstop so this test file can never reach the real Task
        # Scheduler no matter what the implementation calls.
        Mock -ModuleName WslAutomation Register-WslScheduledTask { }
        Mock -ModuleName WslAutomation Set-WslScheduledTask { }
        Mock -ModuleName WslAutomation Set-WslScheduledTaskEnabled { }
        Mock -ModuleName WslAutomation Register-ScheduledTask { }
        Mock -ModuleName WslAutomation Set-ScheduledTask { }
        Mock -ModuleName WslAutomation Enable-ScheduledTask { }
        Mock -ModuleName WslAutomation Disable-ScheduledTask { }
        Mock -ModuleName WslAutomation Unregister-ScheduledTask { }
        Mock -ModuleName WslAutomation Rename-Item { }

        # Absolute safety net for the Task Scheduler history log, mirroring the Invoke-WslExe
        # mock above: no test in this file may ever reach the real event log. Every test that
        # reaches Set-WslAutomationScheduledTasks - which now calls Enable-TaskSchedulerHistory
        # once per run - mocks this seam, default-shaped as a currently-disabled log with a
        # SaveChanges ScriptMethod tests can assert against or override per-test.
        $script:taskHistorySaveChangesCallCount = 0
        Mock -ModuleName WslAutomation Get-TaskSchedulerHistoryLog {
            [pscustomobject]@{
                IsEnabled = $false
            } | Add-Member -MemberType ScriptMethod -Name SaveChanges -Value {
                $script:taskHistorySaveChangesCallCount++
            } -PassThru
        }
    }

    Context 'when none of the scheduled tasks already exists' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask { $null }
        }

        It 'gives every trigger a local start boundary with no UTC offset, keeping its wall-clock time' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $script:capturedTriggers.Count | Should -BeGreaterThan 0
            # An at-logon trigger (the Docker watchdog's) has no start boundary to localize.
            foreach ($trigger in @($script:capturedTriggers | Where-Object { -not $_.IsAtLogOn })) {
                $trigger.StartBoundary | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'
            }
            $usageCensusTrigger = @($script:capturedTriggers | Where-Object { $_.At -eq '12:37' })
            $usageCensusTrigger.Count | Should -Be 1
            $usageCensusTrigger[0].StartBoundary | Should -BeLike '*T12:37:00'
        }

        It 'creates the backup task with a wsl-restic-backup.ps1 action passing quoted BackupDir and RepoDir and -NoPause' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            $backupAction = @($script:capturedActions | Where-Object { $_.Argument -match 'wsl-restic-backup\.ps1' })

            $backupAction.Count | Should -Be 1
            $backupAction[0].Execute | Should -Be 'C:\fake\pwsh.exe'
            $expectedScript = Join-Path $script:scriptsDir 'wsl-restic-backup.ps1'
            $backupAction[0].Argument | Should -Be ("-NoProfile -File `"$expectedScript`" -BackupDir `"$($script:backupDir)`" " +
                "-RepoDir `"$($script:resticRepoDir)`" -DistroName Debian -NoPause")
        }

        It 'no longer schedules the wsl --export backup or passes -Format' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $script:capturedActions | Where-Object { $_.Argument -match 'wsl-ubuntu-backup\.ps1' } | Should -BeNullOrEmpty
            $script:capturedActions | Where-Object { $_.Argument -match '-Format' } | Should -BeNullOrEmpty
        }

        It 'requires -ResticRepoDir' {
            (Get-Command Set-WslAutomationScheduledTasks).Parameters['ResticRepoDir'].Attributes |
                Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] } |
                ForEach-Object { $_.Mandatory } | Should -Contain $true
            (Get-Command Set-WslAutomationScheduledTasks).Parameters.ContainsKey('Format') | Should -BeFalse
        }

        It 'creates the keeper task with an action that references ensure-claude-session.ps1 and threads DistroName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            $keeperAction = $script:capturedActions | Where-Object { $_.Argument -match 'ensure-claude-session\.ps1' }

            $keeperAction | Should -Not -BeNullOrEmpty
            $keeperAction.Argument | Should -Match '-DistroName Debian'
        }

        It 'creates exactly one daily trigger for the backup task and no logon trigger of its own' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskTrigger -Times 1 -Exactly -ParameterFilter {
                $Daily -eq $true -and $At -eq '02:00'
            }
            # The only at-logon trigger anywhere is the Docker watchdog's, and it names the user.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskTrigger -Times 1 -Exactly -ParameterFilter {
                $AtLogOn -eq $true
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and @($Trigger).Count -eq 1 -and -not $Trigger.IsAtLogOn
            }
        }

        It 'registers the backup task via Register-WslScheduledTask with the backup action and daily trigger' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # ParameterFilter checks the actual Action.Argument and Trigger passed to the real
            # registration call, not just $script:capturedActions/$script:capturedTriggers (the
            # factory mocks' own captures) - an implementation that swapped the backup and
            # keeper actions, or registered the backup task with the wrong trigger, would fail
            # this even though it might still satisfy the factory-capture-only assertions above.
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Action.Argument -match 'wsl-restic-backup\.ps1' -and
                $Action.Argument -match '-NoPause' -and
                $Trigger.IsDaily -eq $true
            }
        }

        It 'registers the keeper task via Register-WslScheduledTask with the keeper action and a once/repeating trigger' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Code Session Keeper' -and
                $Action.Argument -match 'ensure-claude-session\.ps1' -and
                $Trigger.IsOnce -eq $true
            }
        }

        It 'runs all eleven background tasks as S4U in session 0, where no desktop window can flash' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # The backup, keeper, ccstatusline sync, memory log, Claude settings sync, Codex Cloud sync, usage census, session miner,
            # memory curation, waiting feed publish, and task health publish are windowless background tasks.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskPrincipal -Times 11 -Exactly -ParameterFilter {
                $LogonType -eq 'S4U'
            }
        }

        It 'no longer relies on -WindowStyle Hidden in the background task actions (they need no window trick)' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $keeperAction = $script:capturedActions | Where-Object { $_.Argument -match 'ensure-claude-session\.ps1' }
            $keeperAction.Argument | Should -Not -Match 'WindowStyle'
            $ccstatuslineAction = $script:capturedActions | Where-Object { $_.Argument -match 'sync-ccstatusline-config\.ps1' }
            $ccstatuslineAction.Argument | Should -Not -Match 'WindowStyle'
            $memoryLogAction = $script:capturedActions | Where-Object { $_.Argument -match 'log-wsl-memory\.ps1' }
            $memoryLogAction.Argument | Should -Not -Match 'WindowStyle'
            $claudeSettingsSyncAction = $script:capturedActions | Where-Object { $_.Argument -match 'sync-claude-settings\.ps1' }
            $claudeSettingsSyncAction.Argument | Should -Not -Match 'WindowStyle'
        }

        It 'registers the interactive launcher task with a wt.exe action that opens the distro profile running a Remote Control session, and no trigger of its own' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WtPath 'C:\fake\wt.exe' -DistroName 'Ubuntu' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Code Session Launcher' -and
                $Action.Execute -eq 'C:\fake\wt.exe' -and
                $Action.Argument -match 'new-tab' -and
                $Action.Argument -match '-p Ubuntu' -and
                # Quoted, so wt.exe hands bash -c one argument. See the Get-ClaudeSessionWtArgumentList
                # tests for why losing these quotes is the failure that matters here.
                $Action.Argument -match 'bash -l -c "cd ~/repos \|\| cd ~ && exec claude rc --spawn same-dir"' -and
                $null -eq $Trigger
            }
        }

        It 'registers the interactive Codex remote control launcher task with a wt.exe action running codex remote-control start, and no trigger of its own' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WtPath 'C:\fake\wt.exe' -DistroName 'Debian' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Remote Control Launcher' -and
                $Action.Execute -eq 'C:\fake\wt.exe' -and
                $Action.Argument -match 'new-tab' -and
                $Action.Argument -match '-p Debian' -and
                $Action.Argument -match '--title "Codex Remote Control"' -and
                $Action.Argument -match 'bash -l -c "cd ~/repos \|\| cd ~ && exec codex remote-control start"' -and
                $Settings.FakeSettings -eq $true -and
                $null -eq $Trigger
            }
            # Same settings as the Claude Code launcher: on battery, never stopped, one instance.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 2 -Exactly -ParameterFilter {
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and $MultipleInstances -eq 'IgnoreNew' -and
                $null -eq $ExecutionTimeLimit
            }
        }

        It 'honors -CodexLauncherTaskName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -CodexLauncherTaskName 'My Codex Tab' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'My Codex Tab' -and $Action.Argument -match 'exec codex remote-control start"'
            }
        }

        It 'runs only the two launchers and the Docker watchdog interactively; the backup task is S4U for the current user, never SYSTEM' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # Both launchers must show a terminal and the Docker watchdog must restart Docker Desktop in
            # the user's session; the restic backup runs in the background.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskPrincipal -Times 3 -Exactly -ParameterFilter {
                $LogonType -eq 'Interactive'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Principal.LogonType -eq 'S4U' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'configures the keeper task repetition interval from KeeperIntervalMinutes' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -KeeperIntervalMinutes 5

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Code Session Keeper' -and $Trigger.Repetition.Interval -eq 'PT5M'
            }
        }

        It 'creates the ccstatusline sync task with an action that references sync-ccstatusline-config.ps1 and threads DistroName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            $ccstatuslineAction = $script:capturedActions | Where-Object { $_.Argument -match 'sync-ccstatusline-config\.ps1' }

            $ccstatuslineAction | Should -Not -BeNullOrEmpty
            $ccstatuslineAction.Argument | Should -Match '-DistroName Debian'
        }

        It 'registers the ccstatusline task via Register-WslScheduledTask with the sync action and a once/repeating trigger at the configured interval' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -CcstatuslineIntervalMinutes 5

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'ccstatusline Config Sync' -and
                $Action.Argument -match 'sync-ccstatusline-config\.ps1' -and
                $Trigger.IsOnce -eq $true -and
                $Trigger.Repetition.Interval -eq 'PT5M'
            }
        }

        It 'creates the memory log task with an action that runs log-wsl-memory.ps1 with a quoted -LogDir and DistroName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -MemoryLogDir 'C:\Logs\Mem Log' -Confirm:$false

            $memoryLogAction = $script:capturedActions | Where-Object { $_.Argument -match 'log-wsl-memory\.ps1' }

            $memoryLogAction | Should -Not -BeNullOrEmpty
            $memoryLogAction.Execute | Should -Be 'C:\fake\pwsh.exe'
            $memoryLogAction.Argument | Should -Be "-NoProfile -File `"$(Join-Path $script:scriptsDir 'log-wsl-memory.ps1')`" -LogDir `"C:\Logs\Mem Log`" -DistroName Debian"
        }

        It 'passes -LogDir resolved from LOCALAPPDATA at install time by default' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $memoryLogAction = $script:capturedActions | Where-Object { $_.Argument -match 'log-wsl-memory\.ps1' }
            $memoryLogAction.Argument | Should -Match ([regex]::Escape("-LogDir `"$(Join-Path $env:LOCALAPPDATA 'WslMemoryLog')`" "))
        }

        It 'trims a trailing separator from -MemoryLogDir so it cannot escape the closing quote' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -MemoryLogDir 'C:\Logs\Mem\' -Confirm:$false

            $memoryLogAction = $script:capturedActions | Where-Object { $_.Argument -match 'log-wsl-memory\.ps1' }
            $memoryLogAction.Argument | Should -Match ([regex]::Escape('-LogDir "C:\Logs\Mem" '))
        }

        It 'registers the memory log task as S4U with a once/repeating trigger at the configured interval' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log' -and
                $Action.Argument -match 'log-wsl-memory\.ps1' -and
                $Trigger.IsOnce -eq $true -and
                $Trigger.Repetition.Interval -eq 'PT5M' -and
                $Principal.LogonType -eq 'S4U' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'honors -MemoryLogTaskName and -MemoryLogIntervalMinutes' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -MemoryLogIntervalMinutes 10 -MemoryLogTaskName 'Custom Memory Log'

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Memory Log' -and $Trigger.Repetition.Interval -eq 'PT10M'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log'
            }
        }

        It 'gives the memory log task the on-battery, 5 minute limit, one-instance settings' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log' -and
                $Settings.DisallowStartIfOnBatteries -eq $false -and $Settings.StopIfGoingOnBatteries -eq $false -and
                $Settings.ExecutionTimeLimit.TotalMinutes -eq 5 -and $Settings.MultipleInstances -eq 'IgnoreNew' -and
                $Settings.StartWhenAvailable -eq $false -and $Settings.WakeToRun -eq $false
            }
        }

        It 'registers nothing for the memory log task under -WhatIf' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WhatIf | Out-Null

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log'
            }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log'
            }
        }

        It 'creates the Claude settings sync task as a dry run by default, threading DistroName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            $syncAction = $script:capturedActions | Where-Object { $_.Argument -match 'sync-claude-settings\.ps1' }

            $syncAction.Execute | Should -Be 'C:\fake\pwsh.exe'
            $syncAction.Argument | Should -Be "-NoProfile -File `"$(Join-Path $script:scriptsDir 'sync-claude-settings.ps1')`" -DistroName Debian"
        }

        It 'passes -Live to the Claude settings sync only when -ClaudeSettingsSyncLive is given' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -ClaudeSettingsSyncLive -Confirm:$false

            $syncAction = $script:capturedActions | Where-Object { $_.Argument -match 'sync-claude-settings\.ps1' }
            $syncAction.Argument | Should -Match ' -Live$'
        }

        It 'registers the Claude settings sync as S4U, every 15 minutes, catching up a missed run once, on battery, one instance at a time' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync' -and
                $Trigger.IsOnce -eq $true -and $Trigger.Repetition.Interval -eq 'PT15M' -and
                $Principal.LogonType -eq 'S4U' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME" -and
                $Settings.DisallowStartIfOnBatteries -eq $false -and $Settings.StopIfGoingOnBatteries -eq $false -and
                $Settings.StartWhenAvailable -eq $true -and $Settings.WakeToRun -eq $false -and
                $Settings.ExecutionTimeLimit.TotalMinutes -eq 5 -and $Settings.MultipleInstances -eq 'IgnoreNew'
            }
        }

        It 'honors -ClaudeSettingsSyncTaskName and -ClaudeSettingsSyncIntervalMinutes' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -ClaudeSettingsSyncIntervalMinutes 30 -ClaudeSettingsSyncTaskName 'Custom Settings Sync'

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Settings Sync' -and $Trigger.Repetition.Interval -eq 'PT30M'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync'
            }
        }

        It 'registers nothing for the Claude settings sync under -WhatIf' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WhatIf | Out-Null

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync'
            }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync'
            }
        }

        It 'registers the Codex Cloud sync task with only midnight and noon triggers and no catch-up setting' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Cloud Environment Sync' -and
                $Action.Argument -match 'sync-codex-cloud-environments\.ps1' -and
                $Action.Argument -match '-DistroName Debian' -and
                $Trigger.Count -eq 2 -and $Trigger[0].IsDaily -and $Trigger[0].At -eq '00:00' -and
                $Trigger[1].IsDaily -and $Trigger[1].At -eq '12:00'
            }
            # The Codex Cloud sync alone uses these settings (no catch-up).
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 1 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and -not $StartWhenAvailable
            }
            # Usage census, session miner and task health share the catch-up settings.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 3 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and $StartWhenAvailable -and
                $RestartCount -eq 3 -and $RestartInterval.TotalMinutes -eq 10
            }
        }

        It 'registers the usage census task as a direct wsl.exe action with one daily trigger, S4U, and catch-up with restarts' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Usage Census Publish' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsDaily -and $Trigger.At -eq '12:37' -and
                $Principal.FakePrincipal
            }
            # The Codex Cloud sync alone uses these settings (no catch-up).
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 1 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and -not $StartWhenAvailable
            }
            # Usage census, session miner and task health share the catch-up settings.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 3 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and $StartWhenAvailable -and
                $RestartCount -eq 3 -and $RestartInterval.TotalMinutes -eq 10
            }

            $censusAction = @($script:capturedActions | Where-Object { $_.Argument -match 'publish-usage-census\.sh' })
            $censusAction.Count | Should -Be 1
            $censusAction[0].Argument | Should -Match '--distribution Ubuntu'
            $censusAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $censusAction[0].Argument | Should -Match '--exec /bin/bash \./publish-usage-census\.sh$'
            $censusAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'builds the usage census principal for the current user, never SYSTEM, as S4U' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Usage Census Publish' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskPrincipal -Times 11 -Exactly -ParameterFilter {
                $LogonType -eq 'S4U' -and $UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'honors -UsageCensusTime, -UsageCensusTaskName, -WslExePath and -DistroName for the usage census task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -UsageCensusTime '03:15' `
                -UsageCensusTaskName 'Custom Census' -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Census' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Trigger.At -eq '03:15'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Usage Census Publish'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the usage census --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $censusAction = $script:capturedActions | Where-Object { $_.Argument -match 'publish-usage-census\.sh' }

            # A raw trailing backslash before the closing quote would escape it and swallow --exec.
            $censusAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $censusAction.Argument | Should -Not -Match '\\"'
        }

        It 'registers the session miner task as a direct wsl.exe action with one daily trigger, S4U, and catch-up with restarts' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Session Miner' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsDaily -and $Trigger.At -eq '12:47' -and
                $Principal.FakePrincipal
            }
            # The Codex Cloud sync alone uses these settings (no catch-up).
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 1 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and -not $StartWhenAvailable
            }
            # Usage census, session miner and task health share the catch-up settings.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 3 -Exactly -ParameterFilter {
                $ExecutionTimeLimit.TotalMinutes -eq 15 -and $MultipleInstances -eq 'IgnoreNew' -and
                $AllowStartIfOnBatteries -and $DontStopIfGoingOnBatteries -and $StartWhenAvailable -and
                $RestartCount -eq 3 -and $RestartInterval.TotalMinutes -eq 10
            }

            $minerAction = @($script:capturedActions | Where-Object { $_.Argument -match 'run-session-miner\.sh' })
            $minerAction.Count | Should -Be 1
            $minerAction[0].Argument | Should -Match '--distribution Ubuntu'
            $minerAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $minerAction[0].Argument | Should -Match '--exec /bin/bash \./run-session-miner\.sh$'
            $minerAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'builds the session miner principal for the current user, never SYSTEM, as S4U' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Session Miner' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskPrincipal -Times 11 -Exactly -ParameterFilter {
                $LogonType -eq 'S4U' -and $UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'honors -SessionMinerTime, -SessionMinerTaskName, -WslExePath and -DistroName for the session miner task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -SessionMinerTime '03:15' `
                -SessionMinerTaskName 'Custom Miner' -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Miner' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Trigger.At -eq '03:15'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Session Miner'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the session miner --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $minerAction = $script:capturedActions | Where-Object { $_.Argument -match 'run-session-miner\.sh' }

            # A raw trailing backslash before the closing quote would escape it and swallow --exec.
            $minerAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $minerAction.Argument | Should -Not -Match '\\"'
        }

        It 'registers the memory curation task as a direct wsl.exe action with one weekly Monday trigger, S4U, a 3 hour limit, and no catch-up setting' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Memory Curation' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsWeekly -and -not $Trigger.IsDaily -and
                @($Trigger.DaysOfWeek).Count -eq 1 -and $Trigger.DaysOfWeek[0] -eq 'Monday' -and $Trigger.At -eq '13:47' -and
                $Principal.FakePrincipal -and
                $Settings.ExecutionTimeLimit.TotalHours -eq 3 -and $Settings.MultipleInstances -eq 'IgnoreNew' -and
                -not $Settings.DisallowStartIfOnBatteries -and -not $Settings.StopIfGoingOnBatteries -and
                -not $Settings.StartWhenAvailable
            }

            $curationAction = @($script:capturedActions | Where-Object { $_.Argument -match 'run-memory-curation\.sh' })
            $curationAction.Count | Should -Be 1
            $curationAction[0].Argument | Should -Match '--distribution Ubuntu'
            $curationAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $curationAction[0].Argument | Should -Match '--exec /bin/bash \./run-memory-curation\.sh$'
            $curationAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'builds the memory curation principal for the current user, never SYSTEM, as S4U' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Memory Curation' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME" -and
                $Principal.LogonType -eq 'S4U'
            }
        }

        It 'honors -MemoryCurationTime, -MemoryCurationTaskName, -WslExePath and -DistroName for the memory curation task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -MemoryCurationTime '04:20' `
                -MemoryCurationTaskName 'Custom Curation' -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Curation' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Trigger.At -eq '04:20'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Memory Curation'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the memory curation --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $curationAction = $script:capturedActions | Where-Object { $_.Argument -match 'run-memory-curation\.sh' }

            # A raw trailing backslash before the closing quote would escape it and swallow --exec.
            $curationAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $curationAction.Argument | Should -Not -Match '\\"'
        }

        It 'registers the task health task as a direct wsl.exe action with one daily trigger, S4U, and catch-up with restarts' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Task Health Publish' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsDaily -and $Trigger.At -eq '23:47' -and
                $Principal.FakePrincipal -and
                $Settings.ExecutionTimeLimit.TotalMinutes -eq 15 -and $Settings.MultipleInstances -eq 'IgnoreNew' -and
                -not $Settings.DisallowStartIfOnBatteries -and -not $Settings.StopIfGoingOnBatteries -and
                $Settings.StartWhenAvailable -and $Settings.RestartCount -eq 3
            }

            $healthAction = @($script:capturedActions | Where-Object { $_.Argument -match 'publish-task-health\.sh' })
            $healthAction.Count | Should -Be 1
            $healthAction[0].Argument | Should -Match '--distribution Ubuntu'
            $healthAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $healthAction[0].Argument | Should -Match '--exec /bin/bash \./publish-task-health\.sh$'
            $healthAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'builds the task health principal for the current user, never SYSTEM, as S4U' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Task Health Publish' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME" -and
                $Principal.LogonType -eq 'S4U'
            }
        }

        It 'honors -TaskHealthTime, -TaskHealthTaskName, -WslExePath and -DistroName for the task health task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -TaskHealthTime '05:10' `
                -TaskHealthTaskName 'Custom Health' -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Health' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Trigger.At -eq '05:10'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Task Health Publish'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the task health --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $healthAction = $script:capturedActions | Where-Object { $_.Argument -match 'publish-task-health\.sh' }

            # A raw trailing backslash before the closing quote would escape it and swallow --exec.
            $healthAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $healthAction.Argument | Should -Not -Match '\\"'
        }

        It 'registers the waiting feed task as a direct wsl.exe action repeating every minute indefinitely, S4U, IgnoreNew' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Waiting Feed Publish' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsOnce -eq $true -and
                $Trigger.Repetition.Interval -eq 'PT1M' -and $null -eq $Trigger.Repetition.Duration -and
                $Principal.FakePrincipal -and $Principal.LogonType -eq 'S4U' -and
                $Settings.MultipleInstances -eq 'IgnoreNew' -and -not $Settings.StartWhenAvailable
            }

            $feedAction = @($script:capturedActions | Where-Object { $_.Argument -match 'publish-waiting-feed\.sh' })
            $feedAction.Count | Should -Be 1
            $feedAction[0].Argument | Should -Match '--distribution Ubuntu'
            $feedAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $feedAction[0].Argument | Should -Match '--exec /bin/bash \./publish-waiting-feed\.sh$'
            $feedAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'builds the waiting feed principal for the current user, never SYSTEM, as S4U' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Waiting Feed Publish' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'honors -WaitingFeedTaskName, -WslExePath and -DistroName for the waiting feed task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -WaitingFeedTaskName 'Custom Feed' `
                -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Feed' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Action.Argument -match 'publish-waiting-feed\.sh'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Waiting Feed Publish'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the waiting feed --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $feedAction = $script:capturedActions | Where-Object { $_.Argument -match 'publish-waiting-feed\.sh' }

            # A raw trailing backslash before the closing quote would escape it and swallow --exec.
            $feedAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $feedAction.Argument | Should -Not -Match '\\"'
        }

        It 'registers the Docker watchdog task as an Interactive conhost --headless pwsh action for the current user, never SYSTEM' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -ConhostPath 'C:\fake\conhost.exe' -DistroName 'Debian' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog' -and
                $Principal.FakePrincipal -and $Principal.LogonType -eq 'Interactive' -and
                $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }

            $watchdogAction = @($script:capturedActions | Where-Object { $_.Argument -match 'ensure-docker-wsl-integration\.ps1' })
            $watchdogAction.Count | Should -Be 1
            $watchdogAction[0].Execute | Should -Be 'C:\fake\conhost.exe'
            $expectedScript = Join-Path $script:scriptsDir 'ensure-docker-wsl-integration.ps1'
            $watchdogAction[0].Argument | Should -Be "--headless `"C:\fake\pwsh.exe`" -NoProfile -File `"$expectedScript`" -DistroName Debian"
        }

        It 'gives the Docker watchdog an at-logon trigger delayed 12 minutes and an indefinite 30 minute repetition, both for the current user' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog' -and
                @($Trigger).Count -eq 2 -and
                $Trigger[0].IsAtLogOn -eq $true -and $Trigger[0].User -eq "$env:USERDOMAIN\$env:USERNAME" -and $Trigger[0].Delay -eq 'PT12M' -and
                $Trigger[1].IsOnce -eq $true -and $Trigger[1].Repetition.Interval -eq 'PT30M' -and $null -eq $Trigger[1].Repetition.Duration
            }
        }

        It 'registers the Docker watchdog on battery with a 20 minute limit, one instance at a time, and no catch-up run' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog' -and
                -not $Settings.DisallowStartIfOnBatteries -and -not $Settings.StopIfGoingOnBatteries -and
                $Settings.ExecutionTimeLimit -eq (New-TimeSpan -Minutes 20) -and
                $Settings.MultipleInstances -eq 'IgnoreNew' -and -not $Settings.StartWhenAvailable
            }
        }

        It 'honors -DockerWatchdogTaskName, -DockerWatchdogIntervalMinutes and -DockerWatchdogLogonDelayMinutes' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DockerWatchdogTaskName 'Custom Docker Watchdog' `
                -DockerWatchdogIntervalMinutes 45 -DockerWatchdogLogonDelayMinutes 15 -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Docker Watchdog' -and
                $Trigger[0].Delay -eq 'PT15M' -and $Trigger[1].Repetition.Interval -eq 'PT45M'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog'
            }
        }
        It 'registers the backup task without -WakeToRun by default (no scheduled wake on Modern Standby)' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # New-ScheduledTaskSettingsSet is called for both tasks; neither may request WakeToRun
            # by default. -WakeToRun is a switch, so it binds as $true only when actually passed.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 0 -Exactly -ParameterFilter {
                $WakeToRun -eq $true
            }
        }

        It 'registers the backup task with -WakeToRun when -WakeBackupToRun is set' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -WakeBackupToRun

            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 1 -Exactly -ParameterFilter {
                $WakeToRun -eq $true
            }
        }

        It 'registers the backup task with StartWhenAvailable = $false (hourly retry replaces the catch-up run)' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # Only the backup task's Settings explicitly pins StartWhenAvailable; the other
            # New-ScheduledTaskSettingsSet calls (keeper, ccstatusline, Codex Cloud) never pass
            # the parameter at all, so it binds as $null there, not $false.
            Should -Invoke -ModuleName WslAutomation New-ScheduledTaskSettingsSet -Times 1 -Exactly -ParameterFilter {
                $StartWhenAvailable -eq $false
            }
        }

        It 'registers the backup task to run on battery: a daily restic run takes a minute or two' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            # The old AC-only rule existed for a 27-65 GB export; it would now only keep a laptop
            # that is rarely plugged in from backing up.
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Settings.DisallowStartIfOnBatteries -eq $false -and $Settings.StopIfGoingOnBatteries -eq $false
            }
        }

        It 'registers the backup task with a 2 hour limit and one instance at a time' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Settings.ExecutionTimeLimit.TotalHours -eq 2 -and $Settings.MultipleInstances -eq 'IgnoreNew' -and
                $Settings.StartWhenAvailable -eq $false -and $Settings.WakeToRun -eq $false
            }
        }

        It 'builds the backup trigger with Repetition.Interval PT1H and Duration P1D by default' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Trigger.Repetition.Interval -eq 'PT1H' -and $Trigger.Repetition.Duration -eq 'P1D'
            }
        }

        It 'builds the backup trigger repetition interval from -BackupRetryIntervalMinutes' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -BackupRetryIntervalMinutes 30

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and $Trigger.Repetition.Interval -eq 'PT30M'
            }
        }

        It 'sanitizes a trailing backslash in BackupDir so the composed action arguments stay well-formed' {
            $backupDirWithTrailingSlash = $script:backupDir + '\'

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $backupDirWithTrailingSlash -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $backupAction = $script:capturedActions | Where-Object { $_.Argument -match 'wsl-restic-backup\.ps1' }

            # A raw trailing backslash before the closing quote (...backups\") would escape the
            # quote under native command-line parsing and swallow every argument after it,
            # including -NoPause. Trimmed, the argument must end the BackupDir value cleanly.
            $backupAction.Argument | Should -Match ([regex]::Escape('-BackupDir "' + $script:backupDir + '"'))
            $backupAction.Argument | Should -Not -Match '\\"'
            $backupAction.Argument | Should -Match '-NoPause'
        }

        It 'sanitizes a trailing backslash in ResticRepoDir the same way' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir `
                -ResticRepoDir ($script:resticRepoDir + '\') -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            $backupAction = $script:capturedActions | Where-Object { $_.Argument -match 'wsl-restic-backup\.ps1' }

            $backupAction.Argument | Should -Match ([regex]::Escape('-RepoDir "' + $script:resticRepoDir + '" -DistroName'))
            $backupAction.Argument | Should -Not -Match '\\"'
            $backupAction.Argument | Should -Match '-NoPause$'
        }
    }

    Context 'when the backup task already exists' {

        BeforeEach {
            # Shaped like the interactive, AC-only 'wsl --export' task this change replaces, so
            # the tests below can tell carried-through settings from rebuilt ones.
            $script:existingBackupTask = [pscustomobject]@{
                TaskName  = 'WSL Ubuntu Daily Backup'
                Settings  = [pscustomobject]@{
                    ExistingSettings           = $true
                    StartWhenAvailable         = $true
                    DisallowStartIfOnBatteries = $true
                    StopIfGoingOnBatteries     = $true
                    WakeToRun                  = $true
                }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true; LogonType = 'Interactive' }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'WSL Ubuntu Daily Backup') {
                    return $script:existingBackupTask
                }
                return $null
            }
        }

        It 'updates it in place with the restic action and freshly rebuilt Settings and Principal' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Action.Argument -match 'wsl-restic-backup\.ps1' -and
                $Settings.FakeSettings -eq $true -and -not $Settings.PSObject.Properties['ExistingSettings'] -and
                $Principal.FakePrincipal -eq $true -and -not $Principal.PSObject.Properties['ExistingPrincipal']
            }
        }

        It 'switches the principal from Interactive to S4U for the current user' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Principal.LogonType -eq 'S4U' -and $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
            }
        }

        It 'allows battery, turns StartWhenAvailable off, and drops a carried-over WakeToRun without -WakeBackupToRun' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Settings.DisallowStartIfOnBatteries -eq $false -and $Settings.StopIfGoingOnBatteries -eq $false -and
                $Settings.StartWhenAvailable -eq $false -and $Settings.WakeToRun -eq $false -and
                $Settings.ExecutionTimeLimit.TotalHours -eq 2 -and $Settings.MultipleInstances -eq 'IgnoreNew'
            }
        }

        It 'keeps WakeToRun on an existing task when -WakeBackupToRun is passed' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -WakeBackupToRun

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and $Settings.WakeToRun -eq $true
            }
        }

        It 'does not create a second backup task via Register-WslScheduledTask' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup'
            }
        }

        It 'still sets exactly one daily trigger, dropping any prior logon trigger' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Trigger.Count -eq 1 -and $Trigger[0].IsDaily -eq $true
            }
        }

        It 'sets Repetition.Interval PT1H and Duration P1D on the trigger by default' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup' -and
                $Trigger[0].Repetition.Interval -eq 'PT1H' -and $Trigger[0].Repetition.Duration -eq 'P1D'
            }
        }
    }

    Context 'when the ccstatusline task already exists' {

        BeforeEach {
            $script:existingCcstatuslineTask = [pscustomobject]@{
                TaskName  = 'ccstatusline Config Sync'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'ccstatusline Config Sync') {
                    return $script:existingCcstatuslineTask
                }
                return $null
            }
        }

        It 'updates it via Set-WslScheduledTask' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'ccstatusline Config Sync'
            }
        }

        It 'does not create a second ccstatusline task via Register-WslScheduledTask' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'ccstatusline Config Sync'
            }
        }
    }

    Context 'when the memory log task already exists' {

        BeforeEach {
            $script:existingMemoryLogTask = [pscustomobject]@{
                TaskName  = 'WSL Memory Log'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'WSL Memory Log') {
                    return $script:existingMemoryLogTask
                }
                return $null
            }
        }

        It 'updates it in place with a rebuilt action, trigger, settings and principal' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log' -and
                $Action.Argument -match 'log-wsl-memory\.ps1' -and
                $Trigger.Repetition.Interval -eq 'PT5M' -and
                $Settings.FakeSettings -and $Principal.FakePrincipal -and $Principal.LogonType -eq 'S4U'
            }
        }

        It 'does not create a second memory log task via Register-WslScheduledTask' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Memory Log'
            }
        }
    }

    Context 'when the Claude settings sync task already exists' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Claude Settings Sync') {
                    return [pscustomobject]@{ TaskName = 'Claude Settings Sync' }
                }
                return $null
            }
        }

        It 'updates it in place, so re-running with -ClaudeSettingsSyncLive switches it from dry run to live' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -ClaudeSettingsSyncLive -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync' -and $Action.Argument -match ' -Live$' -and $Principal.LogonType -eq 'S4U'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Settings Sync'
            }
        }
    }

    Context 'when the Codex remote control launcher task already exists' {

        BeforeEach {
            $script:existingCodexLauncherTask = [pscustomobject]@{
                TaskName  = 'Codex Remote Control Launcher'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Codex Remote Control Launcher') {
                    return $script:existingCodexLauncherTask
                }
                return $null
            }
        }

        It 'updates it in place with a rebuilt action, settings and principal, and no trigger' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WtPath 'C:\fake\wt.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Remote Control Launcher' -and
                $Action.Execute -eq 'C:\fake\wt.exe' -and
                $Action.Argument -match 'exec codex remote-control start"' -and
                $Settings.FakeSettings -eq $true -and
                $Principal.FakePrincipal -eq $true -and
                $null -eq $Trigger
            }
        }

        It 'does not create a second Codex remote control launcher task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Remote Control Launcher'
            }
        }
    }

    Context 'when the Codex Cloud sync task already exists' {

        BeforeEach {
            $script:existingCodexCloudTask = [pscustomobject]@{
                TaskName  = 'Codex Cloud Environment Sync'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Codex Cloud Environment Sync') {
                    return $script:existingCodexCloudTask
                }
                return $null
            }
        }

        It 'rebuilds settings and principal while replacing the action with the two daily triggers' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Cloud Environment Sync' -and
                $Action.Argument -match 'sync-codex-cloud-environments\.ps1' -and
                $Trigger.Count -eq 2 -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
        }

        It 'does not create a second Codex Cloud sync task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Cloud Environment Sync'
            }
        }
    }

    Context 'when the usage census task already exists' {

        BeforeEach {
            $script:existingUsageCensusTask = [pscustomobject]@{
                TaskName  = 'Usage Census Publish'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Usage Census Publish') {
                    return $script:existingUsageCensusTask
                }
                return $null
            }
        }

        It 'rebuilds settings and principal while replacing the action and trigger in place' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Usage Census Publish' -and
                $Action.Argument -match 'publish-usage-census\.sh' -and
                $Trigger.IsDaily -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
        }

        It 'does not create a second usage census task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Usage Census Publish'
            }
        }
    }

    Context 'when the session miner task already exists' {

        BeforeEach {
            $script:existingSessionMinerTask = [pscustomobject]@{
                TaskName  = 'Session Miner'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Session Miner') {
                    return $script:existingSessionMinerTask
                }
                return $null
            }
        }

        It 'rebuilds settings and principal while replacing the action and trigger in place' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Session Miner' -and
                $Action.Argument -match 'run-session-miner\.sh' -and
                $Trigger.IsDaily -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
        }

        It 'does not create a second session miner task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Session Miner'
            }
        }
    }

    Context 'when the memory curation task already exists' {

        BeforeEach {
            $script:existingMemoryCurationTask = [pscustomobject]@{
                TaskName  = 'Memory Curation'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Memory Curation') {
                    return $script:existingMemoryCurationTask
                }
                return $null
            }
        }

        It 'rebuilds settings and principal while replacing the action and trigger in place' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Memory Curation' -and
                $Action.Argument -match 'run-memory-curation\.sh' -and
                $Trigger.IsWeekly -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
        }

        It 'does not create a second memory curation task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Memory Curation'
            }
        }
    }

    Context 'when the task health task already exists' {

        BeforeEach {
            $script:existingTaskHealthTask = [pscustomobject]@{
                TaskName  = 'Task Health Publish'
                Settings  = [pscustomobject]@{ ExistingSettings = $true }
                Principal = [pscustomobject]@{ ExistingPrincipal = $true }
            }

            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Task Health Publish') {
                    return $script:existingTaskHealthTask
                }
                return $null
            }
        }

        It 'rebuilds settings and principal while replacing the action and trigger in place' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Task Health Publish' -and
                $Action.Argument -match 'publish-task-health\.sh' -and
                $Trigger.IsDaily -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
        }

        It 'does not create a second task health task' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Task Health Publish'
            }
        }
    }

    Context 'when the waiting feed task already exists' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Claude Waiting Feed Publish') {
                    return [pscustomobject]@{ TaskName = 'Claude Waiting Feed Publish' }
                }
                return $null
            }
        }

        It 'updates the task in place and does not create a second one' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Waiting Feed Publish' -and
                $Action.Argument -match 'publish-waiting-feed\.sh' -and
                $Trigger.Repetition.Interval -eq 'PT1M' -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Waiting Feed Publish'
            }
        }
    }

    Context 'the loop status task is opt-in' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask { $null }
        }

        It 'does not register, update or touch the task without -EnableLoopStatusTask' {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                [pscustomobject]@{ TaskName = $TaskName }
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter { $TaskName -eq 'Loop Status Publish' }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 0 -Exactly -ParameterFilter { $TaskName -eq 'Loop Status Publish' }
            Should -Invoke -ModuleName WslAutomation Get-ScheduledTask -Times 0 -Exactly -ParameterFilter { $TaskName -eq 'Loop Status Publish' }
            @($script:capturedActions | Where-Object { $_.Argument -match 'publish-loop-status' }).Count | Should -Be 0
        }

        It 'leaves the registered task set unchanged without the switch' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 14 -Exactly
            $script:capturedActions.Count | Should -Be 14
        }

        It 'registers the task as a direct wsl.exe action repeating every 5 minutes indefinitely, S4U, IgnoreNew, with the switch' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableLoopStatusTask -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 15 -Exactly
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Loop Status Publish' -and
                $Action.Execute -like '*wsl.exe' -and
                @($Trigger).Count -eq 1 -and $Trigger.IsOnce -eq $true -and
                $Trigger.Repetition.Interval -eq 'PT5M' -and $null -eq $Trigger.Repetition.Duration -and
                $Principal.FakePrincipal -and $Principal.LogonType -eq 'S4U' -and
                $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME" -and
                $Settings.MultipleInstances -eq 'IgnoreNew' -and -not $Settings.StartWhenAvailable -and
                $Settings.ExecutionTimeLimit -eq (New-TimeSpan -Minutes 5) -and
                -not $Settings.DisallowStartIfOnBatteries -and -not $Settings.StopIfGoingOnBatteries
            }

            $loopAction = @($script:capturedActions | Where-Object { $_.Argument -match 'publish-loop-status\.sh' })
            $loopAction.Count | Should -Be 1
            $loopAction[0].Argument | Should -Match '--distribution Ubuntu'
            $loopAction[0].Argument.Contains('--cd "' + $script:scriptsDir + '"') | Should -BeTrue
            $loopAction[0].Argument | Should -Match '--exec /bin/bash \./publish-loop-status\.sh$'
            $loopAction[0].Argument | Should -Not -Match 'pwsh'
        }

        It 'gives the trigger a local start boundary, like every other trigger' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableLoopStatusTask -Confirm:$false

            $fiveMinuteTriggers = @($script:capturedTriggers | Where-Object { $_.Repetition.Interval -eq 'PT5M' -and $_.IsOnce })
            $fiveMinuteTriggers.Count | Should -BeGreaterThan 0
            foreach ($trigger in $fiveMinuteTriggers) {
                $trigger.StartBoundary | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'
            }
        }

        It 'honors -LoopStatusTaskName, -WslExePath and -DistroName' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -EnableLoopStatusTask -LoopStatusTaskName 'Custom Loop' `
                -WslExePath 'C:\fake\wsl.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Custom Loop' -and
                $Action.Execute -eq 'C:\fake\wsl.exe' -and
                $Action.Argument -match '--distribution Debian' -and
                $Action.Argument -match 'publish-loop-status\.sh'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Loop Status Publish'
            }
        }

        It 'sanitizes a trailing backslash in ScriptsDir so the --cd argument stays well-formed' {
            Set-WslAutomationScheduledTasks -ScriptsDir ($script:scriptsDir + '\') -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableLoopStatusTask -Confirm:$false

            $loopAction = $script:capturedActions | Where-Object { $_.Argument -match 'publish-loop-status\.sh' }
            $loopAction.Argument.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
            $loopAction.Argument | Should -Not -Match '\\"'
        }

        It 'updates the task in place, without a second registration, when it already exists' {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Loop Status Publish') {
                    return [pscustomobject]@{ TaskName = 'Loop Status Publish' }
                }
                return $null
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableLoopStatusTask -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Loop Status Publish' -and
                $Action.Argument -match 'publish-loop-status\.sh' -and
                $Trigger.Repetition.Interval -eq 'PT5M' -and $Settings.FakeSettings -and $Principal.FakePrincipal
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Loop Status Publish'
            }
        }

        It 'registers nothing and changes nothing under -WhatIf' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableLoopStatusTask -WhatIf

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 0 -Exactly
        }
    }

    Context 'when the Docker watchdog task already exists' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -eq 'Docker WSL Integration Watchdog') {
                    return [pscustomobject]@{ TaskName = 'Docker WSL Integration Watchdog' }
                }
                return $null
            }
        }

        It 'rebuilds action, both triggers, settings and the Interactive principal in place' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog' -and
                $Action.Argument -match 'ensure-docker-wsl-integration\.ps1' -and
                @($Trigger).Count -eq 2 -and $Settings.FakeSettings -and $Principal.LogonType -eq 'Interactive'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter {
                $TaskName -eq 'Docker WSL Integration Watchdog'
            }
        }
    }
    Context 'Codex tasks are disabled unless -EnableCodexTasks is passed' {

        BeforeEach {
            # Records the order of registrations and enable/disable calls, so a task is shown to
            # be registered (or updated) first and switched afterward.
            $script:callOrder = [System.Collections.Generic.List[string]]::new()
            Mock -ModuleName WslAutomation Register-WslScheduledTask { $script:callOrder.Add("register:$TaskName") }
            Mock -ModuleName WslAutomation Set-WslScheduledTask { $script:callOrder.Add("update:$TaskName") }
            Mock -ModuleName WslAutomation Set-WslScheduledTaskEnabled { $script:callOrder.Add("enabled=${Enabled}:$TaskName") }
            Mock -ModuleName WslAutomation Get-ScheduledTask { $null }
        }

        It 'registers both Codex tasks and then disables them by default' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Codex Remote Control Launcher' }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Codex Cloud Environment Sync' }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 2 -Exactly
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Remote Control Launcher' -and $Enabled -eq $false
            }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Cloud Environment Sync' -and $Enabled -eq $false
            }
            $script:callOrder.IndexOf('register:Codex Remote Control Launcher') | Should -BeLessThan $script:callOrder.IndexOf('enabled=False:Codex Remote Control Launcher')
            $script:callOrder.IndexOf('register:Codex Cloud Environment Sync') | Should -BeLessThan $script:callOrder.IndexOf('enabled=False:Codex Cloud Environment Sync')
        }

        It 'appends -NoCodexRemoteControl to the keeper action by default, and to no other action' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -Confirm:$false

            $keeperAction = $script:capturedActions | Where-Object { $_.Argument -match 'ensure-claude-session\.ps1' }
            $keeperAction.Argument | Should -Match ' -DistroName Debian -NoCodexRemoteControl$'
            @($script:capturedActions | Where-Object { $_.Argument -match 'NoCodexRemoteControl' }).Count | Should -Be 1
        }

        It 'enables both Codex tasks and leaves -NoCodexRemoteControl off the keeper with -EnableCodexTasks' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -DistroName 'Debian' -EnableCodexTasks -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 2 -Exactly
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Remote Control Launcher' -and $Enabled -eq $true
            }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Codex Cloud Environment Sync' -and $Enabled -eq $true
            }
            $keeperAction = $script:capturedActions | Where-Object { $_.Argument -match 'ensure-claude-session\.ps1' }
            $keeperAction.Argument | Should -Match ' -DistroName Debian$'
            $keeperAction.Argument | Should -Not -Match 'NoCodexRemoteControl'
        }

        It 'honors -CodexLauncherTaskName and -CodexCloudEnvironmentSyncTaskName when switching' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -CodexLauncherTaskName 'My Codex Tab' -CodexCloudEnvironmentSyncTaskName 'My Codex Sync' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'My Codex Tab' -and $Enabled -eq $false
            }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'My Codex Sync' -and $Enabled -eq $false
            }
        }

        It 'updates already-registered Codex tasks in place and then disables them by default' {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -in 'Codex Remote Control Launcher', 'Codex Cloud Environment Sync') {
                    return [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled' }
                }
                return $null
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 0 -Exactly -ParameterFilter { $TaskName -like 'Codex*' }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Codex Remote Control Launcher' }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Codex Cloud Environment Sync' }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 2 -Exactly -ParameterFilter { $Enabled -eq $false }
            $script:callOrder.IndexOf('update:Codex Cloud Environment Sync') | Should -BeLessThan $script:callOrder.IndexOf('enabled=False:Codex Cloud Environment Sync')
        }

        It 'enables already-registered, disabled Codex tasks when -EnableCodexTasks is passed' {
            Mock -ModuleName WslAutomation Get-ScheduledTask {
                if ($TaskName -in 'Codex Remote Control Launcher', 'Codex Cloud Environment Sync') {
                    return [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled' }
                }
                return $null
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableCodexTasks -Confirm:$false

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 2 -Exactly -ParameterFilter { $Enabled -eq $true }
            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 0 -Exactly -ParameterFilter { $Enabled -eq $false }
        }

        It 'neither disables nor enables anything under -WhatIf' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WhatIf | Out-Null
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableCodexTasks -WhatIf | Out-Null

            Should -Invoke -ModuleName WslAutomation Set-WslScheduledTaskEnabled -Times 0 -Exactly
        }

        It 'says in the summary whether the Codex tasks are enabled or disabled' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -InformationVariable disabledInfo | Out-Null
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -EnableCodexTasks -Confirm:$false -InformationVariable enabledInfo | Out-Null

            $disabledCodexLines = @($disabledInfo | ForEach-Object { "$_" } | Where-Object { $_ -match '^Codex (remote control launcher|Cloud) task' })
            $disabledCodexLines.Count | Should -Be 2
            $disabledCodexLines | ForEach-Object { $_ | Should -Match '\(.*disabled; pass -EnableCodexTasks to enable' }
            @($disabledInfo | ForEach-Object { "$_" } | Where-Object { $_ -match '^Keeper task' }) | Should -Match 'NoCodexRemoteControl'

            $enabledCodexLines = @($enabledInfo | ForEach-Object { "$_" } | Where-Object { $_ -match '^Codex (remote control launcher|Cloud) task' })
            $enabledCodexLines.Count | Should -Be 2
            $enabledCodexLines | ForEach-Object { $_ | Should -Match ', enabled\)' }
            @($enabledInfo | ForEach-Object { "$_" } | Where-Object { $_ -match '^Keeper task' }) | Should -Not -Match 'NoCodexRemoteControl'
        }
    }

    Context 'legacy script archiving' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask { $null }
        }

        It 'renames a legacy script to a .superseded-<yyyyMMdd> name when it exists' {
            $legacyPath = Join-Path $TestDrive 'old-backup.ps1'
            Set-Content -Path $legacyPath -Value '# legacy script' -Encoding utf8
            $todaySuffix = (Get-Date).ToString('yyyyMMdd')

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($legacyPath)

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 1 -Exactly -ParameterFilter {
                ($Path -eq $legacyPath -or $LiteralPath -eq $legacyPath) -and
                ($NewName -match [regex]::Escape("superseded-$todaySuffix"))
            }
        }

        It 'does not attempt to rename a legacy path that does not exist' {
            $missingPath = Join-Path $TestDrive 'does-not-exist.ps1'

            {
                Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                    -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($missingPath)
            } | Should -Not -Throw

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 0 -Exactly
        }

        It 'skips and warns instead of renaming when the archived target name already exists' {
            $legacyPath = Join-Path $TestDrive 'already-archived.ps1'
            Set-Content -Path $legacyPath -Value '# legacy script' -Encoding utf8
            $todaySuffix = (Get-Date).ToString('yyyyMMdd')
            $existingTargetPath = "$legacyPath.superseded-$todaySuffix"
            Set-Content -Path $existingTargetPath -Value '# already archived earlier today' -Encoding utf8

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($legacyPath) -WarningVariable warnings

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 0 -Exactly -ParameterFilter {
                ($Path -eq $legacyPath -or $LiteralPath -eq $legacyPath)
            }
            $warnings | Should -Not -BeNullOrEmpty
        }

        It 'expands a single comma-joined element of two rooted paths and renames both (pwsh -File comma-flattening workaround)' {
            # Simulates the proven -File argument-binding footgun: two array elements arriving
            # from another shell (e.g. Windows PowerShell 5.1 calling `pwsh -File ...`) flattened
            # into one literal comma-joined string, rather than -LegacyScriptsToArchive actually
            # receiving a two-element array.
            $legacyPathOne = Join-Path $TestDrive 'legacy-one.ps1'
            $legacyPathTwo = Join-Path $TestDrive 'legacy-two.ps1'
            Set-Content -Path $legacyPathOne -Value '# legacy script one' -Encoding utf8
            Set-Content -Path $legacyPathTwo -Value '# legacy script two' -Encoding utf8
            $todaySuffix = (Get-Date).ToString('yyyyMMdd')
            $flattenedElement = "$legacyPathOne,$legacyPathTwo"

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($flattenedElement)

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 1 -Exactly -ParameterFilter {
                ($Path -eq $legacyPathOne -or $LiteralPath -eq $legacyPathOne) -and
                ($NewName -match [regex]::Escape("superseded-$todaySuffix"))
            }
            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 1 -Exactly -ParameterFilter {
                ($Path -eq $legacyPathTwo -or $LiteralPath -eq $legacyPathTwo) -and
                ($NewName -match [regex]::Escape("superseded-$todaySuffix"))
            }
        }

        It 'warns when a legacy path does not exist and no .superseded-* sibling is present' {
            $missingPath = Join-Path $TestDrive 'no-sibling-yet.ps1'

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($missingPath) -WarningVariable warnings

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 0 -Exactly
            $warnings | Where-Object { $_ -match 'Legacy script not found' } | Should -Not -BeNullOrEmpty
        }

        It 'stays silent when a legacy path does not exist but a .superseded-* sibling from a previous run is present' {
            # An idempotent re-run: a prior invocation already renamed this legacy script out of
            # the way, so it no longer exists at its original path. That's expected, not an error.
            $missingPath = Join-Path $TestDrive 'archived-on-prior-run.ps1'
            $todaySuffix = (Get-Date).ToString('yyyyMMdd')
            $priorSupersededPath = "$missingPath.superseded-$todaySuffix"
            Set-Content -Path $priorSupersededPath -Value '# archived on a prior run' -Encoding utf8

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -LegacyScriptsToArchive @($missingPath) -WarningVariable warnings

            Should -Invoke -ModuleName WslAutomation Rename-Item -Times 0 -Exactly
            $warnings | Where-Object { $_ -match 'Legacy script not found' } | Should -BeNullOrEmpty
        }
    }

    Context 'Task Scheduler history' {

        BeforeEach {
            Mock -ModuleName WslAutomation Get-ScheduledTask { $null }
        }

        It 'enables the log and reports Enabled when it is currently disabled' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -InformationVariable infoMessages | Out-Null

            $script:taskHistorySaveChangesCallCount | Should -Be 1
            ($infoMessages | Out-String) | Should -Match ([regex]::Escape('Task Scheduler history (Microsoft-Windows-TaskScheduler/Operational): Enabled'))
        }

        It 'does not call SaveChanges when the log is already enabled, and reports AlreadyEnabled' {
            Mock -ModuleName WslAutomation Get-TaskSchedulerHistoryLog {
                [pscustomobject]@{ IsEnabled = $true } | Add-Member -MemberType ScriptMethod -Name SaveChanges -Value {
                    $script:taskHistorySaveChangesCallCount++
                } -PassThru
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -InformationVariable infoMessages | Out-Null

            $script:taskHistorySaveChangesCallCount | Should -Be 0
            ($infoMessages | Out-String) | Should -Match ([regex]::Escape('Task Scheduler history (Microsoft-Windows-TaskScheduler/Operational): AlreadyEnabled'))
        }

        It 'does not call SaveChanges under -WhatIf' {
            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -WhatIf | Out-Null

            $script:taskHistorySaveChangesCallCount | Should -Be 0
        }

        It 'never invokes the task-history helper when -SkipTaskHistory is passed' {
            Mock -ModuleName WslAutomation Enable-TaskSchedulerHistory { 'Enabled' }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -SkipTaskHistory

            Should -Invoke -ModuleName WslAutomation Enable-TaskSchedulerHistory -Times 0 -Exactly
        }

        It 'warns but still registers the other tasks when SaveChanges throws' {
            Mock -ModuleName WslAutomation Get-TaskSchedulerHistoryLog {
                [pscustomobject]@{ IsEnabled = $false } | Add-Member -MemberType ScriptMethod -Name SaveChanges -Value {
                    throw 'access denied'
                } -PassThru
            }

            Set-WslAutomationScheduledTasks -ScriptsDir $script:scriptsDir -BackupDir $script:backupDir -ResticRepoDir $script:resticRepoDir `
                -PwshPath 'C:\fake\pwsh.exe' -Confirm:$false -WarningVariable warnings -WarningAction SilentlyContinue

            $warnings | Where-Object { $_ -match 'Failed to enable Task Scheduler history' } | Should -Not -BeNullOrEmpty
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WSL Ubuntu Daily Backup'
            }
            Should -Invoke -ModuleName WslAutomation Register-WslScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'Claude Code Session Keeper'
            }
        }
    }
}

Describe 'Scheduled task checkout bootstrap coverage (PowerShell AST)' {
    BeforeAll {
        $script:repoRoot = Split-Path $PSScriptRoot -Parent
        $parseErrors = $null
        $script:taskAst = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $script:repoRoot 'src/WslAutomation/Public/Set-WslAutomationScheduledTasks.ps1'),
            [ref]$null, [ref]$parseErrors)
        $parseErrors.Count | Should -Be 0
        $script:assignments = @{}
        foreach ($assignment in $script:taskAst.FindAll({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] }, $true)) {
            if ($assignment.Left -is [Management.Automation.Language.VariableExpressionAst]) {
                $script:assignments[$assignment.Left.VariablePath.UserPath] = $assignment.Right
            }
        }
        function Get-TaskActionScript {
            param($Node, [string[]]$Seen = @())
            foreach ($constant in $Node.FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
                if ($constant.Value.EndsWith('.ps1')) { $constant.Value }
            }
            foreach ($expanded in $Node.FindAll({ param($n) $n -is [Management.Automation.Language.ExpandableStringExpressionAst] }, $true)) {
                if ($expanded.Value.EndsWith('--exec /bin/bash ./publish-usage-census.sh')) { 'publish-usage-census.sh' }
                if ($expanded.Value.EndsWith('--exec /bin/bash ./run-session-miner.sh')) { 'run-session-miner.sh' }
                if ($expanded.Value.EndsWith('--exec /bin/bash ./run-memory-curation.sh')) { 'run-memory-curation.sh' }
                if ($expanded.Value.EndsWith('--exec /bin/bash ./publish-waiting-feed.sh')) { 'publish-waiting-feed.sh' }
                if ($expanded.Value.EndsWith('--exec /bin/bash ./publish-task-health.sh')) { 'publish-task-health.sh' }
                if ($expanded.Value.EndsWith('--exec /bin/bash ./publish-loop-status.sh')) { 'publish-loop-status.sh' }
            }
            foreach ($variable in $Node.FindAll({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] }, $true)) {
                $name = $variable.VariablePath.UserPath
                if ($script:assignments.ContainsKey($name) -and $name -notin $Seen) {
                    Get-TaskActionScript -Node $script:assignments[$name] -Seen ($Seen + $name)
                }
            }
        }
        $script:actionScripts = @()
        $actions = @($script:taskAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'New-ScheduledTaskAction'
        }, $true))
        foreach ($action in $actions) {
            $argumentIndex = 0
            for ($i = 0; $i -lt $action.CommandElements.Count; $i++) {
                $element = $action.CommandElements[$i]
                if ($element -is [Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -eq 'Argument') { $argumentIndex = $i + 1 }
            }
            $script:actionScripts += @(Get-TaskActionScript -Node $action.CommandElements[$argumentIndex])
        }
        $script:actionCount = $actions.Count
    }

    It 'covers all thirteen script actions among fifteen registered task actions' {
        $script:actionCount | Should -Be 15
        $script:actionScripts.Count | Should -Be 13
        @($script:actionScripts | Sort-Object) | Should -Be @(
            'ensure-claude-session.ps1', 'ensure-docker-wsl-integration.ps1', 'log-wsl-memory.ps1', 'publish-loop-status.sh', 'publish-task-health.sh', 'publish-usage-census.sh', 'publish-waiting-feed.sh', 'run-memory-curation.sh', 'run-session-miner.sh',
            'sync-ccstatusline-config.ps1', 'sync-claude-settings.ps1', 'sync-codex-cloud-environments.ps1', 'wsl-restic-backup.ps1'
        )
    }

    It 'bootstraps every script action, so a new task cannot skip the checkout update' {
        # Discovered from the installer rather than listed, so a task added later fails here
        # until its entry goes through one of the two shared bootstraps.
        foreach ($entry in $script:actionScripts) {
            $path = Join-Path $script:repoRoot 'scripts' $entry
            if ($entry.EndsWith('.ps1')) {
                $source = Get-Content $path -Raw
                $source | Should -Match '(?m)^\. \(Join-Path \$PSScriptRoot ''update-task-checkout\.ps1''\)\r?$' -Because $entry
                $source | Should -Match '(?m)^\$taskBootstrap = Initialize-WslAutomationTask ' -Because $entry
                continue
            }
            $entry | Should -BeLike '*.sh'
            # Before the call: only comments, set -euo pipefail, and the two lines that find
            # and source the shared Bash bootstrap.
            $allowed = @(
                'set -euo pipefail',
                'scripts_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)',
                '. "$scripts_dir/update-task-checkout.sh"'
            )
            $call = "wsl_automation_task_bootstrap `"`$scripts_dir/$entry`" "
            $lines = @(Get-Content $path)
            $callIndex = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].StartsWith($call)) { $i } })
            $callIndex.Count | Should -Be 1 -Because "$entry calls the bootstrap once, for itself"
            $lines[$callIndex[0]] | Should -Match ' \d+ \d+ "\$@"$' -Because "$entry passes its interval, deadline and arguments"
            $before = @($lines[0..($callIndex[0] - 1)] | Where-Object { $_.Trim() -ne '' -and -not $_.StartsWith('#') })
            $before | Should -Be $allowed -Because "$entry updates before any other work"
        }
    }

    It 'bootstraps <Entry> before importing and invoking task code' -ForEach @(
        @{ Entry = 'ensure-claude-session.ps1'; Work = 'Invoke-ClaudeSessionKeeper' },
        @{ Entry = 'ensure-docker-wsl-integration.ps1'; Work = 'Invoke-DockerWslIntegrationWatchdog' },
        @{ Entry = 'log-wsl-memory.ps1'; Work = 'Write-WslMemorySample' },
        @{ Entry = 'sync-ccstatusline-config.ps1'; Work = 'Update-CcstatuslineConfig' },
        @{ Entry = 'sync-claude-settings.ps1'; Work = 'Invoke-ClaudeSettingsSync' },
        @{ Entry = 'sync-codex-cloud-environments.ps1'; Work = 'Invoke-CodexCloudEnvironmentSync' },
        @{ Entry = 'wsl-restic-backup.ps1'; Work = 'Invoke-WslResticBackup' }
    ) {
        $script:actionScripts | Should -Contain $Entry
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:repoRoot 'scripts' $Entry), [ref]$null, [ref]$errors)
        $errors.Count | Should -Be 0
        $commands = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
        $bootstrap = @($commands | Where-Object { $_.GetCommandName() -eq 'Initialize-WslAutomationTask' })
        $import = @($commands | Where-Object { $_.GetCommandName() -eq 'Import-Module' })
        $workCommand = @($commands | Where-Object { $_.GetCommandName() -eq $Work })
        $bootstrap.Count | Should -Be 1
        $import.Count | Should -Be 1
        $workCommand.Count | Should -Be 1
        $bootstrap[0].Extent.StartOffset | Should -BeLessThan $import[0].Extent.StartOffset
        $bootstrap[0].Extent.StartOffset | Should -BeLessThan $workCommand[0].Extent.StartOffset
        $sourced = @($commands | Where-Object { $_.InvocationOperator -eq 'Dot' })
        $sourced.Count | Should -Be 1
        @($sourced[0].FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -eq 'update-task-checkout.ps1' }, $true)).Count | Should -Be 1
        $sourced[0].Extent.StartOffset | Should -BeLessThan $bootstrap[0].Extent.StartOffset
        $exitBlocks = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.IfStatementAst] }, $true) | Where-Object {
            @($_.Clauses[0].Item1.FindAll({ param($n) $n -is [Management.Automation.Language.MemberExpressionAst] -and $n.Member.Value -eq 'Relaunched' }, $true)).Count -gt 0
        })
        $exitBlocks.Count | Should -Be 1
        @($exitBlocks[0].FindAll({ param($n) $n -is [Management.Automation.Language.ExitStatementAst] }, $true)).Count | Should -Be 1
        $exitBlocks[0].Extent.EndOffset | Should -BeLessThan $import[0].Extent.StartOffset
    }
}

Describe 'register-tasks.ps1 forwards -EnableLoopStatusTask (PowerShell AST)' {
    BeforeAll {
        $script:wrapperPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/register-tasks.ps1'
        $parseErrors = $null
        $script:wrapperAst = [Management.Automation.Language.Parser]::ParseFile($script:wrapperPath, [ref]$null, [ref]$parseErrors)
        $parseErrors.Count | Should -Be 0
        $script:wrapperParameters = @($script:wrapperAst.ParamBlock.Parameters)
    }

    It 'declares a switch parameter that is off by default' {
        $parameter = $script:wrapperParameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'EnableLoopStatusTask' }
        $parameter | Should -Not -BeNullOrEmpty
        $parameter.StaticType.Name | Should -Be 'SwitchParameter'
        $parameter.DefaultValue | Should -BeNullOrEmpty
    }

    It 'passes it, and only it, as a switch to Set-WslAutomationScheduledTasks' {
        $call = @($script:wrapperAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Set-WslAutomationScheduledTasks'
        }, $true))
        $call.Count | Should -Be 1
        $forwarded = @($call[0].CommandElements | Where-Object {
            $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'EnableLoopStatusTask'
        })
        $forwarded.Count | Should -Be 1
        $forwarded[0].Argument.VariablePath.UserPath | Should -Be 'EnableLoopStatusTask'
    }

    It 'documents the switch in the help and leaves the synopsis alone' {
        $help = Get-Content -LiteralPath $script:wrapperPath -Raw
        $help | Should -Match '(?m)^\.PARAMETER EnableLoopStatusTask\r?$'
        $help | Should -Not -Match '(?s)\.SYNOPSIS[^.]*Loop Status'
    }

    It 'names every wrapper switch the function knows, so none drifts' {
        $function = Get-Command -Module WslAutomation -Name Set-WslAutomationScheduledTasks
        $function.Parameters.ContainsKey('EnableLoopStatusTask') | Should -BeTrue
        $function.Parameters['EnableLoopStatusTask'].SwitchParameter | Should -BeTrue
    }
}
