#requires -Version 7.6
<#
.SYNOPSIS
Runs PSScriptAnalyzer for CI and reports every finding in full.

.DESCRIPTION
Prints one untruncated line per finding, and the same finding as a GitHub
Actions error annotation on its file and line, then throws when there is any
finding so the step fails. Text taken from the linted files is escaped before
it reaches a workflow command.

tests/CiLint.Tests.ps1 runs this against throwaway directories.
#>
[CmdletBinding()]
param(
    [string]$Path = '.',
    [string]$Settings = './PSScriptAnalyzerSettings.psd1'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Workflow-command escaping as actions/toolkit does it: a message escapes
# %, CR and LF; a property value also escapes : and ,.
function ConvertTo-WorkflowCommandText {
    param([AllowEmptyString()][string]$Text)
    $Text.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
}

function ConvertTo-WorkflowCommandProperty {
    param([AllowEmptyString()][string]$Text)
    (ConvertTo-WorkflowCommandText -Text $Text).Replace(':', '%3A').Replace(',', '%2C')
}

$root = (Resolve-Path -LiteralPath $Path).Path
$findings = @(Invoke-ScriptAnalyzer -Path $root -Recurse -Settings $Settings)

foreach ($finding in $findings) {
    $file = ''
    if ($finding.ScriptPath) {
        $file = [System.IO.Path]::GetRelativePath($root, $finding.ScriptPath).Replace('\', '/')
    }
    $message = ConvertTo-WorkflowCommandText -Text "$($finding.Message)"

    $properties = [System.Collections.Generic.List[string]]::new()
    if ($file) { $properties.Add('file=' + (ConvertTo-WorkflowCommandProperty -Text $file)) }
    if ($finding.Line -gt 0) { $properties.Add("line=$([int]$finding.Line)") }
    if ($finding.Column -gt 0) { $properties.Add("col=$([int]$finding.Column)") }
    $properties.Add('title=' + (ConvertTo-WorkflowCommandProperty -Text "$($finding.RuleName)"))

    # The plain line starts with a fixed word, so no file name can turn it
    # into a workflow command.
    Write-Output ('finding: {0}:{1}:{2}: {3} [{4}] {5}' -f $file, $finding.Line, $finding.Column, $finding.Severity, $finding.RuleName, $message)
    Write-Output ('::error {0}::{1}' -f ($properties -join ','), $message)
}

if ($findings.Count -gt 0) {
    throw "PSScriptAnalyzer found $($findings.Count) issue(s)"
}
Write-Output 'PSScriptAnalyzer found no issues.'
