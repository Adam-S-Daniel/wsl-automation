function Get-WslAutomationRepoMutexName {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoPath)

    # Global on Windows: interactive backup and S4U tasks run in different sessions.
    $canonicalPath = [IO.Path]::GetFullPath($RepoPath).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ($IsWindows) { $canonicalPath = $canonicalPath.ToUpperInvariant() }
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($canonicalPath)))
    $prefix = if ($IsWindows) { 'Global\' } else { '' }
    "${prefix}WslAutomationRepoUpdate-$digest"
}

function New-WslAutomationRepoMutex {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$RepoPath)

    if (-not $PSCmdlet.ShouldProcess('checkout update lock', 'Create mutex')) { throw 'lock creation skipped' }
    $name = Get-WslAutomationRepoMutexName -RepoPath $RepoPath
    if (-not $IsWindows) { return [Threading.Mutex]::new($false, $name) }

    # The first task to run creates the Global mutex, and without an explicit DACL it takes
    # that task's default DACL. An S4U task holds the full administrator token, whose
    # default DACL grants the Administrators group rather than the user, so a filtered
    # (non-elevated) process of the same user - every bash task's pwsh.exe, started through
    # WSL interop - got "Access to the path 'Global\...' is denied" and skipped the update.
    # Grant the user's own SID, which every token of that user carries, whoever creates it.
    $security = [Security.AccessControl.MutexSecurity]::new()
    $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new(
            [Security.Principal.WindowsIdentity]::GetCurrent().User,
            [Security.AccessControl.MutexRights]::FullControl,
            [Security.AccessControl.AccessControlType]::Allow))
    $createdNew = $false
    [Threading.MutexAcl]::Create($false, $name, [ref]$createdNew, $security)
}
