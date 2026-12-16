<#
.SYNOPSIS
    Full-bucket checkver health check.

.DESCRIPTION
    Runs Scoop checkver WITHOUT -SkipUpdated so every manifest with a checkver
    block must produce exactly one per-app output line. Output is captured via
    the information stream (checkver prints with Write-Host in fragments) and
    reconstructed into console lines before structural classification:

      app: version                          -> OK
      app: remote (scoop version is local)  -> drift (update pending)
      any other "app: ..." line             -> checkver error

    A manifest with checkver that produces no output line is reported as an
    error. This guards against silent no-ops (broken wrappers, checkver
    regressions) and against upstream tag/regex/asset format changes.

    In addition, current manifest download URLs and autoupdate URL templates
    are validated with HTTP HEAD/GET requests:
      - current URLs catch assets that were renamed/deleted without a version
        bump (checkver alone cannot see those);
      - autoupdate templates are expanded with the detected version for drift
        apps, so a 404 caused by an upstream asset rename is reported with the
        exact failing URL.

.PARAMETER Dir
    Bucket directory (default: ../bucket).

.PARAMETER SummaryPath
    Markdown report path (default: checkver-health-summary.md in $env:TEMP).
    The default deliberately avoids the repository root: a local run must not
    leave an untracked, soon-stale report next to the manifests. CI always
    passes -SummaryPath explicitly, so it still writes into the workspace.

.PARAMETER IgnoreDrift
    Exit 0 when only drift is found; checkver errors still fail.

.PARAMETER SkipUrlChecks
    Skip HTTP validation of current URLs and autoupdate templates.

.EXAMPLE
    PS> .\bin\checkver-health.ps1

.EXAMPLE
    PS> .\bin\checkver-health.ps1 -IgnoreDrift

.EXAMPLE
    PS> .\bin\checkver-health.ps1 -SkipUrlChecks
#>
#Requires -Version 5.1

param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [String] $Dir = (Join-Path $PSScriptRoot '..\bucket'),

    # Defaults to the temp directory, not the repo root: a local run used to drop
    # an untracked, self-staling report beside the manifests. CI passes
    # -SummaryPath explicitly and is unaffected.
    [String] $SummaryPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'checkver-health-summary.md'),

    [Switch] $IgnoreDrift,
    [Switch] $SkipUrlChecks
)

function Get-ManifestUrls {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $urls = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Manifest.url) {
        $Manifest.url | ForEach-Object { $urls.Add([string]$_) }
    } elseif ($null -ne $Manifest.architecture) {
        foreach ($arch in @('64bit', '32bit', 'arm64')) {
            $entry = $Manifest.architecture.$arch
            if ($null -ne $entry -and $null -ne $entry.url) {
                $entry.url | ForEach-Object { $urls.Add([string]$_) }
            }
        }
    }

    return $urls.ToArray()
}

function Get-AutoupdateTemplates {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Autoupdate
    )

    $templates = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Autoupdate.url) {
        $Autoupdate.url | ForEach-Object { $templates.Add([string]$_) }
    } elseif ($null -ne $Autoupdate.architecture) {
        foreach ($arch in @('64bit', '32bit', 'arm64')) {
            $entry = $Autoupdate.architecture.$arch
            if ($null -ne $entry -and $null -ne $entry.url) {
                $entry.url | ForEach-Object { $templates.Add([string]$_) }
            }
        }
    }

    return $templates.ToArray()
}

function Expand-AutoupdateTemplate {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Template,

        [Parameter(Mandatory = $true)]
        [string] $Version
    )

    # Templates with variables other than $version (e.g. $matchAsset, $baseurl,
    # $cleanVersion) cannot be resolved without running checkver regex captures.
    # Scoop permits "$version" immediately followed by "_" (e.g. "$version_x64.exe"),
    # so only reject '$' not starting the literal token '$version'.
    if ($Template -match '\$(?!version)') {
        return $null
    }

    return $Template.Replace('$version', $Version)
}

function New-HealthHttpClient {
    param(
        [int] $TimeoutSeconds = 10
    )

    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
    return $client
}

