# Whether bytes are still the bytes that were written, and whether there is
# room to write them.
#
# A zip carries a CRC-32 of every file in it, but .NET does not compare it when
# an entry is read: an archive with a flipped bit used to restore a damaged
# session, count one file, and report success. A small C# class does the
# comparing, because it runs over every byte of a backup.

if (-not ('ClaudExt.Integrity' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Text;

namespace ClaudExt
{
    public static class Integrity
    {
        private static readonly uint[][] T = MakeTables();

        private static uint[][] MakeTables()
        {
            var t = new uint[8][];
            for (int j = 0; j < 8; j++) t[j] = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
                t[0][i] = c;
            }
            for (int i = 0; i < 256; i++)
                for (int j = 1; j < 8; j++) t[j][i] = (t[j - 1][i] >> 8) ^ t[0][t[j - 1][i] & 0xFF];
            return t;
        }

        // Eight bytes at a time: byte by byte this would cost more than
        // unpacking the archive does.
        private static uint Append(uint c, byte[] b, int n)
        {
            int i = 0;
            for (; i + 8 <= n; i += 8)
            {
                uint lo = c ^ (uint)(b[i] | b[i + 1] << 8 | b[i + 2] << 16 | b[i + 3] << 24);
                uint hi = (uint)(b[i + 4] | b[i + 5] << 8 | b[i + 6] << 16 | b[i + 7] << 24);
                c = T[7][lo & 0xFF] ^ T[6][(lo >> 8) & 0xFF] ^ T[5][(lo >> 16) & 0xFF] ^ T[4][lo >> 24]
                  ^ T[3][hi & 0xFF] ^ T[2][(hi >> 8) & 0xFF] ^ T[1][(hi >> 16) & 0xFF] ^ T[0][hi >> 24];
            }
            for (; i < n; i++) c = T[0][(c ^ b[i]) & 0xFF] ^ (c >> 8);
            return c;
        }

        private static bool Matches(Stream stream, uint crc, long length)
        {
            var buffer = new byte[1 << 17];
            uint c = 0xFFFFFFFF;
            long total = 0;
            int read;
            while ((read = stream.Read(buffer, 0, buffer.Length)) > 0) { c = Append(c, buffer, read); total += read; }
            return total == length && (c ^ 0xFFFFFFFF) == crc;
        }

        // Reads an entry from end to end. One that cannot be unpacked, or that
        // the drive cannot read, is not intact either.
        public static bool EntryIsIntact(ZipArchiveEntry entry)
        {
            try { using (var stream = entry.Open()) return Matches(stream, entry.Crc32, entry.Length); }
            catch (InvalidDataException) { return false; }
            catch (IOException) { return false; }
        }

        // Shared with everyone: a virus scanner looks at a new file the moment
        // it is closed, and must not make an intact one look unreadable.
        public static bool FileMatches(string path, uint crc, long length)
        {
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
                return Matches(stream, crc, length);
        }

        // Copies a file and returns the CRC-32 of the bytes read from it, with
        // the count in length: what the copy, and the archive made from it,
        // are held against.
        public static uint CopyFile(string from, string to, out long length)
        {
            var buffer = new byte[1 << 17];
            uint c = 0xFFFFFFFF;
            length = 0;
            using (var source = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1))
            using (var target = new FileStream(to, FileMode.Create, FileAccess.Write, FileShare.None, 1))
            {
                int read;
                while ((read = source.Read(buffer, 0, buffer.Length)) > 0)
                {
                    c = Append(c, buffer, read);
                    target.Write(buffer, 0, read);
                    length += read;
                }
            }
            return c ^ 0xFFFFFFFF;
        }

        // Reading back right after writing would be answered from memory.
        // Opening a file unbuffered makes Windows let go of what it holds of
        // it, so the next read comes from the drive. A courtesy, not a promise.
        public static void ForgetCached(string path)
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) return;
            try { using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, (FileOptions)0x20000000)) { } }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetDiskFreeSpaceExW(string directory, out ulong available, out ulong total, out ulong free);
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumePathNameW(string path, StringBuilder volume, uint length);

        // Asked about the folder itself, so a junction or a drive mounted in a
        // folder answers for where it leads.
        public static long WindowsFreeSpace(string directory, out string volume)
        {
            volume = "";
            ulong available, total, free;
            var name = new StringBuilder(1024);
            if (!GetDiskFreeSpaceExW(directory, out available, out total, out free)) return -1;
            if (!GetVolumePathNameW(directory, name, (uint)name.Capacity)) return -1;
            volume = name.ToString();
            return available > long.MaxValue ? long.MaxValue : (long)available;
        }

        // Finished lines only: a file cut off in the middle of its last line
        // must not look as long as the whole one.
        public static long CountLines(string path)
        {
            var buffer = new byte[1 << 17];
            long lines = 0;
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
            {
                int read;
                while ((read = stream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    for (int i = 0; i < read; i++) if (buffer[i] == (byte)'\n') lines++;
                }
            }
            return lines;
        }
    }
}
'@
}

