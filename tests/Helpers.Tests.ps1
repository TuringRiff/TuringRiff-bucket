#Requires -Version 5.1

BeforeAll {
    $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
    . (Join-Path $script:RepoRoot 'scripts\utils.ps1')
    . (Join-Path $script:RepoRoot 'bin\_forward-dir.ps1')
    . (Join-Path $script:RepoRoot 'bin\lint.ps1')
    . (Join-Path $script:RepoRoot 'bin\checkver-health.ps1')
}

Describe 'scripts/utils.ps1' {
    BeforeEach {
        $script:TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("scoop_utils_test_" + [guid]::NewGuid().ToString('N'))
        New-Item -Path $script:TestRoot -ItemType Directory -Force | Out-Null
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:TestRoot) {
            # Remove any junctions safely before recursive directory cleanup
            Get-ChildItem -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
                ForEach-Object { try { $_.Delete() } catch { Write-Verbose $_.Exception.Message } }
            Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'Resolve-NormalizedPath' {
        It 'strips trailing separators and device prefixes (including UNC) while preserving drive roots' {
            Resolve-NormalizedPath -Path 'C:\' | Should -Be 'C:\'
            Resolve-NormalizedPath -Path 'C:\Foo\Bar\' | Should -Be 'C:\Foo\Bar'
            Resolve-NormalizedPath -Path '\\?\C:\Foo\Bar\' | Should -Be 'C:\Foo\Bar'
            Resolve-NormalizedPath -Path '\\?\UNC\Server\Share\Folder\' | Should -Be '\\Server\Share\Folder'
            Resolve-NormalizedPath -Path 'C:\Foo\..\Bar\' | Should -Be 'C:\Bar'
        }
    }

    Context 'Copy-DirectoryMerge' {
        It 'migrates hidden files non-destructively and merges into existing subdirectories without overwriting persisted files' {
            $src = Join-Path $script:TestRoot 'src'
            $dst = Join-Path $script:TestRoot 'dst'
            New-Item -Path (Join-Path $src 'sub'), (Join-Path $src '.hiddenDir'), (Join-Path $dst 'sub') -ItemType Directory -Force | Out-Null

            [System.IO.File]::WriteAllText((Join-Path $src 'normal.txt'), 'from-src')
            [System.IO.File]::WriteAllText((Join-Path $src '.hidden.txt'), 'hidden-src')
            (Get-Item -LiteralPath (Join-Path $src '.hidden.txt')).Attributes = [System.IO.FileAttributes]::Hidden
            [System.IO.File]::WriteAllText((Join-Path $src '.hiddenDir\secret.txt'), 'secret')
            (Get-Item -LiteralPath (Join-Path $src '.hiddenDir')).Attributes = [System.IO.FileAttributes]::Hidden
            [System.IO.File]::WriteAllText((Join-Path $src 'sub\new.txt'), 'sub-new')
            [System.IO.File]::WriteAllText((Join-Path $src 'sub\conflict.txt'), 'src-version')
            [System.IO.File]::WriteAllText((Join-Path $dst 'sub\conflict.txt'), 'dst-version')
            [System.IO.File]::WriteAllText((Join-Path $dst 'sub\keep.txt'), 'dst-keep')

            $unmigrated = Copy-DirectoryMerge -SourcePath $src -DestinationPath $dst

            $unmigrated | Should -BeFalse
            # Source files stay intact until New-PersistDirectory commits the junction swap
            Test-Path -LiteralPath (Join-Path $src 'normal.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $src '.hiddenDir\secret.txt') | Should -BeTrue
            [System.IO.File]::ReadAllText((Join-Path $dst 'normal.txt')) | Should -Be 'from-src'
            [System.IO.File]::ReadAllText((Join-Path $dst '.hidden.txt')) | Should -Be 'hidden-src'
            [System.IO.File]::ReadAllText((Join-Path $dst '.hiddenDir\secret.txt')) | Should -Be 'secret'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\new.txt')) | Should -Be 'sub-new'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\conflict.txt')) | Should -Be 'dst-version'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\keep.txt')) | Should -Be 'dst-keep'
        }

        It 'reports unresolved conflict without leaving source half-moved when a later entry collides' {
            $src = Join-Path $script:TestRoot 'src_conflict'
            $dst = Join-Path $script:TestRoot 'dst_conflict'
            New-Item -Path (Join-Path $src '00_first_sub'), (Join-Path $src 'zz_clash'), $dst -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $src '00_first_sub\early.txt'), 'early-data')
            [System.IO.File]::WriteAllText((Join-Path $src 'zz_clash\inside.txt'), 'data')
            [System.IO.File]::WriteAllText((Join-Path $dst 'zz_clash'), 'existing-file')

            $unmigrated = Copy-DirectoryMerge -SourcePath $src -DestinationPath $dst -WarningAction SilentlyContinue

            $unmigrated | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $src '00_first_sub\early.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $src 'zz_clash\inside.txt') | Should -BeTrue
            [System.IO.File]::ReadAllText((Join-Path $dst 'zz_clash')) | Should -Be 'existing-file'
        }

        It 'detects nested junctions inside new subdirectories instead of moving them wholesale' {
            $src = Join-Path $script:TestRoot 'src_nested_junc'
            $dst = Join-Path $script:TestRoot 'dst_nested_junc'
            $extTarget = Join-Path $script:TestRoot 'external_target'
            New-Item -Path (Join-Path $src 'level1\level2'), $dst, $extTarget -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $extTarget 'protected.txt'), 'do-not-touch')
            New-Item -ItemType Junction -Path (Join-Path $src 'level1\level2\linked') -Target $extTarget | Out-Null

            $unmigrated = Copy-DirectoryMerge -SourcePath $src -DestinationPath $dst -WarningAction SilentlyContinue

            $unmigrated | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $extTarget 'protected.txt') | Should -BeTrue
        }
    }

    Context 'New-PersistDirectory and Remove-Junction' {
        It 'creates a junction, migrates hidden data, is idempotent, and cleans up safely' {
            $dataDir = Join-Path $script:TestRoot 'AppData\MyApp [v1]'
            $persistDir = Join-Path $script:TestRoot 'persist\AppData'
            New-Item -Path $dataDir -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dataDir 'config.json'), '{}')
            [System.IO.File]::WriteAllText((Join-Path $dataDir '.dotfile'), 'secret')
            (Get-Item -LiteralPath (Join-Path $dataDir '.dotfile')).Attributes = [System.IO.FileAttributes]::Hidden

            New-PersistDirectory $dataDir $persistDir -Migrate

            $linkItem = Get-Item -LiteralPath $dataDir -Force
            $linkItem.LinkType | Should -Be 'Junction'
            [System.IO.File]::ReadAllText((Join-Path $persistDir 'config.json')) | Should -Be '{}'
            [System.IO.File]::ReadAllText((Join-Path $persistDir '.dotfile')) | Should -Be 'secret'

            # Calling again with trailing slash / different case must remain idempotent
            New-PersistDirectory "$dataDir\" "$($persistDir.ToUpperInvariant())\" -Migrate
            (Get-Item -LiteralPath $dataDir -Force).LinkType | Should -Be 'Junction'

            # Remove-Junction removes only the link, preserving persisted data
            Remove-Junction $dataDir
            Get-Item -LiteralPath $dataDir -Force -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            [System.IO.File]::ReadAllText((Join-Path $persistDir 'config.json')) | Should -Be '{}'
        }

        It 'recovers from a broken junction pointing to a deleted target' {
            $oldTarget = Join-Path $script:TestRoot 'old_persist'
            $newTarget = Join-Path $script:TestRoot 'new_persist'
            $dataDir = Join-Path $script:TestRoot 'AppData\BrokenApp'
            New-Item -Path $oldTarget, (Split-Path $dataDir -Parent) -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $dataDir -Target $oldTarget | Out-Null
            Remove-Item -LiteralPath $oldTarget -Force

            New-PersistDirectory $dataDir $newTarget -Migrate

            $item = Get-Item -LiteralPath $dataDir -Force
            $item.LinkType | Should -Be 'Junction'
            (Resolve-NormalizedPath -Path (@($item.Target)[0])) | Should -Be (Resolve-NormalizedPath -Path $newTarget)
        }

        It 'refuses to delete source directory when migration hits a file/directory type conflict' {
            $dataDir = Join-Path $script:TestRoot 'AppData\ClashApp'
            $persistDir = Join-Path $script:TestRoot 'persist\ClashApp'
            New-Item -Path (Join-Path $dataDir 'item'), $persistDir -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dataDir 'item\keep.txt'), 'important')
            [System.IO.File]::WriteAllText((Join-Path $persistDir 'item'), 'blocking-file')

            { New-PersistDirectory $dataDir $persistDir -Migrate -WarningAction SilentlyContinue } | Should -Throw '*unresolved conflicts*'
            Test-Path -LiteralPath (Join-Path $dataDir 'item\keep.txt') | Should -BeTrue
        }

        It 'unlinks nested junctions safely without deleting their external target contents when -Migrate is omitted' {
            $externalDir = Join-Path $script:TestRoot 'ExternalImportant'
            $dataDir = Join-Path $script:TestRoot 'AppData\NonMigrateApp'
            $persistDir = Join-Path $script:TestRoot 'persist\NonMigrateApp'
            New-Item -Path $externalDir, (Join-Path $dataDir 'sub'), $persistDir -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $externalDir 'must-survive.txt'), 'alive')
            New-Item -ItemType Junction -Path (Join-Path $dataDir 'sub\nested_link') -Target $externalDir | Out-Null

            New-PersistDirectory $dataDir $persistDir

            (Get-Item -LiteralPath $dataDir -Force).LinkType | Should -Be 'Junction'
            Test-Path -LiteralPath (Join-Path $externalDir 'must-survive.txt') | Should -BeTrue
        }

        It 'refuses to overwrite a regular file at dataPath or overlapping data/persist paths' {
            $fileAsData = Join-Path $script:TestRoot 'AppData\unexpected_file'
            $persistDir = Join-Path $script:TestRoot 'persist\FileCollision'
            New-Item -Path (Split-Path $fileAsData -Parent) -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText($fileAsData, 'user-file')

            { New-PersistDirectory $fileAsData $persistDir -Migrate } | Should -Throw '*regular file*'
            [System.IO.File]::ReadAllText($fileAsData) | Should -Be 'user-file'

            $outer = Join-Path $script:TestRoot 'OverlapRoot'
            $inner = Join-Path $outer 'nested'
            { New-PersistDirectory $outer $inner -Migrate } | Should -Throw '*must not overlap*'
        }
    }

    Context 'Remove-EmptyDirectory' {
        It 'removes an empty directory, skips non-empty directories, and ignores junctions' {
            $emptyDir = Join-Path $script:TestRoot 'empty'
            $nonEmptyDir = Join-Path $script:TestRoot 'nonempty'
            $targetDir = Join-Path $script:TestRoot 'junc_target'
            $junctionDir = Join-Path $script:TestRoot 'junc_link'
            New-Item -Path $emptyDir, $nonEmptyDir, $targetDir -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $nonEmptyDir '.hidden'), 'x')
            (Get-Item -LiteralPath (Join-Path $nonEmptyDir '.hidden')).Attributes = [System.IO.FileAttributes]::Hidden
            New-Item -ItemType Junction -Path $junctionDir -Target $targetDir | Out-Null

            Remove-EmptyDirectory $emptyDir
            Remove-EmptyDirectory $nonEmptyDir
            Remove-EmptyDirectory $junctionDir

            Test-Path -LiteralPath $emptyDir | Should -BeFalse
            Test-Path -LiteralPath $nonEmptyDir | Should -BeTrue
            (Get-Item -LiteralPath $junctionDir -Force).LinkType | Should -Be 'Junction'
        }
    }
}

