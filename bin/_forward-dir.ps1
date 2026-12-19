# Shared helpers for bin wrappers and health/drift scripts.
# Dot-source: . "$PSScriptRoot\_forward-dir.ps1"
#Requires -Version 5.1

# Resolves a caller-supplied path against PowerShell's $PWD (instead of .NET's
# [Environment]::CurrentDirectory, which Set-Location does not update).
function Resolve-CallerFilePath {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

# Scoop's core.ps1 resolves apps/, cache/ and buckets/ from $env:SCOOP, not from
# SCOOP_HOME. Every Get-ScoopHome branch must export it, otherwise a non-default
# install (e.g. D:\Scoop) silently falls back to ~\scoop and reads the wrong
# directories. Only derive it from a "<root>\apps\scoop\current" layout: CI
# points SCOOP_HOME at a bare Scoop checkout that has no install root above it.
function Export-ScoopRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ScoopHome
    )

    if ($env:SCOOP) { return }

    $appsScoop = Split-Path $ScoopHome -Parent
    $apps = Split-Path $appsScoop -Parent
    if ((Split-Path $ScoopHome -Leaf) -ne 'current') { return }
    if ((Split-Path $appsScoop -Leaf) -ne 'scoop') { return }
    if ((Split-Path $apps -Leaf) -ne 'apps') { return }

    $root = Split-Path $apps -Parent
    if ($root -and (Test-Path -LiteralPath $root)) {
        $env:SCOOP = $root
    }
}

