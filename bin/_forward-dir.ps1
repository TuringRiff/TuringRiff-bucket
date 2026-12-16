# Shared helpers for bin wrappers and health/drift scripts.
# Dot-source: . "$PSScriptRoot\_forward-dir.ps1"
#Requires -Version 5.1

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
        $resolved = (Resolve-Path -LiteralPath $env:SCOOP_HOME).Path
        Export-ScoopRoot -ScoopHome $resolved
        return $resolved
    }

    # Prefer "scoop prefix scoop" when shims are on PATH (local dev)
    try {
        $cmd = Get-Command scoop -ErrorAction Stop
        if ($cmd) {
            $prefix = & scoop prefix scoop 2>$null
            if ($prefix -and (Test-Path -LiteralPath (Join-Path $prefix 'bin\checkver.ps1'))) {
                $resolved = (Resolve-Path -LiteralPath $prefix).Path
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
            $resolved = (Resolve-Path -LiteralPath $candidate).Path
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
        $shim = Join-Path $env:SCOOP 'shims'
        if ((Test-Path -LiteralPath $shim) -and (($env:Path -split ';') -notcontains $shim)) {
            $env:Path = "$shim;$env:Path"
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

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    if ($Append) {
        [System.IO.File]::AppendAllText($Path, $Content, $utf8NoBom)
    } else {
        [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
    }
}

# Appends key=value lines to $env:GITHUB_OUTPUT using UTF-8 without BOM and LF endings.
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
        [void]$sb.Append("$key=$valText`n")
    }

    Write-Utf8NoBom -Path $OutputPath -Content $sb.ToString() -Append
}

# Executes Scoop's checkver.ps1 safely (without inheriting Stop/StrictMode into Scoop)
# and reconstructs real console lines from fragmented Write-Host output.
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

    $checkverArgs = @{ Dir = $BucketDir }
    if ($SkipUpdated) {
        $checkverArgs['SkipUpdated'] = $true
    }

    # checkver is noisy and uses non-terminating patterns; never inherit Stop/StrictMode into Scoop.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Set-StrictMode -Off
    try {
        $captured = @(& $checkver @checkverArgs 6>&1 | ForEach-Object { "$_" })
    } finally {
        $ErrorActionPreference = $prevEap
    }

    return @(ConvertTo-CheckverLines -Fragments $captured)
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

    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $trim = $line.Trim()

        # app: 3.7.17 (scoop version is 3.7.13) autoupdate available
        if ($trim -match '^(?<app>[\w][\w.-]*):\s+(?<remote>\S+)\s+\(scoop version is\s+(?<local>.+?)\)') {
            [void]$reported.Add($Matches.app)
            $outdated.Add([pscustomobject]@{
                    App             = $Matches.app
                    ManifestVersion = $Matches.local.Trim()
                    DetectedVersion = $Matches.remote.Trim()
                })
            continue
        }

        if ($trim -match 'Could not update\s+(?<app>[\w][\w.-]*)') {
            [void]$reported.Add($Matches.app)
            $errors.Add($trim)
            continue
        }

        # app: version (OK) or app: <error text> (failure)
        if ($trim -match '^(?<app>[\w*][\w.-]*):\s+(?<msg>.+)$') {
            [void]$reported.Add($Matches.app)
            if ($trim -match '^[\w*][\w.-]*:\s+\S+$') { continue }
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
# lines: a fragment that does not start a new "app: " line is a
# continuation of the current line.
#
# The whitespace after the colon is required, not cosmetic. Without it a
# fragment beginning with "https://..." or "C:\..." looks like a new app line,
# which splits an error message away from the app name that prefixes it. The
# orphaned half then matches no parser rule and is dropped, so the failing URL
# never reaches the report.
#
# A single fragment can also carry several console lines, because checkver
# writes some messages with an embedded newline (e.g. "<exception>`r`nURL ...
# is not valid"). Such a fragment is split first. Appending it whole made the
# app line multi-line, and the callers parse with "^(?<app>...):\s+(?<msg>.+)$"
# where '.' does not match a newline, so the match failed and the entire record
# was dropped: a broken app vanished from the drift report instead of being
# reported. Only the newlines are split; the pieces are still concatenated
# verbatim, so a token that checkver split across two Write-Host calls is never
# altered.
function ConvertTo-CheckverLines {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Fragments
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($fragment in $Fragments) {
        if ([string]::IsNullOrEmpty($fragment)) { continue }
        foreach ($piece in ($fragment -split "`r?`n")) {
            if ([string]::IsNullOrEmpty($piece)) { continue }
            if (($lines.Count -gt 0) -and ($piece -notmatch '^\s*[\w*][\w.-]*:\s')) {
                $lines[$lines.Count - 1] += $piece
            } else {
                $lines.Add($piece)
            }
        }
    }

    return $lines.ToArray()
}
