#requires -Version 7.6

# Parses .github/workflows/*.yml and .github/workflows/actions.lock with
# powershell-yaml and asserts the shape that keeps the CI jobs usable as
# required status checks and every third-party action locked.

BeforeDiscovery {
    $script:YamlAvailable = [bool](Get-Module -ListAvailable -Name powershell-yaml)
    if (-not $script:YamlAvailable -and $env:CI) {
        throw 'powershell-yaml is not installed; CI must install it before Pester runs.'
    }
}

BeforeAll {
    if (Get-Module -ListAvailable -Name powershell-yaml) {
        Import-Module powershell-yaml -ErrorAction Stop
    }

    $script:WorkflowDir = Join-Path $PSScriptRoot '..' '.github' 'workflows'
    $script:CiPath = Join-Path $script:WorkflowDir 'ci.yml'
    $script:LockPath = Join-Path $script:WorkflowDir 'actions.lock'

    function script:Read-Yaml([string]$Path) {
        ConvertFrom-Yaml -Yaml (Get-Content -LiteralPath $Path -Raw)
    }

    # 'on' is a plain key to powershell-yaml (YAML 1.2), but guard against a
    # YAML 1.1 reading that turns it into a boolean.
    function script:Get-OnBlock($Workflow) {
        foreach ($key in $Workflow.Keys) {
            if ("$key" -eq 'on' -or "$key" -eq 'True') { return $Workflow[$key] }
        }
        $null
    }

    function script:Test-ThirdPartyAction([string]$Uses) {
        -not ($Uses.StartsWith('./') -or $Uses.StartsWith('$/') -or
            $Uses.StartsWith('docker://') -or $Uses.StartsWith('Adam-S-Daniel/cms-platform/'))
    }

    $script:Ci = Read-Yaml $script:CiPath
    $script:Lock = Read-Yaml $script:LockPath
}