function Get-ScoopHome {
    if ($env:SCOOP_HOME -and (Test-Path -LiteralPath (Join-Path $env:SCOOP_HOME 'bin\checkver.ps1'))) {
        $resolved = (Resolve-Path -LiteralPath $env:SCOOP_HOME).ProviderPath
        Export-ScoopRoot -ScoopHome $resolved
        return $resolved
    }

    # Prefer "scoop prefix scoop" when shims are on PATH (local dev)
    try {
        $cmd = Get-Command scoop -ErrorAction Stop
        if ($cmd) {
            $prefixLines = @(& scoop prefix scoop 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
            $prefix = $prefixLines | Select-Object -Last 1
            if ($prefix -and (Test-Path -LiteralPath (Join-Path $prefix 'bin\checkver.ps1'))) {
                $resolved = (Resolve-Path -LiteralPath $prefix).ProviderPath
                Export-ScoopRoot -ScoopHome $resolved
                return $resolved
            }
        }
    } catch {
        # Ignore - fall through to well-known paths (CI often has Scoop installed but PATH not refreshed)
        Write-Verbose "Could not resolve Scoop via 'scoop prefix scoop': $($_.Exception.Message)"
    }

    $roots = @()
    if ($env:SCOOP) { $roots += $env:SCOOP }
    if ($env:USERPROFILE) {
        $roots += (Join-Path $env:USERPROFILE 'scoop')
        $roots += (Join-Path $env:USERPROFILE 'SCOOP')
    }
    if ($env:ProgramData) { $roots += (Join-Path $env:ProgramData 'scoop') }

    foreach ($root in ($roots | Select-Object -Unique)) {
        $candidate = Join-Path $root 'apps\scoop\current'
        if (Test-Path -LiteralPath (Join-Path $candidate 'bin\checkver.ps1')) {
            $resolved = (Resolve-Path -LiteralPath $candidate).ProviderPath
            Export-ScoopRoot -ScoopHome $resolved
            return $resolved
        }
    }

    return $null
}

# Prepares SCOOP_HOME, SCOOP, shims PATH, and GitHub API token forwarding in one
# place so every wrapper and health/drift script behaves identically locally and in CI.
function Initialize-ScoopEnvironment {
    $scoopHome = Get-ScoopHome
    if (-not $scoopHome) {
        throw 'Scoop is not available. Install Scoop or set SCOOP_HOME / SCOOP (and ensure apps\scoop\current exists).'
    }

    $env:SCOOP_HOME = $scoopHome

    if ($env:SCOOP) {
        $shim = (Join-Path $env:SCOOP 'shims').TrimEnd('\', '/')
        if (Test-Path -LiteralPath $shim) {
            $normalizedEntries = @($env:Path -split ';' | ForEach-Object { $_.Trim().TrimEnd('\', '/') } | Where-Object { $_ })
            if ($normalizedEntries -notcontains $shim) {
                $env:Path = "$shim;$env:Path"
            }
        }
    }

    if (-not $env:SCOOP_GH_TOKEN -and $env:GITHUB_TOKEN) {
        $env:SCOOP_GH_TOKEN = $env:GITHUB_TOKEN
    }

    return $scoopHome
}

# Writes UTF-8 without BOM reliably on both Windows PowerShell 5.1 and PowerShell 7+.
# Windows PowerShell 5.1's `Set-Content/Out-File/Add-Content -Encoding UTF8` prepends a
# BOM on every write (and breaks GitHub Actions GITHUB_OUTPUT key parsing on line 1).
function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Content,

        [switch] $Append
    )

    $resolvedPath = Resolve-CallerFilePath -Path $Path
    $dir = Split-Path -Path $resolvedPath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    if ($Append) {
        [System.IO.File]::AppendAllText($resolvedPath, $Content, $utf8NoBom)
    } else {
        [System.IO.File]::WriteAllText($resolvedPath, $Content, $utf8NoBom)
    }
}

# Appends key=value lines to $env:GITHUB_OUTPUT using UTF-8 without BOM and LF endings.
# Automatically uses GitHub Actions' heredoc delimiter syntax when a value spans multiple lines.
function Write-GitHubOutput {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary] $Values,

        [string] $OutputPath = $env:GITHUB_OUTPUT
    )

    if (-not $OutputPath) { return }

    $sb = [System.Text.StringBuilder]::new()
    foreach ($key in $Values.Keys) {
        $val = $Values[$key]
        if ($val -is [bool]) {
            $valText = $val.ToString().ToLowerInvariant()
        } else {
            $valText = [string]$val
        }

        if ($valText.Contains("`n") -or $valText.Contains("`r")) {
            $normalized = ($valText -replace "`r`n", "`n") -replace "`r", "`n"
            $delim = "GH_OUT_$([guid]::NewGuid().ToString('N'))"
            while ($normalized.Contains($delim)) {
                $delim = "GH_OUT_$([guid]::NewGuid().ToString('N'))"
            }
            [void]$sb.Append("$key<<$delim`n$normalized`n$delim`n")
        } else {
            [void]$sb.Append("$key=$valText`n")
        }
    }

    Write-Utf8NoBom -Path $OutputPath -Content $sb.ToString() -Append
}

# Executes Scoop's checkver.ps1 safely (without inheriting Stop/StrictMode into Scoop)
# and reconstructs real console lines from fragmented Write-Host and Error stream output.
function Invoke-ScoopCheckver {
    param(
        [Parameter(Mandatory = $true)]
        [string] $BucketDir,

        [string] $ScoopHome = $env:SCOOP_HOME,

        [switch] $SkipUpdated
    )

    if (-not $ScoopHome) {
        throw 'SCOOP_HOME is not set. Call Initialize-ScoopEnvironment first.'
    }

    $checkver = Join-Path $ScoopHome 'bin\checkver.ps1'
    if (-not (Test-Path -LiteralPath $checkver -PathType Leaf)) {
        throw "checkver.ps1 not found at $checkver"
    }

    $resolvedBucketDir = Resolve-CallerFilePath -Path $BucketDir
    $knownApps = @()
    if (Test-Path -LiteralPath $resolvedBucketDir -PathType Container) {
        $knownApps = @(Get-ChildItem -LiteralPath $resolvedBucketDir -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName })
    }

    $checkverArgs = @{ Dir = $resolvedBucketDir }
    if ($SkipUpdated) {
        $checkverArgs['SkipUpdated'] = $true
    }

    # checkver is noisy and uses non-terminating patterns; never inherit Stop/StrictMode into Scoop.
    # Capture both stream 6 (Write-Host) and stream 2 (Write-Error / non-terminating cmdlet errors)
    # so broken checkver.script errors are never silently dropped into false-green results.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Set-StrictMode -Off
    $captured = [System.Collections.Generic.List[string]]::new()
    try {
        $global:LASTEXITCODE = 0
        $rawOutput = @(& $checkver @checkverArgs 2>&1 6>&1)
        $exitCode = $LASTEXITCODE
        foreach ($item in $rawOutput) {
            if ($null -eq $item) { continue }
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $errMsg = if ($item.Exception -and -not [string]::IsNullOrWhiteSpace($item.Exception.Message)) {
                    $item.Exception.Message
                } else {
                    "$item"
                }
                # Start on its own line with 'ERROR ' so ConvertTo-CheckverLines never glues
                # a standalone stream-2 error onto the previous app's Write-Host output.
                $captured.Add("`nERROR $($errMsg.Trim())`n")
            } else {
                $captured.Add("$item")
            }
        }
        if ($null -ne $exitCode -and $exitCode -ne 0) {
            $captured.Add("`nERROR checkver.ps1 exited with code $exitCode`n")
        }
    } catch {
        $captured.Add("`nERROR $($_.Exception.Message)`n")
    } finally {
        $ErrorActionPreference = $prevEap
    }

    return @(ConvertTo-CheckverLines -Fragments $captured.ToArray() -KnownApps $knownApps)
}

