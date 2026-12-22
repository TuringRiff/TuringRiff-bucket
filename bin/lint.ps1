#Requires -Version 5.1

param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string] $Dir = (Join-Path $PSScriptRoot '..\bucket')
)

# Resolves a caller-supplied path against PowerShell's $PWD instead of .NET's
# [Environment]::CurrentDirectory.
function Resolve-LintFilePath {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

# Scans raw JSON text for duplicate property keys within the same JSON object
# (ConvertFrom-Json silently overwrites duplicate keys on both PS 5.1 and PS 7).
function Find-JsonDuplicateKeys {
    param(
        [Parameter(Mandatory = $true)]
        [string] $JsonText
    )

    $duplicates = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $len = $JsonText.Length
    $i = 0
    $line = 1
    $expectingKey = $false

    while ($i -lt $len) {
        $ch = $JsonText[$i]

        if ($ch -eq "`r") {
            $line++
            if (($i + 1 -lt $len) -and ($JsonText[$i + 1] -eq "`n")) { $i++ }
            $i++
            continue
        }
        if ($ch -eq "`n") {
            $line++
            $i++
            continue
        }
        if ([char]::IsWhiteSpace($ch)) {
            $i++
            continue
        }

        switch ($ch) {
            '{' {
                $frame = [pscustomobject]@{
                    IsObject = $true
                    Keys     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                }
                $stack.Push($frame)
                $expectingKey = $true
                $i++
            }
            '}' {
                if ($stack.Count -gt 0) { [void]$stack.Pop() }
                $expectingKey = $false
                $i++
            }
            '[' {
                $stack.Push([pscustomobject]@{ IsObject = $false; Keys = $null })
                $expectingKey = $false
                $i++
            }
            ']' {
                if ($stack.Count -gt 0) { [void]$stack.Pop() }
                $expectingKey = $false
                $i++
            }
            ',' {
                if ($stack.Count -gt 0 -and $stack.Peek().IsObject) {
                    $expectingKey = $true
                } else {
                    $expectingKey = $false
                }
                $i++
            }
            ':' {
                $expectingKey = $false
                $i++
            }
            '"' {
                $startLine = $line
                $sb = [System.Text.StringBuilder]::new()
                $i++
                while ($i -lt $len) {
                    $c = $JsonText[$i]
                    if ($c -eq '\') {
                        if ($i + 1 -lt $len) {
                            $next = $JsonText[$i + 1]
                            switch ($next) {
                                '"' { [void]$sb.Append('"'); $i += 2 }
                                '\' { [void]$sb.Append('\'); $i += 2 }
                                '/' { [void]$sb.Append('/'); $i += 2 }
                                'b' { [void]$sb.Append([char]8); $i += 2 }
                                'f' { [void]$sb.Append([char]12); $i += 2 }
                                'n' { [void]$sb.Append("`n"); $i += 2 }
                                'r' { [void]$sb.Append("`r"); $i += 2 }
                                't' { [void]$sb.Append("`t"); $i += 2 }
                                'u' {
                                    if ($i + 5 -lt $len) {
                                        $hex = $JsonText.Substring($i + 2, 4)
                                        $code = 0
                                        if ([int]::TryParse($hex, [System.Globalization.NumberStyles]::HexNumber, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$code)) {
                                            [void]$sb.Append([char]$code)
                                        }
                                        $i += 6
                                    } else {
                                        $i += 2
                                    }
                                }
                                default { [void]$sb.Append($next); $i += 2 }
                            }
                            continue
                        }
                    }
                    if ($c -eq '"') {
                        $i++
                        break
                    }
                    if ($c -eq "`r") {
                        $line++
                        if (($i + 1 -lt $len) -and ($JsonText[$i + 1] -eq "`n")) { $i++ }
                    } elseif ($c -eq "`n") {
                        $line++
                    }
                    [void]$sb.Append($c)
                    $i++
                }

                if ($expectingKey -and $stack.Count -gt 0 -and $stack.Peek().IsObject) {
                    $j = $i
                    while ($j -lt $len -and [char]::IsWhiteSpace($JsonText[$j])) { $j++ }
                    if ($j -lt $len -and $JsonText[$j] -eq ':') {
                        $keyName = $sb.ToString()
                        if (-not $stack.Peek().Keys.Add($keyName)) {
                            $duplicates.Add("Line ${startLine}: Duplicate JSON property key '$keyName'.")
                        }
                    }
                    $expectingKey = $false
                }
            }
            default {
                $i++
            }
        }
    }

    return $duplicates.ToArray()
}

# Returns the text that carries a required field's meaning, or $null when the
# field has a type the manifest schema does not allow there.
#
# Only 'license' may be an SPDX string or an object whose 'identifier' is required;
# version, description, and homepage must strictly be plain strings.
function Resolve-FieldText {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [object] $Value,

        [switch] $AllowLicenseObject
    )

    if ($Value -is [string]) { return $Value }
    if ($AllowLicenseObject -and
        $Value -is [System.Management.Automation.PSCustomObject] -and
        ($Value.PSObject.Properties.Name -contains 'identifier')) {
        $identifier = $Value.identifier
        if ($identifier -is [string]) { return $identifier }
    }

    return $null
}