function Test-Url {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Url,

        [int] $TimeoutSeconds = 10,

        [System.Net.Http.HttpClient] $Client
    )

    $clean = ($Url -split '#/')[0]
    if ($clean -notmatch '^https?://') {
        return [pscustomobject]@{ Url = $Url; Ok = $false; Status = 'unsupported'; Detail = 'Not an http(s) URL' }
    }

    $ownsClient = ($null -eq $Client)
    if ($ownsClient) {
        $Client = New-HealthHttpClient -TimeoutSeconds $TimeoutSeconds
    }

    try {
        foreach ($method in @([System.Net.Http.HttpMethod]::Head, [System.Net.Http.HttpMethod]::Get)) {
            for ($attempt = 0; $attempt -lt 2; $attempt++) {
                $request = [System.Net.Http.HttpRequestMessage]::new($method, $clean)
                $response = $null
                try {
                    $response = $Client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                    $status = [int]$response.StatusCode
                    if ($status -ge 200 -and $status -lt 400) {
                        return [pscustomobject]@{ Url = $Url; Ok = $true; Status = $status; Detail = '' }
                    }
                    # Some CDNs/object stores reject HEAD with 403/405/501; fall back to GET.
                    if ($method -eq [System.Net.Http.HttpMethod]::Head -and $status -in @(403, 405, 501)) {
                        break
                    }
                    # Retry once on transient server/rate-limit errors before failing.
                    if (($status -eq 429 -or $status -ge 500) -and $attempt -eq 0) {
                        Start-Sleep -Milliseconds 500
                        continue
                    }
                    return [pscustomobject]@{ Url = $Url; Ok = $false; Status = $status; Detail = '' }
                } catch {
                    if ($attempt -eq 0) {
                        Start-Sleep -Milliseconds 500
                        continue
                    }
                    if ($method -eq [System.Net.Http.HttpMethod]::Get) {
                        return [pscustomobject]@{ Url = $Url; Ok = $false; Status = 'Error'; Detail = $_.Exception.Message }
                    }
                } finally {
                    if ($null -ne $response) { $response.Dispose() }
                    $request.Dispose()
                }
            }
        }
    } finally {
        if ($ownsClient -and $null -ne $Client) {
            $Client.Dispose()
        }
    }

    return [pscustomobject]@{ Url = $Url; Ok = $false; Status = 'Error'; Detail = 'HEAD and GET requests failed' }
}

