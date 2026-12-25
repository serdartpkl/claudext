#requires -Version 7.0
<#
.SYNOPSIS
    Restores Claude Code state from a backup archive, remapping paths as needed.
.DESCRIPTION
    Verifies the archive before writing anything. When the home directory has
    changed, builds an old-to-new path mapping, shows it, and requires explicit
    confirmation. Paths outside the old home cannot be inferred and are asked
    for one by one.

    Nothing already on the machine is lost: a file the restore would replace
    is kept in <Claude folder>\claudext-replaced\<time> first.

    The restore sequence itself lives in Invoke-ClaudExtRestore, which the GUI
    calls too. Only the interactive confirmation is specific to this entry point.
.EXAMPLE
    .\import.ps1 -Archive E:\claude-backup\claude-backup-DESKTOP-2026-08-11-1430.zip
.EXAMPLE
    .\import.ps1 -Archive E:\backup.zip -DryRun
.EXAMPLE
    .\import.ps1 -Archive E:\backup.zip -TargetRoot E:\restore-test
    Restores into E:\restore-test as a stand-in home and touches nothing else.
.EXAMPLE
    .\import.ps1 -Archive E:\backup.zip -ExcludeProject C:\Users\ada\old-app,C--Users-ada-scratch
    Leaves two projects out: one named by its path, one by its folder name, as
    -DryRun lists them.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Archive,
    # Where the archive is extracted. Omitted: '.claudext-work' inside
    # -TargetRoot when that is given, otherwise a folder in the temp directory
    # that is removed completely afterwards. A folder given here must be empty
    # or one ClaudExt made: it is emptied.
    [string]$WorkDir,
    [string]$ManifestPath,
    # Where Claude Code keeps its files on this machine. Omitted, it is
    # detected: CLAUDE_CONFIG_DIR when set, ~/.claude otherwise.
    [string]$ClaudeDir,
    # Restore into this existing folder as a stand-in home instead of the
    # live one. Nothing outside it is written.
    [string]$TargetRoot,
    [switch]$DryRun,
    # Accepts the automatically resolved mapping without prompting and keeps
    # any path that could not be inferred as it was. For unattended runs.
    [switch]$Yes,
    # Projects to leave out, each by its path or by its folder name as -DryRun
    # lists them; several are separated with ',' (or ';' inside quotes: a
    # shell ends the command at a bare ';'). Their sessions, memory, project
    # records and prompts are not restored, and nothing is asked about where
    # they live now.
    [string[]]$ExcludeProject = @(),
    # Claude Code deletes sessions unused for longer than cleanupPeriodDays (30
    # unless settings.json says otherwise) when it starts. This raises that
    # period to a year at least, longer when a session is older or this machine
    # kept them longer. Without it you are asked when it matters, or with -Yes
    # only warned.
    [switch]$KeepOldSessions
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'src' 'ClaudExt.psm1') -Force

if ($TargetRoot) {
    $TargetRoot = Resolve-ClaudExtFullPath $TargetRoot
    if (-not (Test-Path -LiteralPath $TargetRoot -PathType Container)) {
        throw "That folder does not exist: $TargetRoot"
    }
}
# The Claude folder may be missing — a fresh machine has none — but it
# cannot be a file. Checked before anything is extracted.
if ($ClaudeDir) {
    $ClaudeDir = Resolve-ClaudExtFullPath $ClaudeDir
    if (Test-Path -LiteralPath $ClaudeDir -PathType Leaf) { throw "That is a file, not a folder: $ClaudeDir" }
}

Write-Host 'Inspecting archive...' -ForegroundColor Cyan
$inspect = Invoke-ApiArchive -Parameters @{ Path = $Archive }
if (-not $inspect.Ok) { throw $inspect.Error }

$backupManifest = $inspect.Data.Manifest
Write-Host "  $($inspect.Data.EntryCount) entries, archive opens cleanly"

$sourceHome = $backupManifest.sourceHome
$targetHome = Get-UserHome

Write-Host ''
$takenOn = if ($backupManifest.sourceHost) { " on $($backupManifest.sourceHost)" } else { '' }
Write-Host "Backup taken : $($backupManifest.createdAt)$takenOn ($($backupManifest.platform))"
Write-Host "Source home  : $sourceHome"
Write-Host "Target home  : $targetHome"
Write-Host "Claude folder: $((Get-ClaudeLocation -ConfigDir $ClaudeDir).ConfigDir)"
if ($TargetRoot) { Write-Host "Writing into : $TargetRoot (a stand-in home; nothing else is touched)" -ForegroundColor Cyan }

