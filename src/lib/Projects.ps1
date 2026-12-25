# The projects an archive holds, and which recorded path belongs to which of
# them — so a restore can leave out the projects a person unticks, together
# with everything that names them: their sessions and memory, their records in
# ~/.claude.json and their prompt history.

function Get-ArchiveProjectDirs {
    <#
    .SYNOPSIS
        Maps each transcript folder in an archive to the real path it was
        named after, as far as the archive records it.
    .DESCRIPTION
        Recorded at backup time since schema 2, and rebuilt by encoding every
        recorded project path for older archives. A folder no recorded path
        encodes to is not in the map: its path is unknown.

        Keyed exactly: these are folder names, and on a case-sensitive file
        system two of them can differ in case alone.

        With -ArchiveDirs, the folders the archive really holds, a rebuilt
        name is kept only for one of them, under its own spelling: a worktree
        whose sessions are filed under its repository has no folder of its
        own, and must not pass for a project that could be left out alone.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$BackupManifest,
        [string[]]$ArchiveDirs
    )

    $dirs = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
    $recorded = $BackupManifest['projectDirs']
    if ($recorded -is [System.Collections.IDictionary]) {
        foreach ($k in $recorded.Keys) { $dirs[[string]$k] = [string]$recorded[$k] }
        return $dirs
    }

    $exact = $null
    if ($PSBoundParameters.ContainsKey('ArchiveDirs')) {
        $exact = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $folded = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($d in @($ArchiveDirs | Where-Object { $_ })) {
            [void]$exact.Add($d)
            if (-not $folded.ContainsKey($d)) { $folded[$d] = [System.Collections.Generic.List[string]]::new() }
            $folded[$d].Add($d)
        }
    }
    foreach ($p in @($BackupManifest['projectPaths'] | Where-Object { $_ })) {
        $name = ConvertTo-ProjectDirName ([string]$p)
        if ($null -ne $exact -and -not $exact.Contains($name)) {
            # A Windows path names its folder in any case — when only one fits.
            if ((Test-ClaudExtWindowsStylePath ([string]$p)) -and $folded.ContainsKey($name) -and $folded[$name].Count -eq 1) {
                $name = $folded[$name][0]
            }
            else { continue }
        }
        if (-not $dirs.ContainsKey($name)) { $dirs[$name] = [string]$p }
    }
    return $dirs
}

