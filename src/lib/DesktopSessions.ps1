# The desktop app's list of Claude Code sessions.
#
# The conversations are the transcripts in ~/.claude/projects, which the app
# shares with the terminal. Its sidebar is not made from them: each session it
# lists has a small record of its own, claude-code-sessions/<account>/
# <organization>/local_<id>.json, with the title, the folder, whether it is
# archived or starred, and the transcript it continues. Without those records a
# restored machine has every conversation and shows none of them — and the app
# keeps only the transcripts it lists from being cleaned up.

function Get-ClaudExtRecordProjectPath {
    <#
    .SYNOPSIS
        The folder a desktop session record was started in, or ''.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    try { $record = Read-ClaudExtJson -Path $Path } catch { return '' }
    if ($record -isnot [System.Collections.IDictionary]) { return '' }
    foreach ($key in 'originCwd', 'cwd') { if ($record[$key] -is [string] -and $record[$key]) { return $record[$key] } }
    return ''
}

function ConvertTo-ClaudExtPortableRecord {
    <#
    .SYNOPSIS
        Rewrites a desktop session record in place with only the fields named,
        keeping its date. Returns $false for a record that is no use on another
        machine.
    .DESCRIPTION
        The app keeps far more in a record than its list needs, and adds to it
        with every release: the account's e-mail address, remote control links,
        permissions to control this computer's screen, connector set-ups, whose
        address can hold a key. So the fields to keep are named, not the ones
        to drop, and what a later version adds stays out until it is looked at.
        The app fills in the rest again.

        Inside the kept fields, anything whose name speaks of a secret or of
        the account goes as well. A connector list keeps its place, empty: the
        app expects one.

        A session on another computer (over SSH, or inside WSL) has its
        conversation there, and only that machine's address here.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$KeepKeys
    )

    $record = Read-ClaudExtJson -Path $Path
    if ($record -isnot [System.Collections.IDictionary] -or -not $record['sessionId']) { throw 'it is not a session record' }
    if ($record['sshConfig'] -or $record['wslConfig']) { return $false }

    $kept = [ordered]@{}
    foreach ($key in $record.Keys) { if ($KeepKeys -ccontains $key) { $kept[$key] = $record[$key] } }
    if ($record.Contains('remoteMcpServersConfig')) { $kept['remoteMcpServersConfig'] = @() }

    $pending = [System.Collections.Generic.Stack[object]]::new()
    $pending.Push($kept)
    while ($pending.Count -gt 0) {
        $node = $pending.Pop()
        if ($node -is [System.Collections.IDictionary]) {
            foreach ($key in @($node.Keys)) {
                if ([string]$key -match '(?i)token|secret|password|credential|authorization|api[_-]?key|private[_-]?key|e-?mail|account') { $node.Remove($key); continue }
                if ($node[$key] -is [System.Collections.IDictionary] -or $node[$key] -is [System.Collections.IList]) { $pending.Push($node[$key]) }
            }
        }
        else { foreach ($item in $node) { if ($item -is [System.Collections.IDictionary] -or $item -is [System.Collections.IList]) { $pending.Push($item) } } }
    }

    $when = [System.IO.File]::GetLastWriteTimeUtc($Path)
    Write-ClaudExtJson -Path $Path -Value $kept
    [System.IO.File]::SetLastWriteTimeUtc($Path, $when)
    return $true
}
