# The backup and restore sequences, in one place. extract.ps1, import.ps1 and
# the GUI jobs all call these, so the CLI and the browser cannot drift apart.
#
# Progress is optional: pass a synchronized hashtable and the operation reports
# into it, or omit it and the operation runs silently. Callers that want console
# output subscribe by passing a -OnStep scriptblock.

# Roughly how much of the wall-clock each phase takes on a home of a few
# gigabytes. Only the proportions matter. Without weights the bar followed file
# counts alone, reached the end during the copy, and sat there through the
# archive — which on a large home is the longest wait of all.
$script:BackupPlan = [ordered]@{
    measure = 6; paths = 2; copy = 36; inventory = 5; archive = 36; verify = 12; finish = 3
}
$script:RestorePlan = [ordered]@{
    verify = 3; extract = 40; restore = 52; compare = 5
}

function Write-OperationStep {
    param(
        $Progress,
        [scriptblock]$OnStep,
        [System.Collections.Specialized.OrderedDictionary]$Plan,
        [string]$Phase,
        # Omitted for updates that only move the bar, so the log gets one line
        # per piece of work rather than one per file.
        [string]$Message,
        # How far through this phase, from 0 to 1.
        [double]$Fraction = 0,
        # 'warn' for a line that reports a problem the operation carries on past.
        [ValidateSet('info', 'warn')][string]$Level = 'info'
    )

    if ($Progress) {
        $Progress.Phase = $Phase

        if ($Plan) {
            $keys = @($Plan.Keys)
            $index = [array]::IndexOf($keys, $Phase)
            if ($Phase -eq 'done') {
                $Progress.Steps = $keys.Count
                $Progress.Step = $keys.Count
                $Progress.Percent = 100
            }
            elseif ($index -ge 0) {
                $sum = ($Plan.Values | Measure-Object -Sum).Sum
                $before = 0
                for ($i = 0; $i -lt $index; $i++) { $before += $Plan[$keys[$i]] }
                $clamped = [math]::Min(1.0, [math]::Max(0.0, $Fraction))
                $percent = [int][math]::Floor(100 * ($before + $Plan[$Phase] * $clamped) / $sum)

                $Progress.Steps = $keys.Count
                if ($index + 1 -gt $Progress.Step) { $Progress.Step = $index + 1 }
                # Never backwards, and never full before the work is: a bar
                # that retreats or sits at 100% reads as something gone wrong.
                if ($percent -gt $Progress.Percent) { $Progress.Percent = [math]::Min(99, $percent) }
            }
        }

        if ($Message) {
            $Progress.Message = $Message
            # Built in a list, not with '$existing + $Message': assigning an
            # if-expression unrolls a one-line array into a bare string, and
            # '+' then concatenated the second message onto the first.
            $log = [System.Collections.Generic.List[object]]::new()
            if ($Progress.Log) { foreach ($line in $Progress.Log) { $log.Add($line) } }
            # The level lets the page mark a line that reports a problem as a
            # warning, instead of stamping it [OK] like every other line.
            $log.Add([pscustomobject]@{ Text = $Message; Level = $Level })
            # Replaced rather than appended in place, so a poll reading the
            # array from the listener thread never sees it mid-change.
            $Progress.Log = $log.ToArray()
        }
    }
    if ($OnStep -and $Message) { & $OnStep $Phase $Message $Level }
}

