#requires -Version 7.6

# Runs .github/scripts/ci-pester.ps1, the Pester step of both CI test jobs,
# against throwaway test files in a child pwsh. The step is a required check,
# so the cases that matter are: every kind of Pester failure still fails it,
# Invoke-Pester erroring or returning nothing fails it, and each failure is
# annotated on its file and line.

BeforeAll {
    $script:PesterScript = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '.github' 'scripts' 'ci-pester.ps1')).Path
    $script:Pwsh = (Get-Process -Id $PID).Path

    function script:New-PesterCase([string]$Name, [hashtable]$Files) {
        $dir = Join-Path $TestDrive $Name
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        foreach ($file in $Files.Keys) {
            Set-Content -LiteralPath (Join-Path $dir $file) -Value $Files[$file] -Encoding ascii
        }
        $dir
    }

    # Runs the script in a child pwsh from $Dir; $Prelude runs first in the
    # same child, to replace Invoke-Pester. Returns the exit code, the output
    # lines and the job-summary text. Only the file name is asserted in an
    # annotation: on Windows the temp directory can be an 8.3 short path.
    function script:Invoke-CiPester([string]$Dir, [string]$Prelude = '') {
        $summary = Join-Path $Dir 'summary.md'
        $command = "& '$($script:PesterScript)' -CiPesterTestPath '$Dir'; exit `$LASTEXITCODE"
        if ($Prelude) { $command = "$Prelude`n$command" }
        $previous = $env:GITHUB_STEP_SUMMARY
        $env:GITHUB_STEP_SUMMARY = $summary
        try {
            Push-Location -LiteralPath $Dir
            $lines = @(& $script:Pwsh -NoProfile -NonInteractive -Command $command 2>&1 | ForEach-Object { "$_" })
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
            $env:GITHUB_STEP_SUMMARY = $previous
        }
        $summaryText = if (Test-Path -LiteralPath $summary) { Get-Content -LiteralPath $summary -Raw } else { '' }
        [pscustomobject]@{ ExitCode = $code; Lines = $lines; Summary = $summaryText }
    }

    $script:Passing = "Describe 'ok' {`n    It 'passes' { 1 | Should -Be 1 }`n}`n"
    # The newest Pester 5 on this machine: what the guard should load, and what the
    # Pester-6-only case copies into place in lieu of a download.
    $script:Pester5 = @(Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending)[0]
}

