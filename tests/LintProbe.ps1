# Deliberate PSScriptAnalyzer finding for a throwaway CI experiment.
# This file must never reach main.
function Get-LintProbe {
    $neverUsed = 1
    'probe'
}