Describe 'bin/_forward-dir.ps1' {
    BeforeEach {
        $script:ForwardRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("scoop_forward_test_" + [guid]::NewGuid().ToString('N'))
        New-Item -Path $script:ForwardRoot -ItemType Directory -Force | Out-Null
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:ForwardRoot) {
            Remove-Item -LiteralPath $script:ForwardRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'ConvertTo-CheckverLines' {
        It 'reconstructs fragmented Write-Host output without splitting URLs or dropping embedded newlines' {
            $fragments = @(
                'app1: ',
                '1.2.3',
                'app2: ',
                "ERROR https://example.com/file.zip`r`nURL is not valid",
                'app3: ',
                '2.0.0 ',
                '(scoop version is 1.0.0) autoupdate available'
            )

            $lines = @(ConvertTo-CheckverLines -Fragments $fragments)

            $lines.Count | Should -Be 3
            $lines[0] | Should -Be 'app1: 1.2.3'
            $lines[1] | Should -Be 'app2: ERROR https://example.com/file.zipURL is not valid'
            $lines[2] | Should -Be 'app3: 2.0.0 (scoop version is 1.0.0) autoupdate available'
        }
    }

    Context 'ConvertFrom-CheckverLines' {
        It 'classifies ok, outdated, Could not update, and checkver error lines accurately' {
            $lines = @(
                'ok-app: 1.0.0',
                'drift-app: 2.0.0 (scoop version is 1.5.0) autoupdate available',
                'Could not update broken-update',
                'err-app: ERROR https://example.com/404 Not Found'
            )

            $parsed = ConvertFrom-CheckverLines -Lines $lines

            $parsed.Reported.Contains('ok-app') | Should -BeTrue
            $parsed.Reported.Contains('drift-app') | Should -BeTrue
            $parsed.Reported.Contains('broken-update') | Should -BeTrue
            $parsed.Reported.Contains('err-app') | Should -BeTrue
            $parsed.Outdated.Count | Should -Be 1
            $parsed.Outdated[0].App | Should -Be 'drift-app'
            $parsed.Outdated[0].ManifestVersion | Should -Be '1.5.0'
            $parsed.Outdated[0].DetectedVersion | Should -Be '2.0.0'
            $parsed.Errors.Count | Should -Be 2
            ($parsed.Errors -join "`n") | Should -Match 'Could not update broken-update'
            ($parsed.Errors -join "`n") | Should -Match 'err-app: ERROR'
        }
    }

    Context 'Write-Utf8NoBom and Write-GitHubOutput' {
        It 'writes UTF-8 without BOM and formats lowercase booleans with LF endings for GITHUB_OUTPUT' {
            $outFile = Join-Path $script:ForwardRoot 'nested\github_output.txt'

            Write-GitHubOutput -OutputPath $outFile -Values ([ordered]@{
                    has_errors  = $false
                    has_drift   = $true
                    drift_count = 3
                })

            $bytes = [System.IO.File]::ReadAllBytes($outFile)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            $text | Should -Be "has_errors=false`nhas_drift=true`ndrift_count=3`n"
        }
    }

    Context 'Initialize-ScoopEnvironment' {
        It 'forwards GITHUB_TOKEN to SCOOP_GH_TOKEN and prepends shims to PATH once' {
            $fakeRoot = Join-Path $script:ForwardRoot 'scoop'
            $fakeHome = Join-Path $fakeRoot 'apps\scoop\current'
            $fakeShims = Join-Path $fakeRoot 'shims'
            New-Item -Path (Join-Path $fakeHome 'bin'), $fakeShims -ItemType Directory -Force | Out-Null
            Write-Utf8NoBom -Path (Join-Path $fakeHome 'bin\checkver.ps1') -Content '# stub'

            $savedHome = $env:SCOOP_HOME
            $savedScoop = $env:SCOOP
            $savedPath = $env:Path
            $savedGh = $env:GITHUB_TOKEN
            $savedScoopGh = $env:SCOOP_GH_TOKEN
            $sampleGh = 'sample-gh-' + [guid]::NewGuid().ToString('N')
            try {
                $env:SCOOP_HOME = $fakeHome
                $env:SCOOP = $null
                $env:GITHUB_TOKEN = $sampleGh
                $env:SCOOP_GH_TOKEN = $null

                $resolved = Initialize-ScoopEnvironment

                $resolved | Should -Be $fakeHome
                $env:SCOOP | Should -Be $fakeRoot
                $env:SCOOP_GH_TOKEN | Should -Be $sampleGh
                ($env:Path -split ';')[0] | Should -Be $fakeShims
            } finally {
                $env:SCOOP_HOME = $savedHome
                $env:SCOOP = $savedScoop
                $env:Path = $savedPath
                $env:GITHUB_TOKEN = $savedGh
                $env:SCOOP_GH_TOKEN = $savedScoopGh
            }
        }
    }
}

Describe 'bin/checkver-health.ps1' {
    Context 'Expand-AutoupdateTemplate' {
        It 'expands $version including Scoop underscore-delimited filenames and skips non-version placeholders' {
            $t1 = 'https://example.com/v$version/App_$version_x64-setup.exe#/dl.7z'
            Expand-AutoupdateTemplate -Template $t1 -Version '1.2.3' | Should -Be 'https://example.com/v1.2.3/App_1.2.3_x64-setup.exe#/dl.7z'

            $t2 = 'https://example.com/$version/$matchAsset'
            Expand-AutoupdateTemplate -Template $t2 -Version '1.2.3' | Should -BeNullOrEmpty
        }
    }

    Context 'Format-ExtractedHash' {
        It 'normalizes algorithm prefixes, maps md5/sha1/sha256/sha512 lengths, and rejects non-hex or mismatched prefixes' {
            $md5 = '0123456789ABCDEF0123456789ABCDEF'
            $sha1 = '0123456789ABCDEF0123456789ABCDEF01234567'
            $sha256 = 'A' * 64
            $sha512 = 'B' * 128

            Format-ExtractedHash -Hash $md5 | Should -Be "md5:$($md5.ToLowerInvariant())"
            Format-ExtractedHash -Hash "MD5:$md5" | Should -Be "md5:$($md5.ToLowerInvariant())"
            Format-ExtractedHash -Hash $sha1 | Should -Be "sha1:$($sha1.ToLowerInvariant())"
            Format-ExtractedHash -Hash "sha1:$sha1" | Should -Be "sha1:$($sha1.ToLowerInvariant())"
            Format-ExtractedHash -Hash "  SHA256:$sha256  " | Should -Be $sha256.ToLowerInvariant()
            Format-ExtractedHash -Hash $sha512 | Should -Be "sha512:$($sha512.ToLowerInvariant())"
            Format-ExtractedHash -Hash "SHA512:$sha512" | Should -Be "sha512:$($sha512.ToLowerInvariant())"
            Format-ExtractedHash -Hash ('z' * 64) | Should -BeNullOrEmpty
            Format-ExtractedHash -Hash "sha512:$sha256" | Should -BeNullOrEmpty
            Format-ExtractedHash -Hash 'not-a-hash' | Should -BeNullOrEmpty
            Format-ExtractedHash -Hash '' | Should -BeNullOrEmpty
        }
    }

    Context 'Get-AutoupdateHashTargets' {
        It 'collects top-level and architecture-specific hash rules and skips mode=download' {
            $manifestArch = [pscustomobject]@{
                version      = '1.2.3'
                architecture = [pscustomobject]@{
                    '64bit' = [pscustomobject]@{ url = 'https://example.com/app-x64.zip'; hash = ('a' * 64) }
                    'arm64' = [pscustomobject]@{ url = 'https://example.com/app-arm64.zip'; hash = ('b' * 64) }
                }
                autoupdate   = [pscustomobject]@{
                    hash         = [pscustomobject]@{ url = '$baseurl/SHA256SUMS.txt' }
                    architecture = [pscustomobject]@{
                        'arm64' = [pscustomobject]@{
                            hash = [pscustomobject]@{ url = '$url.sha256'; regex = '$sha256' }
                        }
                    }
                }
            }
            $targets = @(Get-AutoupdateHashTargets -Manifest $manifestArch)
            $targets.Count | Should -Be 2
            $targets[0].Arch | Should -Be '64bit'
            $targets[0].HashConfig.url | Should -Be '$baseurl/SHA256SUMS.txt'
            $targets[1].Arch | Should -Be 'arm64'
            $targets[1].HashConfig.url | Should -Be '$url.sha256'

            $manifestDownload = [pscustomobject]@{
                version    = '1.0.0'
                url        = 'https://example.com/app.exe'
                hash       = ('c' * 64)
                autoupdate = [pscustomobject]@{
                    hash = [pscustomobject]@{ mode = 'download' }
                }
            }
            @(Get-AutoupdateHashTargets -Manifest $manifestDownload).Count | Should -Be 0
        }
    }

    Context 'Get-ScoopRemoteFilename and New-HashSubstitutions' {
        It 'strips Scoop rename fragments, decodes %20, preserves literal +, and builds version tokens' {
            $url = 'https://example.com/releases/v1.2.3/App%20Setup+x64.exe#/dl.7z'
            Get-ScoopRemoteFilename -Url $url | Should -Be 'App Setup+x64.exe'

            $subs = New-HashSubstitutions -Version '1.2.3-beta' -Url $url
            $subs['$version'] | Should -Be '1.2.3-beta'
            $subs['$majorVersion'] | Should -Be '1'
            $subs['$minorVersion'] | Should -Be '2'
            $subs['$patchVersion'] | Should -Be '3'
            $subs['$cleanVersion'] | Should -Be '123beta'
            $subs['$underscoreVersion'] | Should -Be '1_2_3_beta'
            $subs['$url'] | Should -Be 'https://example.com/releases/v1.2.3/App%20Setup+x64.exe'
            $subs['$baseurl'] | Should -Be 'https://example.com/releases/v1.2.3'
            $subs['$basename'] | Should -Be 'App Setup+x64.exe'
            $subs['$basenameNoExt'] | Should -Be 'App Setup+x64'

            # Longest-key-first substitution prevents $url/$basename from corrupting $urlNoExt/$basenameNoExt
            Resolve-ScoopSubstitution -InputText '$urlNoExt.sha256|$basenameNoExt.txt' -Substitutions $subs |
                Should -Be 'https://example.com/releases/v1.2.3/App%20Setup+x64.sha256|App Setup+x64.txt'
        }
    }

    Context 'Get-ExtractedHashFromContent' {
        It 'extracts hashes from explicit regex, bare single-hash files, multi-line checksum fallbacks, base64, and xpath' {
            $url = 'https://example.com/releases/1.2.3/demo+x64.zip'
            $subs = New-HashSubstitutions -Version '1.2.3' -Url $url
            $h1 = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
            $h2 = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210'

            # Explicit regex with $sha256 and regex-escaped $basename (literal '+')
            $cfgRegex = [pscustomobject]@{ url = '$baseurl/sums.txt'; regex = '$sha256\s+$basename' }
            Get-ExtractedHashFromContent -Content "$h1  other.zip`n$h2  demo+x64.zip`n" -HashConfig $cfgRegex -Substitutions $subs | Should -Be $h2

            # Default bare hash file
            $cfgBare = [pscustomobject]@{ url = '$url.sha256' }
            Get-ExtractedHashFromContent -Content "  $($h1.ToUpperInvariant())`r`n" -HashConfig $cfgBare -Substitutions $subs | Should -Be $h1

            # Multi-line checksum file fallback by $basename without explicit regex
            $checksumText = "$h1 *other.zip`n$h2  demo+x64.zip`n"
            Get-ExtractedHashFromContent -Content $checksumText -HashConfig $cfgBare -Substitutions $subs | Should -Be $h2

            # Base64 sha256 decoding
            $rawBytes = [byte[]]@(for ($i = 0; $i -lt 32; $i++) { [Convert]::ToByte($h1.Substring($i * 2, 2), 16) })
            $b64 = [Convert]::ToBase64String($rawBytes)
            $cfgB64 = [pscustomobject]@{ url = '$baseurl/latest.yml'; regex = 'sha256:\s*$base64' }
            Get-ExtractedHashFromContent -Content "sha256: $b64" -HashConfig $cfgB64 -Substitutions $subs | Should -Be $h1

            # XPath with XML namespace
            $xml = '<ns:root xmlns:ns="urn:test"><ns:file name="demo+x64.zip"><ns:sha256>' + $h2 + '</ns:sha256></ns:file></ns:root>'
            $cfgXpath = [pscustomobject]@{ url = '$baseurl/hash.xml'; xpath = "//ns:file[@name='`$basename']/ns:sha256" }
            Get-ExtractedHashFromContent -Content $xml -HashConfig $cfgXpath -Substitutions $subs | Should -Be $h2
        }

        It 'extracts sha256-prefixed digest via jsonpath' {
            $dll = if ($env:SCOOP_HOME) { Join-Path $env:SCOOP_HOME 'supporting\validator\bin\Newtonsoft.Json.dll' } else { '' }
            if (-not $dll -or -not (Test-Path -LiteralPath $dll -PathType Leaf)) {
                $scoopCmd = Get-Command scoop -ErrorAction SilentlyContinue
                if ($scoopCmd) {
                    $candidateRoot = Split-Path (Split-Path $scoopCmd.Source -Parent) -Parent
                    $candidateDll = Join-Path $candidateRoot 'apps\scoop\current\supporting\validator\bin\Newtonsoft.Json.dll'
                    if (Test-Path -LiteralPath $candidateDll -PathType Leaf) {
                        $dll = $candidateDll
                    }
                }
            }
            if (-not ('Newtonsoft.Json.JsonConvert' -as [type]) -and (-not $dll -or -not (Test-Path -LiteralPath $dll -PathType Leaf))) {
                Set-ItResult -Skipped -Because 'Newtonsoft.Json is not loaded and SCOOP_HOME is unset'
                return
            }

            $h = 'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789'
            $json = '{"assets":[{"name":"demo.zip","digest":"sha256:' + $h + '"}]}'
            $subs = New-HashSubstitutions -Version '1.0.0' -Url 'https://example.com/demo.zip'
            $cfg = [pscustomobject]@{ url = 'https://api.github.com/test'; jsonpath = '$.assets[?(@.name == ''$basename'')].digest' }

            Get-ExtractedHashFromContent -Content $json -HashConfig $cfg -Substitutions $subs -NewtonsoftDllPath $dll | Should -Be $h
        }
    }

    Context 'Test-UrlsConcurrent' {
        It 'handles empty URL arrays and rejects non-http(s) URLs offline' {
            (Test-UrlsConcurrent -Urls @()).Count | Should -Be 0

            $res = Test-UrlsConcurrent -Urls @('ftp://example.com/file.zip')
            $res['ftp://example.com/file.zip'].Ok | Should -BeFalse
            $res['ftp://example.com/file.zip'].Status | Should -Be 'unsupported'
        }
    }
}

Describe 'PowerShell script encoding hygiene' {
    It 'keeps all repository .ps1 files pure ASCII with CRLF endings and no UTF-8 BOM' {
        $psFiles = @(
            Get-ChildItem -LiteralPath $script:RepoRoot -Filter '*.ps1' -File
            foreach ($dirName in @('bin', 'scripts', 'tests')) {
                $sub = Join-Path $script:RepoRoot $dirName
                if (Test-Path -LiteralPath $sub -PathType Container) {
                    Get-ChildItem -LiteralPath $sub -Filter '*.ps1' -File -Recurse
                }
            }
        ) | Sort-Object FullName -Unique

        $violations = [System.Collections.Generic.List[string]]::new()
        foreach ($f in $psFiles) {
            $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $violations.Add("$($f.Name): has UTF-8 BOM")
            }
            for ($i = 0; $i -lt $bytes.Length; $i++) {
                if ($bytes[$i] -gt 0x7F) {
                    $violations.Add("$($f.Name): non-ASCII byte 0x$($bytes[$i].ToString('X2')) at offset $i")
                    break
                }
            }
            $text = [System.Text.Encoding]::ASCII.GetString($bytes)
            $withoutCrlf = $text -replace "`r`n", ''
            if ($withoutCrlf.Contains("`n") -or $withoutCrlf.Contains("`r")) {
                $violations.Add("$($f.Name): contains non-CRLF line endings")
            }
        }

        $violations | Should -BeNullOrEmpty
    }
}

