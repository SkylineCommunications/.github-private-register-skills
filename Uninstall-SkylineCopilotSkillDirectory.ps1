[CmdletBinding(SupportsShouldProcess = $true)]
param()

$ErrorActionPreference = 'Stop'
$copilot = Join-Path $HOME '.copilot'
$skills = Join-Path $copilot 'skills'
$sync = Join-Path $copilot 'skyline-skills-sync'
$repo = Join-Path $sync 'repo'
$manifest = Join-Path $sync 'installed-skills.txt'
$worker = Join-Path $sync 'Sync-SkylineCopilotSkills.ps1'
$launcher = Join-Path $sync 'Run-SkylineCopilotSkillsSyncHidden.vbs'
$taskName = 'Skyline Copilot Skills Sync'
$marker = '.skyline-copilot-managed'

# Invoke-Expression does not create the $PSCmdlet supplied by direct script execution.
$scriptCmdlet = $PSCmdlet

function Test-SkylineShouldProcess($target, $action) {
    if ($null -ne $scriptCmdlet) {
        return $scriptCmdlet.ShouldProcess($target, $action)
    }
    if ($WhatIfPreference) {
        Write-Host "What if: Performing the operation `"$action`" on target `"$target`"."
        return $false
    }
    return $true
}

function Assert-NotLink($item) {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Leaving linked path untouched: $($item.FullName)"
    }
}

# Inspect each level before descending, including on Windows PowerShell 5.1.
function Get-PlainTree($directory) {
    Assert-NotLink $directory
    foreach ($child in $directory.GetFileSystemInfos()) {
        Assert-NotLink $child
        $child
        if ($child -is [IO.DirectoryInfo]) { Get-PlainTree $child }
    }
}

function Test-UnchangedSkill($directory, $source) {
    if (-not [IO.Directory]::Exists($source)) { return $false }
    $original = @{}
    foreach ($entry in Get-PlainTree ([IO.DirectoryInfo]$source)) {
        $original[$entry.FullName.Substring($source.Length + 1)] = $entry
    }
    if (-not $original.ContainsKey('SKILL.md')) { return $false }
    foreach ($entry in Get-PlainTree $directory) {
        $name = $entry.FullName.Substring($directory.FullName.Length + 1)
        if ($name -eq $marker) { continue }
        $other = $original[$name]
        if (-not $other -or $entry.GetType() -ne $other.GetType()) { return $false }
        if ($entry -is [IO.FileInfo] -and
            ((Get-FileHash -LiteralPath $entry.FullName).Hash -ne (Get-FileHash -LiteralPath $other.FullName).Hash)) {
            return $false
        }
        $original.Remove($name)
    }
    return $original.Count -eq 0
}

function Test-InstallerCheckout {
    # Do not let a locally edited source serve as the reference for deleting a skill.
    Get-PlainTree ([IO.DirectoryInfo]$repo) | Out-Null
    function Invoke-CheckoutGit([string[]]$arguments) {
        $result = & git --no-optional-locks -c core.fsmonitor=false -C $repo @arguments
        if ($LASTEXITCODE -ne 0) { throw "Cannot verify checkout; leaving it at $repo" }
        $result
    }
    if (-not [IO.Directory]::Exists((Join-Path $repo '.git'))) { return $false }
    $refs = @(Invoke-CheckoutGit @('for-each-ref','--format=%(refname)'))
    return (
        (Invoke-CheckoutGit @('remote','get-url','origin')) -eq 'https://github.com/SkylineCommunications/.github-private.git' -and
        [IO.Path]::GetFullPath((Invoke-CheckoutGit @('rev-parse','--show-toplevel'))) -eq $repo -and
        -not (Invoke-CheckoutGit @('status','--porcelain','--ignored','--untracked-files=all')) -and
        $refs -contains 'refs/remotes/origin/main' -and
        -not ($refs -like 'refs/heads/*' | Where-Object { $_ -ne 'refs/heads/main' }) -and
        @(Invoke-CheckoutGit @('remote')).Count -eq 1 -and
        @((Invoke-CheckoutGit @('worktree','list','--porcelain')) -like 'worktree *').Count -eq 1 -and
        -not (Invoke-CheckoutGit @('rev-list','--all','HEAD','--not','--remotes=origin')) -and
        -not (Invoke-CheckoutGit @('stash','list'))
    )
}

foreach ($path in @($HOME, $copilot, $sync, $skills, $repo, (Join-Path $repo 'skills'), $manifest)) {
    if (Test-Path -LiteralPath $path) { Assert-NotLink (Get-Item -LiteralPath $path -Force) }
}

