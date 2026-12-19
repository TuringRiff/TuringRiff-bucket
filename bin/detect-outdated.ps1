<#
.SYNOPSIS
    Detect manifests that still lag upstream (read-only; does not update files).

.DESCRIPTION
    Runs Scoop checkver -SkipUpdated and reports residual outdated apps / checkver errors.
    Used after Excavator soft-fails so silent autoupdate failures become visible.

.PARAMETER Dir
    Bucket directory (default: ../bucket).

.PARAMETER SummaryPath
    Markdown report path (default: outdated-summary.md in $env:TEMP).
    The default deliberately avoids the repository root: a local run must not
    leave an untracked, soon-stale report next to the manifests. CI always
    passes -SummaryPath explicitly, so it still writes into the workspace.

.PARAMETER FailOnOutdated
    Exit 1 when drift or errors are found.

.OUTPUTS
    GITHUB_OUTPUT keys: has_outdated, has_errors, outdated_count, error_count,
    has_drift (true when either kind is present), and fingerprint (stable
    identifier of the current outdated/error app set for issue deduplication).
    has_outdated and has_errors are reported separately because they are
    different faults: outdated means checkver worked but autoupdate did not land,
    while errors means the app could not be checked at all.
#>
#Requires -Version 5.1

param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [String] $Dir = (Join-Path $PSScriptRoot '..\bucket'),

    # Defaults to the temp directory, not the repo root: matches checkver-health.ps1
    # so a local run does not leave an untracked report next to the manifests.
    # CI passes -SummaryPath explicitly and is unaffected.
    [String] $SummaryPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'outdated-summary.md'),

    [Switch] $FailOnOutdated
)

# Do NOT enable Set-StrictMode here: Scoop's checkver/core.ps1 probes optional
# config properties (e.g. root_path). Under StrictMode that becomes a terminating error.
$ErrorActionPreference = 'Stop'

$Dir = (Resolve-Path -LiteralPath $Dir).Path
. (Join-Path $PSScriptRoot '_forward-dir.ps1')
$null = Initialize-ScoopEnvironment

Write-Host "Running checkver -SkipUpdated on $Dir" -ForegroundColor Cyan
Write-Host "SCOOP=$env:SCOOP SCOOP_HOME=$env:SCOOP_HOME" -ForegroundColor DarkGray

$logLines = @(Invoke-ScoopCheckver -BucketDir $Dir -SkipUpdated)
$logText = $logLines -join "`r`n"

Write-Host '----- checkver output -----' -ForegroundColor DarkGray
Write-Host $logText
Write-Host '----- end checkver output -----' -ForegroundColor DarkGray

$parsed = ConvertFrom-CheckverLines -Lines $logLines
$outdated = @($parsed.Outdated)
$errors = @($parsed.Errors)

$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine('## Manifest drift report')
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')")
[void]$sb.AppendLine('')

if ($outdated.Count -eq 0 -and $errors.Count -eq 0) {
    [void]$sb.AppendLine('No outdated manifests detected. Bucket versions match checkver results.')
} else {
    if ($outdated.Count -gt 0) {
        [void]$sb.AppendLine('### Outdated (upstream newer than manifest)')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('| App | Manifest | Detected |')
        [void]$sb.AppendLine('|:----|:---------|:---------|')
        foreach ($item in $outdated) {
            [void]$sb.AppendLine("| $($item.App) | $($item.ManifestVersion) | **$($item.DetectedVersion)** |")
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Typical causes: wrong `autoupdate.url` (e.g. `v$version` vs `$version`), asset rename, hash extraction failure, or network blip during hash download.')
        [void]$sb.AppendLine('')
    }
    if ($errors.Count -gt 0) {
        [void]$sb.AppendLine('### checkver errors')
        [void]$sb.AppendLine('')
        foreach ($err in $errors) {
            [void]$sb.AppendLine("- $err")
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('These apps produced no usable version at all, so their update state is unknown. Fixing `checkver` comes first: an update cannot be detected for an app that cannot be checked.')
        [void]$sb.AppendLine('')
    }

    # Outdated and broken are different failures with different fixes. Print only
    # the commands that apply, so a broken checkver is not "repaired" by re-running
    # autoupdate, which would just leave the manifest untouched again.
    [void]$sb.AppendLine('### Suggested fix')
    [void]$sb.AppendLine('')
    if ($outdated.Count -gt 0) {
        [void]$sb.AppendLine('For manifests that lag upstream (rewrite from upstream and refresh hashes):')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('```powershell')
        [void]$sb.AppendLine('.\bin\checkver.ps1 <app> -u')
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine('')
    }
    if ($errors.Count -gt 0) {
        [void]$sb.AppendLine('For manifests whose checkver fails (inspect the error, do NOT use -u):')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('```powershell')
        [void]$sb.AppendLine('.\bin\checkver.ps1 <app> -ThrowError')
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine('')
    }
}

$summary = $sb.ToString()
Write-Utf8NoBom -Path $SummaryPath -Content $summary
Write-Host "Wrote summary: $SummaryPath" -ForegroundColor Green
Write-Host $summary

$hasOutdated = $outdated.Count -gt 0
$hasErrors = $errors.Count -gt 0

# Build a deterministic fingerprint of the current failure set so the workflow
# only posts an update comment when the failing apps/versions actually change.
$fpParts = [System.Collections.Generic.List[string]]::new()
foreach ($item in ($outdated | Sort-Object App)) {
    $fpParts.Add("outdated:$($item.App)@$($item.DetectedVersion)")
}
foreach ($err in ($errors | Sort-Object)) {
    $errKey = if ($err -match '^(?:ERROR[:\s]+)?Could not update\s+([\w][\w.+@-]*)') {
        $Matches[1]
    } elseif ($err -match '^ERROR[:\s]+([\w][\w.+@-]*)\s+checkver\b') {
        $Matches[1]
    } elseif ($err -match '^(?!ERROR\b)([\w*][\w.+@-]*):') {
        $Matches[1]
    } else {
        ($err -replace '\s+', ' ').Trim()
    }
    $fpParts.Add("error:$errKey")
}
$fingerprint = ($fpParts | Select-Object -Unique) -join '|'

# has_outdated and has_errors stay separate on purpose. They are different
# faults: an outdated app needs an autoupdate fix, an erroring app needs its
# checkver fixed. A consumer that only looks at has_drift cannot tell them
# apart and ends up reporting every checkver error as an "autoupdate
# soft-fail", which points the maintainer at the wrong field.
# has_drift keeps its original meaning (either kind present) for callers
# outside this repository.
Write-GitHubOutput -Values ([ordered]@{
        has_outdated   = $hasOutdated
        has_errors     = $hasErrors
        outdated_count = $outdated.Count
        error_count    = $errors.Count
        has_drift      = ($hasOutdated -or $hasErrors)
        fingerprint    = $fingerprint
    })

if ($env:GITHUB_STEP_SUMMARY) {
    Write-Utf8NoBom -Path $env:GITHUB_STEP_SUMMARY -Content $summary -Append
}

if ($FailOnOutdated -and ($hasOutdated -or $hasErrors)) {
    exit 1
}

exit 0
