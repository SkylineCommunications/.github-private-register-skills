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
    $problems = @()

    # Do not let a locally edited source serve as the reference for deleting a skill.
    try {
        Get-PlainTree ([IO.DirectoryInfo]$repo) | Out-Null
    } catch {
        $problems += $_.Exception.Message
    }

    if (-not [IO.Directory]::Exists((Join-Path $repo '.git'))) {
        $problems += 'The directory is not a Git checkout.'
        return [pscustomobject]@{
            Valid = $false
            Problems = $problems
        }
    }

    function Invoke-CheckoutGit([string[]]$arguments) {
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $result = & git --no-optional-locks -c core.fsmonitor=false -C $repo @arguments 2>&1
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }
        if ($exitCode -ne 0) {
            throw "git $($arguments -join ' ') failed with exit code $exitCode`: $($result -join ' ')"
        }
        $result | ForEach-Object { "$_" }
    }

    try {
        $origin = Invoke-CheckoutGit @('remote','get-url','origin')
        $topLevel = Invoke-CheckoutGit @('rev-parse','--show-toplevel')
        $status = @(Invoke-CheckoutGit @('status','--porcelain','--untracked-files=all'))
        $refs = @(Invoke-CheckoutGit @('for-each-ref','--format=%(refname)'))
        $remotes = @(Invoke-CheckoutGit @('remote'))
        $worktrees = @((Invoke-CheckoutGit @('worktree','list','--porcelain')) -like 'worktree *')
        $head = Invoke-CheckoutGit @('rev-parse','HEAD')
        $originMain = Invoke-CheckoutGit @('rev-parse','refs/remotes/origin/main')
        $stashes = @(Invoke-CheckoutGit @('stash','list'))
        $fetchHead = $null
        $fetchHeadPath = Join-Path $repo '.git\FETCH_HEAD'
        if ([IO.File]::Exists($fetchHeadPath)) {
            foreach ($line in [IO.File]::ReadAllLines($fetchHeadPath)) {
                $match = [regex]::Match($line, '^([0-9a-fA-F]{40,64})\s')
                if ($match.Success) {
                    $fetchHead = $match.Groups[1].Value
                    break
                }
            }
        }
    } catch {
        $problems += "Git could not verify the checkout: $($_.Exception.Message)"
        return [pscustomobject]@{
            Valid = $false
            Problems = $problems
        }
    }

    if ($origin -ne 'https://github.com/SkylineCommunications/.github-private.git') {
        $problems += 'The origin remote is not the expected Skyline skills repository.'
    }
    if ([IO.Path]::GetFullPath($topLevel) -ne $repo) {
        $problems += 'The directory is not the Git worktree root.'
    }
    if ($status.Count -gt 0) {
        $sample = @($status | Select-Object -First 5) -join '; '
        $suffix = if ($status.Count -gt 5) { "; and $($status.Count - 5) more" } else { '' }
        $problems += "The worktree has tracked or untracked changes: $sample$suffix."
    }
    if ($refs -notcontains 'refs/remotes/origin/main') {
        $problems += 'The origin/main remote-tracking branch is missing.'
    }
    $unexpectedBranches = @($refs -like 'refs/heads/*' | Where-Object { $_ -ne 'refs/heads/main' })
    if ($unexpectedBranches.Count -gt 0) {
        $problems += "Unexpected local branches exist: $($unexpectedBranches -join ', ')."
    }
    if ($remotes.Count -ne 1 -or $remotes -notcontains 'origin') {
        $problems += "Expected only the origin remote, found: $($remotes -join ', ')."
    }
    if ($worktrees.Count -ne 1) {
        $problems += "Expected one worktree, found $($worktrees.Count)."
    }
    if ($head -ne $originMain -and ($null -eq $fetchHead -or $head -ne $fetchHead)) {
        $problems += 'The checked-out commit was not created by the Skyline installer fetch.'
    }
    if ($stashes.Count -gt 0) {
        $problems += "The checkout contains $($stashes.Count) stash entry or entries."
    }

    return [pscustomobject]@{
        Valid = $problems.Count -eq 0
        Problems = $problems
    }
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

$checkoutStatus = if ([IO.Directory]::Exists($repo)) { Test-InstallerCheckout }
$verifiedCheckout = $null -ne $checkoutStatus -and $checkoutStatus.Valid
if ([IO.Directory]::Exists($repo) -and -not $verifiedCheckout) {
    $reasons = @($checkoutStatus.Problems | ForEach-Object { "  - $_" }) -join "`n"
    Write-Warning @"
Leaving unrecognized or locally changed checkout, skills and sync state: $repo
$reasons
No files were removed. Review the checkout before deleting it or rerunning the installer:
  git -C "$repo" status --untracked-files=all
"@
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
