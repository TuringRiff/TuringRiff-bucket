#Requires -Version 5.1

function Resolve-NormalizedPath {
    param (
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    # Strip Windows device prefixes (e.g. \\?\) that .NET / PS 7 may expose on junction targets.
    $trimmed = $Path -replace '^\\\\\?\\', ''
    $full = [System.IO.Path]::GetFullPath($trimmed)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        $full = $full.TrimEnd('\', '/')
    }

    return $full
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

    $unmigrated = $false
    foreach ($entry in @(Get-ChildItem -LiteralPath $SourcePath -Force -ErrorAction Stop)) {
        $targetPath = Join-Path $DestinationPath $entry.Name
        $targetItem = Get-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue

        # Never traverse into nested reparse points; leave them untouched and avoid
        # deleting the source tree when one is encountered.
        if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            Write-Warning "Skipping nested reparse point '$($entry.FullName)' during migration."
            $unmigrated = $true
            continue
        }

        if ($entry.PSIsContainer) {
            if ($null -eq $targetItem) {
                Move-Item -LiteralPath $entry.FullName -Destination $targetPath -ErrorAction Stop
            } elseif ($targetItem.PSIsContainer -and -not ($targetItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                $childUnmigrated = Copy-DirectoryMerge -SourcePath $entry.FullName -DestinationPath $targetPath
                if ($childUnmigrated) {
                    $unmigrated = $true
                }
            } else {
                # A file or reparse point already occupies the same name in $persistPath; do not
                # delete the source directory silently so the user can resolve the conflict.
                Write-Warning "Skipping migration of directory '$($entry.FullName)': a conflicting entry already exists at '$targetPath'."
                $unmigrated = $true
            }
        } else {
            if ($null -eq $targetItem) {
                Move-Item -LiteralPath $entry.FullName -Destination $targetPath -ErrorAction Stop
            } elseif ($targetItem.PSIsContainer -or ($targetItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                Write-Warning "Skipping migration of file '$($entry.FullName)': a conflicting entry already exists at '$targetPath'."
                $unmigrated = $true
            }
            # Otherwise a regular persisted file already exists: keep persisted data intact;
            # New-PersistDirectory cleans up the source tree once the full merge succeeds.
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

    # Ensure persist directory exists
    if (-not (Test-Path -LiteralPath $normalizedPersist -PathType Container)) {
        New-Item -Path $normalizedPersist -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    # Use Get-Item -Force instead of Test-Path alone: in Windows PowerShell 5.1,
    # Test-Path returns $false for broken junctions even though the reparse point still exists.
    $dataPathItem = Get-Item -LiteralPath $normalizedData -Force -ErrorAction SilentlyContinue
    if ($null -ne $dataPathItem) {
        $isReparse = [bool]($dataPathItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
        if ($dataPathItem.LinkType -eq 'Junction' -or $isReparse) {
            # Idempotent: skip if this junction already points to the exact persist target
            $currentTarget = @($dataPathItem.Target | Select-Object -First 1)
            if ($dataPathItem.LinkType -eq 'Junction' -and $currentTarget.Count -gt 0 -and $currentTarget[0]) {
                $normalizedTarget = Resolve-NormalizedPath -Path $currentTarget[0]
                if ($normalizedTarget -ieq $normalizedPersist) {
                    return
                }
            }

            # Remove old or broken junction without touching its target's contents.
            # Do not use Remove-Item -Recurse on junctions in Windows PowerShell 5.1.
            $dataPathItem.Delete()
        } else {
            if ($Migrate -and $dataPathItem.PSIsContainer) {
                $hasUnmigrated = Copy-DirectoryMerge -SourcePath $normalizedData -DestinationPath $normalizedPersist
                if ($hasUnmigrated) {
                    throw "Migration from '$normalizedData' to '$normalizedPersist' had unresolved conflicts; aborting before removing source directory."
                }
            }

            if ($dataPathItem.PSIsContainer) {
                # Only remove the original directory after migration succeeded without conflicts or errors.
                Remove-Item -LiteralPath $normalizedData -Force -Recurse -ErrorAction Stop
            } else {
                Remove-Item -LiteralPath $normalizedData -Force -ErrorAction Stop
            }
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
        [string] $dataPath
    )

    # Use Get-Item -Force so broken junctions are also cleaned up.
    $dataPathItem = Get-Item -LiteralPath $dataPath -Force -ErrorAction SilentlyContinue
    if ($null -ne $dataPathItem) {
        $isJunction = ($dataPathItem.LinkType -eq 'Junction') -or (
            $dataPathItem.PSIsContainer -and [bool]($dataPathItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
        )
        if ($isJunction) {
            try {
                $dataPathItem.Delete()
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
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        return
    }

    if (-not (Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        try {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        } catch {
            Write-Warning "Failed to remove empty directory '$Path': $($_.Exception.Message)"
        }
    }
}
