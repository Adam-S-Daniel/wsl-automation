#requires -Version 7.6
<#
.SYNOPSIS
Runs Pester for CI, then reports the result in one line and each failure on its
file and line.

.DESCRIPTION
Writes one summary line to the log and, when GITHUB_STEP_SUMMARY is set, to
the job summary. Writes a GitHub Actions error annotation for each failed test,
failed block (a throwing BeforeAll, for example) and failed container (a test
file that cannot be discovered, such as one with a parse error). Exits 1 when
Pester reports anything but a pass, or when Invoke-Pester itself errors or
returns no result.

Pester's own Run.Exit would exit before the result could be read, so this
script decides the exit code itself; it fails in every case Run.Exit did.

tests/CiPester.Tests.ps1 runs this against throwaway test files.

Dot-source it (". ./.github/scripts/ci-pester.ps1 ..."), as both CI steps do,
so Invoke-Pester runs in the caller's scope rather than in a new script scope.
Called with "&" or by path, tests/InvokeWslBackup.Tests.ps1 failed one test
whose Mock -ParameterFilter reads a $script: variable: the mock no longer
matched (CI run 49343326827).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string[]]$Path,
    [string[]]$ExcludePath = @()
)

$ErrorActionPreference = 'Stop'

# Workflow-command escaping as actions/toolkit does it (the same rules as
# ci-lint.ps1): a message escapes %, CR and LF; a property value also : and ,.
function ConvertTo-WorkflowCommandText {
    param([AllowEmptyString()][string]$Text)
    $Text.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
}

function ConvertTo-WorkflowCommandProperty {
    param([AllowEmptyString()][string]$Text)
    (ConvertTo-WorkflowCommandText -Text $Text).Replace(':', '%3A').Replace(',', '%2C')
}

function Write-FailureAnnotation {
    param([string]$Kind, [string]$Name, [string]$File, [int]$Line, $ErrorRecord)
    $first = @($ErrorRecord | Where-Object { $null -ne $_ })
    $message = if ($first.Count -gt 0) { "$($first[0].Exception.Message)" } else { 'no error record' }
    $properties = [System.Collections.Generic.List[string]]::new()
    if ($File) {
        $relative = [System.IO.Path]::GetRelativePath((Get-Location).Path, $File).Replace('\', '/')
        $properties.Add('file=' + (ConvertTo-WorkflowCommandProperty -Text $relative))
        if ($Line -gt 0) { $properties.Add("line=$Line") }
    }
    $properties.Add('title=' + (ConvertTo-WorkflowCommandProperty -Text "$Kind failed: $Name"))
    Write-Output ('::error {0}::{1}' -f ($properties -join ','), (ConvertTo-WorkflowCommandText -Text $message))
}

$pester = Get-Module -ListAvailable -Name Pester | Sort-Object Version -Descending | Select-Object -First 1
Write-Output "Pester version available: $($pester.Version)"

$cfg = New-PesterConfiguration
$cfg.Run.Path = $Path
if ($ExcludePath.Count -gt 0) { $cfg.Run.ExcludePath = $ExcludePath }
$cfg.Run.PassThru = $true
$cfg.Run.Exit = $false
$cfg.Output.Verbosity = 'Detailed'

$result = $null
try {
    $result = Invoke-Pester -Configuration $cfg
}
catch {
    Write-Output ('::error title=Pester did not run::' + (ConvertTo-WorkflowCommandText -Text "$_"))
    $result = $null
}

if ($null -eq $result -or $null -eq $result.Result) {
    $line = 'Pester: no result (Invoke-Pester errored or returned nothing)'
    Write-Output $line
    if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $line }
    exit 1
}

foreach ($test in @($result.Failed)) {
    Write-FailureAnnotation -Kind 'Test' -Name "$($test.ExpandedPath)" -File "$($test.ScriptBlock.File)" -Line ([int]$test.StartLine) -ErrorRecord $test.ErrorRecord
}
foreach ($block in @($result.FailedBlocks)) {
    Write-FailureAnnotation -Kind 'Block' -Name "$($block.Path -join '.')" -File "$($block.ScriptBlock.File)" -Line ([int]$block.StartLine) -ErrorRecord $block.ErrorRecord
}
foreach ($container in @($result.FailedContainers)) {
    Write-FailureAnnotation -Kind 'Container' -Name "$($container.Item)" -File "$($container.Item)" -Line 0 -ErrorRecord $container.ErrorRecord
}

$failedCount = [int]$result.FailedCount
$failedBlocks = [int]$result.FailedBlocksCount
$failedContainers = [int]$result.FailedContainersCount
$line = 'Pester {0}: {1} passed, {2} failed, {3} skipped, {4} not run; {5} failed block(s), {6} failed container(s)' -f `
    $result.Result, [int]$result.PassedCount, $failedCount, [int]$result.SkippedCount, [int]$result.NotRunCount, $failedBlocks, $failedContainers
Write-Output $line
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $line }

if ("$($result.Result)" -ne 'Passed' -or $failedCount -gt 0 -or $failedBlocks -gt 0 -or $failedContainers -gt 0) {
    exit 1
}

exit 0