# Collects every embedded PowerShell script block inside a Scoop manifest
# (both top-level and architecture.{64bit,32bit,arm64}) so syntax and static
# anti-pattern checks run against the real AST across all scopes.
function Get-ManifestScripts {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $scripts = [System.Collections.Generic.List[pscustomobject]]::new()

    $collectFromScope = {
        param([object]$ScopeObj, [string]$Prefix, [string[]]$SubSections)
        if ($null -eq $ScopeObj -or $ScopeObj -isnot [System.Management.Automation.PSCustomObject]) {
            return
        }

        foreach ($hook in @('pre_install', 'post_install', 'pre_uninstall', 'post_uninstall')) {
            if ($ScopeObj.PSObject.Properties.Name -contains $hook -and $null -ne $ScopeObj.$hook) {
                $label = if ($Prefix) { "$Prefix.$hook" } else { $hook }
                $scripts.Add([pscustomobject]@{
                        Section = $label
                        Code    = (@($ScopeObj.$hook) -join "`n")
                    })
            }
        }

        foreach ($section in $SubSections) {
            if ($ScopeObj.PSObject.Properties.Name -contains $section) {
                $obj = $ScopeObj.$section
                if ($obj -is [System.Management.Automation.PSCustomObject] -and
                    ($obj.PSObject.Properties.Name -contains 'script') -and
                    $null -ne $obj.script) {
                    $label = if ($Prefix) { "$Prefix.$section.script" } else { "$section.script" }
                    $scripts.Add([pscustomobject]@{
                            Section = $label
                            Code    = (@($obj.script) -join "`n")
                        })
                }
            }
        }
    }

    & $collectFromScope $Manifest '' @('installer', 'uninstaller', 'checkver')

    if ($Manifest.PSObject.Properties.Name -contains 'architecture' -and
        $Manifest.architecture -is [System.Management.Automation.PSCustomObject]) {
        foreach ($archProp in $Manifest.architecture.PSObject.Properties) {
            $archName = $archProp.Name
            & $collectFromScope $archProp.Value "architecture.$archName" @('installer', 'uninstaller')
        }
    }

    return $scripts.ToArray()
}

