#Requires -Version 5.1

if (-not ('ScoopBucket.ReparsePointInspector' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace ScoopBucket {
    public static class ReparsePointInspector {
        private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        private const uint FILE_SHARE_ALL = 0x00000007;
        private const uint OPEN_EXISTING = 3;
        private const uint FSCTL_GET_REPARSE_POINT = 0x000900A8;
        private const uint IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003;
        private const uint IO_REPARSE_TAG_SYMLINK = 0xA000000C;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFileW(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(
            IntPtr hDevice,
            uint dwIoControlCode,
            IntPtr lpInBuffer,
            uint nInBufferSize,
            byte[] lpOutBuffer,
            uint nOutBufferSize,
            out uint lpBytesReturned,
            IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        public static bool IsNameSurrogateLink(string path) {
            IntPtr handle = CreateFileW(
                path,
                0,
                FILE_SHARE_ALL,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle == IntPtr.Zero || handle == new IntPtr(-1)) {
                return false;
            }
            try {
                byte[] buffer = new byte[16384];
                uint bytesReturned;
                if (!DeviceIoControl(
                    handle,
                    FSCTL_GET_REPARSE_POINT,
                    IntPtr.Zero,
                    0,
                    buffer,
                    (uint)buffer.Length,
                    out bytesReturned,
                    IntPtr.Zero) || bytesReturned < 4) {
                    return false;
                }
                uint tag = BitConverter.ToUInt32(buffer, 0);
                return tag == IO_REPARSE_TAG_MOUNT_POINT || tag == IO_REPARSE_TAG_SYMLINK;
            } finally {
                CloseHandle(handle);
            }
        }
    }
}
'@
}

function Resolve-NormalizedPath {
    param (
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    # Strip Windows device prefixes (e.g. \\?\ and \\?\UNC\) that .NET / PS 7 may expose on junction targets.
    if ($Path -match '^\\\\\?\\UNC\\(.+)$') {
        $trimmed = '\\' + $Matches[1]
    } else {
        $trimmed = $Path -replace '^(\\\\\?\\|\\\?\?\\)', ''
    }

    if (-not [System.IO.Path]::IsPathRooted($trimmed)) {
        $baseDir = if ($PWD -and $PWD.Provider.Name -eq 'FileSystem') {
            $PWD.ProviderPath
        } else {
            [System.Environment]::CurrentDirectory
        }
        $trimmed = [System.IO.Path]::Combine($baseDir, $trimmed)
    }

    $full = [System.IO.Path]::GetFullPath($trimmed)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        $full = $full.TrimEnd('\', '/')
    }

    return $full
}

function Test-ReparseLink {
    param (
        [Parameter(Mandatory = $true)]
        [System.IO.FileSystemInfo] $Item
    )

    if (-not ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        return $false
    }

    if ($Item.LinkType -in @('Junction', 'SymbolicLink')) {
        return $true
    }

    # Distinguish broken junctions/symlinks (where PS 5.1 may leave LinkType null)
    # from OneDrive Files On-Demand cloud placeholders (IO_REPARSE_TAG_CLOUD*).
    return [ScoopBucket.ReparsePointInspector]::IsNameSurrogateLink($Item.FullName)
}

function Remove-ReparseLinkItem {
    param (
        [Parameter(Mandatory = $true)]
        [System.IO.FileSystemInfo] $Item
    )

    if ($Item.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
        $Item.Attributes = $Item.Attributes -bxor [System.IO.FileAttributes]::ReadOnly
    }
    $Item.Delete()
}

function Remove-DirectoryTreeSafe {
    param (
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return
    }

    # Unlink junctions/symlinks via .Delete() instead of recursing into their targets
    # (Windows PowerShell 5.1's Remove-Item -Recurse traverses directory junctions!).
    if (Test-ReparseLink -Item $item) {
        Remove-ReparseLinkItem -Item $item
        return
    }

    if ($item.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction Stop)) {
            Remove-DirectoryTreeSafe -Path $child.FullName
        }
    }

    if ($item.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
        $item.Attributes = $item.Attributes -bxor [System.IO.FileAttributes]::ReadOnly
    }
    Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
}

function Copy-DirectoryMerge {
    param (
        [Parameter(Mandatory = $true)]
        [string] $SourcePath,

        [Parameter(Mandatory = $true)]
        [string] $DestinationPath
    )

    if (-not (Test-Path -LiteralPath $DestinationPath -PathType Container)) {
        New-Item -Path $DestinationPath -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    $sourceDirItem = Get-Item -LiteralPath $SourcePath -Force -ErrorAction SilentlyContinue
    if ($null -ne $sourceDirItem) {
        $dirFlags = $sourceDirItem.Attributes -band ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System)
        if ($dirFlags) {
            $destDirItem = Get-Item -LiteralPath $DestinationPath -Force -ErrorAction Stop
            $destDirItem.Attributes = $destDirItem.Attributes -bor $dirFlags
        }
    }

    $unmigrated = $false
    foreach ($entry in @(Get-ChildItem -LiteralPath $SourcePath -Force -ErrorAction Stop)) {
        $targetPath = Join-Path $DestinationPath $entry.Name
        $targetItem = Get-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue

        # Never traverse into nested junctions/symlinks; leave them untouched and avoid
        # deleting the source tree when one is encountered at any depth.
        if (Test-ReparseLink -Item $entry) {
            Write-Warning "Skipping nested reparse link '$($entry.FullName)' during migration."
            $unmigrated = $true
            continue
        }

        if ($entry.PSIsContainer) {
            if ($null -eq $targetItem -or ($targetItem.PSIsContainer -and -not (Test-ReparseLink -Item $targetItem))) {
                # Always recurse directory-by-directory via non-destructive copy:
                # 1. Works across volumes (C:\...\AppData -> D:\Scoop\persist\...), where Move-Item fails;
                # 2. Enforces nested reparse-link detection at all directory depths;
                # 3. Keeps $SourcePath completely intact if a later entry hits a conflict or error.
                $childUnmigrated = Copy-DirectoryMerge -SourcePath $entry.FullName -DestinationPath $targetPath
                if ($childUnmigrated) {
                    $unmigrated = $true
                }
            } else {
                # A file or reparse link already occupies the same name in $persistPath; do not
                # delete the source directory silently so the user can resolve the conflict.
                Write-Warning "Skipping migration of directory '$($entry.FullName)': a conflicting entry already exists at '$targetPath'."
                $unmigrated = $true
            }
        } else {
            if ($null -eq $targetItem) {
                Copy-Item -LiteralPath $entry.FullName -Destination $targetPath -Force -ErrorAction Stop
                $fileFlags = $entry.Attributes -band ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System -bor [System.IO.FileAttributes]::ReadOnly)
                if ($fileFlags) {
                    $copiedItem = Get-Item -LiteralPath $targetPath -Force -ErrorAction Stop
                    $copiedItem.Attributes = $copiedItem.Attributes -bor $fileFlags
                }
            } elseif ($targetItem.PSIsContainer -or (Test-ReparseLink -Item $targetItem)) {
                Write-Warning "Skipping migration of file '$($entry.FullName)': a conflicting entry already exists at '$targetPath'."
                $unmigrated = $true
            }
            # Otherwise a regular persisted file already exists: keep persisted data intact;
            # New-PersistDirectory cleans up the source tree only after the full merge and
            # junction swap succeed.
        }
    }

    return $unmigrated
}

function New-PersistDirectory {
    param (
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $dataPath,

        [Parameter(Mandatory = $true, Position = 1)]
        [string] $persistPath,

        [switch] $Migrate
    )

    $normalizedData = Resolve-NormalizedPath -Path $dataPath
    $normalizedPersist = Resolve-NormalizedPath -Path $persistPath

    if ($normalizedData -ieq $normalizedPersist) {
        New-Item -Path $normalizedPersist -ItemType Directory -Force -ErrorAction Stop | Out-Null
        return
    }

    $sep = [System.IO.Path]::DirectorySeparatorChar
    $dataPrefix = $normalizedData.TrimEnd($sep) + $sep
    $persistPrefix = $normalizedPersist.TrimEnd($sep) + $sep
    if ($normalizedPersist.StartsWith($dataPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
        $normalizedData.StartsWith($persistPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Data path '$normalizedData' and persist path '$normalizedPersist' must not overlap."
    }

    # Ensure persist directory exists
    if (-not (Test-Path -LiteralPath $normalizedPersist -PathType Container)) {
        New-Item -Path $normalizedPersist -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    # Use Get-Item -Force instead of Test-Path alone: in Windows PowerShell 5.1,
    # Test-Path returns $false for broken junctions even though the reparse point still exists.
    $dataPathItem = Get-Item -LiteralPath $normalizedData -Force -ErrorAction SilentlyContinue
    if ($null -ne $dataPathItem) {
        if (Test-ReparseLink -Item $dataPathItem) {
            # Idempotent: skip if this junction already points to the exact persist target
            $currentTarget = @($dataPathItem.Target | Select-Object -First 1)
            if ($dataPathItem.LinkType -eq 'Junction' -and $currentTarget.Count -gt 0 -and $currentTarget[0]) {
                $normalizedTarget = Resolve-NormalizedPath -Path $currentTarget[0]
                if ($normalizedTarget -ieq $normalizedPersist) {
                    return
                }
            }

            # Remove old or broken junction without touching its target's contents.
            Remove-ReparseLinkItem -Item $dataPathItem
        } elseif (-not $dataPathItem.PSIsContainer) {
            # Refuse to silently destroy a regular file occupying the expected directory path.
            throw "Cannot create persist junction at '$normalizedData': a regular file already exists at that path."
        } else {
            if ($Migrate) {
                $hasUnmigrated = Copy-DirectoryMerge -SourcePath $normalizedData -DestinationPath $normalizedPersist
                if ($hasUnmigrated) {
                    throw "Migration from '$normalizedData' to '$normalizedPersist' had unresolved conflicts; aborting before removing source directory."
                }
            }

            # Rename the original directory to a sibling backup first, create the junction,
            # and remove the backup safely only after the junction is live (rolling back on error).
            $backupPath = "$normalizedData.scoop-migrate-$([guid]::NewGuid().ToString('N'))"
            Move-Item -LiteralPath $normalizedData -Destination $backupPath -Force -ErrorAction Stop
            $junctionCreated = $false
            try {
                New-Item -ItemType Junction -Path $normalizedData -Target $normalizedPersist -ErrorAction Stop | Out-Null
                $junctionCreated = $true
            } finally {
                if (-not $junctionCreated -and (Test-Path -LiteralPath $backupPath)) {
                    Move-Item -LiteralPath $backupPath -Destination $normalizedData -Force -ErrorAction SilentlyContinue
                }
            }

            Remove-DirectoryTreeSafe -Path $backupPath
            return
        }
    }

    # Ensure parent directory exists before creating Junction
    $parentPath = Split-Path -Path $normalizedData -Parent
    if ($parentPath -and -not (Test-Path -LiteralPath $parentPath -PathType Container)) {
        New-Item -Path $parentPath -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    # Create new Junction
    New-Item -ItemType Junction -Path $normalizedData -Target $normalizedPersist -ErrorAction Stop | Out-Null
}

function Remove-Junction {
    param (
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $dataPath,

        [Parameter(Position = 1)]
        [string] $ExpectedTarget = ''
    )

    # Use Get-Item -Force so broken junctions are also cleaned up.
    $dataPathItem = Get-Item -LiteralPath $dataPath -Force -ErrorAction SilentlyContinue
    if ($null -ne $dataPathItem) {
        if ($dataPathItem.PSIsContainer -and (Test-ReparseLink -Item $dataPathItem)) {
            if (-not [string]::IsNullOrWhiteSpace($ExpectedTarget)) {
                $expectedNormalized = Resolve-NormalizedPath -Path $ExpectedTarget
                $currentTarget = @($dataPathItem.Target | Select-Object -First 1)
                if ($currentTarget.Count -gt 0 -and $currentTarget[0]) {
                    $actualNormalized = Resolve-NormalizedPath -Path $currentTarget[0]
                    if ($actualNormalized -ine $expectedNormalized) {
                        Write-Warning "Skipping removal of junction '$dataPath': target '$actualNormalized' does not match expected '$expectedNormalized'."
                        return
                    }
                }
            }
            try {
                Remove-ReparseLinkItem -Item $dataPathItem
            } catch {
                Write-Warning "Failed to remove junction '$dataPath': $($_.Exception.Message)"
            }
        }
    }
}

function Remove-EmptyDirectory {
    param (
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Path
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or -not $item.PSIsContainer) {
        return
    }

    # Do not treat a junction/symlink as an ordinary empty directory.
    if (Test-ReparseLink -Item $item) {
        return
    }

    $hasChild = $false
    try {
        $hasChild = [bool](Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction Stop | Select-Object -First 1)
    } catch {
        Write-Warning "Skipping removal of directory '$Path': could not enumerate contents ($($_.Exception.Message))."
        return
    }

    if (-not $hasChild) {
        try {
            Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
        } catch {
            Write-Warning "Failed to remove empty directory '$Path': $($_.Exception.Message)"
        }
    }
}