if ($backupManifest.platform -ne (Get-ClaudExtPlatform)) {
    Write-Host ''
    Write-Host "WARNING: the backup was taken on $($backupManifest.platform), restoring onto $(Get-ClaudExtPlatform)." -ForegroundColor Yellow
    Write-Host 'Cross-platform restore is untested. Review the mapping carefully.' -ForegroundColor Yellow
}

$mapping = @{}
$mappingTable = Invoke-ApiMapping -Parameters @{ Path = $Archive; ClaudeDir = $ClaudeDir }
if (-not $mappingTable.Ok) { throw $mappingTable.Error }
$table = @($mappingTable.Data.Rows)
$projects = @($mappingTable.Data.Projects)

# Each project left out, by its folder name (exactly, then without regard to
# case) or by its path. A value that names no project stops the restore
# before anything is written: a typo must not pass for a choice.
$leftOut = [System.Collections.Generic.List[string]]::new()
$findProject = {
    param([string]$Want)
    $hit = @($projects | Where-Object { $_.Dir -ceq $Want })
    if (-not $hit) { $hit = @($projects | Where-Object { $_.Dir -eq $Want }) }
    if (-not $hit) {
        $key = Get-ClaudExtPathKey $Want
        if ($key) { $hit = @($projects | Where-Object { $_.Path -and (Get-ClaudExtPathKey $_.Path) -ceq $key }) }
    }
    $hit
}
foreach ($value in @($ExcludeProject | Where-Object { $_ })) {
    # A whole value first: a path may hold a ',' or ';' of its own. pwsh -File
    # hands the script 'a,b' as one string, whatever shell typed it.
    $parts = if (@(& $findProject $value.Trim()).Count -gt 0) { @($value.Trim()) }
             else { @($value -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    foreach ($want in $parts) {
        $hit = @(& $findProject $want)
        if ($hit.Count -eq 0) { throw "Not a project in this archive: $want. Run with -DryRun to list them." }
        if ($hit.Count -gt 1) { throw "More than one project matches $want; name it by its folder: $(($hit | ForEach-Object Dir) -join ', ')" }
        if (-not $leftOut.Contains($hit[0].Dir)) { $leftOut.Add($hit[0].Dir) }
    }
}

if ($DryRun -or $leftOut.Count -gt 0) {
    Write-Host ''
    $outNote = if ($leftOut.Count -gt 0) { ", $($leftOut.Count) left out" } else { '' }
    Write-Host "Projects in the archive ($($projects.Count)$outNote):"
    foreach ($p in $projects) {
        $name = if ($p.Path) { $p.Path } else { "$($p.Dir) (path not recorded)" }
        $what = if ($p.Sessions) { "$($p.Sessions) session(s)" } else { 'memory only' }
        $when = if ($p.LastUsed) { ([datetime]$p.LastUsed).ToLocalTime().ToString('yyyy-MM-dd') } else { '' }
        $mark = if ($leftOut.Contains($p.Dir)) { '  - left out' } else { '' }
        Write-Host ('    {0}  [{1}, {2:N1} MB{3}]{4}' -f $name, $what, ($p.Bytes / 1MB), $(if ($when) { ", $when" } else { '' }), $mark) `
                   -ForegroundColor $(if ($mark) { 'DarkGray' } else { 'Gray' })
    }
}

if ($mappingTable.Data.RemapNeeded) {
    Write-Host ''
    Write-Host 'Home directory changed. Path mapping required.' -ForegroundColor Yellow
}
elseif ($table.Count -eq 0) {
    Write-Host 'Home directories match - no remapping needed.' -ForegroundColor Green
}
else {
    Write-Host ''
    Write-Host 'Home directories match. These folders are outside it:'
}

if ($table.Count -gt 0) {
    $resolved = @($table | Where-Object Resolved)
    if ($resolved.Count -gt 0) {
        Write-Host ''
        Write-Host '  Resolved automatically:'
        foreach ($e in $resolved) {
            Write-Host "    $($e.From)"
            Write-Host "      -> $($e.To)"
            $mapping[$e.From] = $e.To
        }
    }

    # A folder the archive names itself is asked about even when the home did
    # not change: the archive alone never picks where files are written. A
    # left-out project's paths are not asked about.
    $unresolved = @($table | Where-Object { -not $_.Resolved -and -not ($_.Owner -and $leftOut.Contains($_.Owner)) })
    if ($unresolved.Count -gt 0) {
        Write-Host ''
        Write-Host '  Outside the home, so not inferred - where does each one live now?' -ForegroundColor Yellow
        foreach ($e in $unresolved) {
            Write-Host ''
            if ($e.Kind -eq 'auto-memory') { Write-Host '    Auto memory folder, where the archive says it was:' -ForegroundColor Cyan }
            Write-Host "    $($e.From)"
            # A dry run shows what a restore would ask, and asks nothing.
            if ($DryRun -and -not $Yes) {
                if ($e.Suggested -and $e.Suggested -ceq $e.From) { Write-Host '      a restore suggests keeping it: that folder is on this machine too' }
                elseif ($e.Suggested) { Write-Host "      a restore suggests $($e.Suggested)" }
                else { Write-Host '      a restore will ask' }
                continue
            }
            # A path kept where it was maps to itself, so a mapping of its
            # parent cannot carry it along.
            if ($Yes) {
                if ($e.Suggested) {
                    if ($e.Suggested -ceq $e.From) { Write-Host '      kept: that folder is on this machine too' }
                    else { Write-Host "      -> $($e.Suggested) (the home mapping; -Yes was given)" -ForegroundColor Yellow }
                    $mapping[$e.From] = $e.Suggested
                }
                elseif ($e.Kind -eq 'auto-memory') {
                    # The archive alone never picks where files are written.
                    Write-Host '      not restored: only the archive says where it goes. Run without -Yes to choose.' -ForegroundColor Yellow
                }
                else {
                    Write-Host '      kept as it was (-Yes was given, so nothing is guessed)' -ForegroundColor Yellow
                    $mapping[$e.From] = $e.From
                }
                continue
            }
            $prompt = if ($e.Suggested -and $e.Suggested -ceq $e.From) { '      New full path (Enter keeps it: that folder is on this machine too)' }
                      elseif ($e.Suggested) { "      New full path (Enter takes $($e.Suggested), '-' keeps the old path)" }
                      else { '      New full path (blank keeps the old path as it is)' }
            while ($true) {
                $answer = ([string](Read-Host $prompt)).Trim()
                if (-not $answer -and $e.Suggested) { $answer = $e.Suggested }
                if (-not $answer -or $answer -eq '-') { $mapping[$e.From] = $e.From; break }
                # The same check and the same normalising the GUI's answers
                # get: a drive root keeps its separator, '..' and doubled
                # separators are resolved.
                try {
                    $checked = ConvertTo-RestoreMapping -Mapping @{ ($e.From) = $answer }
                    $mapping[$e.From] = @($checked.Values)[0]
                    break
                }
                catch { Write-Host '      That is not a full path, e.g. D:\Work\project. Try again.' -ForegroundColor Yellow }
            }
        }
    }

    Write-Host ''
    $moving = @($mapping.Keys | Where-Object { $mapping[$_] -cne $_ }).Count
    Write-Host "$moving mappings will be applied."
    if (-not $Yes -and -not $DryRun) {
        $confirm = Read-Host 'Proceed? (yes/no)'
        if ($confirm -ne 'yes') {
            Write-Host 'Aborted, nothing was written.' -ForegroundColor Yellow
            exit 1
        }
    }
}

$oldSessions = [int](($projects | Where-Object { -not $leftOut.Contains($_.Dir) } | Measure-Object -Property OldSessions -Sum).Sum)
$losingHere = if ($TargetRoot) { 0 } else { [int]$mappingTable.Data.LosingHere }
$shortensFrom = if ($TargetRoot) { 0 } else { [int]$mappingTable.Data.ShortensFrom }
if ($oldSessions + $losingHere + $shortensFrom -gt 0) {
    $period = $mappingTable.Data.Retention.Days
    Write-Host ''
    if ($oldSessions -gt 0) { Write-Host "$oldSessions session(s) were last used more than $period days ago. Claude Code deletes such sessions when it starts." -ForegroundColor Yellow }
    if ($shortensFrom -gt 0) { Write-Host "This machine keeps sessions for $shortensFrom days, the archived settings for $period." -ForegroundColor Yellow }
    if ($losingHere -gt 0) { Write-Host "That would cost $losingHere session(s) already here at the next start." -ForegroundColor Yellow }
    if (-not $KeepOldSessions -and -not $Yes -and -not $DryRun) {
        $KeepOldSessions = (Read-Host 'Keep them, by raising cleanupPeriodDays in settings.json? (yes/no)') -eq 'yes'
    }
    elseif (-not $KeepOldSessions) { Write-Host 'Add -KeepOldSessions to keep them.' -ForegroundColor Yellow }
}

if ($DryRun) {
    Write-Host ''
    Write-Host 'Dry run: stopping before any file is written.' -ForegroundColor Yellow
    exit 0
}

if (-not $TargetRoot -and (Test-ClaudeRunning)) {
    Write-Host ''
    Write-Host 'Claude is running. Close every Claude Code session and the Claude app before restoring:' -ForegroundColor Yellow
    Write-Host 'a running Claude writes ~/.claude.json back when it exits, over the restored project records.' -ForegroundColor Yellow
    if (-not $Yes) {
        $confirm = Read-Host 'Restore anyway? (yes/no)'
        if ($confirm -ne 'yes') {
            Write-Host 'Aborted, nothing was written.' -ForegroundColor Yellow
            exit 1
        }
    }
}

Write-Host ''
Write-Host 'Restoring...' -ForegroundColor Cyan

$onStep = {
    param($Phase, $Message, $Level)
    $colour = if ($Level -eq 'warn') { 'Yellow' } else { 'Gray' }
    Write-Host "  $Message" -ForegroundColor $colour
}

$restoreArgs = @{
    Archive = $Archive; Mapping = $mapping; ManifestPath = $ManifestPath
    ClaudeDir = $ClaudeDir; TargetRoot = $TargetRoot; OnStep = $onStep
    ExcludeProject = @($leftOut)
    KeepOldSessions = $KeepOldSessions
}
if ($WorkDir) { $restoreArgs.WorkDir = $WorkDir }
$result = Invoke-ClaudExtRestore @restoreArgs

Write-Host ''
if ($result.AllMatched) {
    Write-Host 'All source counts match the manifest.' -ForegroundColor Green
}
else {
    Write-Host 'RESTORE INCOMPLETE:' -ForegroundColor Red
    foreach ($m in $result.Mismatches) {
        Write-Host "  $($m.Id): expected $($m.Expected), restored $($m.Actual)" -ForegroundColor Red
    }
    if (@($result.Damaged).Count -gt 0) {
        Write-Host "  $(@($result.Damaged).Count) file(s) are damaged inside the archive itself. Try another copy of it." -ForegroundColor Red
    }
}
if ($result.SessionsAtRisk -gt 0) {
    Write-Host ''
    Write-Host "Before you start Claude Code: it would delete $($result.SessionsAtRisk) of the restored sessions (see the warning above)." -ForegroundColor Yellow
}

if ($result.ReplacedCount -gt 0) {
    Write-Host ''
    Write-Host "$($result.ReplacedCount) file(s) that were already here are kept in:" -ForegroundColor Yellow
    Write-Host "  $($result.ReplacedDir)"
}

if ($result.InventoryPath -and (Test-Path -LiteralPath $result.InventoryPath)) {
    # Reported, never copied elsewhere. Writing into the user's Desktop or any
    # other directory they did not name is not this tool's business.
    Write-Host ''
    Write-Host "Installed-software list: $($result.InventoryPath)"
}
else {
    Write-Host ''
    Write-Host 'Installed-software list: INVENTORY.md inside the archive.'
}

Write-Host ''
Write-Host 'Next steps:'
Write-Host '  1. Start Claude Code - it reinstalls plugins from settings.json.'
Write-Host '  2. Run /login to restore authentication (credentials are not backed up by design).'
Write-Host '  3. Open one of your projects and check that its memory came back:'
Write-Host '     ~/.claude/projects/<encoded path>/memory/'

if (-not $result.AllMatched) { exit 1 }