# Parses reconstructed checkver lines into structured Outdated, Errors, and Reported sets.
function ConvertFrom-CheckverLines {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Lines
    )

    $reported = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $outdated = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()

    $appPattern = '[\w*][\w.+@-]*'
    $strictAppPattern = '[\w][\w.+@-]*'
    $errorSingleTokens = @('ERROR', 'ERR', 'WARN', 'WARNING', 'FATAL', 'FAIL', 'FAILED', 'TIMEOUT', 'NULL', 'NONE', 'UNKNOWN', 'INVALID', 'EXCEPTION', '-')

    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $clean = [regex]::Replace($line, '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
        $trim = $clean.Trim()
        if ([string]::IsNullOrWhiteSpace($trim)) { continue }

        # app: 3.7.17 (scoop version is 3.7.13) autoupdate available
        if ($trim -match "^(?<app>$strictAppPattern):\s+(?<remote>\S+)\s+\(scoop version is\s+(?<local>.+?)\)") {
            [void]$reported.Add($Matches.app)
            $outdated.Add([pscustomobject]@{
                    App             = $Matches.app
                    ManifestVersion = $Matches.local.Trim()
                    DetectedVersion = $Matches.remote.Trim()
                })
            continue
        }

        # Could not update <app> (or ERROR Could not update <app>...)
        if ($trim -match "^(?:ERROR[:\s]+)?Could not update\s+(?<app>$strictAppPattern)\b") {
            [void]$reported.Add($Matches.app)
            $errors.Add($trim)
            continue
        }

        # Standalone Scoop / PowerShell error line without an 'app: ' prefix
        # (e.g. "ERROR <name> checkver expects homepage to be a valid GitHub repository URL"
        # or a stream-2 ErrorRecord captured from checkver.script).
        if ($trim -match '^ERROR(?::|\s+)(?<rest>.+)$') {
            $rest = $Matches.rest.Trim()
            if ($rest -match "^(?<errApp>$strictAppPattern)\s+checkver\b") {
                [void]$reported.Add($Matches.errApp)
            }
            $errors.Add($trim)
            continue
        }

        # app: version (OK) or app: <error text> (failure)
        if ($trim -match "^(?<app>$appPattern):\s+(?<msg>.+)$") {
            $appName = $Matches.app
            $msg = $Matches.msg.Trim()
            [void]$reported.Add($appName)

            # Single-token check: must look like a real Scoop version (contains a digit,
            # only allowed version characters, and not a known error keyword like 'ERROR').
            if ($msg -match '^[A-Za-z0-9_.+\-]+\z' -and
                $msg -match '\d' -and
                ($errorSingleTokens -notcontains $msg.ToUpperInvariant())) {
                continue
            }
            $errors.Add($trim)
        }
    }

    return [pscustomobject]@{
        Outdated = @($outdated | Sort-Object App -Unique)
        Errors   = @($errors | Select-Object -Unique)
        Reported = $reported
    }
}

