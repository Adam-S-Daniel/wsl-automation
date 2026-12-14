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

Every variable that exists while Invoke-Pester runs carries a ciPester
prefix, the two parameters included. PowerShell scopes are dynamic, so a test
can read this script's variables: a Mock -ParameterFilter that reads "$Path"
for an unbound parameter got this script's former -Path value, and its mock
stopped matching (tests/InvokeWslBackup.Tests.ps1:354, CI runs 49343326827
and 49344419650).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string[]]$CiPesterTestPath,
    [string[]]$CiPesterExcludePath = @()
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

# Pester major-version guard (#158, D4 guard). Pester 6 is a breaking major, so
# load the newest Pester 5.x the runner image already has, which costs nothing.
# Only when the image has no 5.x is a fixed 5.x installed. Nothing updates this
# pin automatically (Dependabot has no PowerShell Gallery ecosystem).
$ciPesterFallbackVersion = '5.9.0'
$ciPesterModule = @(Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending)[0]
if (-not $ciPesterModule) {
    Write-Output "No Pester 5.x on this machine; installing Pester $ciPesterFallbackVersion."
    Install-Module -Name Pester -RequiredVersion $ciPesterFallbackVersion -Repository PSGallery -Scope CurrentUser -Force -SkipPublisherCheck
    $ciPesterModule = @(Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending)[0]
}
if (-not $ciPesterModule) {
    Write-Output '::error title=Pester did not run::No Pester 5.x is available after the install.'
    exit 1
}
# Import only when that exact module is not loaded yet: a forced re-import would
# also replace anything a caller has already put in place of Pester's commands.
# Compare ModuleBase: a loaded module's Path names its .psm1, -ListAvailable its .psd1.
if (-not (Get-Module -Name Pester | Where-Object { $_.ModuleBase -eq $ciPesterModule.ModuleBase })) {
    Import-Module -Name $ciPesterModule.Path -Force
}
Write-Output "Pester version loaded: $((Get-Module -Name Pester).Version)"

$ciPesterConfig = New-PesterConfiguration
$ciPesterConfig.Run.Path = $CiPesterTestPath
if ($CiPesterExcludePath.Count -gt 0) { $ciPesterConfig.Run.ExcludePath = $CiPesterExcludePath }
$ciPesterConfig.Run.PassThru = $true
$ciPesterConfig.Run.Exit = $false
$ciPesterConfig.Output.Verbosity = 'Detailed'

$ciPesterResult = $null
try {
    $ciPesterResult = Invoke-Pester -Configuration $ciPesterConfig
}
catch {
    Write-Output ('::error title=Pester did not run::' + (ConvertTo-WorkflowCommandText -Text "$_"))
    $ciPesterResult = $null
}

if ($null -eq $ciPesterResult -or $null -eq $ciPesterResult.Result) {
    $line = 'Pester: no result (Invoke-Pester errored or returned nothing)'
    Write-Output $line
    if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $line }
    exit 1
}

foreach ($test in @($ciPesterResult.Failed)) {
    Write-FailureAnnotation -Kind 'Test' -Name "$($test.ExpandedPath)" -File "$($test.ScriptBlock.File)" -Line ([int]$test.StartLine) -ErrorRecord $test.ErrorRecord
}
foreach ($block in @($ciPesterResult.FailedBlocks)) {
    Write-FailureAnnotation -Kind 'Block' -Name "$($block.Path -join '.')" -File "$($block.ScriptBlock.File)" -Line ([int]$block.StartLine) -ErrorRecord $block.ErrorRecord
}
foreach ($container in @($ciPesterResult.FailedContainers)) {
    Write-FailureAnnotation -Kind 'Container' -Name "$($container.Item)" -File "$($container.Item)" -Line 0 -ErrorRecord $container.ErrorRecord
}

$failedCount = [int]$ciPesterResult.FailedCount
$failedBlocks = [int]$ciPesterResult.FailedBlocksCount
$failedContainers = [int]$ciPesterResult.FailedContainersCount
$line = 'Pester {0}: {1} passed, {2} failed, {3} skipped, {4} not run; {5} failed block(s), {6} failed container(s)' -f `
    $ciPesterResult.Result, [int]$ciPesterResult.PassedCount, $failedCount, [int]$ciPesterResult.SkippedCount, [int]$ciPesterResult.NotRunCount, $failedBlocks, $failedContainers
Write-Output $line
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $line }

if ("$($ciPesterResult.Result)" -ne 'Passed' -or $failedCount -gt 0 -or $failedBlocks -gt 0 -or $failedContainers -gt 0) {
    exit 1
}

exit 0
