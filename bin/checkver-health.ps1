<#
.SYNOPSIS
    Full-bucket checkver health check.

.DESCRIPTION
    Runs Scoop checkver WITHOUT -SkipUpdated so every manifest with a checkver
    block must produce exactly one per-app output line. Output is captured via
    the information and error streams (checkver prints with Write-Host in
    fragments) and reconstructed into console lines before classification:

      app: version                          -> OK
      app: remote (scoop version is local)  -> drift (update pending)
      any other "app: ..." / ERROR line     -> checkver error

    A manifest with checkver that produces no output line is reported as a
    silent no-op error. This guards against broken wrappers and checkver
    regressions.

    In addition, current manifest download URLs, autoupdate URL templates, and
    autoupdate.hash extraction rules are validated concurrently over HTTP:
      - current URLs catch assets that were renamed/deleted without a version
        bump (checkver alone cannot see those);
      - autoupdate templates are expanded with the detected version for drift
        apps (or current version for up-to-date apps), deduplicating HTTP probes
        without dropping per-manifest reporting;
      - autoupdate.hash extraction rules (extract / jsonpath / xpath) are
        dry-run against the current manifest version and verified to match the
        manifest's recorded hash, without downloading installer binaries.

.PARAMETER Dir
    Bucket directory (default: ../bucket).

.PARAMETER SummaryPath
    Markdown report path (default: checkver-health-summary.md in $env:TEMP).
    The default deliberately avoids the repository root: a local run must not
    leave an untracked, soon-stale report next to the manifests. CI always
    passes -SummaryPath explicitly, so it still writes into the workspace.

.PARAMETER IgnoreDrift
    Exit 0 when only drift is found; checkver errors, silent no-ops, URL
    failures, and hash extraction failures still fail.

.PARAMETER IgnoreCheckverErrors
    Do not fail the exit code on explicit checkver errors (silent no-ops,
    manifest parse errors, current URL failures, autoupdate URL failures, and
    autoupdate.hash extraction failures still fail). Useful in scheduled
    deep-health runs when Excavator's detect-outdated job already owns checkver
    error alerts.

.PARAMETER SkipUrlChecks
    Skip HTTP validation of current URLs and autoupdate templates.

.PARAMETER SkipHashChecks
    Skip HTTP dry-run validation of autoupdate.hash extraction rules.

.PARAMETER SkipStaleCheckverChecks
    Skip GitHub Releases lag detection for checkver.script manifests that filter
    the releases list (guards against silent asset or tag renames).

.PARAMETER StaleReleaseThreshold
    Minimum number of newer stable GitHub releases after the matched version
    before a filtered checkver.script is flagged as suspect stale (default: 10).

.PARAMETER StaleDaysThreshold
    Minimum day gap between the matched release and the latest stable release
    (requiring at least 2 newer stable releases) before a filtered
    checkver.script is flagged as suspect stale (default: 14).

.PARAMETER MaxConcurrency
    Maximum number of concurrent HTTP requests for URL checks (default: 8).

.EXAMPLE
    PS> .\bin\checkver-health.ps1

.EXAMPLE
    PS> .\bin\checkver-health.ps1 -IgnoreDrift -IgnoreCheckverErrors

.EXAMPLE
    PS> .\bin\checkver-health.ps1 -SkipUrlChecks -SkipHashChecks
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
    [Switch] $IgnoreCheckverErrors,
    [Switch] $SkipUrlChecks,
    [Switch] $SkipHashChecks,
    [Switch] $SkipStaleCheckverChecks,

    [ValidateRange(1, 100)]
    [int] $StaleReleaseThreshold = 10,

    [ValidateRange(1, 365)]
    [int] $StaleDaysThreshold = 14,

    [ValidateRange(1, 32)]
    [int] $MaxConcurrency = 8
)

# Load System.Net.Http on Windows PowerShell 5.1 at script load time (including
# when dot-sourced) so [System.Net.Http.HttpClient] parameter bindings succeed.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    Add-Type -AssemblyName System.Net.Http
}

function Get-ManifestUrls {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $urls = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Manifest.url) {
        $Manifest.url | ForEach-Object { $urls.Add([string]$_) }
    }
    if ($null -ne $Manifest.architecture) {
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
    }
    if ($null -ne $Autoupdate.architecture) {
        foreach ($arch in @('64bit', '32bit', 'arm64')) {
            $entry = $Autoupdate.architecture.$arch
            if ($null -ne $entry -and $null -ne $entry.url) {
                $entry.url | ForEach-Object { $templates.Add([string]$_) }
            }
        }
    }

    return $templates.ToArray()
}

function Resolve-ScoopSubstitution {
    param(
        [Parameter(Mandatory = $true)]
        [string] $InputText,

        [Parameter(Mandatory = $true)]
        [hashtable] $Substitutions,

        [switch] $RegexEscape
    )

    # Sort keys longest-first so shorter prefixes ($url, $basename, $version) cannot
    # corrupt longer tokens ($urlNoExt, $basenameNoExt) under randomized hashtable
    # iteration order, AND verify that a token is not a prefix of another identifier
    # such as '$versionTag' (while still allowing Scoop's '$version_x64.exe' underscore delimiter).
    $result = $InputText
    $orderedKeys = @($Substitutions.Keys | Sort-Object { ([string]$_).Length } -Descending)
    foreach ($key in $orderedKeys) {
        $val = $Substitutions[$key]
        if ($null -eq $val) { continue }
        $replacement = if ($RegexEscape) { [regex]::Escape([string]$val) } else { [string]$val }
        $pattern = [regex]::Escape([string]$key) + '(?![A-Za-z0-9])'
        $result = [regex]::Replace(
            $result,
            $pattern,
            [System.Text.RegularExpressions.MatchEvaluator]{ $replacement },
            [System.Text.RegularExpressions.RegexOptions]::None
        )
    }
    return $result
}

function New-VersionSubstitutions {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Version
    )

    $firstPart = ($Version.Split('-') | Select-Object -First 1)
    $preRelease = if ($Version -match '-(.+)$') { $Matches[1] } else { '' }
    $parts = $firstPart.Split('.')

    $subs = @{
        '$version'           = $Version
        '$dotVersion'        = ($Version -replace '[._-]', '.')
        '$underscoreVersion' = ($Version -replace '[._-]', '_')
        '$dashVersion'       = ($Version -replace '[._-]', '-')
        '$cleanVersion'      = ($Version -replace '[._-]', '')
        '$majorVersion'      = [string]($parts | Select-Object -First 1)
        '$minorVersion'      = [string]($parts | Select-Object -Skip 1 -First 1)
        '$patchVersion'      = [string]($parts | Select-Object -Skip 2 -First 1)
        '$buildVersion'      = [string]($parts | Select-Object -Skip 3 -First 1)
        '$preReleaseVersion' = $preRelease
    }
    if ($Version -match '(?<head>\d+\.\d+(?:\.\d+)?)(?<tail>.*)') {
        $subs['$matchHead'] = $Matches['head']
        $subs['$matchTail'] = $Matches['tail']
    }

    return $subs
}

function Expand-AutoupdateTemplate {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Template,

        [Parameter(Mandatory = $true)]
        [string] $Version
    )

    # Expand all deterministic Scoop version tokens ($version, $cleanVersion,
    # $underscoreVersion, $majorVersion, $matchHead, etc.) using case-sensitive
    # token boundaries. If any '$' variable remains afterward (e.g. $matchAsset,
    # $VERSION, $versionTag), skip probing because checkver regex captures are needed.
    $subs = New-VersionSubstitutions -Version $Version
    $expanded = Resolve-ScoopSubstitution -InputText $Template -Substitutions $subs
    if ($expanded -cmatch '\$') {
        return $null
    }

    return $expanded
}