# checkver prints each part of a line with separate Write-Host calls (e.g.
# "$name: " and the version). Capturing the information stream yields those
# fragments without the newlines that the host renders. Reconstruct console
# lines accurately:
#   - Strip ANSI escape codes first.
#   - Recognize standalone "Could not update <app>" and "ERROR ..." lines so
#     they are never glued onto the previous app's line.
#   - Only allow the FIRST piece of a fragment to open a new "<app>: " line
#     (validated against -KnownApps when provided, or rejecting common diagnostic
#     headers like Status:/ERROR:/HTTP: when -KnownApps is omitted), and join
#     embedded-newline continuation pieces within the same fragment with a single
#     space so multi-line errors stay attached to their app without word-gluing.
function ConvertTo-CheckverLines {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Fragments,

        [AllowEmptyCollection()]
        [string[]] $KnownApps = @()
    )

    $knownSet = $null
    if ($null -ne $KnownApps -and $KnownApps.Count -gt 0) {
        $knownSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($a in $KnownApps) {
            if (-not [string]::IsNullOrWhiteSpace($a)) {
                [void]$knownSet.Add($a.Trim())
            }
        }
    }

    $nonAppHeaders = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(
            'ERROR', 'WARN', 'WARNING', 'INFO', 'DEBUG', 'FATAL', 'EXCEPTION',
            'STATUS', 'HTTP', 'HTTPS', 'URL', 'URI', 'CODE', 'REASON', 'MESSAGE',
            'DETAIL', 'DETAILS', 'NOTE', 'HINT', 'LINE', 'AT', 'CATEGORYINFO',
            'FULLYQUALIFIEDERRORID', 'RESPONSE', 'HEADER', 'HEADERS'
        ),
        [System.StringComparer]::OrdinalIgnoreCase
    )

    $appHeaderRegex = '^\s*(?<candidate>[\w*][\w.+@-]*):\s'
    $standaloneLineRegex = '^\s*(?:Could not update\s+[\w][\w.+@-]*|ERROR(?::|\s)\S|Forcing autoupdate!|Autoupdating\s+\S|Searching hash for\s+|Computed hash:\s+|Writing updated\s+|No updates for\s+)'

    $lines = [System.Collections.Generic.List[string]]::new()
    $pendingPrefix = $false

    foreach ($rawFragment in $Fragments) {
        if ([string]::IsNullOrEmpty($rawFragment)) { continue }
        $fragment = [regex]::Replace($rawFragment, '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
        if ([string]::IsNullOrEmpty($fragment)) { continue }

        $rawPieces = $fragment -split "`r?`n"
        $isFirstNonEmptyPiece = $true
        $pieceIdx = 0

        foreach ($piece in $rawPieces) {
            $hadNewlineBefore = ($pieceIdx -gt 0)
            $pieceIdx++
            if ([string]::IsNullOrEmpty($piece)) { continue }

            $startsStandalone = ($piece -match $standaloneLineRegex)
            $startsAppLine = $false

            if (-not $startsStandalone -and $isFirstNonEmptyPiece -and ($piece -match $appHeaderRegex)) {
                $candidate = $Matches.candidate
                if ($null -ne $knownSet) {
                    $startsAppLine = ($candidate -eq '*') -or $knownSet.Contains($candidate)
                } else {
                    $startsAppLine = -not $nonAppHeaders.Contains($candidate)
                }
            }

            $isFirstNonEmptyPiece = $false

            # If the previous line is solely an incomplete "<app>: " prefix from
            # Write-Host "$app: " -NoNewline, keep attaching the immediate error/version
            # payload (e.g. "ERROR: 404") unless a brand-new real app line or a
            # standalone "Could not update <app>" record begins.
            if ($pendingPrefix -and $lines.Count -gt 0) {
                if ($startsAppLine -or ($piece -match '^\s*Could not update\s+')) {
                    $lines.Add($piece)
                    $pendingPrefix = ($piece -match '^\s*[\w*][\w.+@-]*:\s*$')
                } else {
                    $lines[$lines.Count - 1] += $piece.TrimStart()
                    $pendingPrefix = $false
                }
                continue
            }

            if ($lines.Count -eq 0 -or $startsAppLine -or $startsStandalone) {
                $lines.Add($piece)
                $pendingPrefix = ($piece -match '^\s*[\w*][\w.+@-]*:\s*$')
            } else {
                if ($hadNewlineBefore) {
                    $prev = $lines[$lines.Count - 1]
                    if ($prev.Length -gt 0 -and $prev[-1] -ne ' ' -and $piece[0] -ne ' ') {
                        $lines[$lines.Count - 1] = "$prev $($piece.TrimStart())"
                    } else {
                        $lines[$lines.Count - 1] += $piece
                    }
                } else {
                    $lines[$lines.Count - 1] += $piece
                }
                $pendingPrefix = ($lines[$lines.Count - 1] -match '^\s*[\w*][\w.+@-]*:\s*$')
            }
        }
    }

    return $lines.ToArray()
}