Describe 'bin/lint.ps1' {
    BeforeEach {
        $script:LintRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("scoop_lint_test_" + [guid]::NewGuid().ToString('N'))
        New-Item -Path $script:LintRoot -ItemType Directory -Force | Out-Null
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:LintRoot) {
            Remove-Item -LiteralPath $script:LintRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'accepts a valid manifest including Start Menu parent shortcut names like ..\Flix' {
        $path = Join-Path $script:LintRoot 'good.json'
        $content = @(
            '{',
            '    "version": "1.0.0",',
            '    "description": "Valid app",',
            '    "homepage": "https://example.com",',
            '    "license": "MIT",',
            '    "url": "https://example.com/app.zip",',
            '    "hash": "0000000000000000000000000000000000000000000000000000000000000000",',
            '    "shortcuts": [',
            '        [',
            '            "app\\demo.exe",',
            '            "..\\Demo"',
            '        ]',
            '    ],',
            '    "persist": "config.json",',
            '    "pre_uninstall": [',
            '        "if (-not $purge) { Write-Host ''ok'' }"',
            '    ]',
            '}',
            ''
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($path, $content, [System.Text.UTF8Encoding]::new($false))

        @(Test-ScoopManifest -Path $path) | Should -BeNullOrEmpty
    }

        It 'rejects BOM, LF-only endings, out-of-order keys, forward-slash shortcuts, unguarded Get-GitHubToken, and Set-Content JSON writes' {
            $path = Join-Path $script:LintRoot 'bad.json'
            $content = @(
                '{',
                '    "version": "1.0.0",',
                '    "description": "Bad app",',
                '    "homepage": "https://example.com",',
                '    "license": "MIT",',
                '    "url": "https://example.com/app.zip",',
                '    "pre_install": [',
                '        "Set-Content -Path \"$dir\\settings.json\" -Value ''{}''"',
                '    ],',
                '    "shortcuts": [',
                '        [',
                '            "app/demo.exe",',
                '            "Demo"',
                '        ]',
                '    ],',
                '    "pre_uninstall": [',
                '        "if ($true) {"',
                '    ],',
                '    "persist": "settings.json",',
                '    "checkver": {',
                '        "script": [',
                '            "$token = Get-GitHubToken"',
                '        ]',
                '    }',
                '}'
            ) -join "`n"
            [System.IO.File]::WriteAllText($path, $content, [System.Text.UTF8Encoding]::new($true))

            $errs = @(Test-ScoopManifest -Path $path)

            ($errs -join "`n") | Should -Match 'UTF-8 BOM'
            ($errs -join "`n") | Should -Match 'non-CRLF'
            ($errs -join "`n") | Should -Match 'out of Scoop standard order'
            ($errs -join "`n") | Should -Match 'forward slashes'
            ($errs -join "`n") | Should -Match 'syntax error'
            ($errs -join "`n") | Should -Match 'Get-GitHubToken'
            ($errs -join "`n") | Should -Match 'Set-Content'
        }
    }

Describe 'bin/auto-pr.ps1' {
    It 'binds positional argument 0 to -App while keeping -Upstream defaulted to this repository' {
        $fakeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("scoop_autopr_test_" + [guid]::NewGuid().ToString('N'))
        $fakeHome = Join-Path $fakeRoot 'apps\scoop\current'
        New-Item -Path (Join-Path $fakeHome 'bin') -ItemType Directory -Force | Out-Null
        $captureFile = Join-Path $fakeRoot 'captured.json'
        $stubAutoPr = @(
            'param($Upstream, $OriginBranch, $App, $CommitMessageFormat, $Dir, [switch]$Push, [switch]$Request, [switch]$Help, [string[]]$SpecialSnowflakes, [switch]$SkipUpdated, [switch]$ThrowError)'
            '$payload = [ordered]@{ Upstream = $Upstream; OriginBranch = $OriginBranch; App = $App; Push = [bool]$Push } | ConvertTo-Json -Compress'
            "[System.IO.File]::WriteAllText('$($captureFile.Replace("'", "''"))', `$payload, [System.Text.UTF8Encoding]::new(`$false))"
        ) -join "`r`n"
        Write-Utf8NoBom -Path (Join-Path $fakeHome 'bin\checkver.ps1') -Content '# stub'
        Write-Utf8NoBom -Path (Join-Path $fakeHome 'bin\auto-pr.ps1') -Content $stubAutoPr

        $savedHome = $env:SCOOP_HOME
        $savedScoop = $env:SCOOP
        try {
            $env:SCOOP_HOME = $fakeHome
            $env:SCOOP = $fakeRoot
            & (Join-Path $script:RepoRoot 'bin\auto-pr.ps1') -Push 'litemonitor'
            $captured = Get-Content -LiteralPath $captureFile -Raw | ConvertFrom-Json
            $captured.App | Should -Be 'litemonitor'
            $captured.Upstream | Should -Be 'TuringRiff/TuringRiff-bucket:master'
            $captured.Push | Should -BeTrue
        } finally {
            $env:SCOOP_HOME = $savedHome
            $env:SCOOP = $savedScoop
            Remove-Item -LiteralPath $fakeRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

