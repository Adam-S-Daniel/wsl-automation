#requires -Version 7.6

# register-loop-status-task.ps1 registers the optional 'Loop Status Publish' task for the current
# user. The AST tests pin its shape (no elevation, no S4U, the headless wsl.exe action); the
# stubbed tests run it with the Task Scheduler cmdlets that change anything mocked, so nothing here
# can reach the real Task Scheduler. The New-ScheduledTask* builders are pure in-memory objects and
# run for real, which keeps the typed -Action/-Trigger/-Settings/-Principal parameters of the
# mocked Register-/Set-ScheduledTask bindable.

BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:scriptPath = Join-Path $script:repoRoot 'scripts/register-loop-status-task.ps1'
}

Describe 'register-loop-status-task.ps1 shape (PowerShell AST)' {
    BeforeAll {
        $parseErrors = $null
        $script:ast = [Management.Automation.Language.Parser]::ParseFile($script:scriptPath, [ref]$null, [ref]$parseErrors)
        $script:parseErrorCount = @($parseErrors).Count

        $script:commands = @($script:ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))

        # The text of a named parameter's value on a command: '-Name value' or '-Name:value'.
        function script:Get-ParameterText($Command, [string]$Name) {
            $elements = @($Command.CommandElements)
            for ($i = 0; $i -lt $elements.Count; $i++) {
                $element = $elements[$i]
                if ($element -is [Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -eq $Name) {
                    if ($null -ne $element.Argument) { return $element.Argument.Extent.Text }
                    if ($i + 1 -lt $elements.Count) { return $elements[$i + 1].Extent.Text }
                    return ''
                }
            }
            $null
        }
    }

    It 'parses without errors' {
        $script:parseErrorCount | Should -Be 0
    }

    It 'does not require elevation' {
        $script:ast.ScriptRequirements.IsElevationRequired | Should -BeFalse
    }

    It 'supports -WhatIf and takes -Unregister as a switch' {
        $cmdletBinding = $script:ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' }
        $cmdletBinding | Should -Not -BeNullOrEmpty
        @($cmdletBinding.NamedArguments | Where-Object ArgumentName -eq 'SupportsShouldProcess').Count | Should -Be 1

        $unregister = $script:ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Unregister' }
        $unregister | Should -Not -BeNullOrEmpty
        $unregister.StaticType.Name | Should -Be 'SwitchParameter'
    }

    It 'runs the task as the current user, interactive and limited: no S4U, no password, no highest run level, no SYSTEM' {
        $principal = @($script:commands | Where-Object { $_.GetCommandName() -eq 'New-ScheduledTaskPrincipal' })
        $principal.Count | Should -Be 1
        Get-ParameterText $principal[0] 'LogonType' | Should -Be 'Interactive'
        Get-ParameterText $principal[0] 'RunLevel' | Should -Be 'Limited'
        (Get-ParameterText $principal[0] 'UserId') | Should -Match 'USERDOMAIN.+USERNAME'

        $principal[0].Extent.Text | Should -Not -Match 'S4U|Highest|Password|SYSTEM'
        @($script:ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandParameterAst] }, $true) |
            Where-Object { $_.ParameterName -match 'Password|Credential' }).Count | Should -Be 0
    }

    It 'starts wsl.exe through conhost --headless and runs publish-loop-status.sh from the scripts directory' {
        $action = @($script:commands | Where-Object { $_.GetCommandName() -eq 'New-ScheduledTaskAction' })
        $action.Count | Should -Be 1
        Get-ParameterText $action[0] 'Execute' | Should -Be '$ConhostPath'

        $strings = @($script:ast.FindAll({ param($node)
            $node -is [Management.Automation.Language.ExpandableStringExpressionAst] -and $node.Value -match 'publish-loop-status\.sh'
        }, $true))
        $strings.Count | Should -Be 1
        $strings[0].Value | Should -Match '^--headless "\$WslExePath" --distribution \$DistroName --cd "\$ScriptsDir" --exec /bin/bash \./publish-loop-status\.sh$'
    }

    It 'repeats every 5 minutes and ignores a second instance, with a 5 minute limit and no catch-up' {
        $trigger = @($script:commands | Where-Object { $_.GetCommandName() -eq 'New-ScheduledTaskTrigger' })
        $trigger.Count | Should -Be 1
        $trigger[0].CommandElements.Extent.Text -contains '-Once' | Should -BeTrue
        Get-ParameterText $trigger[0] 'RepetitionInterval' | Should -Be '(New-TimeSpan -Minutes 5)'
        Get-ParameterText $trigger[0] 'RepetitionDuration' | Should -BeNullOrEmpty

        $settings = @($script:commands | Where-Object { $_.GetCommandName() -eq 'New-ScheduledTaskSettingsSet' })
        $settings.Count | Should -Be 1
        Get-ParameterText $settings[0] 'MultipleInstances' | Should -Be 'IgnoreNew'
        Get-ParameterText $settings[0] 'ExecutionTimeLimit' | Should -Be '(New-TimeSpan -Minutes 5)'
        $settings[0].CommandElements.Extent.Text -contains '-StartWhenAvailable' | Should -BeFalse
    }

    It 'changes tasks only through Register-, Set- and Unregister-ScheduledTask' {
        $changing = @($script:commands | ForEach-Object { $_.GetCommandName() } |
            Where-Object { $_ -match '^(Register|Set|Unregister|Enable|Disable|Start|Stop)-(ScheduledTask|Service)$|^schtasks' } | Sort-Object -Unique)
        $changing | Should -Be @('Register-ScheduledTask', 'Set-ScheduledTask', 'Unregister-ScheduledTask')
    }

    It 'has the script it runs next to it' {
        Test-Path -LiteralPath (Join-Path (Split-Path $script:scriptPath -Parent) 'publish-loop-status.sh') | Should -BeTrue
    }

    It 'leaves register-tasks.ps1 and the module without the loop status task' {
        foreach ($relative in 'scripts/register-tasks.ps1', 'src/WslAutomation/Public/Set-WslAutomationScheduledTasks.ps1') {
            $text = Get-Content -LiteralPath (Join-Path $script:repoRoot $relative) -Raw
            $text | Should -Not -Match 'LoopStatus|publish-loop-status|Loop Status' -Because "$relative must not know the loop status task"
        }
    }
}