function Test-CommandTargetMatchesJson {
    param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.Language.CommandAst] $CommandAst,

        [Parameter(Mandatory = $true)]
        [hashtable] $JsonVariables
    )

    $elements = $CommandAst.CommandElements
    $pathExprs = [System.Collections.Generic.List[System.Management.Automation.Language.CommandElementAst]]::new()
    $namedValueParams = @('Value', 'Encoding', 'Force', 'NoNewline', 'PassThru', 'Filter', 'Include', 'Exclude', 'Credential', 'WhatIf', 'Confirm', 'Width', 'Append', 'NoClobber')
    $skipNext = $false
    $sawExplicitPathParam = $false

    for ($idx = 1; $idx -lt $elements.Count; $idx++) {
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        $el = $elements[$idx]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
            $pName = $el.ParameterName
            if ($pName -match '^(?:Path|LiteralPath|FilePath|LP|PSPath)$') {
                $sawExplicitPathParam = $true
                if ($null -ne $el.Argument) {
                    $pathExprs.Add($el.Argument)
                } elseif ($idx + 1 -lt $elements.Count -and $elements[$idx + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                    $pathExprs.Add($elements[$idx + 1])
                    $skipNext = $true
                }
                continue
            }
            if ($namedValueParams -contains $pName) {
                if ($null -eq $el.Argument -and $pName -in @('Value', 'Encoding', 'Filter', 'Include', 'Exclude', 'Credential', 'Width') -and
                    ($idx + 1 -lt $elements.Count) -and ($elements[$idx + 1] -isnot [System.Management.Automation.Language.CommandParameterAst])) {
                    $skipNext = $true
                }
                continue
            }
            continue
        }

        # Positional parameter 0 on Set-Content / Add-Content / Out-File is Path/FilePath
        if (-not $sawExplicitPathParam -and $pathExprs.Count -eq 0) {
            $pathExprs.Add($el)
        }
    }

    foreach ($expr in $pathExprs) {
        $text = $expr.Extent.Text
        if ($text -match '\.json(?:[''"`\s)\]]|$)') {
            return $true
        }
        $vars = $expr.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
        foreach ($v in $vars) {
            if ($JsonVariables.ContainsKey($v.VariablePath.UserPath)) {
                return $true
            }
        }
    }

    return $false
}