function New-ClaudExtProjectIndex {
    <#
    .SYNOPSIS
        Builds the lookup Find-ClaudExtProjectOwner answers from.
    .DESCRIPTION
        One entry per project folder whose path is known. A project owns its
        own path and everything inside it — a worktree, a subfolder a session
        ran in — except where a deeper project begins.

        A project that is the old home, a folder above it, or a drive or share
        root owns its own path only. Otherwise leaving it out would take every
        other folder under it along.
    #>
    [CmdletBinding()]
    param(
        [System.Collections.IDictionary]$ProjectDirs = @{},
        [AllowEmptyString()][string]$SourceHome
    )

    $homeKey = Get-ClaudExtPathKey $SourceHome
    # Path keys are already folded for Windows paths, and exact for the rest.
    $exact = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $deep = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)

    foreach ($dir in $ProjectDirs.Keys) {
        $key = Get-ClaudExtPathKey ([string]$ProjectDirs[$dir])
        if (-not $key -or $exact.ContainsKey($key)) { continue }
        $exact[$key] = [string]$dir

        $sep = if (Test-ClaudExtWindowsStylePath $key) { '\' } else { '/' }
        $isRoot = $key.EndsWith($sep) -or ($sep -eq '\' -and $key -match '^\\\\[^\\]+\\[^\\]+$')
        $holdsHome = [bool]$homeKey -and ($homeKey -eq $key -or $homeKey.StartsWith($key + $sep, [System.StringComparison]::Ordinal))
        if (-not $isRoot -and -not $holdsHome) { $deep[$key] = [string]$dir }
    }

    [pscustomobject]@{ Exact = $exact; Deep = $deep }
}

function Find-ClaudExtProjectOwner {
    <#
    .SYNOPSIS
        The project folder a recorded path belongs to, or '' when it belongs
        to none.
    .DESCRIPTION
        The path's own project first, then the nearest folder above it that is
        a project owning what lies inside it. Separators, case and a trailing
        separator do not matter for a Windows path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]$Index,
        [AllowEmptyString()][string]$Path
    )

    $key = Get-ClaudExtPathKey $Path
    if (-not $key) { return '' }
    $dir = $null
    if ($Index.Exact.TryGetValue($key, [ref]$dir)) { return $dir }

    $sep = if (Test-ClaudExtWindowsStylePath $key) { '\' } else { '/' }
    $current = $key
    while ($true) {
        $i = $current.LastIndexOf($sep)
        if ($i -gt 0) {
            $parent = $current.Substring(0, $i)
            # 'c:' is the current folder on C, not its root.
            if ($parent -match '^[a-z]:$') { $parent += '\' }
        }
        elseif ($i -eq 0 -and $current.Length -gt 1) { $parent = $sep }
        else { break }
        if ($parent -eq $current) { break }
        if ($Index.Deep.TryGetValue($parent, [ref]$dir)) { return $dir }
        $current = $parent
    }
    return ''
}

function Get-ArchiveProjectList {
    <#
    .SYNOPSIS
        Every project folder in an archive, with what it holds: sessions,
        files, size, and when a session in it last changed.
    .DESCRIPTION
        Read from the zip's directory alone, so it is quick even for an archive
        of gigabytes: nothing is extracted. A folder whose path the archive
        does not record is listed by its name, with Path empty.

        OldSessions counts the sessions last changed more than -OlderThanDays
        ago, the ones Claude Code would delete when it next starts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [Parameter(Mandatory)]$BackupManifest,
        # 0: nothing is too old.
        [int]$OlderThanDays = 0
    )

    $prefix = 'claude/transcripts/'
    $stats = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $cutoff = if ($OlderThanDays -gt 0) { [DateTimeOffset]::Now.AddDays(-$OlderThanDays) } else { [DateTimeOffset]::MinValue }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-ClaudExtFullPath $ArchivePath))
    try {
        foreach ($entry in $zip.Entries) {
            if (-not $entry.Name) { continue }
            $name = $entry.FullName.Replace('\', '/')
            if (-not $name.StartsWith($prefix, [System.StringComparison]::Ordinal)) { continue }
            $rest = $name.Substring($prefix.Length)
            $slash = $rest.IndexOf('/')
            # A file loose in the projects folder belongs to no project.
            if ($slash -le 0) { continue }
            $dir = $rest.Substring(0, $slash)

            $s = $null
            if (-not $stats.TryGetValue($dir, [ref]$s)) {
                $s = @{ Files = 0; Bytes = 0L; Sessions = 0; Old = 0; LastSession = $null; LastAny = $null }
                $stats[$dir] = $s
            }
            $s.Files++
            $s.Bytes += $entry.Length
            $when = $entry.LastWriteTime
            if ($null -eq $s.LastAny -or $when -gt $s.LastAny) { $s.LastAny = $when }
            # A session is a transcript at the top of its folder; subagents and
            # tool output sit in folders below it.
            $inner = $rest.Substring($slash + 1)
            if (-not $inner.Contains('/') -and $inner.EndsWith('.jsonl', [System.StringComparison]::OrdinalIgnoreCase)) {
                $s.Sessions++
                if ($when -lt $cutoff) { $s.Old++ }
                if ($null -eq $s.LastSession -or $when -gt $s.LastSession) { $s.LastSession = $when }
            }
        }
    }
    finally { $zip.Dispose() }

    $known = Get-ArchiveProjectDirs -BackupManifest $BackupManifest -ArchiveDirs @($stats.Keys)
    $list = foreach ($dir in $stats.Keys) {
        $s = $stats[$dir]
        $last = if ($s.LastSession) { $s.LastSession } else { $s.LastAny }
        [pscustomobject]@{
            Dir      = $dir
            Path     = $(if ($known.ContainsKey($dir)) { [string]$known[$dir] } else { '' })
            Sessions = $s.Sessions
            OldSessions = $s.Old
            Files    = $s.Files
            Bytes    = $s.Bytes
            LastUsed = $(if ($last) { $last.UtcDateTime.ToString('o') } else { '' })
        }
    }
    # Named projects in path order, then the folders no path names.
    return @($list | Sort-Object @{ Expression = { [bool]$_.Path }; Descending = $true },
                                 @{ Expression = { $(if ($_.Path) { $_.Path } else { $_.Dir }).ToLowerInvariant() } })
}