Describe 'register-loop-status-task.ps1 behavior (Task Scheduler stubbed)' -Skip:(-not $IsWindows) {
    BeforeEach {
        $script:scriptsDir = Join-Path $TestDrive 'scripts'
        $script:existingTask = $null
        $script:registered = @()
        $script:updated = @()
        $script:unregistered = @()

        Mock Get-ScheduledTask { $script:existingTask }
        Mock Register-ScheduledTask {
            $script:registered += [pscustomobject]@{
                TaskName = $TaskName; Action = $Action; Trigger = $Trigger; Settings = $Settings; Principal = $Principal
            }
        }
        Mock Set-ScheduledTask {
            $script:updated += [pscustomobject]@{
                TaskName = $TaskName; Action = $Action; Trigger = $Trigger; Settings = $Settings; Principal = $Principal
            }
        }
        Mock Unregister-ScheduledTask { $script:unregistered += $TaskName }
    }

    It 'registers the task for the current user with the headless wsl.exe action' {
        & $script:scriptPath -ScriptsDir $script:scriptsDir -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        $script:registered.Count | Should -Be 1
        $script:updated.Count | Should -Be 0
        $task = $script:registered[0]
        $task.TaskName | Should -Be 'Loop Status Publish'
        @($task.Action).Count | Should -Be 1
        $task.Action.Execute | Should -Be 'C:\fake\conhost.exe'
        $task.Action.Arguments | Should -Be ('--headless "C:\fake\wsl.exe" --distribution Ubuntu --cd "' + $script:scriptsDir + '" --exec /bin/bash ./publish-loop-status.sh')

        @($task.Trigger).Count | Should -Be 1
        $task.Trigger.Repetition.Interval | Should -Be 'PT5M'
        [string]::IsNullOrEmpty($task.Trigger.Repetition.Duration) | Should -BeTrue
        $task.Trigger.StartBoundary | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'

        "$($task.Settings.MultipleInstances)" | Should -Be 'IgnoreNew'
        "$($task.Settings.ExecutionTimeLimit)" | Should -Be 'PT5M'
        $task.Settings.StartWhenAvailable | Should -BeFalse
        $task.Settings.DisallowStartIfOnBatteries | Should -BeFalse
        $task.Settings.StopIfGoingOnBatteries | Should -BeFalse

        "$($task.Principal.LogonType)" | Should -Be 'Interactive'
        "$($task.Principal.RunLevel)" | Should -Be 'Limited'
        $task.Principal.UserId | Should -Be "$env:USERDOMAIN\$env:USERNAME"
    }

    It 'honors -TaskName and -DistroName and trims a trailing backslash from -ScriptsDir' {
        & $script:scriptPath -ScriptsDir ($script:scriptsDir + '\') -DistroName 'Debian' -TaskName 'Custom Loop' `
            -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        $script:registered.Count | Should -Be 1
        $script:registered[0].TaskName | Should -Be 'Custom Loop'
        $script:registered[0].Action.Arguments | Should -BeLike '*--distribution Debian --cd "*" --exec /bin/bash ./publish-loop-status.sh'
        $script:registered[0].Action.Arguments.Contains('--cd "' + $script:scriptsDir + '" --exec') | Should -BeTrue
    }

    It 'updates the task in place, without a second registration, when it already exists' {
        $script:existingTask = [pscustomobject]@{ TaskName = 'Loop Status Publish' }

        & $script:scriptPath -ScriptsDir $script:scriptsDir -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        $script:updated.Count | Should -Be 1
        $script:registered.Count | Should -Be 0
        $script:updated[0].TaskName | Should -Be 'Loop Status Publish'
        $script:updated[0].Action.Arguments | Should -Match 'publish-loop-status\.sh$'
        $script:updated[0].Trigger.Repetition.Interval | Should -Be 'PT5M'
    }

    It 'registers and updates nothing under -WhatIf' {
        & $script:scriptPath -ScriptsDir $script:scriptsDir -WhatIf 6>$null
        $script:existingTask = [pscustomobject]@{ TaskName = 'Loop Status Publish' }
        & $script:scriptPath -ScriptsDir $script:scriptsDir -WhatIf 6>$null

        $script:registered.Count | Should -Be 0
        $script:updated.Count | Should -Be 0
    }

    It 'removes an existing task with -Unregister and does nothing when it is not registered' {
        & $script:scriptPath -Unregister 6>$null
        $script:unregistered.Count | Should -Be 0

        $script:existingTask = [pscustomobject]@{ TaskName = 'Loop Status Publish' }
        & $script:scriptPath -Unregister 6>$null

        $script:unregistered | Should -Be @('Loop Status Publish')
        $script:registered.Count | Should -Be 0
        $script:updated.Count | Should -Be 0
    }

    It 'removes nothing under -Unregister -WhatIf' {
        $script:existingTask = [pscustomobject]@{ TaskName = 'Loop Status Publish' }

        & $script:scriptPath -Unregister -WhatIf 6>$null

        $script:unregistered.Count | Should -Be 0
    }
}