# Validates a single manifest file and returns all error strings (empty array if clean).
function Test-ScoopManifest {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    $resolvedPath = Resolve-LintFilePath -Path $Path
    $errors = [System.Collections.Generic.List[string]]::new()
    $bytes = [System.IO.File]::ReadAllBytes($resolvedPath)

    # 1. File encoding & line ending check (UTF-8 no BOM, CRLF, trailing newline per .editorconfig/.gitattributes)
    $hasUtf8Bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    if ($hasUtf8Bom) {
        $errors.Add('File has a UTF-8 BOM. Save as UTF-8 without BOM.')
    }

    # Decode after any UTF-8 BOM so Windows PowerShell 5.1 ConvertFrom-Json can still
    # parse the manifest and report all remaining issues in a single pass.
    $jsonText = if ($hasUtf8Bom) {
        [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    } else {
        [System.Text.Encoding]::UTF8.GetString($bytes)
    }
    if (-not $jsonText.EndsWith("`r`n")) {
        $errors.Add('File must end with a CRLF newline.')
    }
    $withoutCrlf = $jsonText -replace "`r`n", ''
    if ($withoutCrlf.Contains("`n") -or $withoutCrlf.Contains("`r")) {
        $errors.Add('File contains non-CRLF line endings (LF or CR). Use CRLF.')
    }

    # 2. JSON parsing & duplicate property key check
    $json = $null
    try {
        $json = ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
    } catch {
        $errors.Add("Invalid JSON syntax: $_")
    }

    if ($null -eq $json) {
        return $errors.ToArray()
    }

    foreach ($dupErr in (Find-JsonDuplicateKeys -JsonText $jsonText)) {
        $errors.Add($dupErr)
    }

    # 3. Indentation check (4 spaces, no tabs including mixed leading spaces+tabs, no trailing whitespace)
    $lines = $jsonText -split "`r?`n"
    $lineCount = if ($jsonText.EndsWith("`n")) { $lines.Count - 1 } else { $lines.Count }
    for ($i = 0; $i -lt $lineCount; $i++) {
        $line = $lines[$i]
        $lineNum = $i + 1
        if ($line -match '^[ \t]*\t') {
            $errors.Add("Line ${lineNum}: Contains tab characters in indentation. Use 4 spaces instead.")
            break
        }
        if ($line -match '^( +)') {
            $spaces = $Matches[1].Length
            if ($spaces % 4 -ne 0) {
                $errors.Add("Line ${lineNum}: Indentation is $spaces spaces, which is not a multiple of 4.")
                break
            }
        }
    }
    for ($i = 0; $i -lt $lineCount; $i++) {
        if ($lines[$i] -match '[ \t]+$') {
            $errors.Add("Line $($i + 1): Contains trailing whitespace.")
            break
        }
    }

    # 4. Required fields, paired with what the schema accepts there
    $requiredFields = [ordered]@{
        version     = 'a string'
        description = 'a string'
        homepage    = 'a string'
        license     = "a string, or an object with an 'identifier'"
    }
    foreach ($field in $requiredFields.Keys) {
        $raw = $json.$field
        if ($null -eq $raw) {
            $errors.Add("Missing required field: '$field'")
            continue
        }

        $text = Resolve-FieldText -Value $raw -AllowLicenseObject:($field -eq 'license')
        if ($null -eq $text) {
            $errors.Add("Required field '$field' must be $($requiredFields[$field]); got '$($raw.GetType().Name)'")
        } elseif ([string]::IsNullOrWhiteSpace($text)) {
            $errors.Add("Empty required field: '$field'")
        }
    }

    if ($json.license -is [System.Management.Automation.PSCustomObject] -and
        ($json.license.PSObject.Properties.Name -contains 'url') -and
        $null -ne $json.license.url -and
        ([string]$json.license.url -notmatch '^https?://')) {
        $errors.Add('License URL must start with http:// or https://')
    }

    # 5. Architecture / URL field (reject empty architecture: {} or unknown architecture keys)
    $hasTopUrl = ($json.PSObject.Properties.Name -contains 'url' -and $null -ne $json.url)
    $hasArch = ($json.PSObject.Properties.Name -contains 'architecture' -and $null -ne $json.architecture)
    if (-not $hasTopUrl -and -not $hasArch) {
        $errors.Add("Must specify 'architecture' or a top-level 'url'")
    }
    if ($hasArch) {
        if ($json.architecture -isnot [System.Management.Automation.PSCustomObject]) {
            $errors.Add("Field 'architecture' must be a JSON object.")
        } else {
            $archKeys = @($json.architecture.PSObject.Properties | ForEach-Object { $_.Name })
            if ($archKeys.Count -eq 0) {
                $errors.Add("Field 'architecture' must define at least one of '64bit', '32bit', or 'arm64'.")
            } else {
                foreach ($ak in $archKeys) {
                    if ($ak -notin @('64bit', '32bit', 'arm64')) {
                        $errors.Add("Unsupported architecture key '$ak' (allowed: '64bit', '32bit', 'arm64').")
                    } elseif (-not $hasTopUrl) {
                        $archEntry = $json.architecture.$ak
                        if ($null -eq $archEntry -or -not ($archEntry.PSObject.Properties.Name -contains 'url') -or $null -eq $archEntry.url) {
                            $errors.Add("Architecture '$ak' is missing a 'url' field.")
                        }
                    }
                }
            }
        }
    }

    # 6. Homepage URL format
    if ($json.homepage -is [string] -and -not [string]::IsNullOrWhiteSpace($json.homepage) -and $json.homepage -notmatch '^https?://') {
        $errors.Add('Homepage URL must start with http:// or https://')
    }

    # 7. Scoop standard property order for lifecycle keys (e.g. persist before uninstall hooks)
    $standardOrder = @(
        '##', 'version', 'description', 'homepage', 'license', 'notes', 'depends', 'suggest',
        'cookie', 'architecture', 'url', 'hash', 'innosetup', 'extract_dir', 'extract_to',
        'pre_install', 'installer', 'post_install', 'env_add_path', 'env_set', 'bin',
        'shortcuts', 'psmodule', 'persist', 'pre_uninstall', 'uninstaller', 'post_uninstall',
        'checkver', 'autoupdate'
    )
    $lastOrderIdx = -1
    $lastOrderKey = $null
    foreach ($prop in $json.PSObject.Properties) {
        $idx = [Array]::IndexOf($standardOrder, $prop.Name)
        if ($idx -ge 0) {
            if ($idx -lt $lastOrderIdx) {
                $errors.Add("Property '$($prop.Name)' is out of Scoop standard order (appears after '$lastOrderKey').")
            } else {
                $lastOrderIdx = $idx
                $lastOrderKey = $prop.Name
            }
        }
    }

    # 8. Shortcut target path convention across top-level AND architecture.{64bit,32bit,arm64}
    #    (use Windows backslashes in target exe path; shortcut display name in index 1 may
    #    intentionally use '..\Name' to target Start Menu\Programs root).
    $shortcutScopes = [System.Collections.Generic.List[pscustomobject]]::new()
    if ($json.PSObject.Properties.Name -contains 'shortcuts' -and $null -ne $json.shortcuts) {
        $shortcutScopes.Add([pscustomobject]@{ Scope = 'shortcuts'; Items = $json.shortcuts })
    }
    if ($hasArch -and $json.architecture -is [System.Management.Automation.PSCustomObject]) {
        foreach ($archProp in $json.architecture.PSObject.Properties) {
            $archVal = $archProp.Value
            if ($archVal -is [System.Management.Automation.PSCustomObject] -and
                ($archVal.PSObject.Properties.Name -contains 'shortcuts') -and
                $null -ne $archVal.shortcuts) {
                $shortcutScopes.Add([pscustomobject]@{ Scope = "architecture.$($archProp.Name).shortcuts"; Items = $archVal.shortcuts })
            }
        }
    }
    foreach ($scScope in $shortcutScopes) {
        foreach ($sc in @($scScope.Items)) {
            $arr = @($sc)
            if ($arr.Count -gt 0 -and ($arr[0] -is [string]) -and $arr[0].Contains('/')) {
                $errors.Add("Shortcut target '$($arr[0])' in '$($scScope.Scope)' uses forward slashes '/'. Use Windows backslashes '\\'.")
            }
        }
    }

    # 9. Embedded PowerShell script AST & anti-pattern checks (top-level + architecture.*)
    $writeJsonCmdNames = @('Set-Content', 'Out-File', 'Add-Content', 'sc', 'ac')
    foreach ($entry in (Get-ManifestScripts -Manifest $json)) {
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($entry.Code, [ref]$null, [ref]$parseErrors)

        foreach ($pe in $parseErrors) {
            $errors.Add("Embedded PowerShell syntax error in '$($entry.Section)': $($pe.Message)")
        }

        if ($parseErrors.Count -eq 0 -and $null -ne $ast) {
            $commands = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)

            # 9a. Unguarded Get-GitHubToken in checkver.script crashes bucket-wide checkver runs
            #     when Scoop's helper function is unavailable. Guard must appear BEFORE the call.
            $firstCallOffset = [int]::MaxValue
            $firstGuardOffset = [int]::MaxValue
            foreach ($cmd in $commands) {
                $cmdName = $cmd.GetCommandName()
                if ($cmdName -ieq 'Get-GitHubToken') {
                    if ($cmd.Extent.StartOffset -lt $firstCallOffset) {
                        $firstCallOffset = $cmd.Extent.StartOffset
                    }
                }
                if (($cmdName -iin @('Get-Command', 'gcm') -and $cmd.Extent.Text -match '\bGet-GitHubToken\b') -or
                    ($cmdName -ieq 'Test-Path' -and $cmd.Extent.Text -match 'Function:[\\/]*Get-GitHubToken\b')) {
                    if ($cmd.Extent.StartOffset -lt $firstGuardOffset) {
                        $firstGuardOffset = $cmd.Extent.StartOffset
                    }
                }
            }
            if ($firstCallOffset -lt [int]::MaxValue -and $firstGuardOffset -gt $firstCallOffset) {
                $errors.Add("Script '$($entry.Section)' calls Get-GitHubToken without guarding it beforehand via Get-Command.")
            }

            # Track variables assigned a .json file path (e.g. $cfg = Join-Path $dir 'settings.json'
            # or $cfg = "$dir\config.json") so indirect writes like `Set-Content $cfg` or `> $cfg`
            # cannot bypass the BOM-safety check.
            $jsonVars = @{}
            $assignments = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
            foreach ($assign in $assignments) {
                if ($assign.Left -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    $varName = $assign.Left.VariablePath.UserPath
                    if ($assign.Right.Extent.Text -match '\.json(?:[''"`\s)\]]|$)') {
                        $jsonVars[$varName] = $true
                    }
                }
            }

            # 9b. Avoid Set-Content / Out-File / Add-Content (including aliases sc / ac) or '>'
            #     file redirection writing .json files: Windows PowerShell 5.1 writes ANSI or
            #     UTF-8/UTF-16LE with BOM, which breaks many JSON parsers.
            foreach ($cmd in $commands) {
                $cmdName = $cmd.GetCommandName()
                if ($null -eq $cmdName) { continue }

                if ($cmdName -iin $writeJsonCmdNames) {
                    $writesJsonTarget = Test-CommandTargetMatchesJson -CommandAst $cmd -JsonVariables $jsonVars
                    $pipedFromConvertToJson = $false
                    if ($cmd.Parent -is [System.Management.Automation.Language.PipelineAst]) {
                        $pipeEls = $cmd.Parent.PipelineElements
                        for ($pIdx = 0; $pIdx -lt $pipeEls.Count; $pIdx++) {
                            if ($pipeEls[$pIdx] -eq $cmd -and $pIdx -gt 0) {
                                for ($prevIdx = 0; $prevIdx -lt $pIdx; $prevIdx++) {
                                    if ($pipeEls[$prevIdx] -is [System.Management.Automation.Language.CommandAst] -and
                                        $pipeEls[$prevIdx].GetCommandName() -ieq 'ConvertTo-Json') {
                                        $pipedFromConvertToJson = $true
                                        break
                                    }
                                }
                            }
                        }
                    }

                    if ($writesJsonTarget -or $pipedFromConvertToJson) {
                        $errors.Add("Script '$($entry.Section)' uses '$cmdName' to write JSON data. Use [System.IO.File]::WriteAllText(..., [System.Text.UTF8Encoding]::new(`$false)) for UTF-8 without BOM.")
                    }
                }
            }

            $fileRedirections = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FileRedirectionAst] }, $true)
            foreach ($redir in $fileRedirections) {
                $locText = $redir.Location.Extent.Text
                $targetsJson = ($locText -match '\.json(?:[''"`\s)\]]|$)')
                if (-not $targetsJson) {
                    $redirVars = $redir.Location.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
                    foreach ($rv in $redirVars) {
                        if ($jsonVars.ContainsKey($rv.VariablePath.UserPath)) {
                            $targetsJson = $true
                            break
                        }
                    }
                }
                if (-not $targetsJson -and $redir.Parent -is [System.Management.Automation.Language.CommandBaseAst] -and
                    $redir.Parent.Extent.Text -match '\bConvertTo-Json\b') {
                    $targetsJson = $true
                }
                if ($targetsJson) {
                    $errors.Add("Script '$($entry.Section)' uses file redirection ('>' / '>>') to write a .json file (writes UTF-16LE with BOM in Windows PowerShell 5.1). Use [System.IO.File]::WriteAllText(..., [System.Text.UTF8Encoding]::new(`$false)).")
                }
            }
        }
    }

    return $errors.ToArray()
}

