# Compress-Archive is deliberately not used anywhere in this project: the
# backup exceeds 3 GB and needs Zip64, which System.IO.Compression provides.
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-BackupArchive {
    <#
    .SYNOPSIS
        Zips a staging directory into a single archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$ArchivePath,
        # Called as ($fraction) while entries are written. CreateFromDirectory
        # would be one opaque call lasting minutes, so entries are added one at
        # a time instead — the archive it produces is the same.
        [scriptblock]$OnProgress
    )

    $SourceDir = Resolve-ClaudExtFullPath $SourceDir
    $ArchivePath = Resolve-ClaudExtFullPath $ArchivePath

    $archiveDir = Split-Path -Parent $ArchivePath
    if ($archiveDir -and -not (Test-Path -LiteralPath $archiveDir)) {
        New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null
    }

    $source = (Get-Item -LiteralPath $SourceDir -Force).FullName
    $cut = $source.TrimEnd('\', '/').Length
    $files = @(Get-ChildItem -LiteralPath $source -Recurse -File -Force)
    $totalBytes = [math]::Max(1L, ($files | Measure-Object -Property Length -Sum).Sum)

    # Written under a temporary name and moved over the final one only once
    # complete. Deleting the earlier archive first and writing in place meant a
    # failed run left neither the earlier backup nor a usable new one — and a
    # truncated zip under a name that looks finished.
    $partial = $ArchivePath + '.partial'
    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
    try {
        # The stream is held here, not by the zip, so it can be flushed out of
        # the system's cache and onto the drive before it is closed: a backup
        # drive is often unplugged the moment the page says it is done.
        $stream = [System.IO.FileStream]::new($partial, 'Create', 'ReadWrite', 'Read')
        $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            $written = 0L
            $index = 0
            foreach ($file in $files) {
                # Forward slashes are what the zip format specifies, and what
                # CreateFromDirectory wrote before this.
                $name = $file.FullName.Substring($cut).TrimStart('\', '/').Replace('\', '/')
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                    $zip, $file.FullName, $name, [System.IO.Compression.CompressionLevel]::Optimal)
                $written += $file.Length
                $index++
                if ($OnProgress -and $index % 25 -eq 0) { & $OnProgress ($written / $totalBytes) }
            }
        }
        finally {
            try { $zip.Dispose(); $stream.Flush($true) } finally { $stream.Dispose() }
        }
    }
    catch {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        throw
    }
    try {
        # An earlier archive of the same day may be read-only. File.Move with
        # overwrite refuses it where Remove-Item -Force does not, and the
        # backup then failed after all the work was done.
        if (Test-Path -LiteralPath $ArchivePath) { Remove-Item -LiteralPath $ArchivePath -Force }
        [System.IO.File]::Move($partial, $ArchivePath)
    }
    catch {
        # The .partial is complete at this point, so it is kept and named.
        throw "Could not put the archive in place at ${ArchivePath}: $($_.Exception.Message) The complete archive was left at $partial."
    }
    if ($OnProgress) { & $OnProgress 1.0 }

    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try { $entryCount = @($zip.Entries | Where-Object { $_.Name }).Count }
    finally { $zip.Dispose() }

    [pscustomobject]@{
        EntryCount = $entryCount
        # The files it set out to take, whatever became of the folder since.
        FileCount  = $files.Count
        Bytes      = (Get-Item -LiteralPath $ArchivePath).Length
    }
}

function Test-BackupArchive {
    <#
    .SYNOPSIS
        Verifies an archive opens, and reports its entry count and the room its
        files take unpacked.
    .DESCRIPTION
        Called before anything is written to the target system: nothing is
        restored from an archive that does not open.

        Opening reads only the list at the end of the file, which says nothing
        about the files themselves. With -Content every one of them is unpacked
        in memory and compared with the checksum recorded for it, and Damaged
        names those that do not match. A backup is not done until that has been
        read back.

        A checksum in the archive vouches for the file the archive was made
        from. -Expected holds the ones taken while reading the sources, by
        entry name, so a copy that went bad on its way there is found too, and
        Missing names the files that were copied and are not in the archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [switch]$Content,
        [System.Collections.IDictionary]$Expected,
        # Called as ($fraction) while -Content reads.
        [scriptblock]$OnProgress
    )

    $unusable = { param($why) [pscustomobject]@{ Valid = $false; EntryCount = 0; Bytes = 0L; Largest = 0L; Damaged = @(); Missing = @(); Error = $why } }
    if ([string]::IsNullOrWhiteSpace($ArchivePath)) { return & $unusable 'No archive selected.' }
    $ArchivePath = Resolve-ClaudExtFullPath $ArchivePath
    if (Test-Path -LiteralPath $ArchivePath -PathType Container) { return & $unusable 'That is a folder, not an archive.' }
    if (-not (Test-Path -LiteralPath $ArchivePath)) { return & $unusable 'Archive not found.' }

    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
        try {
            $files = @($zip.Entries | Where-Object { $_.Name })
            $bytes = 0L
            $largest = 0L
            foreach ($e in $files) { $bytes += $e.Length; if ($e.Length -gt $largest) { $largest = $e.Length } }
            $damaged = [System.Collections.Generic.List[string]]::new()
            $missing = @()
            if ($Expected) {
                $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                foreach ($e in $files) { [void]$names.Add($e.FullName) }
                $missing = @($Expected.Keys | Where-Object { -not $names.Contains($_) } | Sort-Object)
            }
            if ($Content) {
                $done = 0L
                $index = 0
                foreach ($e in $files) {
                    $want = if ($Expected) { $Expected[$e.FullName] }
                    if (($want -and ($want.Crc -ne $e.Crc32 -or $want.Length -ne $e.Length)) -or
                        -not [ClaudExt.Integrity]::EntryIsIntact($e)) { $damaged.Add($e.FullName) }
                    $done += $e.Length
                    $index++
                    if ($OnProgress -and $index % 25 -eq 0) { & $OnProgress ($done / [math]::Max(1L, $bytes)) }
                }
            }
        }
        finally { $zip.Dispose() }
        [pscustomobject]@{
            Valid = $true; EntryCount = $files.Count; Bytes = $bytes; Largest = $largest; Damaged = $damaged.ToArray(); Missing = $missing; Error = ''
        }
    }
    catch {
        # The raw text here is a nested .NET message — 'Exception calling
        # "OpenRead" with "1" argument(s): ...' — which tells a person nothing
        # they can act on. Classify it into something short instead.
        $reason = switch -Regex ($_.Exception.Message) {
            'denied|UnauthorizedAccess'   { 'Access to that file is denied.'; break }
            'being used by another|in use' { 'That file is open in another program.'; break }
            'Central Directory|End of Central|not a valid|corrupt' { 'That file is not a zip archive.'; break }
            default                       { 'Archive is not usable.' }
        }
        & $unusable $reason
    }
}

