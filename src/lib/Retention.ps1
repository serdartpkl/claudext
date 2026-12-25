# How long Claude Code keeps a session.
#
# When it starts, it deletes every session whose file was last changed longer
# ago than cleanupPeriodDays, 30 unless settings.json says otherwise. A restore
# keeps each session's own date, so an archive a few weeks old puts back
# sessions that the first start would delete again.

$script:ClaudExtDefaultRetentionDays = 30

function Get-ClaudExtRetention {
    <#
    .SYNOPSIS
        The cleanup period a settings.json asks for: Days, and whether it was
        set there (Explicit). Days is 0 when nothing would be deleted.
    .DESCRIPTION
        Takes the file's text, so it can come from an archive. No text, or
        text that is not JSON, means the default.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    $days = $null
    try {
        $settings = ConvertFrom-ClaudExtJson -Text $Text
        if ($settings -is [System.Collections.IDictionary]) { $days = $settings['cleanupPeriodDays'] }
    }
    catch { }
    if ($days -is [int] -or $days -is [long] -or $days -is [double] -or $days -is [bigint]) {
        # A century, however many nines someone wrote to say 'never': no file
        # is older, and a date can still be counted back that far.
        return [pscustomobject]@{ Days = [math]::Max(0, [int][math]::Min(36500, [double]$days)); Explicit = $true }
    }
    return [pscustomobject]@{ Days = $script:ClaudExtDefaultRetentionDays; Explicit = $false }
}

function Read-ClaudExtSettingsText {
    <#
    .SYNOPSIS
        The text of a settings.json, '' when there is none, or $null when it
        cannot be read now. Another program having it open is no obstacle.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $stream = [System.IO.FileStream]::new($Path, 'Open', 'Read', [System.IO.FileShare]'ReadWrite, Delete')
            $reader = [System.IO.StreamReader]::new($stream)
            try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        catch { if ($attempt -lt 3) { Start-Sleep -Milliseconds (150 * $attempt) } }
    }
    return $null
}

function Get-ClaudExtLiveSessionTimes {
    <#
    .SYNOPSIS
        When each session under a projects folder last changed, by
        '<project folder>/<file>'.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectsRoot)

    $times = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $ProjectsRoot -PathType Container)) { return $times }
    foreach ($dir in Get-ChildItem -LiteralPath $ProjectsRoot -Directory -Force -ErrorAction SilentlyContinue) {
        foreach ($f in Get-ChildItem -LiteralPath $dir.FullName -File -Force -Filter '*.jsonl' -ErrorAction SilentlyContinue) { $times["$($dir.Name)/$($f.Name)"] = $f.LastWriteTimeUtc }
    }
    return $times
}

function Get-ClaudExtLosingSessions {
    <#
    .SYNOPSIS
        Of some sessions, the dates of those a shorter cleanup period would
        now delete: kept under Before, past the end of After. None when the
        period did not get shorter.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Times,
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )

    # 0 is for ever.
    $was = if ($Before.Days -gt 0) { $Before.Days } else { [int]::MaxValue }
    if ($After.Days -le 0 -or $After.Days -ge $was) { return @() }
    $now = [DateTime]::UtcNow
    return @($Times | Where-Object { $age = ($now - $_).TotalDays; $age -gt $After.Days -and $age -le $was })
}

function Get-ClaudExtRetentionFor {
    <#
    .SYNOPSIS
        A cleanup period that keeps sessions as old as the oldest one: a year,
        or 90 days more than its age when that is longer — and never less than
        a period someone had set.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][DateTime]$OldestUtc,
        $Before
    )

    $age = [math]::Ceiling(([DateTime]::UtcNow - $OldestUtc).TotalDays)
    $set = if ($Before -and $Before.Explicit) { if ($Before.Days -gt 0) { $Before.Days } else { 36500 } } else { 0 }
    return [int][math]::Max([math]::Max(365, $age + 90), $set)
}

function Set-ClaudExtSetting {
    <#
    .SYNOPSIS
        Writes one setting into a settings.json, leaving every other as it is.
        The file is created when there is none.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value
    )

    $settings = [ordered]@{}
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $settings = Read-ClaudExtJson -Path $Path
        if ($settings -isnot [System.Collections.IDictionary]) { throw "$Path does not hold a JSON object." }
    }
    $settings[$Name] = $Value
    [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    Write-ClaudExtJson -Path $Path -Value $settings
}