if ($MyInvocation.InvocationName -ne '.') {
    $bucketDir = (Resolve-Path -LiteralPath $Dir).ProviderPath
    $manifests = @(Get-ChildItem -LiteralPath $bucketDir -Filter *.json -File | Sort-Object Name)

    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host 'Running Local Scoop Manifest Linter...' -ForegroundColor Cyan
    Write-Host '==========================================' -ForegroundColor Cyan

    if ($manifests.Count -eq 0) {
        Write-Host "No manifest (*.json) files found in '$bucketDir'." -ForegroundColor Red
        exit 1
    }

    $hasErrors = $false

    foreach ($file in $manifests) {
        Write-Host "Checking: $($file.Name)..." -NoNewline
        $fileErrors = @(Test-ScoopManifest -Path $file.FullName)

        if ($fileErrors.Count -gt 0) {
            $hasErrors = $true
            Write-Host ' [FAILED]' -ForegroundColor Red
            foreach ($err in $fileErrors) {
                Write-Host "  - $err" -ForegroundColor Red
            }
        } else {
            Write-Host ' [PASSED]' -ForegroundColor Green
        }
    }

    Write-Host '==========================================' -ForegroundColor Cyan
    if ($hasErrors) {
        Write-Host 'Linter finished with errors. Please fix them before committing.' -ForegroundColor Red
        exit 1
    } else {
        Write-Host 'All manifests look great! Validation passed.' -ForegroundColor Green
        exit 0
    }
}