function New-HealthHttpClient {
    param(
        [int] $TimeoutSeconds = 20,

        [bool] $AllowAutoRedirect = $true,

        [int] $MaxConnectionsPerServer = 16
    )

    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -AssemblyName System.Net.Http
        # .NET Framework 4.x defaults DefaultConnectionLimit to 2 per host, which queues
        # 8 concurrent github.com / api.github.com requests behind 2 sockets and causes
        # spurious HttpClient timeouts or stream-read cancellations in PS 5.1.
        if ([System.Net.ServicePointManager]::DefaultConnectionLimit -lt $MaxConnectionsPerServer) {
            [System.Net.ServicePointManager]::DefaultConnectionLimit = $MaxConnectionsPerServer
        }
    }

    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $AllowAutoRedirect
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    if ($handler.PSObject.Properties.Name -contains 'MaxConnectionsPerServer') {
        $handler.MaxConnectionsPerServer = $MaxConnectionsPerServer
    }
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
    return $client
}

# Probes a batch of URLs concurrently using HttpClient.SendAsync (native to both
# Windows PowerShell 5.1 and PowerShell 7+, no runspace serialization overhead).
# Runs HEAD in bounded waves, then falls back to GET or single retry only for
# the subset that rejected HEAD or hit transient errors.
function Test-UrlsConcurrent {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]] $Urls,

        [int] $MaxConcurrency = 8,

        [int] $TimeoutSeconds = 20,

        [System.Net.Http.HttpClient] $Client
    )

    $results = @{}
    if ($Urls.Count -eq 0) { return $results }

    $ownsClient = ($null -eq $Client)
    if ($ownsClient) {
        $Client = New-HealthHttpClient -TimeoutSeconds $TimeoutSeconds
    }

    try {
        $pending = [System.Collections.Generic.List[object]]::new()
        foreach ($url in $Urls) {
            $clean = ($url -split '#/')[0]
            if ($clean -notmatch '^https?://') {
                $results[$url] = [pscustomobject]@{ Url = $url; Ok = $false; Status = 'unsupported'; Detail = 'Not an http(s) URL' }
                continue
            }
            $parsedUri = $null
            if (-not [System.Uri]::TryCreate($clean, [System.UriKind]::Absolute, [ref]$parsedUri) -or
                $parsedUri.Scheme -notin @('http', 'https')) {
                $results[$url] = [pscustomobject]@{ Url = $url; Ok = $false; Status = 'invalid-uri'; Detail = 'Malformed HTTP(S) URI' }
                continue
            }
            $pending.Add([pscustomobject]@{
                    Url     = $url
                    Clean   = $parsedUri.AbsoluteUri
                    Uri     = $parsedUri
                    Method  = [System.Net.Http.HttpMethod]::Head
                    Attempt = 0
                })
        }

        while ($pending.Count -gt 0) {
            $nextWave = [System.Collections.Generic.List[object]]::new()
            $needsBackoff = $false

            for ($offset = 0; $offset -lt $pending.Count; $offset += $MaxConcurrency) {
                $end = [Math]::Min($offset + $MaxConcurrency, $pending.Count) - 1
                $active = [System.Collections.Generic.List[object]]::new()

                for ($i = $offset; $i -le $end; $i++) {
                    $item = $pending[$i]
                    $req = $null
                    try {
                        $req = [System.Net.Http.HttpRequestMessage]::new($item.Method, $item.Uri)
                        $task = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
                        $active.Add([pscustomobject]@{
                                Item    = $item
                                Request = $req
                                Task    = $task
                            })
                    } catch {
                        if ($null -ne $req) { $req.Dispose() }
                        $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $false; Status = 'Error'; Detail = $_.Exception.Message }
                    }
                }

                # Wait for every task in the wave to settle (catch AggregateException so
                # individual timeouts/DNS errors are inspected per-task below).
                if ($active.Count -gt 0) {
                    $tasks = [System.Threading.Tasks.Task[]]@($active | ForEach-Object { $_.Task })
                    try {
                        [System.Threading.Tasks.Task]::WaitAll($tasks)
                    } catch [System.AggregateException] {
                        Write-Verbose "One or more HTTP probes in wave faulted: $($_.Exception.Message)"
                    }
                }

                foreach ($entry in $active) {
                    $item = $entry.Item
                    $response = $null
                    try {
                        if ($entry.Task.IsFaulted -or $entry.Task.IsCanceled) {
                            $errMsg = if ($entry.Task.IsFaulted -and $entry.Task.Exception) {
                                $entry.Task.Exception.GetBaseException().Message
                            } else {
                                "Request timed out after ${TimeoutSeconds}s"
                            }

                            if ($item.Attempt -eq 0) {
                                $needsBackoff = $true
                                $nextWave.Add([pscustomobject]@{
                                        Url     = $item.Url
                                        Clean   = $item.Clean
                                        Uri     = $item.Uri
                                        Method  = $item.Method
                                        Attempt = 1
                                    })
                            } elseif ($item.Method -eq [System.Net.Http.HttpMethod]::Head) {
                                $nextWave.Add([pscustomobject]@{
                                        Url     = $item.Url
                                        Clean   = $item.Clean
                                        Uri     = $item.Uri
                                        Method  = [System.Net.Http.HttpMethod]::Get
                                        Attempt = 0
                                    })
                            } else {
                                $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $false; Status = 'Error'; Detail = $errMsg }
                            }
                            continue
                        }

                        $response = $entry.Task.Result
                        $status = [int]$response.StatusCode
                        # Only 2xx is healthy; an unfollowed 3xx with AllowAutoRedirect=true
                        # indicates a blocked HTTPS->HTTP downgrade or broken/missing Location.
                        if ($status -ge 200 -and $status -lt 300) {
                            $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $true; Status = $status; Detail = '' }
                            continue
                        }

                        if ($status -ge 300 -and $status -lt 400) {
                            $loc = if ($null -ne $response.Headers.Location) { $response.Headers.Location.ToString() } else { 'missing Location header' }
                            $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $false; Status = $status; Detail = "Unfollowed redirect ($loc)" }
                            continue
                        }

                        # Some CDNs/object stores reject HEAD with 403/405/501; fall back to GET.
                        if ($item.Method -eq [System.Net.Http.HttpMethod]::Head -and $status -in @(403, 405, 501)) {
                            $nextWave.Add([pscustomobject]@{
                                    Url     = $item.Url
                                    Clean   = $item.Clean
                                    Uri     = $item.Uri
                                    Method  = [System.Net.Http.HttpMethod]::Get
                                    Attempt = 0
                                })
                            continue
                        }

                        # Retry once on transient server/rate-limit errors before failing.
                        if (($status -eq 429 -or $status -ge 500) -and $item.Attempt -eq 0) {
                            $needsBackoff = $true
                            $nextWave.Add([pscustomobject]@{
                                    Url     = $item.Url
                                    Clean   = $item.Clean
                                    Uri     = $item.Uri
                                    Method  = $item.Method
                                    Attempt = 1
                                })
                            continue
                        }

                        $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $false; Status = $status; Detail = '' }
                    } finally {
                        if ($null -ne $response) { $response.Dispose() }
                        $entry.Request.Dispose()
                    }
                }
            }

            if ($nextWave.Count -gt 0 -and $needsBackoff) {
                Start-Sleep -Milliseconds 500
            }
            $pending = $nextWave
        }
    } finally {
        if ($ownsClient -and $null -ne $Client) {
            $Client.Dispose()
        }
    }

    return $results
}

function Format-ExtractedHash {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Hash
    )

    if ([string]::IsNullOrWhiteSpace($Hash)) { return $null }
    $normalized = $Hash.Trim().ToLowerInvariant()
    $prefix = ''
    if ($normalized -match '^(md5|sha1|sha256|sha512):(.+)$') {
        $prefix = $Matches[1]
        $normalized = $Matches[2]
    }

    if ($normalized -notmatch '^[a-f0-9]+$') { return $null }

    switch ($normalized.Length) {
        32 { if ($prefix -and $prefix -ne 'md5') { return $null }; return "md5:$normalized" }
        40 { if ($prefix -and $prefix -ne 'sha1') { return $null }; return "sha1:$normalized" }
        64 { if ($prefix -and $prefix -ne 'sha256') { return $null }; return $normalized }
        128 { if ($prefix -and $prefix -ne 'sha512') { return $null }; return "sha512:$normalized" }
        default { return $null }
    }
}