function Expand-BackupArchive {
    <#
    .SYNOPSIS
        Extracts an archive into a target directory, returning the file count.
    .DESCRIPTION
        Every file is compared with the checksum the archive recorded for it.
        .NET does not do that by itself: a damaged session would be written out
        and counted like any other. A file that does not match is removed again
        and added to -Damaged; without that list it stops the extraction.

        An entry that is fine and still cannot be unpacked — a virus scanner
        holds or removes the new file — costs only itself: it is tried again a
        few times and then added to -Blocked with the reason. A full drive
        stops everything.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [Parameter(Mandatory)][string]$TargetDir,
        # Called as ($fraction) while entries are extracted.
        [scriptblock]$OnProgress,
        # Collects the names of files that are not what was archived.
        [System.Collections.Generic.List[string]]$Damaged,
        # Collects 'name|reason' of files this machine would not let be written.
        [System.Collections.Generic.List[string]]$Blocked
    )

    $ArchivePath = Resolve-ClaudExtFullPath $ArchivePath
    $TargetDir = Resolve-ClaudExtFullPath $TargetDir

    if (-not (Test-Path -LiteralPath $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }

    # A drive root keeps its separator: 'E:' alone is the current folder on E.
    $root = Get-ClaudExtTrimmedPath $TargetDir
    $rootWithSeparator = if ($root.EndsWith('\') -or $root.EndsWith('/')) { $root }
                         else { $root + [System.IO.Path]::DirectorySeparatorChar }
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase }
                  else { [System.StringComparison]::Ordinal }

    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $entries = @($zip.Entries)
        $totalBytes = [math]::Max(1L, ($entries | Measure-Object -Property Length -Sum).Sum)
        $done = 0L
        $index = 0
        foreach ($entry in $entries) {
            $destination = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $entry.FullName))

            # ExtractToDirectory refused entries that climb out of the target
            # with '..'; extracting by hand has to keep that promise itself.
            if (-not $destination.StartsWith($rootWithSeparator, $comparison)) {
                throw "Archive entry '$($entry.FullName)' points outside the target folder."
            }

            if (-not $entry.Name) {
                [void][System.IO.Directory]::CreateDirectory($destination)
                continue
            }

            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($destination))
            $why = ''
            $entryIntact = $null
            for ($attempt = 1; $attempt -le 4; $attempt++) {
                $why = ''
                try {
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $true)
                    if ([ClaudExt.Integrity]::FileMatches($destination, $entry.Crc32, $entry.Length)) { break }
                    $why = 'it did not read back as it was written'
                }
                catch {
                    if (Test-ClaudExtDiskFull $_) { throw }
                    $why = ($_.Exception.InnerException ?? $_.Exception).Message
                }
                # The archive's fault, or this machine's?
                if ($null -eq $entryIntact) { $entryIntact = [ClaudExt.Integrity]::EntryIsIntact($entry) }
                if (-not $entryIntact) { break }
                Start-Sleep -Milliseconds (200 * $attempt)
            }
            $done += $entry.Length
            if (-not $why) { $index++ }
            else {
                try { if ([System.IO.File]::Exists($destination)) { [System.IO.File]::Delete($destination) } } catch { }
                if (-not $entryIntact) {
                    if ($null -eq $Damaged) { throw "The archive is damaged: '$($entry.FullName)' is not what was archived." }
                    $Damaged.Add($entry.FullName)
                }
                else {
                    if ($null -eq $Blocked) { throw "'$($entry.FullName)' could not be unpacked: $why" }
                    $Blocked.Add("$($entry.FullName)|$why")
                }
            }
            if ($OnProgress -and $index % 25 -eq 0) { & $OnProgress ($done / $totalBytes) }
        }
    }
    finally { $zip.Dispose() }
    if ($OnProgress) { & $OnProgress 1.0 }

    return $index
}