Describe 'CI workflow shape (required-check readiness)' -Skip:(-not $script:YamlAvailable) {

    It 'has no paths or paths-ignore filter on pull_request or push' {
        $on = Get-OnBlock $script:Ci
        $on | Should -Not -BeNullOrEmpty
        foreach ($eventName in 'pull_request', 'push') {
            $on.Contains($eventName) | Should -BeTrue -Because "ci.yml must trigger on $eventName"
            $trigger = $on[$eventName]
            if ($trigger -is [System.Collections.IDictionary]) {
                $trigger.Contains('paths') | Should -BeFalse -Because "$eventName must not filter on paths"
                $trigger.Contains('paths-ignore') | Should -BeFalse -Because "$eventName must not filter on paths-ignore"
            }
        }
    }

    It 'has no concurrency at workflow or job level' {
        $script:Ci.Contains('concurrency') | Should -BeFalse
        foreach ($id in $script:Ci.jobs.Keys) {
            $script:Ci.jobs[$id].Contains('concurrency') | Should -BeFalse -Because "job $id must not set concurrency"
        }
    }

    It 'has exactly the jobs shell, test and test-linux, with no name or matrix, and a 15-minute timeout on every step' {
        @($script:Ci.jobs.Keys | Sort-Object) | Should -Be @('shell', 'test', 'test-linux')
        foreach ($id in $script:Ci.jobs.Keys) {
            $job = $script:Ci.jobs[$id]
            $job.Contains('name') | Should -BeFalse -Because "job $id is a required check by id"
            # A hung step would otherwise hold a runner for the 360-minute default; the longest
            # job in the 2026-12 baseline took 148 s (#158, D3). The limit sits on each step, not
            # the job: a job its own limit stops reports cancelled, and a cancelled required
            # check blocks the merge until someone re-runs it (agent-checks required-check rule).
            $job.Contains('timeout-minutes') | Should -BeFalse -Because "job $id is a required check and keeps no job-level limit"
            foreach ($step in @($job.steps)) {
                $step['timeout-minutes'] | Should -Be 15 -Because "every step of job $id must time out after 15 minutes"
            }
            if ($job.Contains('strategy')) {
                $job.strategy.Contains('matrix') | Should -BeFalse -Because "job $id must not use a matrix"
            }
        }
    }

    It 'gates every step after the salient step in job <_>' -ForEach @('shell', 'test', 'test-linux') {
        $steps = @($script:Ci.jobs[$_].steps)
        $salient = @(for ($i = 0; $i -lt $steps.Count; $i++) { if ($steps[$i].id -eq 'salient') { $i } })
        $salient.Count | Should -Be 1 -Because "job $_ needs exactly one step with id: salient"

        $last = $steps.Count - 1
        $last | Should -BeGreaterThan $salient[0]
        $steps[$last].if | Should -BeExactly "steps.salient.outputs.run != 'true'" -Because 'the final step reports that nothing salient changed'

        for ($i = $salient[0] + 1; $i -lt $last; $i++) {
            $step = $steps[$i]
            # The lockfile check decides for itself whether to verify.
            if ($_ -eq 'shell' -and $step.name -eq 'Verify action lockfile') { continue }
            $expected = "steps.salient.outputs.run == 'true'"
            # The Windows Pester step also runs after a failed PSScriptAnalyzer
            # step, so a lint finding does not hide the test results. It is
            # the only step allowed a status function, and it stays gated.
            if (($_ -eq 'test' -and $step.name -eq 'Pester') -or ($_ -eq 'test-linux' -and "$($step.run)" -match 'ci-pester\.ps1')) {
                $expected = '${{ !cancelled() && steps.salient.outputs.run == ''true'' }}'
            }
            $step.if | Should -BeExactly $expected -Because "step $i of job $_ must be gated on the salient step"
        }
    }

    It 'decides salience with the shared gate script in job <_>, for pull_request and push' -ForEach @('shell', 'test', 'test-linux') {
        # One tested script (tests/ci-salient.test.sh), not three inline
        # copies. On a push the pull_request fields are empty, so the
        # expressions fall back to the push's before and after commits.
        $step = @($script:Ci.jobs[$_].steps | Where-Object { $_.id -eq 'salient' })[0]
        $step.run | Should -BeExactly 'bash .github/scripts/ci-salient.sh'
        $step.shell | Should -BeExactly 'bash'
        $step.Contains('if') | Should -BeFalse -Because 'the gate itself always runs'
        $step.env.EVENT_NAME | Should -BeExactly '${{ github.event_name }}'
        $step.env.BASE_SHA | Should -BeExactly '${{ github.event.pull_request.base.sha || github.event.before }}'
        $step.env.HEAD_SHA | Should -BeExactly '${{ github.event.pull_request.head.sha || github.sha }}'
    }

    It 'lints and tests the gate script in the shell job' {
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..' '.github' 'scripts' 'ci-salient.sh') | Should -BeTrue
        $steps = @($script:Ci.jobs.shell.steps)
        $shellcheck = @($steps | Where-Object { $_.name -eq 'ShellCheck' })
        $shellcheck.Count | Should -Be 1
        $linted = -split $shellcheck[0].run
        $linted | Should -Contain '.github/scripts/ci-salient.sh'
        $linted | Should -Contain 'tests/ci-salient.test.sh'
        @($steps | Where-Object { $_.run -eq 'bash tests/ci-salient.test.sh' }).Count | Should -Be 1
    }

    It 'lints every tracked shell script and runs every shell behavior test in the shell job' {
        # The ShellCheck file list and the one-step-per-test list are kept by
        # hand, so a new script or test could be committed and never run.
        $repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
        $tracked = @(git -C $repoRoot ls-files -- 'scripts/*.sh' 'tests/*.sh' '.github/scripts/*.sh')
        $LASTEXITCODE | Should -Be 0 -Because 'git ls-files must succeed'
        $tracked.Count | Should -BeGreaterThan 0

        $steps = @($script:Ci.jobs.shell.steps)
        $shellcheck = @($steps | Where-Object { $_.name -eq 'ShellCheck' })
        $shellcheck.Count | Should -Be 1
        $words = @(-split $shellcheck[0].run)
        $words[0] | Should -BeExactly 'shellcheck'
        $linted = @($words | Select-Object -Skip 1)

        foreach ($file in $tracked) {
            $linted | Should -Contain $file -Because "$file is tracked, so the ShellCheck step must name it"
        }
        foreach ($file in $linted) {
            $tracked | Should -Contain $file -Because "the ShellCheck step names $file, which is not a tracked script"
        }
        foreach ($test in @($tracked | Where-Object { $_ -like 'tests/*.test.sh' })) {
            @($steps | Where-Object { $_.run -eq "bash $test" }).Count |
                Should -Be 1 -Because "$test needs exactly one step in the shell job"
        }
    }

    It 'runs PSScriptAnalyzer before Pester in job <_>, with no continue-on-error' -ForEach @('test', 'test-linux') {
        # Both jobs lint (#158, D2): Linux reports sooner, and Windows stays the
        # authority on alias findings, which Linux does not see.
        $steps = @($script:Ci.jobs[$_].steps)
        $names = @($steps | ForEach-Object { "$($_.name)" })
        $lint = [array]::IndexOf($names, 'PSScriptAnalyzer')
        $pester = @(for ($i = 0; $i -lt $steps.Count; $i++) { if ("$($steps[$i].run)" -match 'ci-pester\.ps1') { $i } })
        $lint | Should -BeGreaterThan -1
        $pester.Count | Should -Be 1
        $pester[0] | Should -BeGreaterThan $lint
        foreach ($step in $steps) {
            $step.Contains('continue-on-error') | Should -BeFalse -Because 'a failed lint or test step must fail the required check'
        }
        # The lint step is one tested script (tests/CiLint.Tests.ps1).
        $steps[$lint].run | Should -BeExactly './.github/scripts/ci-lint.ps1'
        $steps[$lint].shell | Should -BeExactly 'pwsh'
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..' '.github' 'scripts' 'ci-lint.ps1') | Should -BeTrue
    }

    It 'runs the whole suite in test-linux and excludes this file from the Windows test job' {
        # test-linux runs every test file (#158, D5), this one included, since only it installs
        # powershell-yaml. The Windows job excludes this file and CiPester.Tests.ps1 by wildcard
        # (Pester matches ExcludePath against the full path).
        $linux = @($script:Ci.jobs['test-linux'].steps | Where-Object { "$($_.run)" -match 'ci-pester\.ps1' })
        $linux.Count | Should -Be 1
        $linux[0].run | Should -Match ' -CiPesterTestPath \./tests$' -Because 'test-linux must run the whole suite'
        $linux[0].run | Should -Not -Match 'CiPesterExcludePath' -Because 'test-linux excludes nothing'
        @($script:Ci.jobs['test-linux'].steps | Where-Object { "$($_.run)" -match 'Install-Module -Name powershell-yaml' }).Count |
            Should -Be 1 -Because 'test-linux installs the module this file needs'

        $windows = @($script:Ci.jobs.test.steps | Where-Object { "$($_.run)" -match 'ci-pester\.ps1' })
        $windows.Count | Should -Be 1
        $windows[0].run | Should -BeExactly "./.github/scripts/ci-pester.ps1 -CiPesterTestPath ./tests -CiPesterExcludePath '*CiWorkflow.Tests.ps1', '*CiPester.Tests.ps1'" -Because 'the Windows job has no powershell-yaml, and CiPester.Tests.ps1 runs on Linux'
        @($script:Ci.jobs.test.steps | Where-Object { "$($_.run)" -match 'powershell-yaml' -and "$($_.run)" -match 'Install-Module' }).Count |
            Should -Be 0 -Because 'the Windows job no longer installs powershell-yaml'
    }

    It 'runs the Linux suite in its own PID namespace as the runner user' {
        # tests/InvokeWslBackup.Tests.ps1 signals processes; a namespace keeps a stray signal
        # from reaching the runner's own processes.
        $linux = @($script:Ci.jobs['test-linux'].steps | Where-Object { "$($_.run)" -match 'ci-pester\.ps1' })
        $linux[0].shell | Should -BeExactly 'bash'
        $linux[0].run | Should -Match '^sudo -E unshare --pid --fork --mount-proc -- setpriv --reuid="\$\(id -u\)" --regid="\$\(id -g\)" --init-groups '
    }

    It 'runs Pester through the tested ci-pester.ps1 script in both test jobs' {
        # The script decides the exit code from the result (tests/CiPester.Tests.ps1),
        # so a step that called Invoke-Pester directly would bypass it.
        foreach ($id in @('test', 'test-linux')) {
            $steps = @($script:Ci.jobs[$id].steps | Where-Object { "$($_.run)" -match 'ci-pester\.ps1' })
            $steps.Count | Should -Be 1 -Because "job $id runs Pester exactly once"
        }
        @($script:Ci.jobs.test.steps | Where-Object { "$($_.run)" -match 'ci-pester\.ps1' })[0].shell | Should -BeExactly 'pwsh'
        foreach ($id in $script:Ci.jobs.Keys) {
            foreach ($step in @($script:Ci.jobs[$id].steps)) {
                "$($step.run)" | Should -Not -Match 'Invoke-Pester' -Because "job $id, step '$($step.name)' must call ci-pester.ps1, not Invoke-Pester"
            }
        }
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..' '.github' 'scripts' 'ci-pester.ps1') | Should -BeTrue
    }

    It 'pins every module install in a pwsh step to an exact version' {
        # Nothing updates a PowerShell Gallery pin (Dependabot has no such
        # ecosystem), so an install without a version would float to whatever
        # is newest on the day of the run.
        $installs = 0
        foreach ($id in $script:Ci.jobs.Keys) {
            foreach ($step in @($script:Ci.jobs[$id].steps)) {
                if (-not $step.Contains('run') -or "$($step.shell)" -ne 'pwsh') { continue }
                $ast = [System.Management.Automation.Language.Parser]::ParseInput([string]$step.run, [ref]$null, [ref]$null)
                $commands = @($ast.FindAll({
                            param($node)
                            $node -is [System.Management.Automation.Language.CommandAst] -and
                            $node.GetCommandName() -in 'Install-Module', 'Install-PSResource'
                        }, $true))
                foreach ($command in $commands) {
                    $installs++
                    $parameters = @($command.CommandElements |
                            Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
                            ForEach-Object { $_.ParameterName })
                    ($parameters -contains 'RequiredVersion' -or $parameters -contains 'Version') |
                        Should -BeTrue -Because "job $id, step '$($step.name)': $($command.Extent.Text) must name an exact version"
                }
            }
        }
        $installs | Should -BeGreaterThan 0 -Because 'test-linux installs powershell-yaml; if no step installs a module any more, remove this floor'
    }

    It 'runs the shared lockfile check exactly once in the shell job, ungated' {
        $verify = @($script:Ci.jobs.shell.steps | Where-Object { $_.name -eq 'Verify action lockfile' })
        $verify.Count | Should -Be 1
        $verify[0].uses | Should -MatchExactly '^Adam-S-Daniel/verify-actions-lock@v\d+\.\d+\.\d+$'
        $verify[0].Contains('if') | Should -BeFalse
    }
}