function Test-ClaudExtDiskFull {
    <#
    .SYNOPSIS
        True when an error means the drive has no room left: the one failure
        that every later file would meet as well.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    # ERROR_HANDLE_DISK_FULL and ERROR_DISK_FULL; ENOSPC elsewhere.
    $codes = if ($IsWindows) { 39, 112 } else { 28 }
    for ($e = $ErrorRecord.Exception; $e; $e = $e.InnerException) {
        if ($e -is [System.IO.IOException] -and ($e.HResult -band 0xFFFF) -in $codes) { return $true }
    }
    return $false
}

function Get-ClaudExtFreeSpace {
    <#
    .SYNOPSIS
        The free bytes on the volume a path is, or would be, on, and which
        volume that is; $null when there is no telling.
    .DESCRIPTION
        The path does not have to exist yet. A network share answers no such
        question in .NET, so it returns $null and nothing is refused for it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        if ($full.StartsWith('\\')) { return $null }
        while (-not [System.IO.Directory]::Exists($full)) {
            $up = [System.IO.Path]::GetDirectoryName($full)
            if (-not $up -or $up -eq $full) { return $null }
            $full = $up
        }
        if ($IsWindows) {
            $volume = ''
            $free = [ClaudExt.Integrity]::WindowsFreeSpace($full, [ref]$volume)
            if ($free -lt 0) { return $null }
            return [pscustomobject]@{ Volume = $volume.ToUpperInvariant(); Free = $free }
        }
        $drive = [System.IO.DriveInfo]::new($full)
        if (-not $drive.IsReady) { return $null }
        return [pscustomobject]@{ Volume = $drive.Name.ToUpperInvariant(); Free = [long]$drive.AvailableFreeSpace }
    }
    catch { return $null }
}

function Format-ClaudExtSize {
    # A size as a person reads it, for messages about room on a drive.
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f [math]::Max(1, [math]::Ceiling($Bytes / 1MB))
}

function Test-ClaudExtRoom {
    <#
    .SYNOPSIS
        Says whether what is about to be written fits, before any of it is.
    .DESCRIPTION
        Needs is a list of @{ Path; Sure; Likely }: bytes that will certainly
        be needed on that path's volume, and bytes that probably will. Needs
        on one volume add up. Problem is set when even the certain part does
        not fit — the caller refuses — and Warning when only the likely part
        does not. A volume whose free space is unknown gets neither.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Needs)

    $volumes = @{}
    foreach ($need in $Needs) {
        $space = Get-ClaudExtFreeSpace -Path $need.Path
        if (-not $space) { continue }
        if (-not $volumes.ContainsKey($space.Volume)) { $volumes[$space.Volume] = @{ Free = $space.Free; Sure = 0L; Likely = 0L } }
        $volumes[$space.Volume].Sure += [long]$need.Sure
        $volumes[$space.Volume].Likely += [long]$need.Likely
    }
    $problem = ''
    $warning = ''
    foreach ($name in $volumes.Keys) {
        $v = $volumes[$name]
        if ($v.Free -lt $v.Sure) {
            $problem = "Not enough room on ${name}: about $(Format-ClaudExtSize $v.Likely) is needed there and $(Format-ClaudExtSize $v.Free) is free."
        }
        elseif ($v.Free -lt $v.Likely) {
            $warning = "$name may run out of room: about $(Format-ClaudExtSize $v.Likely) is needed there and $(Format-ClaudExtSize $v.Free) is free."
        }
    }
    [pscustomobject]@{ Problem = $problem; Warning = $warning }
}
