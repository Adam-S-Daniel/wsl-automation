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
    # No state is shared between the mocks and the tests: the mocks do nothing and the tests ask
    # Pester what they were called with (-ParameterFilter sees the real, typed arguments).
    BeforeEach {
        Mock Get-ScheduledTask { $null }
        Mock Register-ScheduledTask { }
        Mock Set-ScheduledTask { }
        Mock Unregister-ScheduledTask { }
    }

    It 'registers the task for the current user with the headless wsl.exe action' {
        & $script:scriptPath -ScriptsDir 'C:\fake\scripts' -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        Should -Invoke Set-ScheduledTask -Times 0 -Exactly
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Loop Status Publish' }
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            @($Action).Count -eq 1 -and
            $Action.Execute -eq 'C:\fake\conhost.exe' -and
            $Action.Arguments -ceq '--headless "C:\fake\wsl.exe" --distribution Ubuntu --cd "C:\fake\scripts" --exec /bin/bash ./publish-loop-status.sh'
        }
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            @($Trigger).Count -eq 1 -and
            $Trigger.Repetition.Interval -eq 'PT5M' -and
            [string]::IsNullOrEmpty($Trigger.Repetition.Duration)
        }
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            $Trigger.StartBoundary -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$'
        }
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            "$($Settings.MultipleInstances)" -eq 'IgnoreNew' -and
            "$($Settings.ExecutionTimeLimit)" -eq 'PT5M' -and
            -not $Settings.StartWhenAvailable -and
            -not $Settings.DisallowStartIfOnBatteries -and
            -not $Settings.StopIfGoingOnBatteries
        }
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            "$($Principal.LogonType)" -eq 'Interactive' -and
            "$($Principal.RunLevel)" -eq 'Limited' -and
            $Principal.UserId -eq "$env:USERDOMAIN\$env:USERNAME"
        }
    }

    It 'honors -TaskName and -DistroName and trims a trailing backslash from -ScriptsDir' {
        & $script:scriptPath -ScriptsDir 'C:\fake\scripts\' -DistroName 'Debian' -TaskName 'Custom Loop' `
            -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            $TaskName -eq 'Custom Loop' -and
            $Action.Arguments -ceq '--headless "C:\fake\wsl.exe" --distribution Debian --cd "C:\fake\scripts" --exec /bin/bash ./publish-loop-status.sh'
        }
    }

    It 'updates the task in place, without a second registration, when it already exists' {
        Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = 'Loop Status Publish' } }

        & $script:scriptPath -ScriptsDir 'C:\fake\scripts' -WslExePath 'C:\fake\wsl.exe' -ConhostPath 'C:\fake\conhost.exe' 6>$null

        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
        Should -Invoke Set-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            $TaskName -eq 'Loop Status Publish' -and
            $Action.Arguments -like '*--exec /bin/bash ./publish-loop-status.sh' -and
            $Trigger.Repetition.Interval -eq 'PT5M' -and
            "$($Principal.LogonType)" -eq 'Interactive'
        }
    }

    It 'registers and updates nothing under -WhatIf' {
        & $script:scriptPath -ScriptsDir 'C:\fake\scripts' -WhatIf 6>$null
        Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = 'Loop Status Publish' } }
        & $script:scriptPath -ScriptsDir 'C:\fake\scripts' -WhatIf 6>$null

        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
        Should -Invoke Set-ScheduledTask -Times 0 -Exactly
    }

    It 'does nothing with -Unregister when the task is not registered' {
        & $script:scriptPath -Unregister 6>$null

        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
        Should -Invoke Set-ScheduledTask -Times 0 -Exactly
    }

    It 'removes an existing task with -Unregister' {
        Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = 'Loop Status Publish' } }

        & $script:scriptPath -Unregister 6>$null

        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Loop Status Publish' }
        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
        Should -Invoke Set-ScheduledTask -Times 0 -Exactly
    }

    It 'removes nothing under -Unregister -WhatIf' {
        Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = 'Loop Status Publish' } }

        & $script:scriptPath -Unregister -WhatIf 6>$null

        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
    }
}
