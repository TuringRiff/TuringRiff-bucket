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

    A manifest with checkver that produces no output line is reported as a
    silent no-op error. This guards against broken wrappers and checkver
    regressions.

    In addition, current manifest download URLs, autoupdate URL templates, and
    autoupdate.hash extraction rules are validated concurrently over HTTP:
      - current URLs catch assets that were renamed/deleted without a version
        bump (checkver alone cannot see those);
      - autoupdate templates are expanded with the detected version for drift
        apps, so a 404 caused by an upstream asset rename is reported with the
        exact failing URL;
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
    current URL failures, autoupdate URL failures, and autoupdate.hash
    extraction failures still fail). Useful in scheduled deep-health runs when
    Excavator's detect-outdated job already owns checkver error alerts.

.PARAMETER SkipUrlChecks
    Skip HTTP validation of current URLs and autoupdate templates.

.PARAMETER SkipHashChecks
    Skip HTTP dry-run validation of autoupdate.hash extraction rules.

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

    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -AssemblyName System.Net.Http
    }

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

        [int] $TimeoutSeconds = 10,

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
            $pending.Add([pscustomobject]@{
                    Url     = $url
                    Clean   = $clean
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
                    $req = [System.Net.Http.HttpRequestMessage]::new($item.Method, $item.Clean)
                    $task = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
                    $active.Add([pscustomobject]@{
                            Item    = $item
                            Request = $req
                            Task    = $task
                        })
                }

                # Wait for every task in the wave to settle (catch AggregateException so
                # individual timeouts/DNS errors are inspected per-task below).
                $tasks = [System.Threading.Tasks.Task[]]@($active | ForEach-Object { $_.Task })
                try {
                    [System.Threading.Tasks.Task]::WaitAll($tasks)
                } catch [System.AggregateException] {
                    Write-Verbose "One or more HTTP probes in wave faulted: $($_.Exception.Message)"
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
                                        Method  = $item.Method
                                        Attempt = 1
                                    })
                            } elseif ($item.Method -eq [System.Net.Http.HttpMethod]::Head) {
                                $nextWave.Add([pscustomobject]@{
                                        Url     = $item.Url
                                        Clean   = $item.Clean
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
                        if ($status -ge 200 -and $status -lt 400) {
                            $results[$item.Url] = [pscustomobject]@{ Url = $item.Url; Ok = $true; Status = $status; Detail = '' }
                            continue
                        }

                        # Some CDNs/object stores reject HEAD with 403/405/501; fall back to GET.
                        if ($item.Method -eq [System.Net.Http.HttpMethod]::Head -and $status -in @(403, 405, 501)) {
                            $nextWave.Add([pscustomobject]@{
                                    Url     = $item.Url
                                    Clean   = $item.Clean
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
            $expectedHash = if ($i -lt $hashList.Count) { [string]$hashList[$i] } else { '' }
            if ([string]::IsNullOrWhiteSpace($expectedHash)) { continue }
            $targets.Add([pscustomobject]@{
                    Arch         = $ArchLabel
                    Url          = [string]$urlList[$i]
                    ExpectedHash = $expectedHash.ToLowerInvariant()
                    HashConfig   = $cfg
                })
        }
    }

    if ($null -ne $Manifest.url -and $null -ne $Manifest.hash) {
        & $addEntries 'default' $Manifest.url $Manifest.hash $topHashConfig
    } elseif ($null -ne $Manifest.architecture) {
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

function Format-ExtractedHash {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Hash
    )

    if ([string]::IsNullOrWhiteSpace($Hash)) { return $null }
    $normalized = $Hash.Trim().ToLowerInvariant()
    if ($normalized.StartsWith('sha256:')) {
        $normalized = $normalized.Substring(7)
    }

    switch ($normalized.Length) {
        32 { return "md5:$normalized" }
        40 { return "sha1:$normalized" }
        64 { return $normalized }
        128 { return "sha512:$normalized" }
        default { return $null }
    }
}

function Resolve-ScoopSubstitution {
    param(
        [Parameter(Mandatory = $true)]
        [string] $InputText,

        [Parameter(Mandatory = $true)]
        [hashtable] $Substitutions,

        [switch] $RegexEscape
    )

    $result = $InputText
    foreach ($key in $Substitutions.Keys) {
        $val = $Substitutions[$key]
        if ($null -eq $val) { continue }
        $replacement = if ($RegexEscape) { [regex]::Escape([string]$val) } else { [string]$val }
        $result = $result.Replace([string]$key, $replacement)
    }
    return $result
}

function Get-ScoopRemoteFilename {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Url
    )

    $uri = [System.Uri]::new($Url)
    $basename = Split-Path $uri.PathAndQuery -Leaf
    if ($basename -match '.*[?=]+([\w._-]+)') {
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

    $firstPart = ($Version.Split('-') | Select-Object -First 1)
    $lastPart = ($Version.Split('-') | Select-Object -Last 1)
    $originUrl = ($Url -split '#/')[0]
    if ($originUrl -match '#') {
        $originUrl = $originUrl.Substring(0, $originUrl.IndexOf('#'))
    }
    $basename = Get-ScoopRemoteFilename -Url $Url
    $lastSlash = $originUrl.LastIndexOf('/')
    $baseurl = if ($lastSlash -gt 0) { $originUrl.Substring(0, $lastSlash) } else { $originUrl }

    $subs = @{
        '$version'           = $Version
        '$dotVersion'        = ($Version -replace '[._-]', '.')
        '$underscoreVersion' = ($Version -replace '[._-]', '_')
        '$dashVersion'       = ($Version -replace '[._-]', '-')
        '$cleanVersion'      = ($Version -replace '[._-]', '')
        '$majorVersion'      = ($firstPart.Split('.') | Select-Object -First 1)
        '$minorVersion'      = ($firstPart.Split('.') | Select-Object -Skip 1 -First 1)
        '$patchVersion'      = ($firstPart.Split('.') | Select-Object -Skip 2 -First 1)
        '$buildVersion'      = ($firstPart.Split('.') | Select-Object -Skip 3 -First 1)
        '$preReleaseVersion' = $lastPart
        '$url'               = $originUrl
        '$baseurl'           = $baseurl.TrimEnd('/')
        '$basename'          = $basename
        '$urlNoExt'          = ($originUrl -replace '\.[^\.\/]*$', '')
        '$basenameNoExt'     = ($basename -replace '\.[^\.\/]*$', '')
    }
    if ($Version -match '(?<head>\d+\.\d+(?:\.\d+)?)(?<tail>.*)') {
        $subs['$matchHead'] = $Matches['head']
        $subs['$matchTail'] = $Matches['tail']
    }

    return $subs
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
        $expandedPath = Resolve-ScoopSubstitution -InputText $jsonpath -Substitutions $Substitutions -RegexEscape:($jsonpath -like '*=~*')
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
        [xml]$xml = $Content
        $nsList = $xml.SelectNodes('//namespace::*[not(. = ../../namespace::*)]')
        $nsmgr = [System.Xml.XmlNamespaceManager]::new($xml.NameTable)
        foreach ($ns in $nsList) {
            $nsmgr.AddNamespace($ns.LocalName, $ns.Value)
        }
        $node = $xml.SelectSingleNode($expandedXpath, $nsmgr)
        if ($null -eq $node) { return $null }
        $rawText = if (-not [string]::IsNullOrWhiteSpace($node.'#text')) { $node.'#text' } else { $node.InnerText }
        return Format-ExtractedHash -Hash $rawText
    }

    # Text / regex extraction (mirrors Scoop's find_hash_in_textfile).
    $templates = @{
        '$md5'      = '([a-fA-F0-9]{32})'
        '$sha1'     = '([a-fA-F0-9]{40})'
        '$sha256'   = '([a-fA-F0-9]{64})'
        '$sha512'   = '([a-fA-F0-9]{128})'
        '$checksum' = '([a-fA-F0-9]{32,128})'
        '$base64'   = '([a-zA-Z0-9+\/=]{24,88})'
    }

    $effectiveRegex = if ([string]::IsNullOrEmpty($regex)) { '^\s*([a-fA-F0-9]+)\s*$' } else { $regex }
    $effectiveRegex = Resolve-ScoopSubstitution -InputText $effectiveRegex -Substitutions $templates
    $effectiveRegex = Resolve-ScoopSubstitution -InputText $effectiveRegex -Substitutions $Substitutions -RegexEscape

    $hash = $null
    if ($Content -match $effectiveRegex) {
        $hash = ($Matches[1] -replace '\s', '')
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

    if ([string]::IsNullOrEmpty($hash)) {
        $filenameRegex = '([a-fA-F0-9]{32,128})[\x20\t]+.*$basename(?:\s|$)|$basename[\x20\t]+.*?([a-fA-F0-9]{32,128})'
        $filenameRegex = Resolve-ScoopSubstitution -InputText $filenameRegex -Substitutions $Substitutions -RegexEscape
        if ($Content -match $filenameRegex) {
            $hash = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
        } elseif ($Content -match '<hash[^>]+>([a-fA-F0-9]{64})') {
            $hash = $Matches[1]
        }
    }

    return Format-ExtractedHash -Hash $hash
}

function Get-TextUrlBatch {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]] $Urls,

        [Parameter(Mandatory = $true)]
        [System.Net.Http.HttpClient] $Client,

        [int] $MaxConcurrency = 8,

        [string] $GitHubToken = ''
    )

    $results = @{}
    if ($Urls.Count -eq 0) { return $results }

    $pending = [System.Collections.Generic.List[object]]::new()
    foreach ($u in ($Urls | Select-Object -Unique)) {
        $pending.Add([pscustomobject]@{ Url = $u; Attempt = 0 })
    }

    while ($pending.Count -gt 0) {
        $nextWave = [System.Collections.Generic.List[object]]::new()
        $needsBackoff = $false

        for ($offset = 0; $offset -lt $pending.Count; $offset += $MaxConcurrency) {
            $end = [Math]::Min($offset + $MaxConcurrency, $pending.Count) - 1
            $active = [System.Collections.Generic.List[object]]::new()

            for ($i = $offset; $i -le $end; $i++) {
                $item = $pending[$i]
                $u = $item.Url
                $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $u)
                if ($u -match '^https://api\.github\.com/' -and -not [string]::IsNullOrWhiteSpace($GitHubToken)) {
                    $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $GitHubToken)
                    $req.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28') | Out-Null
                }
                $task = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseContentRead)
                $active.Add([pscustomobject]@{
                        Item    = $item
                        Request = $req
                        Task    = $task
                    })
            }

            $tasks = [System.Threading.Tasks.Task[]]@($active | ForEach-Object { $_.Task })
            try {
                [System.Threading.Tasks.Task]::WaitAll($tasks)
            } catch [System.AggregateException] {
                Write-Verbose "One or more hash-source fetches in wave faulted: $($_.Exception.Message)"
            }

            foreach ($entry in $active) {
                $item = $entry.Item
                $response = $null
                try {
                    if ($entry.Task.IsFaulted -or $entry.Task.IsCanceled) {
                        if ($item.Attempt -eq 0) {
                            $needsBackoff = $true
                            $nextWave.Add([pscustomobject]@{ Url = $item.Url; Attempt = 1 })
                            continue
                        }
                        $errMsg = if ($entry.Task.IsFaulted -and $entry.Task.Exception) {
                            $entry.Task.Exception.GetBaseException().Message
                        } else {
                            'Request timed out'
                        }
                        $results[$item.Url] = [pscustomobject]@{ Ok = $false; Status = 'Error'; Content = ''; Detail = $errMsg }
                        continue
                    }
                    $response = $entry.Task.Result
                    $status = [int]$response.StatusCode
                    if ($status -ge 200 -and $status -lt 300) {
                        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                        $results[$item.Url] = [pscustomobject]@{ Ok = $true; Status = $status; Content = $text; Detail = '' }
                    } elseif (($status -eq 429 -or $status -ge 500) -and $item.Attempt -eq 0) {
                        $needsBackoff = $true
                        $nextWave.Add([pscustomobject]@{ Url = $item.Url; Attempt = 1 })
                    } else {
                        $results[$item.Url] = [pscustomobject]@{ Ok = $false; Status = $status; Content = ''; Detail = "HTTP $status" }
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

    return $results
}

if ($MyInvocation.InvocationName -ne '.') {
    # Do NOT enable Set-StrictMode here: Scoop's checkver probes optional
    # config properties; under StrictMode that becomes a terminating error.
    $ErrorActionPreference = 'Stop'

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
    $checkverErrors = @($parsed.Errors | Select-Object -Unique)

    # Every manifest with checkver must have produced an app line (silent no-op guard).
    # Tracked separately from explicit checkverErrors so -IgnoreCheckverErrors never
    # hides a silent no-op (which detect-outdated -SkipUpdated cannot detect).
    $missingApps = @($expected | Where-Object { -not $reported.Contains($_) })
    $missingErrors = @($missingApps | ForEach-Object { "No checkver output for '$_'." })
    $allErrors = @(@($checkverErrors) + @($missingErrors) | Select-Object -Unique)

    $urlFailures = [System.Collections.Generic.List[object]]::new()
    $autoupdateFailures = [System.Collections.Generic.List[object]]::new()
    $hashFailures = [System.Collections.Generic.List[object]]::new()
    $urlChecked = 0
    $autoupdateChecked = 0
    $autoupdateSkipped = 0
    $hashChecked = 0
    $hashSkipped = 0

    $httpClient = New-HealthHttpClient -TimeoutSeconds 10
    try {
        # 1. Concurrent URL-level validation: current download URLs & autoupdate templates.
        if (-not $SkipUrlChecks) {
            $outdatedByApp = @{}
            foreach ($item in $outdated) {
                $outdatedByApp[$item.App] = $item.DetectedVersion
            }

            $testedUrls = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $currentJobs = [System.Collections.Generic.List[object]]::new()
            $autoupdateJobs = [System.Collections.Generic.List[object]]::new()
            $urlsToProbe = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $manifests) {
                $m = $parsedManifests[$file.BaseName]
                if ($null -eq $m) { continue }

                foreach ($u in (Get-ManifestUrls -Manifest $m)) {
                    $clean = ($u -split '#/')[0]
                    if (-not $testedUrls.Add($clean)) { continue }
                    $currentJobs.Add([pscustomobject]@{ App = $file.BaseName; Url = $u })
                    $urlsToProbe.Add($u)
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
                        $autoupdateJobs.Add([pscustomobject]@{
                                App     = $file.BaseName
                                Version = $versionForTemplate
                                Url     = $expanded
                            })
                        $urlsToProbe.Add($expanded)
                    }
                }
            }

            $urlChecked = $currentJobs.Count
            $autoupdateChecked = $autoupdateJobs.Count
            Write-Host "Probing $($urlsToProbe.Count) unique URL(s) (concurrency: $MaxConcurrency)..." -ForegroundColor Cyan
            $probeResults = Test-UrlsConcurrent -Urls $urlsToProbe.ToArray() -MaxConcurrency $MaxConcurrency -Client $httpClient

            foreach ($job in $currentJobs) {
                $r = $probeResults[$job.Url]
                if ($null -ne $r -and -not $r.Ok) {
                    $urlFailures.Add([pscustomobject]@{
                            App    = $job.App
                            Url    = $r.Url
                            Status = $r.Status
                            Detail = $r.Detail
                        })
                }
            }
            foreach ($job in $autoupdateJobs) {
                $r = $probeResults[$job.Url]
                if ($null -ne $r -and -not $r.Ok) {
                    $autoupdateFailures.Add([pscustomobject]@{
                            App     = $job.App
                            Version = $job.Version
                            Url     = $r.Url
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
                    $hashUrl = Resolve-ScoopSubstitution -InputText ([string]$target.HashConfig.url) -Substitutions $subs
                    if ($hashUrl -match '\$') {
                        # Contains unresolved checkver capture variable (e.g. $matchFoo)
                        $hashSkipped++
                        continue
                    }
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
                $fetchedSources = Get-TextUrlBatch -Urls $hashSourceUrls.ToArray() -Client $httpClient -MaxConcurrency $MaxConcurrency -GitHubToken $ghToken

                foreach ($job in $hashJobs) {
                    $resp = $fetchedSources[$job.HashUrl]
                    if ($null -eq $resp -or -not $resp.Ok) {
                        $hashFailures.Add([pscustomobject]@{
                                App     = $job.App
                                Arch    = $job.Arch
                                HashUrl = $job.HashUrl
                                Reason  = "Failed to fetch hash source ($($resp.Detail))"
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
    } finally {
        $httpClient.Dispose()
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('## Checkver health report')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("- Manifests with checkver: $($expected.Count)")
    [void]$sb.AppendLine("- Apps with output: $($reported.Count)")
    [void]$sb.AppendLine("- Silent no-ops: $($missingErrors.Count)")
    [void]$sb.AppendLine("- Checkver errors: $($checkverErrors.Count)")
    [void]$sb.AppendLine("- Drift: $($outdated.Count)")
    [void]$sb.AppendLine("- Current URLs checked: $urlChecked (failures: $($urlFailures.Count))")
    [void]$sb.AppendLine("- Autoupdate templates checked: $autoupdateChecked (failures: $($autoupdateFailures.Count), skipped: $autoupdateSkipped)")
    [void]$sb.AppendLine("- Autoupdate hash rules checked: $hashChecked (failures: $($hashFailures.Count), skipped: $hashSkipped)")
    [void]$sb.AppendLine('')

    $hasAnyFinding = (
        $allErrors.Count -gt 0 -or
        $outdated.Count -gt 0 -or
        $urlFailures.Count -gt 0 -or
        $autoupdateFailures.Count -gt 0 -or
        $hashFailures.Count -gt 0
    )

    if (-not $hasAnyFinding) {
        [void]$sb.AppendLine('All manifests check successfully; no drift, checkver errors, URL failures, or hash extraction failures.')
    } else {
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
                [void]$sb.AppendLine("- $($f.App) [$($f.Arch)]: $($f.Reason) — $($f.HashUrl)")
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
    foreach ($app in ($missingApps | Sort-Object)) {
        $fpParts.Add("noop:$app")
    }
    if (-not $IgnoreCheckverErrors) {
        foreach ($err in ($checkverErrors | Sort-Object)) {
            $errKey = if ($err -match '^([\w*][\w.-]*):') { $Matches[1] } else { ($err -replace '\s+', ' ').Trim() }
            $fpParts.Add("checkver:$errKey")
        }
    }
    if (-not $IgnoreDrift) {
        foreach ($item in ($outdated | Sort-Object App)) {
            $fpParts.Add("drift:$($item.App)@$($item.DetectedVersion)")
        }
    }
    foreach ($f in ($urlFailures | Sort-Object App, Url)) {
        $fpParts.Add("url:$($f.App):$($f.Status)")
    }
    foreach ($f in ($autoupdateFailures | Sort-Object App, Url)) {
        $fpParts.Add("autoupdate:$($f.App)@$($f.Version):$($f.Status)")
    }
    foreach ($f in ($hashFailures | Sort-Object App, Arch)) {
        $fpParts.Add("hash:$($f.App):$($f.Arch)")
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
            manifest_count          = $expected.Count
            output_count            = $reported.Count
            fingerprint             = $fingerprint
        })

    if ($env:GITHUB_STEP_SUMMARY) {
        Write-Utf8NoBom -Path $env:GITHUB_STEP_SUMMARY -Content $summary -Append
    }

    $shouldFail = (
        $missingErrors.Count -gt 0 -or
        $urlFailures.Count -gt 0 -or
        $autoupdateFailures.Count -gt 0 -or
        $hashFailures.Count -gt 0 -or
        ($checkverErrors.Count -gt 0 -and -not $IgnoreCheckverErrors) -or
        ($outdated.Count -gt 0 -and -not $IgnoreDrift)
    )
    if ($shouldFail) {
        exit 1
    }

    exit 0
}