Describe 'Action pins (actions.lock)' -Skip:(-not $script:YamlAvailable) {

    It 'locks every third-party step uses: in ci.yml' {
        $deps = $script:Lock.dependencies
        $deps | Should -Not -BeNullOrEmpty
        $listed = @($script:Lock.workflows['.github/workflows/ci.yml'])
        $listed.Count | Should -BeGreaterThan 0

        $checked = 0
        foreach ($id in $script:Ci.jobs.Keys) {
            foreach ($step in @($script:Ci.jobs[$id].steps)) {
                if (-not $step.Contains('uses')) { continue }
                $uses = [string]$step.uses
                if (-not (Test-ThirdPartyAction $uses)) { continue }

                $at = $uses.LastIndexOf('@')
                $at | Should -BeGreaterThan 0 -Because "$uses must name a ref"
                $name = $uses.Substring(0, $at)
                $ref = $uses.Substring($at + 1)

                # gh actions-lock lowercases owner/repo in its keys; the ref stays exact.
                $matchKey = {
                    param($key)
                    $k = [string]$key
                    $kAt = $k.LastIndexOf('@')
                    $kAt -gt 0 -and $k.Substring(0, $kAt) -ieq $name -and $k.Substring($kAt + 1) -ceq $ref
                }

                $keys = @($deps.Keys | Where-Object { & $matchKey $_ })
                $keys.Count | Should -Be 1 -Because "$uses must have exactly one actions.lock dependency"
                $dep = $deps[$keys[0]]
                $dep.commit | Should -MatchExactly '^sha1-[0-9a-f]{40}$'
                $dep.ref | Should -BeExactly $ref

                @($listed | Where-Object { & $matchKey $_ }).Count | Should -Be 1 -Because "$uses must be listed under .github/workflows/ci.yml"
                $checked++
            }
        }
        $checked | Should -BeGreaterThan 0
    }

    It 'pins every cross-repo reusable workflow to a full commit SHA' {
        # actions.lock does not lock reusable workflows (jobs.<id>.uses), so
        # those still take a 40-character commit SHA.
        foreach ($file in Get-ChildItem -LiteralPath $script:WorkflowDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' }) {
            $workflow = Read-Yaml $file.FullName
            if (-not $workflow.Contains('jobs')) { continue }
            foreach ($id in $workflow.jobs.Keys) {
                $job = $workflow.jobs[$id]
                if (-not $job.Contains('uses')) { continue }
                $uses = [string]$job.uses
                if ($uses.StartsWith('./') -or $uses.StartsWith('$/') -or $uses.StartsWith('Adam-S-Daniel/cms-platform/')) { continue }
                $uses | Should -MatchExactly '@[0-9a-f]{40}$' -Because "$($file.Name) job $id"
            }
        }
    }
}