# Collects (Arch, Url, ExpectedHash, HashConfig) targets from a manifest that
# defines explicit autoupdate.hash rules (skipping mode=download and empty specs).
function Get-AutoupdateHashTargets {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $targets = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Manifest.autoupdate) { return $targets.ToArray() }

    $topHashConfig = $Manifest.autoupdate.hash
    $addEntries = {
        param([string]$ArchLabel, $Urls, $Hashes, $HashCfg)
        if ($null -eq $HashCfg) { return }
        if ($HashCfg -is [System.Array]) {
            $cfgList = @($HashCfg)
        } else {
            $cfgList = @($HashCfg)
        }
        $urlList = @($Urls)
        $hashList = @($Hashes)
        for ($i = 0; $i -lt $urlList.Count; $i++) {
            $cfg = if ($i -lt $cfgList.Count) { $cfgList[$i] } else { $cfgList[0] }
            if ($null -eq $cfg) { continue }
            $mode = if ($cfg.PSObject.Properties.Name -contains 'mode') { [string]$cfg.mode } else { '' }
            if ($mode -eq 'download') { continue }
            $cfgUrl = if ($cfg.PSObject.Properties.Name -contains 'url') { [string]$cfg.url } else { '' }
            if ([string]::IsNullOrWhiteSpace($cfgUrl)) { continue }
            $rawExpected = if ($i -lt $hashList.Count) { [string]$hashList[$i] } else { '' }
            if ([string]::IsNullOrWhiteSpace($rawExpected)) { continue }
            $normalizedExpected = Format-ExtractedHash -Hash $rawExpected
            if ([string]::IsNullOrEmpty($normalizedExpected)) {
                $normalizedExpected = $rawExpected.Trim().ToLowerInvariant()
            }
            $targets.Add([pscustomobject]@{
                    Arch         = $ArchLabel
                    Url          = [string]$urlList[$i]
                    ExpectedHash = $normalizedExpected
                    HashConfig   = $cfg
                })
        }
    }

    if ($null -ne $Manifest.url -and $null -ne $Manifest.hash) {
        & $addEntries 'default' $Manifest.url $Manifest.hash $topHashConfig
    }
    if ($null -ne $Manifest.architecture) {
        foreach ($arch in @('64bit', '32bit', 'arm64')) {
            $archObj = $Manifest.architecture.$arch
            if ($null -eq $archObj -or $null -eq $archObj.url -or $null -eq $archObj.hash) { continue }
            $archHashCfg = $null
            if ($null -ne $Manifest.autoupdate.architecture -and
                $null -ne $Manifest.autoupdate.architecture.$arch -and
                $null -ne $Manifest.autoupdate.architecture.$arch.hash) {
                $archHashCfg = $Manifest.autoupdate.architecture.$arch.hash
            } else {
                $archHashCfg = $topHashConfig
            }
            & $addEntries $arch $archObj.url $archObj.hash $archHashCfg
        }
    }

    return $targets.ToArray()
}

function Get-ScoopRemoteFilename {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Url
    )

    $uri = [System.Uri]::new($Url)
    $basename = Split-Path $uri.PathAndQuery -Leaf
    if ($basename -match '.*[?=]+([\w.%_-]+)') {
        $basename = $Matches[1]
    }
    if (($basename -notlike '*.*') -or ($basename -match '^[v.\d]+$')) {
        $basename = Split-Path $uri.AbsolutePath -Leaf
    }
    if (($basename -notlike '*.*') -and ($uri.Fragment -ne '')) {
        $basename = $uri.Fragment.Trim('/', '#')
    }
    return [System.Uri]::UnescapeDataString($basename)
}

function New-HashSubstitutions {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Version,

        [Parameter(Mandatory = $true)]
        [string] $Url
    )

    $originUrl = ($Url -split '#/')[0]
    if ($originUrl -match '#') {
        $originUrl = $originUrl.Substring(0, $originUrl.IndexOf('#'))
    }
    $basename = Get-ScoopRemoteFilename -Url $Url
    $lastSlash = $originUrl.LastIndexOf('/')
    $baseurl = if ($lastSlash -gt 0) { $originUrl.Substring(0, $lastSlash) } else { $originUrl }

    $subs = New-VersionSubstitutions -Version $Version
    $subs['$url'] = $originUrl
    $subs['$baseurl'] = $baseurl.TrimEnd('/')
    $subs['$basename'] = $basename
    $subs['$urlNoExt'] = ($originUrl -replace '\.[^\.\/]*$', '')
    $subs['$basenameNoExt'] = ($basename -replace '\.[^\.\/]*$', '')

    return $subs
}

# Returns $true if a hash extraction rule (url / regex / find / jsonpath / jp / xpath)
# still contains unresolved checkver capture placeholders (such as $matchAsset or $match1)
# after expanding deterministic version/URL tokens and hash regex templates.
function Test-HashConfigHasUnresolvedVariables {
    param(
        [Parameter(Mandatory = $true)]
        [object] $HashConfig,

        [Parameter(Mandatory = $true)]
        [hashtable] $Substitutions
    )

    $templates = @{
        '$md5'      = ''
        '$sha1'     = ''
        '$sha256'   = ''
        '$sha512'   = ''
        '$checksum' = ''
        '$base64'   = ''
    }

    if ($HashConfig.PSObject.Properties.Name -contains 'url' -and $HashConfig.url) {
        $expandedUrl = Resolve-ScoopSubstitution -InputText ([string]$HashConfig.url) -Substitutions $Substitutions
        if ($expandedUrl -cmatch '\$') { return $true }
    }

    foreach ($prop in @('jsonpath', 'jp', 'xpath')) {
        if ($HashConfig.PSObject.Properties.Name -contains $prop -and $HashConfig.$prop) {
            $expandedExpr = Resolve-ScoopSubstitution -InputText ([string]$HashConfig.$prop) -Substitutions $Substitutions
            # Ignore JSONPath root '$' ('$.' or '$[') while catching '$matchFoo' / '$1'
            if ($expandedExpr -cmatch '\$[A-Za-z0-9_]') { return $true }
        }
    }

    foreach ($prop in @('regex', 'find')) {
        if ($HashConfig.PSObject.Properties.Name -contains $prop -and $HashConfig.$prop) {
            $expandedRegex = Resolve-ScoopSubstitution -InputText ([string]$HashConfig.$prop) -Substitutions $templates
            $expandedRegex = Resolve-ScoopSubstitution -InputText $expandedRegex -Substitutions $Substitutions
            # Ignore regex end-of-line anchors ('$', '\r?$', '$)', '$|') and escaped '\$';
            # only flag unescaped '$<identifier>' placeholders.
            if ($expandedRegex -cmatch '(?<!\\)\$[A-Za-z0-9_]') { return $true }
        }
    }

    return $false
}

function Expand-JsonPathSubstitutions {
    param(
        [Parameter(Mandatory = $true)]
        [string] $JsonPath,

        [Parameter(Mandatory = $true)]
        [hashtable] $Substitutions
    )

    if ($JsonPath -notlike '*=~*') {
        return Resolve-ScoopSubstitution -InputText $JsonPath -Substitutions $Substitutions
    }

    # Only regex-escape substitutions inside `=~ /.../` regex literals so ordinary
    # property lookups like `$.releases['$version']` are not corrupted into `1\.2\.3`.
    $escapedRegexSegments = [regex]::Replace(
        $JsonPath,
        '=~\s*/(?:\\.|[^/])*/[A-Za-z]*',
        [System.Text.RegularExpressions.MatchEvaluator]{
            param($m)
            Resolve-ScoopSubstitution -InputText $m.Value -Substitutions $Substitutions -RegexEscape
        }
    )

    return Resolve-ScoopSubstitution -InputText $escapedRegexSegments -Substitutions $Substitutions
}