# The task name is machine-wide; another user's install can have the same name.
$task = Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $taskName
if ($task) {
    $action = @($task.Actions)[0]
    if (@($task.Actions).Count -eq 1 -and $action.Execute -and $action.Execute.Trim('"') -eq (Join-Path $env:SystemRoot 'System32\wscript.exe') -and
        $action.Arguments -in @($launcher, "`"$launcher`"")) {
        if (Test-SkylineShouldProcess "\$taskName" 'Unregister Skyline sync task') {
            Unregister-ScheduledTask -InputObject $task -Confirm:$false
        } elseif (-not $WhatIfPreference) { return }
    } else {
        Write-Warning "Leaving same-name task untouched: its action does not match this installation."
    }
}

# The VBScript exits without waiting for its worker. Never kill a process based on its command line.
$active = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='wscript.exe' OR Name='pwsh.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and (
        $_.CommandLine.IndexOf($worker, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
        $_.CommandLine.IndexOf($launcher, [StringComparison]::OrdinalIgnoreCase) -ge 0) }
if ($active) { throw 'A process may still be using the sync files. No files removed; retry after it exits.' }

$verifiedCheckout = [IO.Directory]::Exists($repo) -and (Test-InstallerCheckout)
if ([IO.Directory]::Exists($repo) -and -not $verifiedCheckout) {
    Write-Warning "Leaving unrecognized or locally changed checkout, skills and sync state: $repo"
    return
}

$listed = @{}
if (Test-Path -LiteralPath $manifest -PathType Leaf) {
    foreach ($line in Get-Content -LiteralPath $manifest) {
        if ($line) { $listed[$line] = $true }
    }
}

$retainState = $false
if ([IO.Directory]::Exists($skills)) {
    # Enumerate actual children: never turn untrusted manifest text into a deletion path.
    foreach ($dir in ([IO.DirectoryInfo]$skills).GetDirectories()) {
        try {
            Assert-NotLink $dir
            $stamp = Join-Path $dir.FullName $marker
            if (-not [IO.File]::Exists($stamp)) {
                if ($listed.ContainsKey($dir.Name)) { Write-Warning "Leaving unmarked skill: $($dir.FullName)" }
                continue
            }
            Assert-NotLink (Get-Item -LiteralPath $stamp -Force)
            if ([IO.File]::ReadAllText($stamp).TrimEnd("`r","`n") -cne 'Managed by Skyline Copilot skills sync.') {
                Write-Warning "Leaving unrecognized marker: $stamp"
                continue
            }
            if (-not (Test-UnchangedSkill $dir (Join-Path (Join-Path $repo 'skills') $dir.Name))) {
                throw "Leaving changed or unverifiable skill: $($dir.FullName)"
            }
            if (Test-SkylineShouldProcess $dir.FullName 'Remove unchanged Skyline skill') {
                Remove-Item -LiteralPath $dir.FullName -Recurse -Force -Confirm:$false
            } elseif (-not $WhatIfPreference) { $retainState = $true }
        } catch {
            Write-Warning $_.Exception.Message
            $retainState = $true
        }
    }
}

if ($retainState) { Write-Warning 'Keeping sync state for inspection or retry.'; return }
if (-not [IO.Directory]::Exists($sync)) { return }

if ($verifiedCheckout) {
    if (Test-SkylineShouldProcess $repo 'Remove verified Skyline checkout') {
        Remove-Item -LiteralPath $repo -Recurse -Force -Confirm:$false
    }
}

$expectedLauncher = @"
Set shell = CreateObject("WScript.Shell")
q = Chr(34)
powershellPath = "$(Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')"
scriptPath = "$worker"
command = q & powershellPath & q & " -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File " & q & scriptPath & q
shell.Run command, 0, False
"@
# Fingerprint the generated worker, not its filename. Unknown installer versions are retained.
$verifiedWorker = $false
if ([IO.File]::Exists($worker)) {
    Assert-NotLink (Get-Item -LiteralPath $worker -Force)
    $body = [IO.File]::ReadAllText($worker).Replace("`r`n","`n").TrimEnd("`n")
    $digest = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($body))).Replace('-','') }
    finally { $digest.Dispose() }
    $verifiedWorker = $hash -eq '01B52F8B88C0C4BDB31EF47560D0B5F5136F947E8AAEF5C2DFFC5097823EBB2E'
}
# Never recursively delete the sync root: unknown children belong to the user.
foreach ($file in ([IO.DirectoryInfo]$sync).GetFiles()) {
    if ($file.Name -notin @('installed-skills.txt','Sync-SkylineCopilotSkills.ps1','Run-SkylineCopilotSkillsSyncHidden.vbs') -and
        $file.Name -notmatch '^sync\.log(?:\.[1-5])?$') { continue }
    Assert-NotLink $file
    $owned = if ($file.FullName -eq $worker) { $verifiedWorker }
        elseif ($file.FullName -eq $launcher) {
            [IO.File]::ReadAllText($launcher).Replace("`r`n","`n").TrimEnd("`n") -ceq $expectedLauncher.Replace("`r`n","`n")
        } elseif ($file.FullName -eq $manifest) {
            ($verifiedWorker -or $verifiedCheckout) -and -not ($listed.Keys -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$')
        } else {
            ($verifiedWorker -or $verifiedCheckout) -and
                -not (Select-String -LiteralPath $file.FullName -Pattern '^\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] ' -NotMatch -Quiet)
        }
    if (-not $owned) { Write-Warning "Leaving unverified sync file: $($file.FullName)"; continue }
    if (Test-SkylineShouldProcess $file.FullName 'Remove Skyline sync file') {
        Remove-Item -LiteralPath $file.FullName -Force -Confirm:$false
    }
}
if (([IO.DirectoryInfo]$sync).GetFileSystemInfos().Count -eq 0 -and (Test-SkylineShouldProcess $sync 'Remove empty sync directory')) {
    [IO.Directory]::Delete($sync, $false)
}