Describe 'CI Pester step (.github/scripts/ci-pester.ps1)' {

    It 'exits 0 and writes one summary line when every test passes' {
        $dir = New-PesterCase 'pass' @{ 'Ok.Tests.ps1' = $script:Passing }
        $result = Invoke-CiPester $dir
        $result.ExitCode | Should -Be 0
        @($result.Lines | Where-Object { $_ -like '::error*' }).Count | Should -Be 0
        $result.Summary.Trim() | Should -BeExactly 'Pester Passed: 1 passed, 0 failed, 0 skipped, 0 not run; 0 failed block(s), 0 failed container(s)'
        $result.Lines | Should -Contain $result.Summary.Trim()
    }

    It 'leaks no Path, ExcludePath, cfg or result variable into the tests it runs' {
        # Scopes are dynamic: a Mock -ParameterFilter that reads "$Path" for an unbound
        # parameter sees the caller's $Path. A -Path parameter here once broke such a mock
        # in tests/InvokeWslBackup.Tests.ps1.
        $source = "Describe 'scope' {`n    It 'sees none of the runner variables' {`n        foreach (`$name in 'Path', 'ExcludePath', 'cfg', 'result', 'pester') {`n            Get-Variable -Name `$name -ValueOnly -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because `$name`n        }`n    }`n}`n"
        $dir = New-PesterCase 'scope' @{ 'Scope.Tests.ps1' = $source }
        $result = Invoke-CiPester $dir
        $result.ExitCode | Should -Be 0 -Because ($result.Lines -join "`n")
    }

    It 'fails on a failed test and annotates it on its file and line' {
        $source = "Describe 'math' {`n    It 'adds' {`n        1 + 1 | Should -Be 3`n    }`n}`n"
        $dir = New-PesterCase 'test' @{ 'Ok.Tests.ps1' = $script:Passing; 'Bad.Tests.ps1' = $source }
        $result = Invoke-CiPester $dir
        $result.ExitCode | Should -Be 1
        $annotations = @($result.Lines | Where-Object { $_ -like '::error *' })
        $annotations.Count | Should -Be 1
        $annotations[0] | Should -MatchExactly '^::error file=[^,]*Bad\.Tests\.ps1,line=2,title=Test failed%3A math\.adds::.*3.*'
        $result.Summary | Should -Match '^Pester Failed: 1 passed, 1 failed, '
    }

    It 'fails on a failed block (a throwing BeforeAll) and annotates it' {
        $source = "Describe 'setup' {`n    BeforeAll { throw 'setup broke' }`n    It 'never runs' { 1 | Should -Be 1 }`n}`n"
        $dir = New-PesterCase 'block' @{ 'Block.Tests.ps1' = $source }
        $result = Invoke-CiPester $dir
        $result.ExitCode | Should -Be 1
        $block = @($result.Lines | Where-Object { $_ -like '::error *title=Block failed*' })
        $block.Count | Should -Be 1
        $block[0] | Should -MatchExactly '^::error file=[^,]*Block\.Tests\.ps1,line=1,title=Block failed%3A setup::.*setup broke'
        $result.Summary | Should -Match '1 failed block\(s\)'
    }

    It 'fails on a failed container (a test file with a parse error) and annotates it' {
        $source = "Describe 'broken' {`n    It 'x' {`n"
        $dir = New-PesterCase 'container' @{ 'Ok.Tests.ps1' = $script:Passing; 'Broken.Tests.ps1' = $source }
        $result = Invoke-CiPester $dir
        $result.ExitCode | Should -Be 1
        $container = @($result.Lines | Where-Object { $_ -like '::error *title=Container failed*' })
        $container.Count | Should -Be 1
        $container[0] | Should -MatchExactly '^::error file=[^,]*Broken\.Tests\.ps1,title=Container failed%3A '
        $result.Summary | Should -Match '1 failed container\(s\)'
    }

    It 'loads the image Pester 5.x without installing anything' {
        # While the image ships a 5.x, the guard adds no install and no seconds.
        $dir = New-PesterCase 'image5' @{ 'Ok.Tests.ps1' = $script:Passing }
        $result = Invoke-CiPester $dir "function global:Install-Module { throw 'guard installed a module although the image has Pester 5' }"
        $result.ExitCode | Should -Be 0 -Because ($result.Lines -join "`n")
        $result.Lines | Should -Contain "Pester version loaded: $($script:Pester5.Version)"
    }

    It 'installs the fixed Pester 5.x and passes when the machine has only Pester 6' {
        # A fake Pester 6 that fails on import is the only Pester on the module path. The
        # Install-Module stand-in records its arguments and copies this machine's real Pester 5
        # into place (a version folder must match its manifest), so no network is used.
        $modules = Join-Path $TestDrive 'only6'
        $fake = Join-Path $modules 'Pester' '6.0.0'
        New-Item -ItemType Directory -Path $fake -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $fake 'Pester.psm1') -Value "throw 'fake Pester 6 must never be imported'" -Encoding ascii
        Set-Content -LiteralPath (Join-Path $fake 'Pester.psd1') -Value "@{ ModuleVersion = '6.0.0'; RootModule = 'Pester.psm1'; GUID = 'a699dea5-2c73-4616-a270-1f7abb777e71' }" -Encoding ascii
        $log = Join-Path $TestDrive 'install.log'
        $prelude = @"
`$env:PSModulePath = '$modules' + [IO.Path]::PathSeparator + (Join-Path `$PSHOME 'Modules')
function global:Install-Module {
    param([string]`$Name, [string]`$RequiredVersion, [string]`$Repository, [string]`$Scope, [switch]`$Force, [switch]`$SkipPublisherCheck)
    Set-Content -LiteralPath '$log' -Value "`$Name `$RequiredVersion"
    Copy-Item -LiteralPath '$($script:Pester5.ModuleBase)' -Destination (Join-Path '$modules' 'Pester' '$($script:Pester5.Version)') -Recurse
}
"@
        $dir = New-PesterCase 'only6' @{ 'Ok.Tests.ps1' = $script:Passing }
        $result = Invoke-CiPester $dir $prelude
        $result.ExitCode | Should -Be 0 -Because ($result.Lines -join "`n")
        (Get-Content -LiteralPath $log -Raw).Trim() | Should -BeExactly 'Pester 5.9.0'
        $result.Lines | Should -Contain 'No Pester 5.x on this machine; installing Pester 5.9.0.'
        $result.Lines | Should -Contain "Pester version loaded: $($script:Pester5.Version)"
    }

    It 'fails when Invoke-Pester itself errors' {
        $dir = New-PesterCase 'throws' @{ 'Ok.Tests.ps1' = $script:Passing }
        $result = Invoke-CiPester $dir "Import-Module Pester; function global:Invoke-Pester { throw 'pester broke' }"
        $result.ExitCode | Should -Be 1
        $result.Lines | Should -Contain '::error title=Pester did not run::pester broke'
        $result.Summary.Trim() | Should -BeExactly 'Pester: no result (Invoke-Pester errored or returned nothing)'
    }

    It 'fails when Invoke-Pester returns no result' {
        $dir = New-PesterCase 'nothing' @{ 'Ok.Tests.ps1' = $script:Passing }
        $result = Invoke-CiPester $dir "Import-Module Pester; function global:Invoke-Pester { }"
        $result.ExitCode | Should -Be 1
        $result.Summary.Trim() | Should -BeExactly 'Pester: no result (Invoke-Pester errored or returned nothing)'
    }
}