function Get-ArchiveProjectBytes {
    <#
    .SYNOPSIS
        The unpacked size of the named project folders in an archive.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [AllowNull()][string[]]$Dir
    )

    $wanted = @($Dir | Where-Object { $_ })
    if ($wanted.Count -eq 0) { return 0L }
    $total = 0L
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        foreach ($e in $zip.Entries) {
            $part = $e.FullName.Split('/', 4)
            if ($part.Count -eq 4 -and $part[1] -ceq 'transcripts' -and $wanted -ccontains $part[2]) { $total += $e.Length }
        }
    }
    finally { $zip.Dispose() }
    return $total
}

function Remove-ClaudExtProjectHistory {
    <#
    .SYNOPSIS
        Drops the prompts of left-out projects from a history.jsonl, keeping
        every other line byte for byte.
    .DESCRIPTION
        A line belongs to the project its "project" field names. A line that
        names none, or cannot be read as JSON, is kept as it is. The file's
        date is kept too. Returns how many lines were dropped and how many
        that hold anything were kept.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Index,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$LeftOut
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $kept = [System.IO.MemoryStream]::new($bytes.Length)
    $dropped = 0
    $keptLines = 0
    $start = 0
    while ($start -lt $bytes.Length) {
        $end = [Array]::IndexOf($bytes, [byte]10, $start)
        $next = if ($end -lt 0) { $bytes.Length } else { $end + 1 }
        $text = [System.Text.Encoding]::UTF8.GetString($bytes, $start, $next - $start)

        $project = ''
        if ($text.Contains('"project"')) {
            try {
                $record = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                if ($record -is [System.Collections.IDictionary] -and $record['project'] -is [string]) { $project = $record['project'] }
            }
            catch { $project = '' }
        }
        $owner = if ($project) { Find-ClaudExtProjectOwner -Index $Index -Path $project } else { '' }
        if ($owner -and $LeftOut.Contains($owner)) { $dropped++ }
        else {
            $kept.Write($bytes, $start, $next - $start)
            if ($text.Trim()) { $keptLines++ }
        }
        $start = $next
    }

    if ($dropped -gt 0) {
        $when = [System.IO.File]::GetLastWriteTimeUtc($Path)
        [System.IO.File]::WriteAllBytes($Path, $kept.ToArray())
        [System.IO.File]::SetLastWriteTimeUtc($Path, $when)
    }
    [pscustomobject]@{ Dropped = $dropped; Kept = $keptLines }
}

function Remove-ClaudExtProjectRecords {
    <#
    .SYNOPSIS
        Drops the records of left-out projects from a ~/.claude.json: their
        entries under 'projects', and their paths under 'githubRepoPaths'.
    .DESCRIPTION
        Every spelling of a project's path goes, its worktrees and subfolders
        with it. A repository left with no path at all goes too. Everything
        else in the file stays. Returns the number of project entries dropped.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Index,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$LeftOut
    )

    $json = Read-ClaudExtJson -Path $Path
    if ($json -isnot [System.Collections.IDictionary]) { return 0 }
    $isLeftOut = { param($p) $o = Find-ClaudExtProjectOwner -Index $Index -Path ([string]$p); [bool]$o -and $LeftOut.Contains($o) }

    $dropped = 0
    $changed = $false
    $projects = $json['projects']
    if ($projects -is [System.Collections.IDictionary]) {
        foreach ($k in @($projects.Keys)) {
            if (& $isLeftOut $k) { $projects.Remove($k); $dropped++; $changed = $true }
        }
    }
    $repos = $json['githubRepoPaths']
    if ($repos -is [System.Collections.IDictionary]) {
        foreach ($repo in @($repos.Keys)) {
            $paths = @($repos[$repo])
            if (@($paths | Where-Object { $_ -isnot [string] }).Count -gt 0) { continue }
            $keep = @($paths | Where-Object { -not (& $isLeftOut $_) })
            if ($keep.Count -eq $paths.Count) { continue }
            if ($keep.Count -eq 0) { $repos.Remove($repo) } else { $repos[$repo] = $keep }
            $changed = $true
        }
    }

    if ($changed) {
        $when = [System.IO.File]::GetLastWriteTimeUtc($Path)
        Write-ClaudExtJson -Path $Path -Value $json
        [System.IO.File]::SetLastWriteTimeUtc($Path, $when)
    }
    return $dropped
}