# Pure extraction logic mirroring Scoop's lib/autoupdate.ps1 (text/regex, jsonpath,
# xpath) so it can be unit-tested offline and reused during live HTTP pre-checks.
function Get-ExtractedHashFromContent {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Content,

        [Parameter(Mandatory = $true)]
        [object] $HashConfig,

        [Parameter(Mandatory = $true)]
        [hashtable] $Substitutions,

        [string] $NewtonsoftDllPath
    )

    $jsonpath = if ($HashConfig.PSObject.Properties.Name -contains 'jsonpath' -and $HashConfig.jsonpath) {
        [string]$HashConfig.jsonpath
    } elseif ($HashConfig.PSObject.Properties.Name -contains 'jp' -and $HashConfig.jp) {
        [string]$HashConfig.jp
    } else {
        ''
    }

    $xpath = if ($HashConfig.PSObject.Properties.Name -contains 'xpath' -and $HashConfig.xpath) {
        [string]$HashConfig.xpath
    } else {
        ''
    }

    $hasExplicitRegex = (
        ($HashConfig.PSObject.Properties.Name -contains 'regex' -and -not [string]::IsNullOrEmpty([string]$HashConfig.regex)) -or
        ($HashConfig.PSObject.Properties.Name -contains 'find' -and -not [string]::IsNullOrEmpty([string]$HashConfig.find))
    )
    $regex = if ($HashConfig.PSObject.Properties.Name -contains 'regex' -and $HashConfig.regex) {
        [string]$HashConfig.regex
    } elseif ($HashConfig.PSObject.Properties.Name -contains 'find' -and $HashConfig.find) {
        [string]$HashConfig.find
    } else {
        ''
    }

    if ($jsonpath) {
        if (-not ('Newtonsoft.Json.JsonConvert' -as [type])) {
            if (-not $NewtonsoftDllPath -or -not (Test-Path -LiteralPath $NewtonsoftDllPath -PathType Leaf)) {
                throw "Newtonsoft.Json.dll not found at '$NewtonsoftDllPath' (required for jsonpath hash extraction)."
            }
            Add-Type -Path $NewtonsoftDllPath
        }
        $expandedPath = Expand-JsonPathSubstitutions -JsonPath $jsonpath -Substitutions $Substitutions
        $settings = [Newtonsoft.Json.JsonSerializerSettings]::new()
        $settings.DateParseHandling = [Newtonsoft.Json.DateParseHandling]::None
        $obj = [Newtonsoft.Json.JsonConvert]::DeserializeObject($Content, $settings)
        if ($null -eq $obj) { return $null }
        $tokens = @($obj.SelectTokens($expandedPath, $false))
        if ($tokens.Count -eq 0) { return $null }
        return Format-ExtractedHash -Hash ($tokens[0].ToString())
    }

    if ($xpath) {
        $expandedXpath = Resolve-ScoopSubstitution -InputText $xpath -Substitutions $Substitutions
        $xml = [System.Xml.XmlDocument]::new()
        $xml.XmlResolver = $null
        $xmlSettings = [System.Xml.XmlReaderSettings]::new()
        $xmlSettings.DtdProcessing = [System.Xml.DtdProcessing]::Ignore
        $xmlSettings.XmlResolver = $null
        $sr = [System.IO.StringReader]::new($Content)
        $xr = [System.Xml.XmlReader]::Create($sr, $xmlSettings)
        try {
            $xml.Load($xr)
        } finally {
            $xr.Dispose()
            $sr.Dispose()
        }

        $nsList = $xml.SelectNodes('//namespace::*[not(. = ../../namespace::*)]')
        $nsmgr = [System.Xml.XmlNamespaceManager]::new($xml.NameTable)
        foreach ($ns in $nsList) {
            if ($ns.LocalName -eq 'xml') { continue }
            if ($ns.LocalName -eq 'xmlns') {
                # Default namespace (`xmlns="..."`): XmlNamespaceManager forbids adding
                # the reserved prefix 'xmlns'; bind it to 'ns' and rewrite unprefixed
                # XPath element steps to 'ns:<elem>' (matching Scoop's checkver.ps1).
                $nsmgr.AddNamespace('ns', $ns.Value)
                $expandedXpath = $expandedXpath -replace '/(?![/@*])([^:/\[\]]+)(?=/|\[|$)', '/ns:$1'
            } else {
                $nsmgr.AddNamespace($ns.LocalName, $ns.Value)
            }
        }
        $node = $xml.SelectSingleNode($expandedXpath, $nsmgr)
        if ($null -eq $node) { return $null }
        $rawText = if (-not [string]::IsNullOrWhiteSpace($node.'#text')) { $node.'#text' } else { $node.InnerText }
        return Format-ExtractedHash -Hash $rawText
    }

    # Text / regex extraction.
    $templates = @{
        '$md5'      = '([a-fA-F0-9]{32})'
        '$sha1'     = '([a-fA-F0-9]{40})'
        '$sha256'   = '([a-fA-F0-9]{64})'
        '$sha512'   = '([a-fA-F0-9]{128})'
        '$checksum' = '([a-fA-F0-9]{32,128})'
        '$base64'   = '([a-zA-Z0-9+\/=]{24,88})'
    }

    $hash = $null
    if ($hasExplicitRegex) {
        # Evaluate explicit manifest regexes with IgnoreCase + Multiline (so `^` and `$`
        # work on multi-line checksum files even without inline `(?m)`), and NEVER fall
        # back to $filenameRegex when an explicit regex fails - otherwise a broken
        # autoupdate.hash.regex would be silently masked during health checks.
        $effectiveRegex = Resolve-ScoopSubstitution -InputText $regex -Substitutions $templates
        $effectiveRegex = Resolve-ScoopSubstitution -InputText $effectiveRegex -Substitutions $Substitutions -RegexEscape
        $m = [regex]::Match(
            $Content,
            $effectiveRegex,
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Multiline
        )
        if ($m.Success) {
            $capturedVal = if ($m.Groups.Count -gt 1 -and $m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Value }
            $hash = ($capturedVal -replace '\s', '')
        }
    } else {
        $bareMatch = [regex]::Match($Content, '\A\s*([a-fA-F0-9]+)\s*\z', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($bareMatch.Success) {
            $hash = ($bareMatch.Groups[1].Value -replace '\s', '')
        }
    }

    if ($hash -and $hash -match '^(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=|[A-Za-z0-9+\/]{4})$') {
        if (-not ($hash -match '^[a-fA-F0-9]+$') -and $hash.Length -notin @(32, 40, 64, 128)) {
            try {
                $hash = ([System.Convert]::FromBase64String($hash) | ForEach-Object { $_.ToString('x2') }) -join ''
            } catch {
                Write-Verbose "Base64 decode skipped for candidate hash: $($_.Exception.Message)"
            }
        }
    }

    if (-not $hasExplicitRegex -and [string]::IsNullOrEmpty($hash)) {
        $filenameRegex = '([a-fA-F0-9]{32,128})[\x20\t]+.*$basename(?:\s|$)|$basename[\x20\t]+.*?([a-fA-F0-9]{32,128})'
        $filenameRegex = Resolve-ScoopSubstitution -InputText $filenameRegex -Substitutions $Substitutions -RegexEscape
        $fm = [regex]::Match(
            $Content,
            $filenameRegex,
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Multiline
        )
        if ($fm.Success) {
            $hash = if ($fm.Groups[1].Success -and $fm.Groups[1].Value) { $fm.Groups[1].Value } else { $fm.Groups[2].Value }
        } elseif ($Content -match '<hash[^>]+>([a-fA-F0-9]{64})') {
            $hash = $Matches[1]
        }
    }

    return Format-ExtractedHash -Hash $hash
}