function Invoke-ClaudExtBackup {
    <#
    .SYNOPSIS
        Collects the selected sources into a verified archive.
    .DESCRIPTION
        The whole extract sequence: measure, gather project paths, copy the
        sources, build the inventory, write MANIFEST.json, zip, read every file
        in the archive back and compare it, and place a copy of ClaudExt beside
        the archive so the backup can be read on a machine that has been wiped.

        Refused before anything is copied when the destination plainly has no
        room for it.

        The manifest records what was staged, not what was measured beforehand.
        Claude Code keeps writing while this runs; counts taken before the copy
        would disagree with the archive and a perfect restore would be reported
        as incomplete.

        Every archive gets a name of its own, down to the minute, so a quick
        backup of a few sources never replaces a full one taken earlier the
        same day. The staging copy is removed whether the run succeeds or not.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Destination,
        [string[]]$SourceIds,
        [string]$ManifestPath,
        [string]$ToolRoot,
        $Progress,
        [scriptblock]$OnStep,
        [switch]$KeepStaging,
        # Where Claude Code keeps its files. Omitted, it is detected.
        [AllowEmptyString()][string]$ClaudeDir
    )

    $Destination = Resolve-ClaudExtFullPath $Destination
    $manifest = if ($ManifestPath) { Get-ClaudExtManifest -ManifestPath $ManifestPath -ClaudeDir $ClaudeDir -Backup }
                else { Get-ClaudExtManifest -ClaudeDir $ClaudeDir -Backup }

    # Nothing to read is nothing to back up. Finishing with an empty archive
    # and 'Backup complete' is the worst way to find that out.
    if (-not (Test-Path -LiteralPath $manifest.ClaudeDir -PathType Container)) {
        throw "Claude folder not found: $($manifest.ClaudeDir)"
    }

    $selected = if ($SourceIds -and $SourceIds.Count -gt 0) {
        @($manifest.Sources | Where-Object { $SourceIds -contains $_.Id })
    } else {
        @($manifest.Sources | Where-Object { $_.Type -notin @('skip', 'report') })
    }
    $measurable = @($selected | Where-Object { $_.Type -notin @('skip', 'report') })

    # A destination inside what is being copied would copy the staging folder
    # into itself while it grows.
    foreach ($inside in @($manifest.ClaudeDir) + @($measurable | Where-Object { $_.Path -and (Test-Path -LiteralPath $_.Path -PathType Container) } | ForEach-Object Path)) {
        if (Test-PathWithinRoot -Path $Destination -Root $inside) {
            throw "The backup cannot go inside a folder it is backing up: $inside"
        }
    }

    # Local time, to the minute: the name is what a person picks an archive
    # by. Two runs in the same minute still get two names.
    $hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [System.Net.Dns]::GetHostName() }
    $stamp = (Get-Date).ToString('yyyy-MM-dd-HHmm')
    $name = "claude-backup-$hostName-$stamp"
    for ($n = 2; (Test-Path -LiteralPath (Join-Path $Destination "$name.zip")) -or
                 (Test-Path -LiteralPath (Join-Path $Destination "staging-$($name.Substring(14))")); $n++) {
        $name = "claude-backup-$hostName-$stamp-$n"
    }
    $archivePath = Join-Path $Destination "$name.zip"
    $stage = Join-Path $Destination "staging-$($name.Substring(14))"

    # The callbacks below are invoked from inside Copy-Source and the archive
    # functions; they still see $step, $bytesBefore and $totalBytes because
    # PowerShell resolves variables up the call stack.
    $step = @{ Progress = $Progress; OnStep = $OnStep; Plan = $script:BackupPlan }
    $warnings = [System.Collections.Generic.List[string]]::new()
    $warn = {
        param($Phase, $Message)
        $warnings.Add($Message)
        Write-OperationStep @step -Phase $Phase -Level 'warn' -Message $Message
    }

    Write-OperationStep @step -Phase 'measure' -Message 'Measuring Sources'
    foreach ($note in $manifest.Notes) { & $warn 'measure' $note }
    $measured = 0
    $measurements = @{}
    foreach ($s in $measurable) {
        $stat = Get-SourceStat -Path $s.Path -Exclude $s.Exclude -ExcludeTop $s.ExcludeTop -Include $s.Include
        $measurements[$s.Id] = $stat
        $measured++
        Write-OperationStep @step -Phase 'measure' -Fraction ($measured / $measurable.Count) `
            -Message ("{0}: {1:N0} Files, {2:N1} MB" -f $s.Label, $stat.FileCount, ($stat.ByteCount / 1MB))
    }

    # An existing folder can still be the wrong one: a typo that lands on D:\
    # or on the home itself. When none of the selected sources that live in
    # the Claude folder are there, there is nothing worth an archive — only a
    # manifest and an inventory under 'Backup Complete'.
    $insideClaude = @($measurable | Where-Object {
        -not $_.CatchAll -and $_.Path -and (Test-PathWithinRoot -Path $_.Path -Root $manifest.ClaudeDir)
    })
    if ($insideClaude.Count -gt 0 -and -not ($insideClaude | Where-Object { Test-Path -LiteralPath $_.Path })) {
        throw "Nothing to back up in $($manifest.ClaudeDir): none of the selected sources are there."
    }

    Write-OperationStep @step -Phase 'paths' -Message 'Collecting Project Paths'
    $projectsRoot = Join-Path $manifest.ClaudeDir 'projects'
    $pathWarnings = @()
    $transcripts = @($manifest.Sources | Where-Object Id -eq 'transcripts') | Select-Object -First 1
    $leftOut = if ($transcripts) { @($transcripts.ExcludeTop) } else { @() }
    $projectPaths = @(Get-ProjectPaths -ProjectsRoot $projectsRoot -ClaudeJsonPath $manifest.ClaudeJson -ExcludeTop $leftOut `
                                       -WarningVariable pathWarnings -WarningAction SilentlyContinue)
    foreach ($w in $pathWarnings) { & $warn 'paths' ([string]$w.Message) }
    $projectDirs = Get-ProjectDirectoryMap -ProjectsRoot $projectsRoot -ProjectPaths $projectPaths
    $plugins = @(Get-ChildItem -LiteralPath $projectsRoot -Directory -Force -ErrorAction SilentlyContinue |
                 Where-Object { $name = $_.Name; @($leftOut | Where-Object { $name -like $_ }).Count -gt 0 } | ForEach-Object Name)
    if ($plugins.Count -gt 0) {
        Write-OperationStep @step -Phase 'paths' -Message "Left Out, The claude-mem Plugin's Own Sessions: $(@($plugins | Select-Object -First 3) -join ', ')$(if ($plugins.Count -gt 3) { " And $($plugins.Count - 3) More" })"
    }

    # Whose home the records were written under. For this machine's own
    # Claude folder, this machine's. For another machine's, the one its
    # records name — the restore maps paths from there.
    $origin = @{}
    if ($manifest.Foreign) {
        $recordedHome = Get-ClaudExtRecordedHome -ProjectPaths $projectPaths -DiskHome $manifest.DiskHome
        $sourceHome = if ($recordedHome) { $recordedHome }
                      elseif ($manifest.DiskHome) { $manifest.DiskHome }
                      else { Split-Path -Parent $manifest.ClaudeDir }
        $separator = if ($sourceHome.Contains('/') -and -not $sourceHome.Contains('\')) { '/' } else { '\' }
        $origin = @{
            SourceHome        = $sourceHome
            SourceUser        = Split-Path -Leaf $sourceHome
            SourceHost        = ''
            # As that machine named it: where its records point.
            SourceClaudeDir   = if ($manifest.DiskHome) { $sourceHome.TrimEnd('\', '/') + $separator + '.claude' } else { $manifest.ClaudeDir }
            ClaudeCodeVersion = if ($manifest.DiskHome) { Get-ClaudeCodeVersion -AppData (Join-Path $manifest.DiskHome 'AppData' 'Roaming') } else { '' }
        }
        # Where each source was read from, as that machine named it: an
        # auto memory folder is restored to its recorded path.
        if ($manifest.DiskHome) { $origin.DiskHome = $manifest.DiskHome }
        $how = if ($recordedHome) { 'as its records name it' } else { 'guessed from where the folder sits; its records name no home' }
        Write-OperationStep @step -Phase 'paths' -Level $(if ($recordedHome) { 'info' } else { 'warn' }) `
            -Message "Not This Machine's Claude Folder: Its Home Was $sourceHome ($how)"
        if (-not $recordedHome) { $warnings.Add("The old home was guessed as $sourceHome; the records name no home.") }
    }

    $totalBytes = [math]::Max(1L, [long](@($measurements.Values) | Measure-Object -Property ByteCount -Sum).Sum)
    # A plain copy of everything first, then the archive beside it, which for
    # sessions comes to about 40% of that.
    $room = Test-ClaudExtRoom -Needs @(@{ Path = $Destination; Sure = $totalBytes; Likely = [long]($totalBytes * 1.5) })
    if ($room.Problem) { throw "$($room.Problem) Nothing was written." }
    if ($room.Warning) { & $warn 'paths' $room.Warning }
    $bytesBefore = 0L
    $onFile = {
        param($files, $bytes)
        Write-OperationStep @step -Phase 'copy' -Fraction (($bytesBefore + $bytes) / $totalBytes)
    }
    $skipped = [System.Collections.Generic.List[string]]::new()
    $withheld = [System.Collections.Generic.List[string]]::new()
    # The checksum of each file as it was read from its source, by where its
    # copy sits. What the backup rewrites on the way is listed without one, so
    # it is still missed when it goes missing.
    $checksums = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
    $done = $false

    try {
        # Staging is created only now, once there is something to put in it, so
        # a backup refused above leaves nothing behind in the destination.
        New-Item -ItemType Directory -Path $stage -Force | Out-Null

        # Bytes, not files: a transcript can be megabytes and a skill a few
        # hundred bytes, so counting files would race through the small
        # sources and crawl through the large one.
        $stats = foreach ($s in $measurable) {
            $measuredStat = $measurements[$s.Id]
            Write-OperationStep @step -Phase 'copy' -Fraction ($bytesBefore / $totalBytes) `
                -Message ("Copying {0} ({1:N0} Files)" -f $s.Label, $measuredStat.FileCount)
            $stagedDir = Join-Path $stage 'claude' $s.Id
            $outcome = @{ Found = $false; IsFile = $false }

            if ($s.Type -eq 'merge') {
                # Only what a restore merges. The rest of the file is this
                # machine's identity, and an API key can be among it.
                if ($s.Path -and (Test-Path -LiteralPath $s.Path -PathType Leaf)) {
                    $outcome = @{ Found = $true; IsFile = $true }
                    try {
                        $merged = Join-Path $stagedDir (Split-Path -Leaf $s.Path)
                        $null = Export-JsonPortableKeys -SourcePath $s.Path -PortableKeys $s.PortableKeys -DestinationPath $merged
                        $checksums[$merged] = $null
                    }
                    catch { & $warn 'copy' "$($s.Label) not backed up: $($_.Exception.Message)" }
                }
            }
            else {
                $null = Copy-Source -Path $s.Path -TargetDir $stagedDir -Exclude $s.Exclude -ExcludeTop $s.ExcludeTop `
                                    -OnFile $onFile -Skipped $skipped -Outcome $outcome -Include $s.Include -Withheld $withheld `
                                    -Checksums $checksums
                if ($s.KeepKeys) {
                    # A record that cannot be read cannot be cleaned, so it
                    # does not go into an archive nobody has encrypted.
                    $elsewhere = 0
                    $inside = $stagedDir + [System.IO.Path]::DirectorySeparatorChar
                    foreach ($record in @($checksums.Keys | Where-Object { $_.StartsWith($inside, [System.StringComparison]::Ordinal) })) {
                        $checksums[$record] = $null
                        # Taken away already: the count below names it.
                        if (-not [System.IO.File]::Exists($record)) { continue }
                        $keep = $false
                        try { $keep = ConvertTo-ClaudExtPortableRecord -Path $record -KeepKeys $s.KeepKeys; if (-not $keep) { $elsewhere++ } }
                        catch { $skipped.Add("$(Split-Path -Leaf $record) ($($_.Exception.Message))") }
                        if (-not $keep) {
                            $checksums.Remove($record)
                            Remove-Item -LiteralPath $record -Force -ErrorAction SilentlyContinue
                        }
                    }
                    if ($elsewhere -gt 0) {
                        Write-OperationStep @step -Phase 'copy' -Message "$($s.Label): $elsewhere Session(s) On Another Computer Left Out"
                    }
                }
            }
            $bytesBefore += $measuredStat.ByteCount

            # What went into the archive, counted where it now sits, and what
            # the source was at the moment it was copied.
            $staged = Get-SourceStat -Path $stagedDir
            [pscustomobject]@{
                Id = $s.Id; Type = $s.Type; Path = $s.Path; Found = $outcome.Found
                IsFile = $outcome.IsFile; FileCount = $staged.FileCount; ByteCount = $staged.ByteCount
            }
        }
        if ($skipped.Count -gt 0) {
            $shown = @($skipped | Select-Object -First 5) -join '; '
            $more = if ($skipped.Count -gt 5) { " and $($skipped.Count - 5) more" } else { '' }
            & $warn 'copy' "$($skipped.Count) Item(s) Could Not Be Copied: $shown$more"
        }
        if ($withheld.Count -gt 0) {
            Write-OperationStep @step -Phase 'copy' -Fraction 1 `
                -Message "$($withheld.Count) Item(s) Left Out As Possible Secrets, Listed In INVENTORY.md"
        }

        Write-OperationStep @step -Phase 'inventory' -Message 'Building Inventory'
        $inv = New-InventoryReport -OutputPath (Join-Path $stage 'INVENTORY.md') -ClaudeDir $manifest.ClaudeDir `
                                   -PluginsOnly:$manifest.Foreign -Withheld $withheld.ToArray()

        # Counted once more, now that the slow part is over: a virus scanner on
        # the backup drive can take a copy away after it was made. The archive
        # would then hold less than was copied, and agree with itself.
        $gone = [System.Collections.Generic.List[string]]::new()
        foreach ($copy in @($checksums.Keys)) {
            if ([System.IO.File]::Exists($copy)) { continue }
            $gone.Add($copy.Substring($stage.Length).TrimStart('\', '/'))
            $checksums.Remove($copy)
        }
        foreach ($stat in @($stats)) {
            $now = Get-SourceStat -Path (Join-Path $stage 'claude' $stat.Id)
            if ($now.FileCount -lt $stat.FileCount -and -not ($gone | Where-Object { $_ -like "claude?$($stat.Id)?*" })) {
                $gone.Add("$($stat.FileCount - $now.FileCount) file(s) of $($stat.Label ?? $stat.Id)")
            }
            $stat.FileCount = $now.FileCount
            $stat.ByteCount = $now.ByteCount
        }
        $reportGone = {
            param($Names)
            foreach ($n in $Names) { $skipped.Add("$n (taken away after it was copied)") }
            $shown = @($Names | Select-Object -First 5) -join '; '
            $more = if (@($Names).Count -gt 5) { " and $(@($Names).Count - 5) more" } else { '' }
            & $warn 'inventory' "$(@($Names).Count) Copied File(s) Disappeared From The Backup Drive And Are Not In The Archive: $shown$more. A Virus Scanner Is The Usual Reason; Let It Leave The Backup Folder Alone And Back Up Again."
        }
        if ($gone.Count -gt 0) { & $reportGone $gone }

        New-BackupManifestFile -StageDir $stage -Manifest $manifest -SourceStats @($stats) `
                               -ProjectPaths $projectPaths -ProjectDirs $projectDirs @origin | Out-Null

        Write-OperationStep @step -Phase 'archive' -Message 'Creating Archive'
        $onArchive = { param($fraction) Write-OperationStep @step -Phase 'archive' -Fraction $fraction }
        $archive = New-BackupArchive -SourceDir $stage -ArchivePath $archivePath -OnProgress $onArchive

        Write-OperationStep @step -Phase 'verify' -Message 'Verifying Archive'
        $onVerify = { param($fraction) Write-OperationStep @step -Phase 'verify' -Fraction $fraction }
        $expected = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
        foreach ($copy in $checksums.Keys) { $expected[$copy.Substring($stage.Length).TrimStart('\', '/').Replace('\', '/')] = $checksums[$copy] }
        [ClaudExt.Integrity]::ForgetCached($archivePath)
        $check = Test-BackupArchive -ArchivePath $archivePath -Content -Expected $expected -OnProgress $onVerify
        $fault = if (-not $check.Valid) { $check.Error }
                 elseif ($check.EntryCount -ne $archive.FileCount) { "it holds $($check.EntryCount) files but was made from $($archive.FileCount)." }
                 elseif ($check.Damaged.Count -gt 0) {
                     "$($check.Damaged.Count) file(s) did not read back as they were written: $(@($check.Damaged | Select-Object -First 3) -join ', '). The drive may be failing; try another one."
                 }
        if ($fault) {
            # Under its own name it would pass for a backup.
            try { Remove-Item -LiteralPath $archivePath -Force } catch { }
            throw "The archive failed its check and was removed: $fault"
        }
        if ($check.Missing.Count -gt 0) { & $reportGone $check.Missing }
        $done = $true
    }
    finally {
        # On failure too: gigabytes of plain copies, ~/.claude.json's project
        # records among them, must not be left on the backup drive.
        if (-not $KeepStaging -and (Test-Path -LiteralPath $stage)) {
            if ($done) { Write-OperationStep @step -Phase 'finish' -Message 'Removing Staging Folder' }
            try { Remove-Item -LiteralPath $stage -Recurse -Force }
            catch { if ($done) { & $warn 'finish' "Staging folder could not be removed: $stage" } }
        }
    }

    # Without the tool beside it the archive is unreadable after a reinstall,
    # so the copy is checked, created or brought in line, and verified. A copy
    # that cannot be verified does not fail the backup — the archive itself was
    # verified above — but the result says so.
    $tool = $null
    if ($ToolRoot -and (Test-Path -LiteralPath $ToolRoot)) {
        Write-OperationStep @step -Phase 'finish' -Fraction 0.5 -Message 'Checking The ClaudExt Tool Beside The Archive'
        try { $tool = Sync-ClaudExtTool -ToolRoot $ToolRoot -Destination $Destination }
        catch {
            # A locked file or a read-only drive. The archive is already
            # verified, so this is reported, not turned into a failed backup.
            $tool = [pscustomobject]@{
                Action = 'none'; Verified = $false; Files = 0; Changed = 0; IsSelf = $false
                Path = [System.IO.Path]::Combine($Destination, 'claudext-tool')
                Problems = @($_.Exception.Message)
            }
        }
        if ($tool.Verified) {
            $verdict = if ($tool.Action -eq 'created') { "ClaudExt Tool Created ($($tool.Files) Files, Verified)" }
                       elseif ($tool.Action -eq 'refreshed') { "ClaudExt Tool Brought Up To Date ($($tool.Changed) Files, Verified)" }
                       else { "ClaudExt Tool Already Up To Date ($($tool.Files) Files)" }
            Write-OperationStep @step -Phase 'finish' -Fraction 0.9 -Message $verdict
        }
        else {
            & $warn 'finish' "ClaudExt Tool Could Not Be Verified: $(@($tool.Problems)[0..4] -join ', ')"
        }
    }

    Write-OperationStep @step -Phase 'done' -Message 'Backup Complete'

    [pscustomobject]@{
        ArchivePath  = $archivePath
        Bytes        = $archive.Bytes
        EntryCount   = $archive.EntryCount
        ProjectPaths = @($projectPaths)
        ProgramCount = $inv.ProgramCount
        PluginCount  = $inv.PluginCount
        ToolFiles    = if ($tool) { $tool.Files } else { 0 }
        Tool         = $tool
        Skipped      = @($skipped)
        Withheld     = @($withheld)
        Warnings     = @($warnings)
        SourceHome   = if ($origin.SourceHome) { $origin.SourceHome } else { Get-UserHome }
        Sources      = @($stats)
    }
}

function Resolve-RestoreTarget {
    <#
    .SYNOPSIS
        Redirects a restore destination into an alternative root.
    .DESCRIPTION
        Given a root, that folder behaves as a stand-in home: ~/.claude/skills
        becomes <root>/.claude/skills. A path outside the home keeps its drive
        as the first folder — D:\claude-config\projects becomes
        <root>\D\claude-config\projects — so nothing collides and nothing can
        resolve back out of the root.

        This is what makes a full-scale rehearsal possible — and it is also
        useful on its own, for opening an archive to look inside it without
        overwriting the machine you are sitting at.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyString()][string]$TargetRoot
    )

    if ([string]::IsNullOrWhiteSpace($TargetRoot)) { return $Path }

    # Both sides normalised first. Compared as raw strings, a path with '..' in
    # it counted as under the home and was joined, '..' and all, onto the root —
    # writing outside the folder that was promised to hold everything. And a
    # boundary is required, or 'C:\Users\ada.000' counted as under 'C:\Users\ada'.
    $root = Get-ClaudExtTrimmedPath ([System.IO.Path]::GetFullPath($TargetRoot))
    $relative = Get-RestoreRelativePath -Path $Path
    $resolved = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $relative))

    if (-not (Test-PathWithinRoot -Path $resolved -Root $root)) {
        throw "Refusing to write outside the chosen folder: $resolved"
    }
    return $resolved
}

function Initialize-ClaudExtWorkDir {
    <#
    .SYNOPSIS
        Empties and prepares the folder an archive is extracted into.
    .DESCRIPTION
        The folder is deleted recursively before each restore, so it has to be
        one ClaudExt made. A marker file says so; a folder without it is emptied
        only when it is the default work folder ClaudExt chose itself. Anything
        else that already holds files is refused — a mistyped -WorkDir must
        never wipe a drive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Owned
    )

    $marker = Join-Path $Path '.claudext-workdir'
    if (Test-Path -LiteralPath $Path -PathType Leaf) { throw "The work folder is a file: $Path" }
    if (Test-Path -LiteralPath $Path) {
        $occupied = [bool](Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)
        if ($occupied -and -not $Owned -and -not (Test-Path -LiteralPath $marker)) {
            throw "The work folder $Path already holds files ClaudExt did not put there. Choose an empty folder."
        }
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    [System.IO.File]::WriteAllText($marker, 'ClaudExt extracts archives here and empties this folder before each restore.')
}

function Test-ClaudExtSameFile {
    # Same size and same bytes. Size first: it settles almost every case
    # without reading anything.
    param([string]$A, [string]$B)
    $x = [System.IO.FileInfo]::new($A); $y = [System.IO.FileInfo]::new($B)
    if ($x.Length -ne $y.Length) { return $false }
    return (Get-FileHash -LiteralPath $A -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $B -Algorithm SHA256).Hash
}

function Get-ArchiveExtraSource {
    <#
    .SYNOPSIS
        The sources an archive declares that no manifest here defines, which a
        restore may still put back: only an auto memory folder.
    .DESCRIPTION
        A custom auto memory folder exists only in the settings of the machine
        that made the archive, so its place comes from MANIFEST.json. Any other
        id there is not trusted with a destination: an archive could name any
        folder at all — the Startup folder, a PowerShell profile — and nothing
        would show it. Those come back under Refused.

        Each accepted source's recorded path is a path the person restoring
        has to see and decide on, like a project outside the old home, so the
        mapping step lists it (see Get-RestoreDecisionRows).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$BackupManifest,
        [string]$ManifestPath
    )

    $accepted = [System.Collections.Generic.List[object]]::new()
    $refused = [System.Collections.Generic.List[string]]::new()
    # The ids manifest.psd1 defines. 'auto-memory' is never one of them: it
    # appears only when some machine's settings.json names the folder.
    $defined = if ($ManifestPath) { Get-ClaudExtManifest -ManifestPath $ManifestPath } else { Get-ClaudExtManifest }
    $known = @($defined.Sources.Id | Where-Object { $_ -ne 'auto-memory' })
    foreach ($a in @($BackupManifest['sources'] | Where-Object { $_ })) {
        $id = [string]$a['id']
        if (-not $id -or $known -contains $id) { continue }
        if ([int]$a['files'] -le 0) { continue }
        $recorded = ([string]$a['path']).Trim()
        # A plain full path only: no '.' or '..' segment that could carry a
        # suggestion out of the home it seems to sit in.
        $qualified = [System.IO.Path]::IsPathFullyQualified($recorded) -or
                     ($recorded.StartsWith('/') -and -not $recorded.StartsWith('//'))
        $plain = $recorded -and $qualified -and $recorded -notmatch '(^|[\\/])\.{1,2}([\\/]|$)'
        if ($id -eq 'auto-memory' -and $plain -and -not [bool]$a['isFile']) {
            $accepted.Add([pscustomobject]@{ Id = $id; Label = 'Auto Memory Folder'; Path = $recorded })
        }
        else { $refused.Add($id) }
    }
    [pscustomobject]@{ Accepted = @($accepted); Refused = @($refused) }
}

function Get-RestoreDecisionRows {
    <#
    .SYNOPSIS
        The old-to-new path table a restore asks about.
    .DESCRIPTION
        Every recorded project path, rewritten for you when it sits under the
        old home and left to a person otherwise, plus the home itself. Paths
        that differ only in case, separator or a trailing separator are one
        folder and one row.

        A folder the archive names as a destination of its own — an auto
        memory folder — is always a row someone decides, even when the home
        did not change and even when it sits under the old home: the archive's
        word alone never picks where files are written. Kind says which rows
        those are ('auto-memory'; 'project' and 'home' for the rest), and
        Suggested what the home mapping would make of it.

        A project outside the home is asked about whether or not the home
        changed: the same user name on a new machine says nothing about its
        drives. When its folder is there on this machine, the old path is the
        suggestion.

        Owner names the archive's project folder a project row belongs to —
        its own, or the repository a worktree sits in — and is empty for the
        rest. A project left out of a restore needs no answer for its rows.

        The GUI's mapping step, import.ps1 and the check before a restore
        starts all read this one table.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$BackupManifest,
        [string]$ManifestPath,
        # The project folders the archive holds, as Get-ArchiveProjectList
        # names them. Given, only those can own a row.
        [string[]]$ArchiveDirs
    )

    $sourceHome = [string]$BackupManifest['sourceHome']
    $targetHome = Get-UserHome
    $remapNeeded = [bool]$sourceHome -and ($sourceHome -ne $targetHome)
    $homeKey = Get-ClaudExtPathKey $sourceHome

    # Archives written before the fix carry [null] when they had no projects.
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $projects = foreach ($p in @($BackupManifest['projectPaths'] | Where-Object { $_ })) {
        if ($seen.Add((Get-ClaudExtPathKey ([string]$p)))) { [string]$p }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $table = if ($remapNeeded) { @(New-PathMapping -SourceHome $sourceHome -TargetHome $targetHome -ProjectPaths @($projects)) }
             elseif ($sourceHome) {
                 @($projects | Where-Object { $_ -and -not (ConvertTo-MappedPath -Path $_ -Mapping @{ $sourceHome = $sourceHome }) } |
                   ForEach-Object { [pscustomobject]@{ From = $_; To = ''; Resolved = $false } })
             }
             else { @() }
    if (@($table).Count -gt 0) {
        $dirsArgs = @{ BackupManifest = $BackupManifest }
        if ($PSBoundParameters.ContainsKey('ArchiveDirs')) { $dirsArgs.ArchiveDirs = $ArchiveDirs }
        $owners = New-ClaudExtProjectIndex -ProjectDirs (Get-ArchiveProjectDirs @dirsArgs) -SourceHome $sourceHome
        foreach ($r in $table) {
            $kind = if ((Get-ClaudExtPathKey $r.From) -eq $homeKey) { 'home' } else { 'project' }
            $rows.Add([pscustomobject]@{
                From = $r.From; To = $r.To; Resolved = $r.Resolved
                Suggested = $(if (-not $r.Resolved -and (Test-ClaudExtFolderHere -Path $r.From)) { $r.From } else { '' })
                Kind = $kind
                Owner = $(if ($kind -eq 'project') { Find-ClaudExtProjectOwner -Index $owners -Path $r.From } else { '' })
            })
        }
    }

    $extras = Get-ArchiveExtraSource -BackupManifest $BackupManifest -ManifestPath $ManifestPath
    foreach ($e in $extras.Accepted) {
        $key = Get-ClaudExtPathKey $e.Path
        foreach ($same in @($rows | Where-Object { (Get-ClaudExtPathKey $_.From) -eq $key })) { [void]$rows.Remove($same) }
        # Only a suggestion that lands inside the new home: anything else is
        # for a person to type.
        $suggested = if ($remapNeeded) { ConvertTo-MappedPath -Path $e.Path -Mapping @{ $sourceHome = $targetHome } } else { $null }
        if ($suggested) {
            $suggested = Get-ClaudExtTrimmedPath ([System.IO.Path]::GetFullPath($suggested))
            $location = Get-ClaudeLocation
            if (-not (Test-PathWithinRoot -Path $suggested -Root $targetHome) -or
                (Test-ClaudExtMemoryDestination -Path $suggested -ClaudeDir $location.ConfigDir -Also @($location.ClaudeJson))) {
                $suggested = $null
            }
        }
        $rows.Add([pscustomobject]@{
            From = $e.Path; To = ''; Resolved = $false; Suggested = [string]$suggested; Kind = 'auto-memory'; Owner = ''
        })
    }

    [pscustomobject]@{
        SourceHome  = $sourceHome
        TargetHome  = $targetHome
        RemapNeeded = $remapNeeded
        Rows        = @($rows)
    }
}

function Test-ClaudExtFolderHere {
    <#
    .SYNOPSIS
        True when a path an archive recorded is a folder on this machine too.
    .DESCRIPTION
        Only a folder on a drive of this machine is looked for. The path comes
        out of an archive nobody has agreed to restore yet: asking about a
        share would make Windows sign in to whatever server it names, and a
        server that is gone keeps the question waiting for the better part of
        a minute. Windows reads a share in more spellings than '\\server', so
        what is allowed is named, not what is refused.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    if ($IsWindows) {
        if ($Path -notmatch '^[A-Za-z]:[\\/]') { return $false }
        try { if ([System.IO.DriveInfo]::new($Path.Substring(0, 1)).DriveType -eq 'Network') { return $false } } catch { return $false }
    }
    elseif ($Path -notmatch '^/[^/]') { return $false }
    return [System.IO.Directory]::Exists($Path)
}

function Test-ClaudExtMemoryDestination {
    <#
    .SYNOPSIS
        Why a folder may not receive an archive's auto memory, or '' when it
        may.
    .DESCRIPTION
        The last check before files the archive chose are written where the
        archive said, after a person confirmed the place. Refused: anything
        not a plain full path — device paths ('\\?\', '\\.\'), a stream after
        a colon, a share on this very machine ('\\localhost\C$') — the home or
        a folder holding it, the Claude folder or anything inside or around
        it, and the folders where a file runs by itself or changes how the
        machine behaves: start-up folders, every folder on PATH, SSH keys,
        PowerShell profiles, Windows and program folders.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ClaudeDir,
        # More places no memory may go: ~/.claude.json, say.
        [string[]]$Also = @()
    )

    $Path = $Path.Trim()
    if (-not [System.IO.Path]::IsPathFullyQualified($Path)) { return "$Path is not a full path" }
    # One spelling per place, so no other spelling can slip past the checks
    # below: no device prefix, no stream, and a share only on another machine.
    if ($Path -match '^[\\/]{2}[?.][\\/]') { return "$Path is a device path" }
    if ($Path.IndexOf(':', 2) -ge 0) { return "$Path names a stream, not a folder" }
    if ($Path -match '^[\\/]{2}(?<server>[^\\/]+)[\\/](?<share>[^\\/]+)') {
        $server = $Matches['server']; $share = $Matches['share']
        $thisMachine = @('localhost', '127.0.0.1', '::1', '[::1]', $env:COMPUTERNAME, [System.Net.Dns]::GetHostName()) | Where-Object { $_ }
        if ($share.EndsWith('$') -or $thisMachine -contains $server -or $server -match '^127\.') {
            return "$Path is a share of this machine's own disks"
        }
    }
    # Checked as spelled and as it really is: 'C:\Documents and Settings' is a
    # link to 'C:\Users', so a path through it can name the home.
    $real = Resolve-ClaudExtRealPath -Path $Path
    foreach ($candidate in @($Path, $real) | Select-Object -Unique) {
        $problem = Test-ClaudExtGuardedPath -Path $candidate -ClaudeDir $ClaudeDir -Also $Also
        if ($problem) { return $problem }
    }
    return ''
}

function Resolve-ClaudExtRealPath {
    <#
    .SYNOPSIS
        A path with every link along it that exists replaced by where it
        leads; the part that does not exist yet is kept as written.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { return $Path }
    $root = [System.IO.Path]::GetPathRoot($full)
    $current = $root
    $rest = @($full.Substring($root.Length).Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries))
    for ($i = 0; $i -lt $rest.Count; $i++) {
        $next = [System.IO.Path]::Combine($current, $rest[$i])
        $info = [System.IO.DirectoryInfo]::new($next)
        if (-not $info.Exists) { return [System.IO.Path]::Combine(@($next) + @($rest | Select-Object -Skip ($i + 1))) }
        try {
            $target = $info.ResolveLinkTarget($true)
            $current = if ($target) { $target.FullName } else { $next }
        }
        catch { $current = $next }
    }
    return $current
}

function Test-ClaudExtGuardedPath {
    # The checks of Test-ClaudExtMemoryDestination, for one spelling of a path.
    param([string]$Path, [string]$ClaudeDir, [string[]]$Also = @())

    $homeDir = Get-UserHome
    if (Test-PathWithinRoot -Path $homeDir -Root $Path) { return "$Path is the home or holds it" }
    if ((Test-PathWithinRoot -Path $ClaudeDir -Root $Path) -or (Test-PathWithinRoot -Path $Path -Root $ClaudeDir)) {
        return "$Path is the Claude folder, inside it or around it"
    }
    foreach ($a in $Also) {
        if ($a -and ((Test-PathWithinRoot -Path $a -Root $Path) -or (Test-PathWithinRoot -Path $Path -Root $a))) {
            return "$Path is, or holds, $a"
        }
    }

    $documents = [Environment]::GetFolderPath('MyDocuments')
    $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
    $guarded = @(
        [Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'),
        [Environment]::GetFolderPath('Windows'), [Environment]::GetFolderPath('System'),
        [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'),
        (Join-Path $homeDir '.ssh'), (Join-Path $homeDir '.config' 'autostart'), (Join-Path $homeDir '.gnupg'),
        $(if ($documents) { Join-Path $documents 'PowerShell' }), $(if ($documents) { Join-Path $documents 'WindowsPowerShell' }),
        $(if ($localAppData) { Join-Path $localAppData 'Microsoft' 'WindowsApps' })
    ) + @(([string]$env:PATH) -split [System.IO.Path]::PathSeparator | Where-Object { $_ -and [System.IO.Path]::IsPathFullyQualified($_) }) |
        Where-Object { $_ }
    foreach ($g in $guarded) {
        if ((Test-PathWithinRoot -Path $Path -Root $g) -or (Test-PathWithinRoot -Path $g -Root $Path)) {
            return "$Path is, or holds, a folder whose files run by themselves or guard the machine ($g)"
        }
    }
    return ''
}

function Invoke-ClaudExtRestore {
    <#
    .SYNOPSIS
        Restores an archive, applying a confirmed path mapping.
    .DESCRIPTION
        Verifies the archive before writing anything, extracts it, restores each
        source (renaming transcript folders and rewriting embedded paths when
        the home or the Claude folder moved), then compares counts against the
        manifest recorded at backup time.

        Nothing already on the machine is lost. A file the restore would
        replace with different content is moved first into
        <Claude folder>\claudext-replaced\<time>, keeping its place, and so is
        every JSON file before keys are merged into it. The result names that
        folder.

        One source that fails does not stop the others: it is reported as a
        warning and in the count comparison, which always runs, and the
        extracted copy is always removed.

        The archive is opened in a work folder. Restoring into a folder
        (-TargetRoot), that is '.claudext-work' inside it, so a rehearsal
        writes nothing anywhere else, the temp folder included; MANIFEST.json
        and INVENTORY.md stay there. Restoring into this machine, it is a
        folder in the temp directory, and nothing of it is left afterwards.

        A project named in -ExcludeProject is left in the archive: its sessions
        and memory, its records in ~/.claude.json, its prompt history and its
        entries in the desktop app's list. What is left out by choice is not
        counted as missing.

        Every file is compared with its checksum as it is unpacked. A damaged
        one is not restored and is named; the rest are.

        A session that went on here after the backup was taken — same id,
        changed later, no shorter — is kept as it is: putting the archive's
        copy over it would take it back to an earlier point.

        Claude Code deletes sessions unused for longer than cleanupPeriodDays
        when it starts. With -KeepOldSessions settings.json afterwards keeps
        them for a year at least, longer when a session is older, and never
        for less than it did here before. Without it the result warns when a
        session would go, and when the archive's settings are the ones that
        shorten the period.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Archive,
        [System.Collections.IDictionary]$Mapping = @{},
        # Where the archive is opened. Omitted: inside -TargetRoot when there
        # is one, the temp directory otherwise. A folder named here must be
        # empty or one ClaudExt made: it is emptied before use.
        [string]$WorkDir,
        [string]$ManifestPath,
        # When set, everything is written under this folder instead of the live
        # home — the work folder too. Nothing outside it is touched.
        [AllowEmptyString()][string]$TargetRoot,
        $Progress,
        [scriptblock]$OnStep,
        # Where Claude Code keeps its files on this machine. Omitted, it is
        # detected. It does not have to exist yet.
        [AllowEmptyString()][string]$ClaudeDir,
        # Project folders, by their name in the archive, to leave out.
        [string[]]$ExcludeProject = @(),
        # Make sure cleanupPeriodDays keeps every session that is here now.
        [switch]$KeepOldSessions
    )

    $Archive = Resolve-ClaudExtFullPath $Archive
    if (-not [string]::IsNullOrWhiteSpace($TargetRoot)) { $TargetRoot = Resolve-ClaudExtFullPath $TargetRoot }
    # The temp folder is ClaudExt's own and is cleared completely after use.
    # A folder inside the target is emptied before use only once it is empty
    # or carries ClaudExt's marker, like one named by hand.
    $tempWorkDir = $false
    if (-not $WorkDir) {
        if ($TargetRoot) { $WorkDir = Join-Path $TargetRoot '.claudext-work' }
        else { $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) 'claudext-restore'; $tempWorkDir = $true }
    }
    $WorkDir = Resolve-ClaudExtFullPath $WorkDir

    $step = @{ Progress = $Progress; OnStep = $OnStep; Plan = $script:RestorePlan }

    # Checked before anything is extracted: a mapping to nowhere would be
    # written into thousands of records. The answers as given are kept apart
    # from the working mapping, which is trimmed of what a parent implies.
    $map = ConvertTo-RestoreMapping -Mapping $Mapping
    $decisions = $map.Clone()

    Write-OperationStep @step -Phase 'verify' -Message 'Verifying Archive'
    $check = Test-BackupArchive -ArchivePath $Archive
    if (-not $check.Valid) { throw "Archive is not usable: $($check.Error)" }


    Initialize-ClaudExtWorkDir -Path $WorkDir -Owned:$tempWorkDir
    $extractedTree = Join-Path $WorkDir 'claude'
    try {
        # Asked once the folder is empty: what a run that was cut short left in it
        # is gone by now. Everything is unpacked into the work folder first. Each file leaves it as
        # it is put in place, so on one drive the two never add up; on two, the
        # second needs the same room again.
        $claudeTarget = Resolve-RestoreTarget -Path (Get-ClaudeLocation -ConfigDir $ClaudeDir).ConfigDir -TargetRoot $TargetRoot
        $workVolume = Get-ClaudExtFreeSpace -Path $WorkDir
        $targetVolume = Get-ClaudExtFreeSpace -Path $claudeTarget
        $sameVolume = $workVolume -and $targetVolume -and $workVolume.Volume -eq $targetVolume.Volume
        # On a drive of its own the target certainly takes everything that is
        # restored — unless some of it is there already.
        $placed = $check.Bytes - (Get-ArchiveProjectBytes -ArchivePath $Archive -Dir $ExcludeProject)
        $fresh = -not (Test-Path -LiteralPath (Join-Path $claudeTarget 'projects'))
        $room = Test-ClaudExtRoom -Needs @(
            @{ Path = $WorkDir; Sure = $check.Bytes; Likely = $check.Bytes }
            @{ Path = $claudeTarget; Sure = $(if ($fresh -and -not $sameVolume) { $placed } else { 0L }); Likely = $(if ($sameVolume) { $check.Largest } else { $placed }) }
        )
        if ($room.Problem) { throw "$($room.Problem) Nothing was restored." }
        # Said now, while stopping still helps.
        if ($room.Warning) { Write-OperationStep @step -Phase 'verify' -Fraction 1 -Level 'warn' -Message $room.Warning }


        Write-OperationStep @step -Phase 'extract' -Message ("Extracting {0:N0} Entries" -f $check.EntryCount)
        $onExtract = { param($fraction) Write-OperationStep @step -Phase 'extract' -Fraction $fraction }
        $damaged = [System.Collections.Generic.List[string]]::new()
        $blockedRaw = [System.Collections.Generic.List[string]]::new()
        $extracted = Expand-BackupArchive -ArchivePath $Archive -TargetDir $WorkDir -OnProgress $onExtract -Damaged $damaged -Blocked $blockedRaw
        $extractedSafe = [math]::Max(1, $extracted)
        # Entries that are fine in the archive and could not be unpacked here.
        $blocked = [ordered]@{}
        foreach ($b in $blockedRaw) { $part = $b.Split('|', 2); $blocked[$part[0]] = $part[1] }

        $backupManifestPath = Join-Path $WorkDir 'MANIFEST.json'
        if ($damaged -ccontains 'MANIFEST.json') { throw 'The archive is damaged: its MANIFEST.json cannot be read. Use another copy of it.' }
        if ($blocked.Contains('MANIFEST.json')) { throw "MANIFEST.json could not be unpacked: $($blocked['MANIFEST.json'])" }
        if (-not (Test-Path -LiteralPath $backupManifestPath)) { throw 'MANIFEST.json missing from archive.' }
        $backupManifest = Read-ClaudExtJson -Path $backupManifestPath

        $manifest = if ($ManifestPath) { Get-ClaudExtManifest -ManifestPath $ManifestPath -ClaudeDir $ClaudeDir }
                    else { Get-ClaudExtManifest -ClaudeDir $ClaudeDir }

        # The Claude folder itself may live somewhere new — CLAUDE_CONFIG_DIR,
        # or a folder chosen on either side. Paths into the old one follow it.
        $sourceClaudeDir = Get-ClaudExtTrimmedPath ([string]$backupManifest['sourceClaudeDir'])
        if ($sourceClaudeDir) {
            $followed = ConvertTo-MappedPath -Path $sourceClaudeDir -Mapping $map
            if (-not $followed) { $followed = $sourceClaudeDir }
            $sameFolder = [string]::Equals((Get-ClaudExtTrimmedPath $followed), (Get-ClaudExtTrimmedPath $manifest.ClaudeDir),
                                           [System.StringComparison]::OrdinalIgnoreCase)
            if (-not $sameFolder) { $map[$sourceClaudeDir] = $manifest.ClaudeDir }
        }
        # Entries that say nothing a shorter one does not already say — every
        # project under the old home, typically — only slow the rewrite down.
        $map = Get-ClaudExtMinimalMapping -Mapping $map
        $remapper = if ($map.Count -gt 0) { New-PathRemapper -Mapping $map } else { $null }

        # Which transcript folder was named after which path: recorded at
        # backup time since schema 2, rebuilt from the project list for older
        # archives.
        $archiveDirs = @(Get-ChildItem -LiteralPath (Join-Path $extractedTree 'transcripts') -Directory -Force -ErrorAction SilentlyContinue |
                         ForEach-Object Name)
        $knownDirs = Get-ArchiveProjectDirs -BackupManifest $backupManifest -ArchiveDirs $archiveDirs
        $archiveSources = @{}
        foreach ($a in @($backupManifest['sources'] | Where-Object { $_ })) { $archiveSources[[string]$a['id']] = $a }

        $warnings = [System.Collections.Generic.List[string]]::new()
        $notes = [System.Collections.Generic.List[string]]::new()

        # A schema 1 archive is compared with what it holds, counted now: the
        # files leave this folder as they are restored.
        $schema = [int]$backupManifest['schemaVersion']
        $treeCounts = @{}
        if ($schema -lt 2) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $extractedTree -Directory -Force -ErrorAction SilentlyContinue)) {
                $treeCounts[$dir.Name] = @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Force).Count
            }
            foreach ($name in @($damaged) + @($blocked.Keys)) { $part = $name.Split('/'); if ($part[0] -eq 'claude' -and $part.Count -gt 2) { $treeCounts[$part[1]] = 1 + [int]$treeCounts[$part[1]] } }
        }

        # Projects left out by choice, matched by their folder's name in the
        # archive. A name the archive does not hold leaves nothing out, and
        # says so: a typo must not pass for a choice that was carried out.
        $leftOut = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $wanted = @($ExcludeProject | Where-Object { $_ })
        foreach ($name in $wanted) {
            if ($archiveDirs -ccontains $name) { [void]$leftOut.Add($name) }
            else { $warnings.Add("'$name' is not a project in this archive, so nothing was left out for it.") }
        }
        # Files left out by choice, per source, are not missing when counts are
        # compared. Staged files not to be written: by choice, or because the
        # left-out part could not be taken out of them — which is missing.
        $chosenOut = @{}
        $skipChosen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $skipFailed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        if ($leftOut.Count -gt 0) {
            $owners = New-ClaudExtProjectIndex -ProjectDirs $knownDirs -SourceHome ([string]$backupManifest['sourceHome'])
            # Their prompts go from the history. A history with nothing else in
            # it is not written at all, rather than as an empty file over the
            # one this machine has.
            # When the left-out part cannot be taken out, the file stays in the
            # archive whole rather than coming back with what was left out.
            foreach ($staged in @(Get-ChildItem -LiteralPath (Join-Path $extractedTree 'history') -File -Force -ErrorAction SilentlyContinue)) {
                try {
                    $h = Remove-ClaudExtProjectHistory -Path $staged.FullName -Index $owners -LeftOut $leftOut
                    if ($h.Dropped -gt 0 -and $h.Kept -eq 0) { [void]$skipChosen.Add($staged.FullName) }
                }
                catch {
                    $warnings.Add("Prompt History not restored: the prompts of the projects left out could not be taken out of it: $($_.Exception.Message)")
                    [void]$skipFailed.Add($staged.FullName)
                }
            }
            # Their records go from ~/.claude.json before it is merged.
            foreach ($staged in @(Get-ChildItem -LiteralPath (Join-Path $extractedTree 'claude-json') -File -Force -ErrorAction SilentlyContinue)) {
                try { $null = Remove-ClaudExtProjectRecords -Path $staged.FullName -Index $owners -LeftOut $leftOut }
                catch {
                    $warnings.Add("Project Records not restored: the records of the projects left out could not be taken out of them: $($_.Exception.Message)")
                    [void]$skipFailed.Add($staged.FullName)
                }
            }
            # Nor does the desktop app list a session that was left behind.
            foreach ($staged in @(Get-ChildItem -LiteralPath (Join-Path $extractedTree 'desktop-sessions') -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                $owner = Find-ClaudExtProjectOwner -Index $owners -Path (Get-ClaudExtRecordProjectPath -Path $staged.FullName)
                if ($owner -and $leftOut.Contains($owner)) { [void]$skipChosen.Add($staged.FullName) }
            }
            # A file of a left-out project that could not be read is no loss.
            foreach ($name in @($damaged) + @($blocked.Keys)) {
                $part = $name.Split('/')
                if ($part.Count -gt 3 -and $part[1] -eq 'transcripts' -and $leftOut.Contains($part[2])) {
                    $chosenOut['transcripts'] = 1 + [int]$chosenOut['transcripts']
                    [void]$damaged.Remove($name)
                    $blocked.Remove($name)
                }
            }
        }
        if ($blocked.Count -gt 0) {
            $shown = @($blocked.Keys | Select-Object -First 3 | ForEach-Object { "$_ ($($blocked[$_]))" }) -join '; '
            $more = if ($blocked.Count -gt 3) { " and $($blocked.Count - 3) more" } else { '' }
            $warnings.Add("$($blocked.Count) file(s) could not be unpacked on this machine and were not restored: $shown$more. They are fine in the archive; a virus scanner is the usual reason. Restore again once it lets them be.")
        }
        if ($damaged.Count -gt 0) {
            $shown = @($damaged | Select-Object -First 5) -join ', '
            $more = if ($damaged.Count -gt 5) { " and $($damaged.Count - 5) more" } else { '' }
            $warnings.Add("$($damaged.Count) file(s) in this archive are damaged and were not restored: $shown$more. If you have another copy of the archive, use that one.")
        }

        # What to restore: this machine's sources, plus an auto memory folder
        # the archive declares. That folder goes where the restored settings
        # will point: its recorded path, translated like every other path.
        # This machine's own setting names it only when the archive brought no
        # settings to replace it with.
        $plan = [System.Collections.Generic.List[object]]::new()
        $notRestored = @{}
        foreach ($s in $manifest.Sources) {
            if ($s.Type -in @('skip', 'report')) {
                if ($archiveSources.ContainsKey($s.Id) -and [int]$archiveSources[$s.Id]['files'] -gt 0) { $notRestored[$s.Id] = $s.Label }
                continue
            }
            $plan.Add($s)
        }
        $extras = Get-ArchiveExtraSource -BackupManifest $backupManifest -ManifestPath $ManifestPath
        # When the archive carries an auto memory folder, it goes where a
        # person answered, or nowhere — never into this machine's own memory
        # folder by default, and not when the archive's entry was refused.
        if ($archiveSources.ContainsKey('auto-memory') -and [int]$archiveSources['auto-memory']['files'] -gt 0) {
            foreach ($live in @($plan | Where-Object Id -eq 'auto-memory')) { [void]$plan.Remove($live) }
        }
        foreach ($e in $extras.Accepted) {
            # Only where a person said: an answer for this very folder, not
            # one carried over from a parent. Without one, the archive's word
            # would be all there is.
            $decided = @($decisions.Keys | Where-Object { (Get-ClaudExtPathKey $_) -eq (Get-ClaudExtPathKey $e.Path) }) | Select-Object -First 1
            if (-not $decided) {
                $warnings.Add("$($e.Label) not restored: nobody chose where it goes ($($e.Path)). Restore again and answer for it.")
                continue
            }
            $destination = $decisions[$decided]
            $problem = Test-ClaudExtMemoryDestination -Path $destination -ClaudeDir $manifest.ClaudeDir -Also @($manifest.ClaudeJson)
            if (-not $problem -and (Test-Path -LiteralPath (Resolve-RestoreTarget -Path $destination -TargetRoot $TargetRoot) -PathType Leaf)) {
                $problem = "$destination is a file, not a folder"
            }
            if ($problem) {
                $warnings.Add("$($e.Label) not restored: $problem. Choose another place for it and restore again.")
                continue
            }
            $plan.Add([pscustomobject]@{
                Id = $e.Id; Label = $e.Label; Type = 'copy'; Remap = $true; Path = $destination; PortableKeys = @()
                # Notes only: an archive has no say over anything that runs.
                OnlyExtensions = @('.md', '.markdown', '.txt')
            })
        }
        foreach ($id in $extras.Refused) {
            $warnings.Add("'$id' is in the archive, but ClaudExt does not restore it: nothing says where it belongs, and the archive's own word is not trusted with a destination.")
        }
        foreach ($id in $notRestored.Keys) {
            $notes.Add("$($notRestored[$id]): in the archive, not restored — Claude Code on this machine makes its own.")
        }

        $replacedRoot = Join-Path (Resolve-RestoreTarget -Path $manifest.ClaudeDir -TargetRoot $TargetRoot) `
                                  ('claudext-replaced\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        # Counted through one shared table: the helpers below run in scopes of
        # their own, where '$n++' on a plain variable would count a copy.
        $counters = @{ Files = 0; Replaced = 0; ReplacedNewer = 0; SessionsKept = 0; FilesRewritten = 0L; LinesRewritten = 0L; StaleLines = 0L }
        $staleFiles = [System.Collections.Generic.List[string]]::new()
        $pathComparer = if ($IsWindows) { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
        $written = [System.Collections.Generic.HashSet[string]]::new($pathComparer)
        # The ones among them that are the archive's file, not one that was
        # already here and the same.
        $brought = [System.Collections.Generic.HashSet[string]]::new($pathComparer)
        $madeDirs = [System.Collections.Generic.HashSet[string]]::new($pathComparer)
        $dirNames = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
        $dirOutcome = @{ known = 0; prefix = 0; unchanged = 0; 'too-long' = 0 }
        # When each restored session was last used, by its folder and name, and
        # the cleanup period that held here until now, for the cleanup check.
        $sessionTimes = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
        $settingsPath = Join-Path $claudeTarget 'settings.json'
        $periodBefore = Get-ClaudExtRetention -Text (Read-ClaudExtSettingsText -Path $settingsPath)
        $memoryPlace = ''

        # What a project folder is called here, worked out once for each.
        $dirNameOf = {
            param([string]$Name)
            if ($map.Count -eq 0) { return $Name }
            if (-not $dirNames.ContainsKey($Name)) {
                $known = if ($knownDirs.ContainsKey($Name)) { $knownDirs[$Name] } else { '' }
                $resolution = Resolve-ProjectDirName -Name $Name -KnownPath $known -Mapping $map
                $dirNames[$Name] = $resolution.Name
                $dirOutcome[$resolution.How]++
                if ($resolution.How -eq 'too-long') {
                    $warnings.Add("Project folder kept under its old name (Claude Code shortens long names with a hash that cannot be recomputed): $Name")
                }
            }
            return $dirNames[$Name]
        }

        # What a source takes at backup is all it brings back.
        $isIncluded = {
            param($Source, [string]$Name)
            $patterns = @($Source.Include | Where-Object { $_ })
            return $patterns.Count -eq 0 -or @($patterns | Where-Object { $Name -like $_ }).Count -gt 0
        }

        # Zip dates come in steps of two seconds, so a difference has to be
        # larger than that to mean anything.
        $isNewer = { param($Live, $Staged) ([System.IO.File]::GetLastWriteTimeUtc($Live) - [System.IO.File]::GetLastWriteTimeUtc($Staged)).TotalSeconds -gt 2 }

        # Moves whatever sits at a path into the replaced folder, keeping its
        # place.
        $setAside = {
            param($Path)
            $aside = Join-Path $replacedRoot (Get-RestoreRelativePath -Path $Path -Root $TargetRoot)
            $n = 1
            $candidate = $aside
            while (Test-Path -LiteralPath $candidate) { $candidate = "$aside.$n"; $n++ }
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $candidate))
            Move-Item -LiteralPath $Path -Destination $candidate -Force
            $counters.Replaced++
            return $candidate
        }

        $ensureDir = {
            param($Dir)
            if ($madeDirs.Contains($Dir)) { return }
            if (Test-Path -LiteralPath $Dir -PathType Leaf) { $null = & $setAside $Dir }
            [void][System.IO.Directory]::CreateDirectory($Dir)
            [void]$madeDirs.Add($Dir)
        }

        # Gives a finished file its name. A scanner that looks at every new
        # file holds it for a moment, and a held file cannot be renamed; when
        # it will not let go, the file is copied, and the first one cleared
        # away at the end.
        $temporary = [System.Collections.Generic.List[string]]::new()
        $settle = {
            param($From, $To)
            for ($attempt = 1; $attempt -le 5; $attempt++) {
                try { [System.IO.File]::Move($From, $To); return }
                catch { if (-not [System.IO.File]::Exists($From) -or (Test-Path -LiteralPath $To)) { throw }; Start-Sleep -Milliseconds (30 * $attempt * $attempt) }
            }
            $temporary.Add($From)
            [System.IO.File]::Copy($From, $To, $false)
            [System.IO.File]::SetLastWriteTimeUtc($To, [System.IO.File]::GetLastWriteTimeUtc($From))
        }

        # Writes one file into place. A file already there with different
        # content, or one this same restore wrote a moment ago under a
        # colliding name, is set aside first; an identical one is left as it is.
        # It is written beside its place first and moved there whole, so a run
        # cut short leaves no half file under a session's own name. The unpacked
        # copy is gone afterwards, so the two never both take room.
        # How a file is written: 'copy' byte for byte, 'text' and 'json'
        # through the remapper (JSON sees paths only in their escaped form),
        # 'utf16' for a script Windows PowerShell saved as UTF-16.
        $place = {
            param($From, $To, $Mode)
            & $ensureDir (Split-Path -Parent $To)
            $exists = Test-Path -LiteralPath $To
            $counters.Files++
            $target = Join-Path (Split-Path -Parent $To) ".claudext-$PID-$($counters.Files).new"
            $aside = ''
            try {
                if ($Mode -in 'text', 'json') {
                    $r = $remapper.RemapFile($From, $target, ($Mode -eq 'json'))
                    if ($r.LinesChanged -gt 0) { $counters.FilesRewritten++; $counters.LinesRewritten += $r.LinesChanged }
                    if ($r.LinesLeftStale -gt 0) { $counters.StaleLines += $r.LinesLeftStale; $staleFiles.Add($To) }
                }
                elseif ($Mode -eq 'utf16') {
                    $changed = Invoke-ClaudExtUtf16Remap -InputPath $From -OutputPath $target -Remapper $remapper
                    if ($changed -gt 0) { $counters.FilesRewritten++; $counters.LinesRewritten += $changed }
                }
                else { [System.IO.File]::Copy($From, $target, $true) }
                $when = [System.IO.File]::GetLastWriteTimeUtc($From)
                [System.IO.File]::SetLastWriteTimeUtc($target, $when)

                if ($exists) {
                    if (-not $written.Contains($To) -and (Test-Path -LiteralPath $To -PathType Leaf) -and (Test-ClaudExtSameFile $To $target)) {
                        try { [System.IO.File]::Delete($target) } catch { $temporary.Add($target) }
                    }
                    else {
                        $newer = -not $written.Contains($To) -and (& $isNewer $To $From)
                        $aside = & $setAside $To
                        & $settle $target $To
                        if ($newer) { $counters.ReplacedNewer++ }
                        [void]$brought.Add($To)
                    }
                }
                else {
                    & $settle $target $To
                    [void]$brought.Add($To)
                }
            }
            catch {
                # What was here comes back to its place, and nothing half done stays.
                try { if ([System.IO.File]::Exists($target)) { [System.IO.File]::Delete($target) } } catch { $temporary.Add($target) }
                try { if ($aside -and -not (Test-Path -LiteralPath $To)) { Move-Item -LiteralPath $aside -Destination $To -Force; $counters.Replaced-- } } catch { }
                throw
            }
            [void]$written.Add($To)
            # Only to free the room early: the work folder is cleared anyway.
            try { [System.IO.File]::Delete($From) } catch { }
        }

        $actualCounts = @{}
        $ruleSkipped = @{}
        $notPlaced = [System.Collections.Generic.List[string]]::new()
        $restored = 0

        foreach ($s in $plan) {
            $stagedDir = Join-Path $extractedTree $s.Id
            if (-not (Test-Path -LiteralPath $stagedDir)) { continue }
            if (-not $s.Path) {
                $warnings.Add("$($s.Label): nowhere to put it on this system, so it was not restored. It is still in the archive.")
                continue
            }

            $count = 0
            try {
                $destinationRoot = Resolve-RestoreTarget -Path $s.Path -TargetRoot $TargetRoot
                $rewrite = [bool]($remapper -and $s.Remap)

                if ($s.Type -eq 'merge') {
                    $staged = Get-ChildItem -LiteralPath $stagedDir -File |
                              Where-Object { -not $skipFailed.Contains($_.FullName) } | Select-Object -First 1
                    if ($staged) {
                        if (Test-Path -LiteralPath $destinationRoot -PathType Container) { $null = & $setAside $destinationRoot }
                        $aside = ''
                        if (Test-Path -LiteralPath $destinationRoot -PathType Leaf) {
                            # Kept as it was before any key is merged into it.
                            $aside = Join-Path $replacedRoot (Get-RestoreRelativePath -Path $destinationRoot -Root $TargetRoot)
                            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $aside))
                            Copy-Item -LiteralPath $destinationRoot -Destination $aside -Force
                            $counters.Replaced++
                        }
                        $r = Merge-JsonPortableKeys -SourcePath $staged.FullName -TargetPath $destinationRoot `
                                                    -PortableKeys $s.PortableKeys -ReplaceUnreadableTarget `
                                                    -Remapper $(if ($rewrite) { $remapper } else { $null })
                        if ($r.TargetUnreadable) {
                            $warnings.Add("$($s.Label): $destinationRoot could not be read, so the archive's keys went into a fresh file. The unreadable one is kept in $aside.")
                        }
                        $count = 1
                        $restored++
                        Write-OperationStep @step -Phase 'restore' -Fraction ($restored / $extractedSafe) `
                            -Message ("{0}: Merged {1}" -f $s.Label, ($r.KeysMerged -join ', '))
                    }
                    continue
                }

                # A single-file source goes to its own path. Schema 2 archives
                # say which sources are files; for older ones the staged folder
                # is read — one file, nothing else, named like the source.
                $archiveEntry = $archiveSources[$s.Id]
                $isFile = if ($archiveEntry -and $archiveEntry.Contains('isFile')) { [bool]$archiveEntry['isFile'] }
                          else {
                              $children = @(Get-ChildItem -LiteralPath $stagedDir -Force)
                              $children.Count -eq 1 -and -not $children[0].PSIsContainer -and
                                  $children[0].Name -eq (Split-Path -Leaf $s.Path)
                          }

                Write-OperationStep @step -Phase 'restore' -Fraction ($restored / $extractedSafe) -Message "Restoring $($s.Label)"
                $isTranscripts = $s.Id -eq 'transcripts'
                # What a backup never takes, a restore never writes, whatever
                # an archive holds: the catch-all's left-out names (plugins,
                # sessions, credentials...) and, for an archive's own memory
                # folder, anything but notes.
                $only = if ($s.PSObject.Properties['OnlyExtensions']) { @($s.OnlyExtensions) } else { @() }
                $neverTop = if ($s.CatchAll) { @($s.ExcludeTop) } else { @() }
                # Records are brought down to the same few fields as when they
                # were archived: an archive could hold others.
                if ($s.KeepKeys) {
                    foreach ($record in Get-ChildItem -LiteralPath $stagedDir -Recurse -File -Force) {
                        if ($skipChosen.Contains($record.FullName) -or -not (& $isIncluded $s $record.Name)) { continue }
                        $keep = $false
                        try { $keep = ConvertTo-ClaudExtPortableRecord -Path $record.FullName -KeepKeys $s.KeepKeys } catch { }
                        if (-not $keep) { [void]$skipFailed.Add($record.FullName); $notPlaced.Add("$($record.Name) (not a session record)") }
                    }
                }
                $ruleOut = 0
                $choosing = $isTranscripts -and $leftOut.Count -gt 0

                # Sessions that went on here since the backup: newer, and with
                # more finished lines. Lines are what is compared, because a
                # path of another length changes every byte count, and a file
                # with no more of them may be a damaged one someone is
                # restoring over.
                $goneOn = [System.Collections.Generic.HashSet[string]]::new($pathComparer)
                if ($isTranscripts) {
                    foreach ($dir in Get-ChildItem -LiteralPath $stagedDir -Directory -Force) {
                        if ($leftOut.Contains($dir.Name)) { continue }
                        $liveDir = Join-Path $destinationRoot (& $dirNameOf $dir.Name)
                        if (-not (Test-Path -LiteralPath $liveDir -PathType Container)) { continue }
                        foreach ($session in Get-ChildItem -LiteralPath $dir.FullName -File -Force -Filter '*.jsonl') {
                            $live = Join-Path $liveDir $session.Name
                            if (-not (Test-Path -LiteralPath $live -PathType Leaf) -or -not (& $isNewer $live $session.FullName)) { continue }
                            try {
                                if ([ClaudExt.Integrity]::CountLines($live) -gt [ClaudExt.Integrity]::CountLines($session.FullName)) {
                                    [void]$goneOn.Add("$($dir.Name)/$($session.BaseName)")
                                }
                            }
                            catch { }
                        }
                    }
                }
                foreach ($file in Get-ChildItem -LiteralPath $stagedDir -Recurse -File -Force) {
                    if ($only.Count -gt 0 -and $only -notcontains $file.Extension.ToLowerInvariant()) { $ruleOut++; continue }
                    if (-not (& $isIncluded $s $file.Name)) { $ruleOut++; continue }
                    if ($neverTop.Count -gt 0 -or $choosing) {
                        $top = ($file.FullName.Substring($stagedDir.Length).TrimStart('\', '/') -split '[\\/]', 2)[0]
                        if ($neverTop.Count -gt 0 -and @($neverTop | Where-Object { $top -like $_ }).Count -gt 0) { $ruleOut++; continue }
                        # A project left out by choice: its folder stays in the archive.
                        if ($choosing -and $leftOut.Contains($top)) { $chosenOut[$s.Id] = 1 + [int]$chosenOut[$s.Id]; continue }
                    }
                    if ($skipChosen.Contains($file.FullName)) { $chosenOut[$s.Id] = 1 + [int]$chosenOut[$s.Id]; continue }
                    if ($skipFailed.Contains($file.FullName)) { continue }
                    $kept = $false
                    if ($isFile) {
                        $destination = $destinationRoot
                    }
                    else {
                        $relative = $file.FullName.Substring($stagedDir.Length).TrimStart('\', '/')
                        if ($isTranscripts) {
                            $segments = $relative -split '[\\/]', 2
                            # '<id>.jsonl' and everything under '<id>/' are one session.
                            $isSession = $segments.Count -gt 1 -and $segments[1] -match '^[^\\/]+\.jsonl$'
                            if ($segments.Count -gt 1 -and $goneOn.Count -gt 0) {
                                $sessionId = ($segments[1] -split '[\\/]', 2)[0]
                                if ($isSession) { $sessionId = $sessionId.Substring(0, $sessionId.Length - 6) }
                                $kept = $goneOn.Contains("$($segments[0])/$sessionId")
                            }
                            $segments[0] = & $dirNameOf $segments[0]
                            $relative = $segments -join [System.IO.Path]::DirectorySeparatorChar
                        }
                        $destination = Join-Path $destinationRoot $relative
                        if ($s.Id -eq 'desktop-sessions') { $kept = (Test-Path -LiteralPath $destination -PathType Leaf) -and (& $isNewer $destination $file.FullName) }
                    }

                    if ($kept -and (Test-Path -LiteralPath $destination -PathType Leaf)) {
                        # The one here is later. Accounted for, not missing.
                        if ($isTranscripts -and $isSession) { $counters.SessionsKept++ }
                        $count++
                        $restored++
                        continue
                    }


                    $mode = if (-not $rewrite) { 'copy' } else { Get-ClaudExtRemapMode -Path $file.FullName }
                    # One file something else holds costs only itself. A full
                    # drive costs the rest as well, so it ends the source.
                    try { & $place $file.FullName $destination $mode }
                    catch {
                        if (Test-ClaudExtDiskFull $_) { throw }
                        $notPlaced.Add("$destination ($(($_.Exception.InnerException ?? $_.Exception).Message))")
                        continue
                    }
                    if ($isTranscripts -and $isSession) { $sessionTimes[$relative.Replace('\', '/')] = $file.LastWriteTimeUtc }
                    if ($s.Id -eq 'auto-memory') { $memoryPlace = [string]$s.Path }
                    $count++
                    $restored++
                    if ($count % 25 -eq 0) {
                        Write-OperationStep @step -Phase 'restore' -Fraction ($restored / $extractedSafe)
                    }
                }
                if ($ruleOut -gt 0) {
                    # Left out on purpose, so not counted as missing.
                    $ruleSkipped[$s.Id] = $ruleOut
                    $what = if ($only.Count -gt 0) { "files that are not notes ($($only -join ', ') only)" }
                            else { 'files of kinds ClaudExt never collects (plugins, sessions, credentials and the like)' }
                    $warnings.Add("$($s.Label): $ruleOut $what were in the archive and were not restored.")
                }
            }
            catch {
                $warnings.Add("$($s.Label) not fully restored: $($_.Exception.Message)")
            }
            finally { $actualCounts[$s.Id] = $count }
        }
        $replacedCount = $counters.Replaced
        foreach ($file in $temporary) {
            for ($attempt = 1; $attempt -le 4 -and [System.IO.File]::Exists($file); $attempt++) {
                try { [System.IO.File]::Delete($file) } catch { Start-Sleep -Milliseconds (100 * $attempt) }
            }
        }
        if ($notPlaced.Count -gt 0) {
            $shown = @($notPlaced | Select-Object -First 3) -join '; '
            $more = if ($notPlaced.Count -gt 3) { " and $($notPlaced.Count - 3) more" } else { '' }
            $warnings.Add("$($notPlaced.Count) file(s) could not be put in place: $shown$more")
        }

        if ($map.Count -gt 0) {
            $moved = $dirOutcome['known'] + $dirOutcome['prefix']
            Write-OperationStep @step -Phase 'restore' -Fraction 1 `
                -Message ("Paths Rewritten: {0:N0} Lines In {1:N0} Files; {2} Project Folders Renamed" -f $counters.LinesRewritten, $counters.FilesRewritten, $moved)
        }
        if ($counters.StaleLines -gt 0) {
            $shown = @($staleFiles | Select-Object -First 3) -join ', '
            $more = if ($staleFiles.Count -gt 3) { " and $($staleFiles.Count - 3) more" } else { '' }
            $warnings.Add("$($counters.StaleLines) line(s) still hold an old path: they are not UTF-8, and the new path cannot be spelled in their encoding. Edit by hand: $shown$more")
        }

        # Archives written before third-party memory plugins were dropped
        # carry an extra top-level directory. It is not restored, and said out
        # loud so the omission is not a surprise.
        $legacyBackends = @(Get-ChildItem -LiteralPath $WorkDir -Directory -Force -ErrorAction SilentlyContinue |
                            Where-Object { $_.Name -notin @('claude', 'desktop-config') })
        foreach ($legacy in $legacyBackends) {
            $warnings.Add("$($legacy.Name): third-party memory plugin data, not restored. It is still in the archive.")
        }

        if ($leftOut.Count -gt 0) {
            $named = @($leftOut | Sort-Object | ForEach-Object { if ($knownDirs.ContainsKey($_) -and $knownDirs[$_]) { $knownDirs[$_] } else { $_ } })
            $shown = @($named | Select-Object -First 5) -join ', '
            $more = if ($named.Count -gt 5) { " and $($named.Count - 5) more" } else { '' }
            $notes.Add("Left out by choice: $($leftOut.Count) project(s), $shown$more. Their sessions, memory, project records and prompts stay in the archive.")
            # Records and prompts are found by path. Without one, only the
            # folder could be left out, and the note must not claim more.
            $pathless = @($leftOut | Where-Object { -not ($knownDirs.ContainsKey($_) -and $knownDirs[$_]) } | Sort-Object)
            if ($pathless.Count -gt 0) {
                $notes.Add("The archive records no path for $($pathless.Count) of them ($(@($pathless | Select-Object -First 3) -join ', ')$(if ($pathless.Count -gt 3) { ', ...' })): their folders stay in the archive, but any project records or prompts naming them came back.")
            }
        }
        if ($counters.SessionsKept -gt 0) {
            $notes.Add("$($counters.SessionsKept) session(s) went on here after this backup was taken and were kept as they are.")
        }

        # settings.json as Claude Code will find it. A copy of the one that was
        # here goes aside before it is changed, unless it already did.
        $settingsText = Read-ClaudExtSettingsText -Path $settingsPath
        $keepSettings = {
            if ($settingsText -and -not $brought.Contains($settingsPath)) {
                $aside = Join-Path $replacedRoot (Get-RestoreRelativePath -Path $settingsPath -Root $TargetRoot)
                [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $aside))
                Copy-Item -LiteralPath $settingsPath -Destination $aside -Force
                [void]$brought.Add($settingsPath)
                $counters.Replaced++
            }
        }

        # The memory folder was put where someone answered. An address written
        # with '~' does not follow an answer the way a full one does.
        if ($memoryPlace) {
            $named = ''
            try { $named = [string](ConvertFrom-ClaudExtJson -Text $settingsText)['autoMemoryDirectory'] } catch { }
            $points = if ($named) { Resolve-ClaudExtFullPath $named } else { '' }
            if ((Get-ClaudExtPathKey $points) -ne (Get-ClaudExtPathKey $memoryPlace)) {
                try {
                    if ($null -eq $settingsText) { throw 'it cannot be read right now' }
                    & $keepSettings
                    Set-ClaudExtSetting -Path $settingsPath -Name 'autoMemoryDirectory' -Value $memoryPlace
                    $settingsText = Read-ClaudExtSettingsText -Path $settingsPath
                    $notes.Add("autoMemoryDirectory in settings.json now names $memoryPlace, where the memory was put.")
                }
                catch { $warnings.Add("The memory is in $memoryPlace, but autoMemoryDirectory in $settingsPath does not say so ($($_.Exception.Message)). Set it, or Claude Code will not find it.") }
            }
        }

        # Whether Claude Code would delete sessions at its next start: ones just
        # put back, and ones that were here all along under a longer period
        # than the archive's settings now set.
        $retention = Get-ClaudExtRetention -Text $settingsText
        if ($null -eq $settingsText) { $warnings.Add("$settingsPath could not be read, so how long Claude Code keeps sessions is not known; $($retention.Days) days is assumed.") }
        $cutoff = [DateTime]::UtcNow.AddDays(-$retention.Days)
        $restoredOld = @($sessionTimes.Values | Where-Object { $retention.Days -gt 0 -and $_ -lt $cutoff })
        $here = Get-ClaudExtLiveSessionTimes -ProjectsRoot (Join-Path $claudeTarget 'projects')
        foreach ($path in $sessionTimes.Keys) { $here.Remove($path) }
        $hereOld = @(Get-ClaudExtLosingSessions -Times @($here.Values) -Before $periodBefore -After $retention)
        $tooOld = @($restoredOld + $hereOld | Sort-Object)
        $sessionsAtRisk = $tooOld.Count
        # Shorter than it was here: that costs the sessions already here sooner
        # or later, or undoes what someone had set.
        $was = if ($periodBefore.Days -gt 0) { $periodBefore.Days } else { [int]::MaxValue }
        $shorter = ($here.Count -gt 0 -or $periodBefore.Explicit) -and $retention.Days -gt 0 -and $retention.Days -lt $was
        $oldest = @(@($sessionTimes.Values) + @($here.Values) | Sort-Object) | Select-Object -First 1
        $days = if ($oldest) { Get-ClaudExtRetentionFor -OldestUtc $oldest -Before $periodBefore } else { 0 }
        if ($KeepOldSessions -and $retention.Days -gt 0 -and $retention.Days -lt $days) {
            try {
                if ($null -eq $settingsText) { throw 'it cannot be read right now' }
                & $keepSettings
                Set-ClaudExtSetting -Path $settingsPath -Name 'cleanupPeriodDays' -Value $days
                $notes.Add("cleanupPeriodDays is now $days in settings.json, instead of $($retention.Days)$(if ($sessionsAtRisk -gt 0) { ", so Claude Code keeps the $sessionsAtRisk session(s) it would have deleted" }).")
                $sessionsAtRisk = 0
                $shorter = $false
            }
            catch { $warnings.Add("cleanupPeriodDays could not be set in ${settingsPath}: $($_.Exception.Message)") }
        }
        if ($sessionsAtRisk -gt 0) {
            $which = if ($hereOld.Count -eq 0) { "$sessionsAtRisk restored session(s)" }
                     else { "$sessionsAtRisk session(s), $($hereOld.Count) of them on this machine before," }
            $warnings.Add("$which were last used more than $($retention.Days) days ago, and Claude Code deletes such sessions when it starts. Before you start it, add `"cleanupPeriodDays`": $days to $settingsPath, or restore again and keep old sessions.")
        }
        elseif ($shorter) {
            $warnings.Add("The archive's settings keep sessions for $($retention.Days) days; the ones here kept them for $(if ($was -eq [int]::MaxValue) { 'ever' } else { "$was days" }). To keep it that way, add `"cleanupPeriodDays`": $days to $settingsPath.")
        }
        $replacedCount = $counters.Replaced

        foreach ($n in $notes) { Write-OperationStep @step -Phase 'restore' -Fraction 1 -Message $n }
        if ($replacedCount -gt 0) {
            Write-OperationStep @step -Phase 'restore' -Fraction 1 `
                -Message ("$replacedCount Existing File(s) Kept In $replacedRoot" +
                          $(if ($counters.ReplacedNewer -gt 0) { ", $($counters.ReplacedNewer) Of Them Newer Than The Archive's" } else { '' }))
        }
        foreach ($w in $warnings) { Write-OperationStep @step -Phase 'restore' -Fraction 1 -Level 'warn' -Message $w }

        # What the archive holds for each source it restores. Schema 2 records
        # what was staged. Schema 1 recorded a count taken before the copy,
        # which a file created meanwhile made wrong, so what the zip held,
        # entry for entry, is used instead.
        Write-OperationStep @step -Phase 'compare' -Message 'Comparing Counts'
        $expected = foreach ($a in @($backupManifest['sources'] | Where-Object { $_ })) {
            $id = [string]$a['id']
            if ($notRestored.ContainsKey($id)) { continue }
            $files = [int]$a['files']
            if ($schema -lt 2) { $files = [int]$treeCounts[$id] }
            if ($ruleSkipped.ContainsKey($id)) { $files -= $ruleSkipped[$id] }
            if ($chosenOut.ContainsKey($id)) { $files -= $chosenOut[$id] }
            @{ id = $id; files = $files }
        }
        $verdict = Compare-RestoreCount -ManifestJson @{ sources = @($expected) } -ActualCounts $actualCounts
    }
    finally {
        # The extracted copy has done its job, or cannot finish it; left behind
        # it would hold gigabytes for nothing. Nothing at all stays in the temp
        # folder — the archive still holds MANIFEST.json and INVENTORY.md.
        # Beside a restore into a folder, those two stay.
        $clear = if ($tempWorkDir) { $WorkDir } else { $extractedTree }
        if (Test-Path -LiteralPath $clear) {
            try { Remove-Item -LiteralPath $clear -Recurse -Force } catch { }
        }
    }

    Write-OperationStep @step -Phase 'done' `
        -Message $(if ($verdict.AllMatched) { 'Restore Complete' } else { 'Restore Incomplete' })

    [pscustomobject]@{
        AllMatched     = $verdict.AllMatched
        Mismatches     = @($verdict.Mismatches)
        Counts         = $actualCounts
        TargetRoot     = $TargetRoot
        ClaudeDir      = $manifest.ClaudeDir
        WorkDir        = $(if ($tempWorkDir) { '' } else { $WorkDir })
        # Empty when the work folder is gone: the list is in the archive.
        InventoryPath  = $(if ($tempWorkDir) { '' } else { Join-Path $WorkDir 'INVENTORY.md' })
        ReplacedDir    = $(if ($replacedCount -gt 0) { $replacedRoot } else { '' })
        ReplacedCount  = $replacedCount
        FilesRewritten = $counters.FilesRewritten
        LinesRewritten = $counters.LinesRewritten
        FoldersRenamed = $dirOutcome['known'] + $dirOutcome['prefix']
        ProjectsLeftOut = $leftOut.Count
        SessionsKept   = $counters.SessionsKept
        SessionsAtRisk = $sessionsAtRisk
        Damaged        = $damaged.ToArray()
        Warnings       = @($room.Warning | Where-Object { $_ }) + @($warnings)
        Notes          = @($notes)
        SourceHost     = [string]$backupManifest['sourceHost']
        CreatedAt      = [string]$backupManifest['createdAt']
    }
}

function Invoke-GuiBackup {
    <#
    .SYNOPSIS
        Job body wrapper: runs a backup and reports into the progress table.
    #>
    [CmdletBinding()]
    param($Progress, $Arguments)

    Invoke-ClaudExtBackup -Destination $Arguments.Destination `
                        -SourceIds $Arguments.SourceIds `
                        -ToolRoot $Arguments.RepoRoot `
                        -ClaudeDir $Arguments.ClaudeDir `
                        -Progress $Progress
}

function Invoke-GuiRestore {
    <#
    .SYNOPSIS
        Job body wrapper: runs a restore and reports into the progress table.
    #>
    [CmdletBinding()]
    param($Progress, $Arguments)

    $mapping = @{}
    if ($Arguments.Mapping) {
        foreach ($k in $Arguments.Mapping.Keys) { $mapping[$k] = $Arguments.Mapping[$k] }
    }

    Invoke-ClaudExtRestore -Archive $Arguments.Archive -Mapping $mapping `
                           -TargetRoot $Arguments.TargetRoot -ClaudeDir $Arguments.ClaudeDir `
                           -ExcludeProject @($Arguments.ExcludeProject | Where-Object { $_ }) `
                           -KeepOldSessions:([bool]$Arguments.KeepOldSessions) `
                           -Progress $Progress
}
