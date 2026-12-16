#Requires -Version 5.1

param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string] $Dir = (Join-Path $PSScriptRoot '..\bucket')
)

# Returns the text that carries a required field's meaning, or $null when the
# field has a type the manifest schema does not allow there.
#
# 'license' may be an SPDX string or an object whose 'identifier' is required.
# The object form must be unwrapped before any emptiness test: ConvertFrom-Json
# yields a PSCustomObject, and casting one to string produces "@{identifier=}",
# which is never empty. Testing that directly passes every object unconditionally.
function Resolve-FieldText {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [object] $Value
    )

    if ($Value -is [string]) { return $Value }
    if ($Value -is [System.Management.Automation.PSCustomObject] -and
        ($Value.PSObject.Properties.Name -contains 'identifier')) {
        $identifier = $Value.identifier
        if ($identifier -is [string]) { return $identifier }
    }

    return $null
}

# Collects every embedded PowerShell script block inside a Scoop manifest so
# syntax and static anti-pattern checks run against the real AST, not raw JSON.
function Get-ManifestScripts {
    param(
        [Parameter(Mandatory = $true)]
        [object] $Manifest
    )

    $scripts = [System.Collections.Generic.List[pscustomobject]]::new()

    foreach ($hook in @('pre_install', 'post_install', 'pre_uninstall', 'post_uninstall')) {
        if ($Manifest.PSObject.Properties.Name -contains $hook -and $null -ne $Manifest.$hook) {
            $scripts.Add([pscustomobject]@{
                    Section = $hook
                    Code    = (@($Manifest.$hook) -join "`n")
                })
        }
    }

    foreach ($section in @('installer', 'uninstaller', 'checkver')) {
        if ($Manifest.PSObject.Properties.Name -contains $section) {
            $obj = $Manifest.$section
            if ($obj -is [System.Management.Automation.PSCustomObject] -and
                ($obj.PSObject.Properties.Name -contains 'script') -and
                $null -ne $obj.script) {
                $scripts.Add([pscustomobject]@{
                        Section = "$section.script"
                        Code    = (@($obj.script) -join "`n")
                    })
            }
        }
    }

    return $scripts.ToArray()
}

# Validates a single manifest file and returns all error strings (empty array if clean).
function Test-ScoopManifest {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $bytes = [System.IO.File]::ReadAllBytes($Path)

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

    # 2. JSON parsing check
    $json = $null
    try {
        $json = ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
    } catch {
        $errors.Add("Invalid JSON syntax: $_")
    }

    if ($null -eq $json) {
        return $errors.ToArray()
    }

    # 3. Indentation check (4 spaces, no tabs, no trailing whitespace)
    $lines = $jsonText -split "`r?`n"
    $lineCount = if ($jsonText.EndsWith("`n")) { $lines.Count - 1 } else { $lines.Count }
    for ($i = 0; $i -lt $lineCount; $i++) {
        $line = $lines[$i]
        $lineNum = $i + 1
        if ($line -match '^\t+') {
            $errors.Add("Line ${lineNum}: Contains tab characters. Use 4 spaces for indentation instead.")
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

        $text = Resolve-FieldText -Value $raw
        if ($null -eq $text) {
            $errors.Add("Required field '$field' must be $($requiredFields[$field]); got '$($raw.GetType().Name)'")
        } elseif ([string]::IsNullOrWhiteSpace($text)) {
            $errors.Add("Empty required field: '$field'")
        }
    }

    # 5. Architecture / URL field
    if ($null -eq $json.architecture -and $null -eq $json.url) {
        $errors.Add("Must specify 'architecture' or a top-level 'url'")
    }

    # 6. Homepage URL format
    if ($null -ne $json.homepage -and $json.homepage -notmatch '^https?://') {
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

    # 8. Shortcut target path convention (use Windows backslashes in target exe path;
    #    note: shortcut display name in index 1 may intentionally use '..\Name' to target Start Menu\Programs root).
    if ($json.PSObject.Properties.Name -contains 'shortcuts' -and $null -ne $json.shortcuts) {
        foreach ($sc in @($json.shortcuts)) {
            $arr = @($sc)
            if ($arr.Count -gt 0 -and ($arr[0] -is [string]) -and $arr[0].Contains('/')) {
                $errors.Add("Shortcut target '$($arr[0])' uses forward slashes '/'. Use Windows backslashes '\\'.")
            }
        }
    }

    # 9. Embedded PowerShell script AST & anti-pattern checks
    foreach ($entry in (Get-ManifestScripts -Manifest $json)) {
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($entry.Code, [ref]$null, [ref]$parseErrors)

        foreach ($pe in $parseErrors) {
            $errors.Add("Embedded PowerShell syntax error in '$($entry.Section)': $($pe.Message)")
        }

        if ($parseErrors.Count -eq 0 -and $null -ne $ast) {
            $commands = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)

            # 9a. Unguarded Get-GitHubToken in checkver.script crashes bucket-wide checkver runs
            #     when Scoop's helper function is unavailable.
            $callsGitHubToken = $false
            $guardsGitHubToken = $false
            foreach ($cmd in $commands) {
                $cmdName = $cmd.GetCommandName()
                if ($cmdName -ieq 'Get-GitHubToken') {
                    $callsGitHubToken = $true
                }
                if ($cmdName -ieq 'Get-Command' -and $cmd.Extent.Text -match '\bGet-GitHubToken\b') {
                    $guardsGitHubToken = $true
                }
            }
            if ($callsGitHubToken -and -not $guardsGitHubToken) {
                $errors.Add("Script '$($entry.Section)' calls Get-GitHubToken without guarding via Get-Command.")
            }

            # 9b. Avoid Set-Content / Out-File / Add-Content writing .json files without explicit encoding:
            #     Windows PowerShell 5.1 defaults to local ANSI, and -Encoding UTF8 writes a UTF-8 BOM.
            foreach ($cmd in $commands) {
                $cmdName = $cmd.GetCommandName()
                if ($cmdName -iin @('Set-Content', 'Out-File', 'Add-Content')) {
                    $cmdText = $cmd.Extent.Text
                    if ($cmdText -match '\.json\b') {
                        $errors.Add("Script '$($entry.Section)' uses $cmdName to write a .json file. Use [System.IO.File]::WriteAllText(..., [System.Text.UTF8Encoding]::new(`$false)) for UTF-8 without BOM.")
                    }
                }
            }
        }
    }

    return $errors.ToArray()
}

if ($MyInvocation.InvocationName -ne '.') {
    $bucketDir = (Resolve-Path -LiteralPath $Dir).Path
    $manifests = Get-ChildItem -LiteralPath $bucketDir -Filter *.json | Sort-Object Name

    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host 'Running Local Scoop Manifest Linter...' -ForegroundColor Cyan
    Write-Host '==========================================' -ForegroundColor Cyan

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