function Read-BoundedHttpText {
    param(
        [Parameter(Mandatory = $true)]
        [System.Net.Http.HttpContent] $Content,

        [int] $MaxBytes = 5242880
    )

    $declaredLen = $Content.Headers.ContentLength
    if ($null -ne $declaredLen -and $declaredLen -gt $MaxBytes) {
        throw "Response Content-Length ($declaredLen bytes) exceeds max hash-file limit ($MaxBytes bytes)."
    }

    $stream = $Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    $ms = [System.IO.MemoryStream]::new()
    try {
        $buf = New-Object byte[] 16384
        $total = 0
        while ($true) {
            $read = $stream.Read($buf, 0, $buf.Length)
            if ($read -le 0) { break }
            $total += $read
            if ($total -gt $MaxBytes) {
                throw "Response body exceeds max hash-file limit ($MaxBytes bytes)."
            }
            $ms.Write($buf, 0, $read)
        }
        $bytes = $ms.ToArray()
    } finally {
        $ms.Dispose()
        $stream.Dispose()
    }

    if ($bytes.Length -eq 0) { return '' }

    # Respect UTF-8 / UTF-16 BOMs when present; otherwise decode via charset if valid,
    # falling back gracefully to UTF-8 so non-standard charset labels never crash PS 5.1.
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        return [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    }

    $charset = if ($null -ne $Content.Headers.ContentType) { $Content.Headers.ContentType.CharSet } else { $null }
    if (-not [string]::IsNullOrWhiteSpace($charset)) {
        $cleanCharset = $charset.Trim('"', '''', ' ')
        if ($cleanCharset -ieq 'utf8') { $cleanCharset = 'utf-8' }
        try {
            $enc = [System.Text.Encoding]::GetEncoding($cleanCharset)
            return $enc.GetString($bytes)
        } catch {
            Write-Verbose "Unknown response charset '$charset'; falling back to UTF-8."
        }
    }

    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Get-TextUrlBatch {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]] $Urls,

        [System.Net.Http.HttpClient] $Client,

        [int] $MaxConcurrency = 8,

        [int] $TimeoutSeconds = 20,

        [int] $MaxBytes = 5242880,

        [string] $GitHubToken = ''
    )

    $results = @{}
    if ($Urls.Count -eq 0) { return $results }

    # Use a dedicated non-auto-redirect client by default so Authorization / GitHub headers
    # are never forwarded across cross-host redirects on Windows PowerShell 5.1 (.NET 4.x).
    $ownsClient = ($null -eq $Client)
    if ($ownsClient) {
        $Client = New-HealthHttpClient -TimeoutSeconds $TimeoutSeconds -AllowAutoRedirect $false
    }

    try {
        $pending = [System.Collections.Generic.List[object]]::new()
        foreach ($u in ($Urls | Select-Object -Unique)) {
            $parsedUri = $null
            if (-not [System.Uri]::TryCreate($u, [System.UriKind]::Absolute, [ref]$parsedUri) -or
                $parsedUri.Scheme -notin @('http', 'https')) {
                $results[$u] = [pscustomobject]@{ Ok = $false; Status = 'invalid-uri'; Content = ''; Detail = 'Malformed HTTP(S) URI' }
                continue
            }
            $pending.Add([pscustomobject]@{
                    OriginalUrl = $u
                    CurrentUri  = $parsedUri
                    Attempt     = 0
                    Redirects   = 0
                })
        }

        while ($pending.Count -gt 0) {
            $nextWave = [System.Collections.Generic.List[object]]::new()
            $needsBackoff = $false

            for ($offset = 0; $offset -lt $pending.Count; $offset += $MaxConcurrency) {
                $end = [Math]::Min($offset + $MaxConcurrency, $pending.Count) - 1
                $active = [System.Collections.Generic.List[object]]::new()

                for ($i = $offset; $i -le $end; $i++) {
                    $item = $pending[$i]
                    $req = $null
                    try {
                        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $item.CurrentUri)
                        if ($item.CurrentUri.Host -ieq 'api.github.com' -and -not [string]::IsNullOrWhiteSpace($GitHubToken)) {
                            $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $GitHubToken)
                            $req.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28') | Out-Null
                        }
                        $task = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
                        $active.Add([pscustomobject]@{
                                Item    = $item
                                Request = $req
                                Task    = $task
                            })
                    } catch {
                        if ($null -ne $req) { $req.Dispose() }
                        $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = 'Error'; Content = ''; Detail = $_.Exception.Message }
                    }
                }

                if ($active.Count -gt 0) {
                    $tasks = [System.Threading.Tasks.Task[]]@($active | ForEach-Object { $_.Task })
                    try {
                        [System.Threading.Tasks.Task]::WaitAll($tasks)
                    } catch [System.AggregateException] {
                        Write-Verbose "One or more hash-source fetches in wave faulted: $($_.Exception.Message)"
                    }
                }

                foreach ($entry in $active) {
                    $item = $entry.Item
                    $response = $null
                    try {
                        if ($entry.Task.IsFaulted -or $entry.Task.IsCanceled) {
                            if ($item.Attempt -eq 0) {
                                $needsBackoff = $true
                                $nextWave.Add([pscustomobject]@{
                                        OriginalUrl = $item.OriginalUrl
                                        CurrentUri  = $item.CurrentUri
                                        Attempt     = 1
                                        Redirects   = $item.Redirects
                                    })
                                continue
                            }
                            $errMsg = if ($entry.Task.IsFaulted -and $entry.Task.Exception) {
                                $entry.Task.Exception.GetBaseException().Message
                            } else {
                                'Request timed out'
                            }
                            $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = 'Error'; Content = ''; Detail = $errMsg }
                            continue
                        }

                        $response = $entry.Task.Result
                        $status = [int]$response.StatusCode

                        if ($status -in @(301, 302, 303, 307, 308)) {
                            $loc = $response.Headers.Location
                            if ($null -eq $loc) {
                                $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = $status; Content = ''; Detail = "HTTP $status without Location header" }
                                continue
                            }
                            $nextUri = if ($loc.IsAbsoluteUri) { $loc } else { [System.Uri]::new($item.CurrentUri, $loc) }
                            if ($nextUri.Scheme -notin @('http', 'https') -or ($item.CurrentUri.Scheme -eq 'https' -and $nextUri.Scheme -eq 'http')) {
                                $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = $status; Content = ''; Detail = "Blocked unsafe redirect to '$($nextUri.AbsoluteUri)'" }
                                continue
                            }
                            if ($item.Redirects -ge 5) {
                                $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = $status; Content = ''; Detail = 'Exceeded maximum redirects (5)' }
                                continue
                            }
                            $nextWave.Add([pscustomobject]@{
                                    OriginalUrl = $item.OriginalUrl
                                    CurrentUri  = $nextUri
                                    Attempt     = 0
                                    Redirects   = ($item.Redirects + 1)
                                })
                            continue
                        }

                        if ($status -ge 200 -and $status -lt 300) {
                            try {
                                $text = Read-BoundedHttpText -Content $response.Content -MaxBytes $MaxBytes
                                $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $true; Status = $status; Content = $text; Detail = '' }
                            } catch {
                                if ($item.Attempt -eq 0) {
                                    $needsBackoff = $true
                                    $nextWave.Add([pscustomobject]@{
                                            OriginalUrl = $item.OriginalUrl
                                            CurrentUri  = $item.CurrentUri
                                            Attempt     = 1
                                            Redirects   = $item.Redirects
                                        })
                                } else {
                                    $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = 'Error'; Content = ''; Detail = $_.Exception.Message }
                                }
                            }
                        } elseif (($status -eq 429 -or $status -ge 500) -and $item.Attempt -eq 0) {
                            $needsBackoff = $true
                            $nextWave.Add([pscustomobject]@{
                                    OriginalUrl = $item.OriginalUrl
                                    CurrentUri  = $item.CurrentUri
                                    Attempt     = 1
                                    Redirects   = $item.Redirects
                                })
                        } else {
                            $results[$item.OriginalUrl] = [pscustomobject]@{ Ok = $false; Status = $status; Content = ''; Detail = "HTTP $status" }
                        }
                    } finally {
                        if ($null -ne $response) { $response.Dispose() }
                        $entry.Request.Dispose()
                    }
                }
            }

            if ($nextWave.Count -gt 0 -and $needsBackoff) {
                Start-Sleep -Milliseconds 500
            }
            $pending = $nextWave
        }
    } finally {
        if ($ownsClient -and $null -ne $Client) {
            $Client.Dispose()
        }
    }

    return $results
}

function Get-GitHubReleaseFilterTargets {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $targets = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Manifest.checkver -or
        $Manifest.checkver -isnot [System.Management.Automation.PSCustomObject] -or
        -not ($Manifest.checkver.PSObject.Properties.Name -contains 'script') -or
        $null -eq $Manifest.checkver.script) {
        return $targets.ToArray()
    }

    $scriptText = (@($Manifest.checkver.script) -join "`n")
    $rxMatches = [regex]::Matches(
        $scriptText,
        'https://api\.github\.com/repos/(?<owner>[\w.-]+)/(?<repo>[\w.-]+)/releases(?:\?[^''"\s)]*)?',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($match in $rxMatches) {
        $owner = $match.Groups['owner'].Value
        $repo = $match.Groups['repo'].Value
        $key = "$owner/$repo"
        if ($seen.Add($key)) {
            $targets.Add([pscustomobject]@{
                    Owner       = $owner
                    Repo        = $repo
                    RepoKey     = $key
                    ReleasesUrl = "https://api.github.com/repos/$owner/$repo/releases?per_page=100"
                })
        }
    }

    return $targets.ToArray()
}

function ConvertTo-ReleaseDateOffset {
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) { return $null }
    if ($Value -is [System.DateTimeOffset]) { return $Value }
    if ($Value -is [System.DateTime]) {
        $dt = if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            [System.DateTime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
        } else {
            $Value
        }
        return [System.DateTimeOffset]::new($dt)
    }

    $parsed = [System.DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([System.DateTimeOffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        return $parsed
    }

    return $null
}

function Get-StaleCheckverFinding {
    param(
        [Parameter(Mandatory = $true)]
        [string] $App,

        [Parameter(Mandatory = $true)]
        [string] $RepoKey,

        [Parameter(Mandatory = $true)]
        [string] $MatchedVersion,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]] $Releases,

        [int] $ReleaseThreshold = 10,

        [int] $DaysThreshold = 14,

        [int] $MinNewerForDays = 2
    )

    $stable = @($Releases | Where-Object { $null -ne $_ -and -not $_.draft -and -not $_.prerelease })
    if ($stable.Count -eq 0) { return $null }

    $latest = $stable[0]
    $latestTag = [string]$latest.tag_name
    $latestAssetNames = @($latest.assets | Where-Object { $null -ne $_ -and $_.name } | ForEach-Object { [string]$_.name })
    $assetPreview = if ($latestAssetNames.Count -gt 6) {
        (($latestAssetNames | Select-Object -First 6) -join ', ') + ', ...'
    } elseif ($latestAssetNames.Count -gt 0) {
        $latestAssetNames -join ', '
    } else {
        'none'
    }

    $matchedIdx = -1
    for ($i = 0; $i -lt $stable.Count; $i++) {
        $tag = [string]$stable[$i].tag_name
        if ($tag -ieq $MatchedVersion -or $tag -ieq "v$MatchedVersion" -or ($tag -replace '^[vV]', '') -ieq $MatchedVersion) {
            $matchedIdx = $i
            break
        }
    }

    if ($matchedIdx -eq 0) { return $null }

    if ($matchedIdx -lt 0) {
        return [pscustomobject]@{
            App              = $App
            RepoKey          = $RepoKey
            MatchedVersion   = $MatchedVersion
            MatchedTag       = ''
            LatestStableTag  = $latestTag
            NewerStableCount = $stable.Count
            LagDays          = $null
            LatestAssets     = $assetPreview
            Reason           = "Matched version '$MatchedVersion' was not found in the latest $($Releases.Count) release(s); latest stable is '$latestTag' (assets: $assetPreview)"
        }
    }

    $matchedRelease = $stable[$matchedIdx]
    $matchedTag = [string]$matchedRelease.tag_name
    $latestDate = ConvertTo-ReleaseDateOffset -Value $latest.published_at
    $matchedDate = ConvertTo-ReleaseDateOffset -Value $matchedRelease.published_at
    $lagDays = $null
    if ($null -ne $latestDate -and $null -ne $matchedDate) {
        $lagDays = [Math]::Max(0, [int][Math]::Floor(($latestDate - $matchedDate).TotalDays))
    }

    $hitsReleaseCount = ($matchedIdx -ge $ReleaseThreshold)
    $hitsDaySpan = ($matchedIdx -ge $MinNewerForDays -and $null -ne $lagDays -and $lagDays -ge $DaysThreshold)
    if (-not $hitsReleaseCount -and -not $hitsDaySpan) {
        return $null
    }

    $dayText = if ($null -ne $lagDays) { " over $lagDays day(s)" } else { '' }
    return [pscustomobject]@{
        App              = $App
        RepoKey          = $RepoKey
        MatchedVersion   = $MatchedVersion
        MatchedTag       = $matchedTag
        LatestStableTag  = $latestTag
        NewerStableCount = $matchedIdx
        LagDays          = $lagDays
        LatestAssets     = $assetPreview
        Reason           = "$matchedIdx newer stable release(s)$dayText since '$matchedTag' (latest stable: '$latestTag', assets: $assetPreview)"
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    # Do NOT enable Set-StrictMode here: Scoop's checkver probes optional
    # config properties; under StrictMode that becomes a terminating error.
    $ErrorActionPreference = 'Stop'

    $Dir = (Resolve-Path -LiteralPath $Dir).ProviderPath
    . (Join-Path $PSScriptRoot '_forward-dir.ps1')
    $null = Initialize-ScoopEnvironment

    $manifests = @(Get-ChildItem -LiteralPath $Dir -Filter *.json -File | Sort-Object Name)
    $parsedManifests = [ordered]@{}
    $parseErrors = [System.Collections.Generic.List[string]]::new()
    $expected = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $manifests) {
        $m = $null
        try {
            $m = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $msg = "Invalid manifest JSON in '$($file.Name)': $($_.Exception.Message)"
            Write-Warning $msg
            $parseErrors.Add($msg)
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
    $checkverErrors = @($parsed.Errors | Select-Object -Unique)

    # Every manifest with checkver must have produced an app line (silent no-op guard).
    # Tracked separately from explicit checkverErrors so -IgnoreCheckverErrors never
    # hides a silent no-op (which detect-outdated -SkipUpdated cannot detect).
    $missingApps = @($expected | Where-Object { -not $reported.Contains($_) })
    $missingErrors = @($missingApps | ForEach-Object { "No checkver output for '$_'." })
    $allErrors = @(@($parseErrors) + @($checkverErrors) + @($missingErrors) | Select-Object -Unique)

    $urlFailures = [System.Collections.Generic.List[object]]::new()
    $autoupdateFailures = [System.Collections.Generic.List[object]]::new()
    $hashFailures = [System.Collections.Generic.List[object]]::new()
    $staleFailures = [System.Collections.Generic.List[object]]::new()
    $urlChecked = 0
    $autoupdateChecked = 0
    $autoupdateSkipped = 0
    $hashChecked = 0
    $hashSkipped = 0
    $staleChecked = 0
    $staleSkipped = 0
    $outdatedByApp = @{}
    foreach ($item in $outdated) {
        $outdatedByApp[$item.App] = $item.DetectedVersion
    }

    $httpClient = New-HealthHttpClient -TimeoutSeconds 20
    try {
        # 1. Concurrent URL-level validation: current download URLs & autoupdate templates.
        #    Always record every per-manifest job for accurate counts and per-app failure
        #    attribution, while using $testedUrls ONLY to deduplicate HTTP probes by clean URL.
        if (-not $SkipUrlChecks) {
            $testedUrls = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $currentJobs = [System.Collections.Generic.List[object]]::new()
            $autoupdateJobs = [System.Collections.Generic.List[object]]::new()
            $urlsToProbe = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $manifests) {
                $m = $parsedManifests[$file.BaseName]
                if ($null -eq $m) { continue }

                foreach ($u in (Get-ManifestUrls -Manifest $m)) {
                    $clean = ($u -split '#/')[0]
                    $currentJobs.Add([pscustomobject]@{
                            App   = $file.BaseName
                            Url   = $u
                            Clean = $clean
                        })
                    if ($testedUrls.Add($clean)) {
                        $urlsToProbe.Add($clean)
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
                        $autoupdateJobs.Add([pscustomobject]@{
                                App     = $file.BaseName
                                Version = $versionForTemplate
                                Url     = $expanded
                                Clean   = $clean
                            })
                        if ($testedUrls.Add($clean)) {
                            $urlsToProbe.Add($clean)
                        }
                    }
                }
            }

            $urlChecked = $currentJobs.Count
            $autoupdateChecked = $autoupdateJobs.Count
            Write-Host "Probing $($urlsToProbe.Count) unique URL(s) across $urlChecked current and $autoupdateChecked autoupdate target(s) (concurrency: $MaxConcurrency)..." -ForegroundColor Cyan
            $probeResults = Test-UrlsConcurrent -Urls $urlsToProbe.ToArray() -MaxConcurrency $MaxConcurrency -TimeoutSeconds 20 -Client $httpClient

            foreach ($job in $currentJobs) {
                $r = $probeResults[$job.Clean]
                if ($null -ne $r -and -not $r.Ok) {
                    $urlFailures.Add([pscustomobject]@{
                            App    = $job.App
                            Url    = $job.Url
                            Status = $r.Status
                            Detail = $r.Detail
                        })
                }
            }
            foreach ($job in $autoupdateJobs) {
                $r = $probeResults[$job.Clean]
                if ($null -ne $r -and -not $r.Ok) {
                    $autoupdateFailures.Add([pscustomobject]@{
                            App     = $job.App
                            Version = $job.Version
                            Url     = $job.Url
                            Status  = $r.Status
                            Detail  = $r.Detail
                        })
                }
            }
        }

        # 2. Concurrent autoupdate.hash extraction pre-check against the current manifest version.
        if (-not $SkipHashChecks) {
            $newtonsoftDll = Join-Path $env:SCOOP_HOME 'supporting\validator\bin\Newtonsoft.Json.dll'
            $ghToken = if ($env:SCOOP_GH_TOKEN) { $env:SCOOP_GH_TOKEN } elseif ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { '' }
            $hashJobs = [System.Collections.Generic.List[object]]::new()
            $hashSourceUrls = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $manifests) {
                $m = $parsedManifests[$file.BaseName]
                if ($null -eq $m -or [string]::IsNullOrWhiteSpace([string]$m.version)) { continue }

                foreach ($target in (Get-AutoupdateHashTargets -Manifest $m)) {
                    $subs = New-HashSubstitutions -Version ([string]$m.version) -Url $target.Url
                    if (Test-HashConfigHasUnresolvedVariables -HashConfig $target.HashConfig -Substitutions $subs) {
                        # Contains unresolved checkver capture variable (e.g. $matchAsset) in url or rule
                        $hashSkipped++
                        continue
                    }
                    $hashUrl = Resolve-ScoopSubstitution -InputText ([string]$target.HashConfig.url) -Substitutions $subs
                    $hashJobs.Add([pscustomobject]@{
                            App          = $file.BaseName
                            Arch         = $target.Arch
                            HashUrl      = $hashUrl
                            ExpectedHash = $target.ExpectedHash
                            HashConfig   = $target.HashConfig
                            Subs         = $subs
                        })
                    $hashSourceUrls.Add($hashUrl)
                }
            }

            $hashChecked = $hashJobs.Count
            if ($hashChecked -gt 0) {
                Write-Host "Pre-checking $hashChecked autoupdate.hash rule(s) across $(($hashSourceUrls | Select-Object -Unique).Count) source URL(s)..." -ForegroundColor Cyan
                $fetchedSources = Get-TextUrlBatch -Urls $hashSourceUrls.ToArray() -MaxConcurrency $MaxConcurrency -TimeoutSeconds 20 -GitHubToken $ghToken

                foreach ($job in $hashJobs) {
                    $resp = $fetchedSources[$job.HashUrl]
                    if ($null -eq $resp -or -not $resp.Ok) {
                        $detailText = if ($null -ne $resp) { $resp.Detail } else { 'No response recorded' }
                        $hashFailures.Add([pscustomobject]@{
                                App     = $job.App
                                Arch    = $job.Arch
                                HashUrl = $job.HashUrl
                                Reason  = "Failed to fetch hash source ($detailText)"
                            })
                        continue
                    }

                    try {
                        $extracted = Get-ExtractedHashFromContent -Content $resp.Content -HashConfig $job.HashConfig -Substitutions $job.Subs -NewtonsoftDllPath $newtonsoftDll
                    } catch {
                        $hashFailures.Add([pscustomobject]@{
                                App     = $job.App
                                Arch    = $job.Arch
                                HashUrl = $job.HashUrl
                                Reason  = "Extraction error: $($_.Exception.Message)"
                            })
                        continue
                    }

                    if ([string]::IsNullOrEmpty($extracted)) {
                        $hashFailures.Add([pscustomobject]@{
                                App     = $job.App
                                Arch    = $job.Arch
                                HashUrl = $job.HashUrl
                                Reason  = 'Extraction rule returned no hash (regex/jsonpath/xpath mismatch)'
                            })
                    } elseif ($extracted -ne $job.ExpectedHash) {
                        $hashFailures.Add([pscustomobject]@{
                                App     = $job.App
                                Arch    = $job.Arch
                                HashUrl = $job.HashUrl
                                Reason  = "Extracted hash '$extracted' does not match manifest hash '$($job.ExpectedHash)'"
                            })
                    }
                }
            }
        }

        # 3. Stale checkver.script detection for filtered GitHub Releases scripts.
        #    Guards against upstream asset/tag renames that leave checkver silently
        #    matching an older release that still exists in the release list.
        if (-not $SkipStaleCheckverChecks) {
            $ghToken = if ($env:SCOOP_GH_TOKEN) { $env:SCOOP_GH_TOKEN } elseif ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { '' }
            $staleJobs = [System.Collections.Generic.List[object]]::new()
            $staleSourceUrls = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $manifests) {
                $m = $parsedManifests[$file.BaseName]
                if ($null -eq $m) { continue }
                $matchedVersion = if ($outdatedByApp.ContainsKey($file.BaseName)) {
                    [string]$outdatedByApp[$file.BaseName]
                } else {
                    [string]$m.version
                }
                if ([string]::IsNullOrWhiteSpace($matchedVersion)) { continue }

                foreach ($target in (Get-GitHubReleaseFilterTargets -Manifest $m)) {
                    $staleJobs.Add([pscustomobject]@{
                            App            = $file.BaseName
                            RepoKey        = $target.RepoKey
                            ReleasesUrl    = $target.ReleasesUrl
                            MatchedVersion = $matchedVersion
                        })
                    $staleSourceUrls.Add($target.ReleasesUrl)
                }
            }

            $staleChecked = $staleJobs.Count
            if ($staleChecked -gt 0) {
                Write-Host "Checking $staleChecked filtered GitHub checkver.script target(s) for possible asset/tag renames..." -ForegroundColor Cyan
                $fetchedReleases = Get-TextUrlBatch -Urls $staleSourceUrls.ToArray() -MaxConcurrency $MaxConcurrency -TimeoutSeconds 20 -GitHubToken $ghToken

                foreach ($job in $staleJobs) {
                    $resp = $fetchedReleases[$job.ReleasesUrl]
                    if ($null -eq $resp -or -not $resp.Ok) {
                        $detailText = if ($null -ne $resp) { $resp.Detail } else { 'No response recorded' }
                        Write-Warning "Skipping stale checkver check for '$($job.App)' ($($job.RepoKey)): $detailText"
                        $staleSkipped++
                        continue
                    }

                    $releases = $null
                    try {
                        $rawReleases = ConvertFrom-Json -InputObject $resp.Content -ErrorAction Stop
                        $releases = if ($null -eq $rawReleases) {
                            @()
                        } elseif ($rawReleases -is [System.Array]) {
                            $rawReleases
                        } else {
                            @($rawReleases)
                        }
                    } catch {
                        Write-Warning "Skipping stale checkver check for '$($job.App)' ($($job.RepoKey)): invalid JSON ($($_.Exception.Message))"
                        $staleSkipped++
                        continue
                    }

                    $finding = Get-StaleCheckverFinding -App $job.App -RepoKey $job.RepoKey -MatchedVersion $job.MatchedVersion -Releases $releases -ReleaseThreshold $StaleReleaseThreshold -DaysThreshold $StaleDaysThreshold
                    if ($null -ne $finding) {
                        $staleFailures.Add($finding)
                    }
                }
            }
        }
    } finally {
        $httpClient.Dispose()
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('## Checkver health report')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("- Manifests with checkver: $($expected.Count)")
    if ($parseErrors.Count -gt 0) {
        [void]$sb.AppendLine("- Manifest JSON parse errors: $($parseErrors.Count)")
    }
    [void]$sb.AppendLine("- Apps with output: $($reported.Count)")
    [void]$sb.AppendLine("- Silent no-ops: $($missingErrors.Count)")
    [void]$sb.AppendLine("- Checkver errors: $($checkverErrors.Count)")
    [void]$sb.AppendLine("- Drift: $($outdated.Count)")
    [void]$sb.AppendLine("- Current URLs checked: $urlChecked (failures: $($urlFailures.Count))")
    [void]$sb.AppendLine("- Autoupdate templates checked: $autoupdateChecked (failures: $($autoupdateFailures.Count), skipped: $autoupdateSkipped)")
    [void]$sb.AppendLine("- Autoupdate hash rules checked: $hashChecked (failures: $($hashFailures.Count), skipped: $hashSkipped)")
    [void]$sb.AppendLine("- Filtered GitHub checkver scripts checked: $staleChecked (suspect stale: $($staleFailures.Count), skipped: $staleSkipped)")
    [void]$sb.AppendLine('')

    $hasAnyFinding = (
        $allErrors.Count -gt 0 -or
        $outdated.Count -gt 0 -or
        $urlFailures.Count -gt 0 -or
        $autoupdateFailures.Count -gt 0 -or
        $hashFailures.Count -gt 0 -or
        $staleFailures.Count -gt 0
    )

    if (-not $hasAnyFinding) {
        [void]$sb.AppendLine('All manifests check successfully; no drift, checkver errors, URL failures, or hash extraction failures.')
    } else {
        if ($parseErrors.Count -gt 0) {
            [void]$sb.AppendLine('### Manifest JSON parse errors')
            [void]$sb.AppendLine('')
            foreach ($err in $parseErrors) {
                [void]$sb.AppendLine("- $err")
            }
            [void]$sb.AppendLine('')
        }
        if ($missingErrors.Count -gt 0) {
            [void]$sb.AppendLine('### Silent checkver no-ops')
            [void]$sb.AppendLine('')
            foreach ($err in $missingErrors) {
                [void]$sb.AppendLine("- $err")
            }
            [void]$sb.AppendLine('')
        }
        if ($checkverErrors.Count -gt 0) {
            [void]$sb.AppendLine('### checkver errors')
            [void]$sb.AppendLine('')
            foreach ($err in $checkverErrors) {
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
        if ($hashFailures.Count -gt 0) {
            [void]$sb.AppendLine('### Autoupdate hash extraction failures')
            [void]$sb.AppendLine('')
            foreach ($f in $hashFailures) {
                [void]$sb.AppendLine("- $($f.App) [$($f.Arch)]: $($f.Reason) ($($f.HashUrl))")
            }
            [void]$sb.AppendLine('')
        }
        if ($staleFailures.Count -gt 0) {
            [void]$sb.AppendLine('### Possible stale checkver.script filters (asset/tag rename)')
            [void]$sb.AppendLine('')
            foreach ($f in $staleFailures) {
                [void]$sb.AppendLine("- $($f.App) ($($f.RepoKey)): $($f.Reason)")
            }
            [void]$sb.AppendLine('')
        }
        [void]$sb.AppendLine('Typical causes: upstream changed its release tag/asset format, checkver regex no longer matches, autoupdate URL template is stale, or checksum file format changed.')
    }

    $summary = $sb.ToString()
    Write-Utf8NoBom -Path $SummaryPath -Content $summary
    Write-Host "Wrote summary: $SummaryPath" -ForegroundColor Green
    Write-Host $summary -ForegroundColor Cyan

    # Build a deterministic failure fingerprint covering only the failure classes
    # that fail this invocation (respecting -IgnoreDrift and -IgnoreCheckverErrors).
    $fpParts = [System.Collections.Generic.List[string]]::new()
    foreach ($pe in ($parseErrors | Sort-Object)) {
        if ($pe -match "'([^']+\.json)'") {
            $fpParts.Add("parse:$($Matches[1])")
        } else {
            $fpParts.Add("parse:$(($pe -replace '\s+', ' ').Trim())")
        }
    }
    foreach ($app in ($missingApps | Sort-Object)) {
        $fpParts.Add("noop:$app")
    }
    if (-not $IgnoreCheckverErrors) {
        foreach ($err in ($checkverErrors | Sort-Object)) {
            $errKey = if ($err -match '^(?:ERROR[:\s]+)?Could not update\s+([\w][\w.+@-]*)') {
                $Matches[1]
            } elseif ($err -match '^ERROR[:\s]+([\w][\w.+@-]*)\s+checkver\b') {
                $Matches[1]
            } elseif ($err -match '^(?!ERROR\b)([\w*][\w.+@-]*):') {
                $Matches[1]
            } else {
                ($err -replace '\s+', ' ').Trim()
            }
            $fpParts.Add("checkver:$errKey")
        }
    }
    if (-not $IgnoreDrift) {
        foreach ($item in ($outdated | Sort-Object App)) {
            $fpParts.Add("drift:$($item.App)@$($item.DetectedVersion)")
        }
    }
    foreach ($f in ($urlFailures | Sort-Object App, Url)) {
        $fpParts.Add("url:$($f.App):$($f.Status):$(($f.Url -split '#/')[0])")
    }
    foreach ($f in ($autoupdateFailures | Sort-Object App, Url)) {
        $fpParts.Add("autoupdate:$($f.App)@$($f.Version):$($f.Status):$(($f.Url -split '#/')[0])")
    }
    foreach ($f in ($hashFailures | Sort-Object App, Arch, HashUrl)) {
        $fpParts.Add("hash:$($f.App):$($f.Arch):$($f.HashUrl)")
    }
    foreach ($f in ($staleFailures | Sort-Object App, RepoKey, LatestStableTag)) {
        $fpParts.Add("stale:$($f.App):$($f.MatchedVersion)->$($f.LatestStableTag)")
    }
    $fingerprint = ($fpParts | Select-Object -Unique) -join '|'

    Write-GitHubOutput -Values ([ordered]@{
            has_errors              = ($allErrors.Count -gt 0)
            has_silent_noops        = ($missingErrors.Count -gt 0)
            has_checkver_errors     = ($checkverErrors.Count -gt 0)
            has_drift               = ($outdated.Count -gt 0)
            error_count             = $allErrors.Count
            silent_noop_count       = $missingErrors.Count
            checkver_error_count    = $checkverErrors.Count
            drift_count             = $outdated.Count
            url_failed_count        = $urlFailures.Count
            autoupdate_failed_count = $autoupdateFailures.Count
            hash_failed_count       = $hashFailures.Count
            stale_checkver_count    = $staleFailures.Count
            manifest_count          = $expected.Count
            output_count            = $reported.Count
            fingerprint             = $fingerprint
        })

    if ($env:GITHUB_STEP_SUMMARY) {
        Write-Utf8NoBom -Path $env:GITHUB_STEP_SUMMARY -Content $summary -Append
    }

    $shouldFail = (
        $parseErrors.Count -gt 0 -or
        $missingErrors.Count -gt 0 -or
        $urlFailures.Count -gt 0 -or
        $autoupdateFailures.Count -gt 0 -or
        $hashFailures.Count -gt 0 -or
        $staleFailures.Count -gt 0 -or
        ($checkverErrors.Count -gt 0 -and -not $IgnoreCheckverErrors) -or
        ($outdated.Count -gt 0 -and -not $IgnoreDrift)
    )
    if ($shouldFail) {
        exit 1
    }

    exit 0
}
