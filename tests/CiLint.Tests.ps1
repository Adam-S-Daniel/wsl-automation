#requires -Version 7.6

# Runs .github/scripts/ci-lint.ps1, the PSScriptAnalyzer step of the CI test
# job, against throwaway directories. The step is a required check, so the
# cases that matter are: any finding still fails it, and each finding is
# reported on its file and line with its whole message.

BeforeAll {
    $script:LintScript = Join-Path $PSScriptRoot '..' '.github' 'scripts' 'ci-lint.ps1'
    $script:LintSettings = Join-Path $PSScriptRoot '..' 'PSScriptAnalyzerSettings.psd1'

    # Runs the lint script; returns its output lines and the error it threw.
    function script:Invoke-CiLint([string]$Path) {
        $thrown = $null
        $lines = @(
            try { & $script:LintScript -Path $Path -Settings $script:LintSettings }
            catch { $thrown = $_ }
        )
        [pscustomobject]@{ Lines = @($lines | ForEach-Object { "$_" }); Thrown = $thrown }
    }

    function script:New-LintCase([string]$Name, [hashtable]$Files) {
        $dir = Join-Path $TestDrive $Name
        foreach ($relative in $Files.Keys) {
            $target = Join-Path $dir $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Set-Content -LiteralPath $target -Value $Files[$relative] -Encoding ascii
        }
        $dir
    }

    $script:CleanSource = "function Get-Thing {`n    'value'`n}`n"
    $script:UnusedSource = "function Get-Thing {`n    `$unused = 1`n    'value'`n}`n"
}

Describe 'CI lint step (.github/scripts/ci-lint.ps1)' {

    It 'passes a directory with no findings and writes no annotation' {
        $dir = New-LintCase 'clean' @{ 'Good.ps1' = $script:CleanSource }
        $result = Invoke-CiLint $dir
        $result.Thrown | Should -BeNullOrEmpty
        $result.Lines | Should -Contain 'PSScriptAnalyzer found no issues.'
        @($result.Lines | Where-Object { $_ -like '::*' }).Count | Should -Be 0
    }

    It 'fails on one finding and annotates its file and line with the whole message' {
        $dir = New-LintCase 'one' @{ 'Good.ps1' = $script:CleanSource; 'sub/Bad.ps1' = $script:UnusedSource }
        $result = Invoke-CiLint $dir
        "$($result.Thrown)" | Should -BeExactly 'PSScriptAnalyzer found 1 issue(s)'

        $annotations = @($result.Lines | Where-Object { $_ -like '::error *' })
        $annotations.Count | Should -Be 1
        $annotations[0] | Should -MatchExactly '^::error file=sub/Bad\.ps1,line=2,col=\d+,title=PSUseDeclaredVarsMoreThanAssignments::.*unused.*$'

        $plain = @($result.Lines | Where-Object { $_ -like 'finding: *' })
        $plain.Count | Should -Be 1
        $plain[0] | Should -MatchExactly '^finding: sub/Bad\.ps1:2:\d+: Warning \[PSUseDeclaredVarsMoreThanAssignments\] .*unused.*$'
        $result.Lines | Should -Not -Contain 'PSScriptAnalyzer found no issues.'
    }

    It 'counts every finding across files' {
        $dir = New-LintCase 'two' @{ 'A.ps1' = $script:UnusedSource; 'B.ps1' = $script:UnusedSource }
        $result = Invoke-CiLint $dir
        "$($result.Thrown)" | Should -BeExactly 'PSScriptAnalyzer found 2 issue(s)'
        @($result.Lines | Where-Object { $_ -like '::error *' }).Count | Should -Be 2
    }

    It 'escapes text from the linted file before it reaches a workflow command' {
        # A comma would end the file property early and a percent sign would
        # start an escape, so both must arrive encoded.
        $source = "function Get-Thing {`n    `${pct%0Aname} = 1`n    'value'`n}`n"
        $dir = New-LintCase 'escape' @{ 'a,b.ps1' = $source }
        $result = Invoke-CiLint $dir
        "$($result.Thrown)" | Should -BeExactly 'PSScriptAnalyzer found 1 issue(s)'

        $annotations = @($result.Lines | Where-Object { $_ -like '::error *' })
        $annotations.Count | Should -Be 1
        $annotations[0] | Should -MatchExactly '^::error file=a%2Cb\.ps1,line=2,'
        $annotations[0] | Should -MatchExactly 'pct%250Aname'
        $annotations[0] | Should -Not -MatchExactly 'pct%0Aname'
    }
}