if ($MyInvocation.InvocationName -ne '.') {
    # Do NOT enable Set-StrictMode here: Scoop's checkver probes optional
    # config properties; under StrictMode that becomes a terminating error.
    $ErrorActionPreference = 'Stop'

    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -AssemblyName System.Net.Http
    }

    $Dir = (Resolve-Path -LiteralPath $Dir).Path
    . (Join-Path $PSScriptRoot '_forward-dir.ps1')
    $null = Initialize-ScoopEnvironment

    $manifests = @(Get-ChildItem -LiteralPath $Dir -Filter *.json | Sort-Object Name)
    $parsedManifests = [ordered]@{}
    $expected = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $manifests) {
        $m = $null
        try {
            $m = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
        } catch {
            Write-Warning "Failed to parse manifest '$($file.Name)': $($_.Exception.Message)"
        }
        $parsedManifests[$file.BaseName] = $m
        if ($null -ne $m -and $null -ne $m.checkver) {
            $expected.Add($file.BaseName)
        }
    }

    Write-Host "Running checkver on $Dir ($($expected.Count) manifests with checkver)" -ForegroundColor Cyan
    Write-Host "SCOOP=$env:SCOOP SCOOP_HOME=$env:SCOOP_HOME" -ForegroundColor DarkGray

    $logLines = @(Invoke-ScoopCheckver -BucketDir $Dir)
    $logText = $logLines -join "`r`n"

    Write-Host '----- checkver output -----' -ForegroundColor DarkGray
    Write-Host $logText
    Write-Host '----- end checkver output -----' -ForegroundColor DarkGray

    $parsed = ConvertFrom-CheckverLines -Lines $logLines
    $reported = $parsed.Reported
    $outdated = @($parsed.Outdated)
    $errorList = [System.Collections.Generic.List[string]]::new()
    foreach ($e in $parsed.Errors) {
        $errorList.Add($e)
    }

    # Every manifest with checkver must have produced an app line (silent no-op guard).
    $missing = @($expected | Where-Object { -not $reported.Contains($_) })
    foreach ($app in $missing) {
        $errorList.Add("No checkver output for '$app'.")
    }
    $errors = @($errorList | Select-Object -Unique)

    # Optional URL-level validation: current download URLs and autoupdate templates.
    $urlFailures = [System.Collections.Generic.List[object]]::new()
    $autoupdateFailures = [System.Collections.Generic.List[object]]::new()
    $urlChecked = 0
    $autoupdateChecked = 0
    $autoupdateSkipped = 0

    if (-not $SkipUrlChecks) {
        $testedUrls = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $outdatedByApp = @{}
        foreach ($item in $outdated) {
            $outdatedByApp[$item.App] = $item.DetectedVersion
        }

        $httpClient = New-HealthHttpClient -TimeoutSeconds 10
        try {
            foreach ($file in $manifests) {
                $m = $parsedManifests[$file.BaseName]
                if ($null -eq $m) { continue }

                foreach ($u in (Get-ManifestUrls -Manifest $m)) {
                    $clean = ($u -split '#/')[0]
                    if (-not $testedUrls.Add($clean)) { continue }
                    $urlChecked++
                    $r = Test-Url -Url $u -Client $httpClient
                    if (-not $r.Ok) {
                        $urlFailures.Add([pscustomobject]@{
                                App    = $file.BaseName
                                Url    = $r.Url
                                Status = $r.Status
                                Detail = $r.Detail
                            })
                    }
                }

                if ($null -ne $m.autoupdate) {
                    $versionForTemplate = if ($outdatedByApp.ContainsKey($file.BaseName)) {
                        $outdatedByApp[$file.BaseName]
                    } else {
                        [string]$m.version
                    }

                    foreach ($t in (Get-AutoupdateTemplates -Autoupdate $m.autoupdate)) {
                        $expanded = Expand-AutoupdateTemplate -Template $t -Version $versionForTemplate
                        if ($null -eq $expanded) {
                            $autoupdateSkipped++
                            continue
                        }
                        $clean = ($expanded -split '#/')[0]
                        if (-not $testedUrls.Add($clean)) { continue }
                        $autoupdateChecked++
                        $r = Test-Url -Url $expanded -Client $httpClient
                        if (-not $r.Ok) {
                            $autoupdateFailures.Add([pscustomobject]@{
                                    App     = $file.BaseName
                                    Version = $versionForTemplate
                                    Url     = $r.Url
                                    Status  = $r.Status
                                    Detail  = $r.Detail
                                })
                        }
                    }
                }
            }
        } finally {
            $httpClient.Dispose()
        }
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('## Checkver health report')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("- Manifests with checkver: $($expected.Count)")
    [void]$sb.AppendLine("- Apps with output: $($reported.Count)")
    [void]$sb.AppendLine("- Errors: $($errors.Count)")
    [void]$sb.AppendLine("- Drift: $($outdated.Count)")
    [void]$sb.AppendLine("- Current URLs checked: $urlChecked (failures: $($urlFailures.Count))")
    [void]$sb.AppendLine("- Autoupdate templates checked: $autoupdateChecked (failures: $($autoupdateFailures.Count), skipped: $autoupdateSkipped)")
    [void]$sb.AppendLine('')

    if ($errors.Count -eq 0 -and $outdated.Count -eq 0 -and $urlFailures.Count -eq 0 -and $autoupdateFailures.Count -eq 0) {
        [void]$sb.AppendLine('All manifests check successfully; no drift, checkver errors, or URL failures.')
    } else {
        if ($errors.Count -gt 0) {
            [void]$sb.AppendLine('### checkver errors')
            [void]$sb.AppendLine('')
            foreach ($err in $errors) {
                [void]$sb.AppendLine("- $err")
            }
            [void]$sb.AppendLine('')
        }
        if ($outdated.Count -gt 0) {
            [void]$sb.AppendLine('### Outdated (upstream newer than manifest)')
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('| App | Manifest | Detected |')
            [void]$sb.AppendLine('|:----|:---------|:---------|')
            foreach ($item in $outdated) {
                [void]$sb.AppendLine("| $($item.App) | $($item.ManifestVersion) | **$($item.DetectedVersion)** |")
            }
            [void]$sb.AppendLine('')
        }
        if ($urlFailures.Count -gt 0) {
            [void]$sb.AppendLine('### Current URL failures')
            [void]$sb.AppendLine('')
            foreach ($f in $urlFailures) {
                $detail = if ($f.Detail) { " ($($f.Detail))" } else { '' }
                [void]$sb.AppendLine("- $($f.App): HTTP $($f.Status) $($f.Url)$detail")
            }
            [void]$sb.AppendLine('')
        }
        if ($autoupdateFailures.Count -gt 0) {
            [void]$sb.AppendLine('### Autoupdate URL failures')
            [void]$sb.AppendLine('')
            foreach ($f in $autoupdateFailures) {
                $detail = if ($f.Detail) { " ($($f.Detail))" } else { '' }
                [void]$sb.AppendLine("- $($f.App) (version $($f.Version)): HTTP $($f.Status) $($f.Url)$detail")
            }
            [void]$sb.AppendLine('')
        }
        [void]$sb.AppendLine('Typical causes: upstream changed its release tag/asset format, checkver regex no longer matches, autoupdate URL template is stale, or hash extraction failed.')
    }

    $summary = $sb.ToString()
    Write-Utf8NoBom -Path $SummaryPath -Content $summary
    Write-Host "Wrote summary: $SummaryPath" -ForegroundColor Green
    Write-Host $summary -ForegroundColor Cyan

    Write-GitHubOutput -Values ([ordered]@{
            has_errors              = ($errors.Count -gt 0)
            has_drift               = ($outdated.Count -gt 0)
            error_count             = $errors.Count
            drift_count             = $outdated.Count
            url_failed_count        = $urlFailures.Count
            autoupdate_failed_count = $autoupdateFailures.Count
            manifest_count          = $expected.Count
            output_count            = $reported.Count
        })

    if ($env:GITHUB_STEP_SUMMARY) {
        Write-Utf8NoBom -Path $env:GITHUB_STEP_SUMMARY -Content $summary -Append
    }

    if ($errors.Count -gt 0 -or $urlFailures.Count -gt 0 -or $autoupdateFailures.Count -gt 0) {
        exit 1
    }
    if ($outdated.Count -gt 0 -and -not $IgnoreDrift) {
        exit 1
    }

    exit 0
}
