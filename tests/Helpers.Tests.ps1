#Requires -Version 5.1

BeforeAll {
    $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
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

        It 'skips removing a junction when -ExpectedTarget does not match its actual target' {
            $ownedTarget = Join-Path $script:TestRoot 'persist\OwnedTarget'
            $otherTarget = Join-Path $script:TestRoot 'persist\OtherTarget'
            $dataDir = Join-Path $script:TestRoot 'AppData\GuardedLink'
            New-Item -Path $ownedTarget, $otherTarget, (Split-Path $dataDir -Parent) -ItemType Directory -Force | Out-Null
            New-Item -ItemType Junction -Path $dataDir -Target $otherTarget | Out-Null

            Remove-Junction -dataPath $dataDir -ExpectedTarget $ownedTarget -WarningAction SilentlyContinue
            (Get-Item -LiteralPath $dataDir -Force).LinkType | Should -Be 'Junction'

            Remove-Junction -dataPath $dataDir -ExpectedTarget $otherTarget
            Get-Item -LiteralPath $dataDir -Force -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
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

    Context 'ConvertTo-CheckverLines and ConvertFrom-CheckverLines' {
        It 'reconstructs fragmented Write-Host output without word-gluing, splitting diagnostic headers, or swallowing Could not update lines' {
            $esc = [char]27
            $fragments = @(
                'app+1: ',
                "$esc[32m1.2.3$esc[0m",
                'Could not update broken+app',
                'app@2: ',
                "ERROR https://example.com/file.zip`r`nStatus: 403 Forbidden`r`nURL is not valid",
                'single-err: ',
                'ERROR',
                'app3: ',
                '2.0.0 ',
                '(scoop version is 1.0.0) autoupdate available',
                "`nERROR bad-gh checkver expects homepage to be a valid GitHub repository URL`n"
            )

            $lines = @(ConvertTo-CheckverLines -Fragments $fragments)

            $lines.Count | Should -Be 6
            $lines[0] | Should -Be 'app+1: 1.2.3'
            $lines[1] | Should -Be 'Could not update broken+app'
            $lines[2] | Should -Be 'app@2: ERROR https://example.com/file.zip Status: 403 Forbidden URL is not valid'
            $lines[3] | Should -Be 'single-err: ERROR'
            $lines[4] | Should -Be 'app3: 2.0.0 (scoop version is 1.0.0) autoupdate available'
            $lines[5] | Should -Be 'ERROR bad-gh checkver expects homepage to be a valid GitHub repository URL'

            $parsed = ConvertFrom-CheckverLines -Lines $lines
            $parsed.Reported.Contains('app+1') | Should -BeTrue
            $parsed.Reported.Contains('broken+app') | Should -BeTrue
            $parsed.Reported.Contains('app@2') | Should -BeTrue
            $parsed.Reported.Contains('single-err') | Should -BeTrue
            $parsed.Reported.Contains('app3') | Should -BeTrue
            $parsed.Reported.Contains('bad-gh') | Should -BeTrue
            $parsed.Reported.Contains('Status') | Should -BeFalse
            $parsed.Outdated.Count | Should -Be 1
            $parsed.Outdated[0].App | Should -Be 'app3'
            $parsed.Errors.Count | Should -Be 4
        }

        It 'captures stream-2 Write-Error diagnostics from checkver.ps1 instead of silently dropping them' {
            $fakeHome = Join-Path $script:ForwardRoot 'scoop_err_stream'
            $fakeBucket = Join-Path $script:ForwardRoot 'bucket_err_stream'
            New-Item -Path (Join-Path $fakeHome 'bin'), $fakeBucket -ItemType Directory -Force | Out-Null
            Write-Utf8NoBom -Path (Join-Path $fakeBucket 'demo.json') -Content '{}'
            $stubCheckver = @(
                'param($Dir, [switch]$SkipUpdated)'
                'Write-Error "API rate limit exceeded in checkver.script"'
            ) -join "`r`n"
            Write-Utf8NoBom -Path (Join-Path $fakeHome 'bin\checkver.ps1') -Content $stubCheckver

            $lines = @(Invoke-ScoopCheckver -BucketDir $fakeBucket -ScoopHome $fakeHome -SkipUpdated)
            $parsed = ConvertFrom-CheckverLines -Lines $lines

            $parsed.Errors.Count | Should -Be 1
            $parsed.Errors[0] | Should -Match 'API rate limit exceeded'
        }
    }

    Context 'Write-Utf8NoBom and Write-GitHubOutput' {
        It 'writes UTF-8 without BOM, formats lowercase booleans, and escapes multiline values via heredoc delimiters' {
            $outFile = Join-Path $script:ForwardRoot 'nested\github_output.txt'

            Write-GitHubOutput -OutputPath $outFile -Values ([ordered]@{
                    has_errors  = $false
                    has_drift   = $true
                    drift_count = 3
                    multi       = "line1`r`nline2"
                })

            $bytes = [System.IO.File]::ReadAllBytes($outFile)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            $text | Should -Match "^has_errors=false`nhas_drift=true`ndrift_count=3`nmulti<<GH_OUT_[0-9a-f]{32}`nline1`nline2`nGH_OUT_[0-9a-f]{32}`n\z"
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
        It 'expands deterministic Scoop version tokens while rejecting case-mismatched, prefixed, or custom capture placeholders' {
            $t1 = 'https://example.com/v$version/App_$version_x64-setup.exe#/dl.7z'
            Expand-AutoupdateTemplate -Template $t1 -Version '1.2.3' | Should -Be 'https://example.com/v1.2.3/App_1.2.3_x64-setup.exe#/dl.7z'

            $t2 = 'https://example.com/v$majorVersion.$minorVersion/App_$underscoreVersion-$cleanVersion.zip'
            Expand-AutoupdateTemplate -Template $t2 -Version '2.4.6-rc1' | Should -Be 'https://example.com/v2.4/App_2_4_6_rc1-246rc1.zip'

            Expand-AutoupdateTemplate -Template 'https://example.com/$version/$matchAsset' -Version '1.2.3' | Should -BeNullOrEmpty
            Expand-AutoupdateTemplate -Template 'https://example.com/$VERSION/app.zip' -Version '1.2.3' | Should -BeNullOrEmpty
            Expand-AutoupdateTemplate -Template 'https://example.com/$versionTag/app.zip' -Version '1.2.3' | Should -BeNullOrEmpty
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

    Context 'Get-AutoupdateHashTargets and Test-HashConfigHasUnresolvedVariables' {
        It 'collects top-level and architecture-specific hash rules, normalizes sha256: prefixes, and detects unresolved $match* rules' {
            $manifestArch = [pscustomobject]@{
                version      = '1.2.3'
                url          = 'https://example.com/app-any.zip'
                hash         = 'SHA256:' + ('d' * 64)
                architecture = [pscustomobject]@{
                    '64bit' = [pscustomobject]@{ url = 'https://example.com/app-x64.zip'; hash = 'sha256:' + ('a' * 64) }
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
            $targets.Count | Should -Be 3
            $targets[0].Arch | Should -Be 'default'
            $targets[0].ExpectedHash | Should -Be ('d' * 64)
            $targets[1].Arch | Should -Be '64bit'
            $targets[1].ExpectedHash | Should -Be ('a' * 64)
            $targets[1].HashConfig.url | Should -Be '$baseurl/SHA256SUMS.txt'
            $targets[2].Arch | Should -Be 'arm64'
            $targets[2].HashConfig.url | Should -Be '$url.sha256'

            $subs = New-HashSubstitutions -Version '1.2.3' -Url 'https://example.com/app-x64.zip'
            $subs['$preReleaseVersion'] | Should -Be ''
            Test-HashConfigHasUnresolvedVariables -HashConfig ([pscustomobject]@{ url = '$baseurl/SHA256SUMS.txt'; regex = '^$sha256\s+$basename\r?$' }) -Substitutions $subs | Should -BeFalse
            Test-HashConfigHasUnresolvedVariables -HashConfig ([pscustomobject]@{ url = '$baseurl/SHA256SUMS.txt'; regex = '^$sha256\s+$matchFile$' }) -Substitutions $subs | Should -BeTrue
            Test-HashConfigHasUnresolvedVariables -HashConfig ([pscustomobject]@{ url = 'https://api.example.com/rel'; jsonpath = '$.assets[?(@.name == ''$matchAsset'')].digest' }) -Substitutions $subs | Should -BeTrue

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
            Get-ScoopRemoteFilename -Url 'https://example.com/download?file=App%20Setup.exe' | Should -Be 'App Setup.exe'

            $subs = New-HashSubstitutions -Version '1.2.3-beta.1' -Url $url
            $subs['$version'] | Should -Be '1.2.3-beta.1'
            $subs['$majorVersion'] | Should -Be '1'
            $subs['$minorVersion'] | Should -Be '2'
            $subs['$patchVersion'] | Should -Be '3'
            $subs['$preReleaseVersion'] | Should -Be 'beta.1'
            $subs['$cleanVersion'] | Should -Be '123beta1'
            $subs['$underscoreVersion'] | Should -Be '1_2_3_beta_1'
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
        It 'extracts hashes from explicit regex, bare single-hash files, multi-line checksum fallbacks, base64, and xpath (including default xmlns)' {
            $url = 'https://example.com/releases/1.2.3/demo+x64.zip'
            $subs = New-HashSubstitutions -Version '1.2.3' -Url $url
            $h1 = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
            $h2 = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210'

            # Explicit regex with ^/$ anchors (without inline (?m)), $sha256, and regex-escaped $basename (literal '+')
            $cfgRegex = [pscustomobject]@{ url = '$baseurl/sums.txt'; regex = '^$sha256\s+$basename\r?$' }
            Get-ExtractedHashFromContent -Content "$h1  other.zip`r`n$h2  demo+x64.zip`r`n" -HashConfig $cfgRegex -Substitutions $subs | Should -Be $h2

            # Explicit broken regex must NOT be silently masked by filename fallback
            $cfgBrokenRegex = [pscustomobject]@{ url = '$baseurl/sums.txt'; regex = '^NO_SUCH_PREFIX\s+$sha256$' }
            Get-ExtractedHashFromContent -Content "$h2  demo+x64.zip`n" -HashConfig $cfgBrokenRegex -Substitutions $subs | Should -BeNullOrEmpty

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

            # XPath with prefixed XML namespace AND default xmlns="..." namespace
            $xml = '<ns:root xmlns:ns="urn:test"><ns:file name="demo+x64.zip"><ns:sha256>' + $h2 + '</ns:sha256></ns:file></ns:root>'
            $cfgXpath = [pscustomobject]@{ url = '$baseurl/hash.xml'; xpath = "//ns:file[@name='`$basename']/ns:sha256" }
            Get-ExtractedHashFromContent -Content $xml -HashConfig $cfgXpath -Substitutions $subs | Should -Be $h2

            $xmlDefaultNs = '<metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="demo+x64.zip"><hash type="sha-256">' + $h1 + '</hash></file></metalink>'
            $cfgDefaultXpath = [pscustomobject]@{ url = '$baseurl/hash.meta4'; xpath = "/metalink/file[@name='`$basename']/hash[@type='sha-256']" }
            Get-ExtractedHashFromContent -Content $xmlDefaultNs -HashConfig $cfgDefaultXpath -Substitutions $subs | Should -Be $h1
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
            $json = '{"releases":{"1.0.0":{"assets":[{"name":"demo+x64.zip","digest":"sha256:' + $h + '"}]}}}'
            $subs = New-HashSubstitutions -Version '1.0.0' -Url 'https://example.com/demo+x64.zip'
            $cfg = [pscustomobject]@{
                url      = 'https://api.github.com/test'
                jsonpath = '$.releases[''$version''].assets[?(@.name =~ /^$basename$/)].digest'
            }

            Get-ExtractedHashFromContent -Content $json -HashConfig $cfg -Substitutions $subs -NewtonsoftDllPath $dll | Should -Be $h
        }
    }

    Context 'Test-UrlsConcurrent' {
        It 'handles empty URL arrays and rejects non-http(s) or malformed URLs offline' {
            (Test-UrlsConcurrent -Urls @()).Count | Should -Be 0

            $res = Test-UrlsConcurrent -Urls @('ftp://example.com/file.zip', 'https://:::bad-uri')
            $res['ftp://example.com/file.zip'].Ok | Should -BeFalse
            $res['ftp://example.com/file.zip'].Status | Should -Be 'unsupported'
            $res['https://:::bad-uri'].Ok | Should -BeFalse
            $res['https://:::bad-uri'].Status | Should -Be 'invalid-uri'
        }
    }

    Context 'Get-GitHubReleaseFilterTargets and Get-StaleCheckverFinding' {
        It 'extracts unique GitHub releases API targets from checkver.script and skips non-script manifests' {
            $scriptManifest = [pscustomobject]@{
                checkver = [pscustomobject]@{
                    script = @(
                        '$uri = ''https://api.github.com/repos/foo/bar/releases?per_page=30'''
                        'Invoke-RestMethod -Uri ''https://api.github.com/repos/foo/bar/releases?per_page=100'''
                    )
                }
            }
            $targets = @(Get-GitHubReleaseFilterTargets -Manifest $scriptManifest)
            $targets.Count | Should -Be 1
            $targets[0].RepoKey | Should -Be 'foo/bar'
            $targets[0].ReleasesUrl | Should -Be 'https://api.github.com/repos/foo/bar/releases?per_page=100'

            $simpleManifest = [pscustomobject]@{ checkver = 'github' }
            @(Get-GitHubReleaseFilterTargets -Manifest $simpleManifest).Count | Should -Be 0
        }

        It 'flags fast-moving and slow-moving asset renames, ignores drafts/prereleases, and handles missing versions and DateTime values' {
            $base = [DateTimeOffset]::Parse('2027-01-01T12:00:00Z', [System.Globalization.CultureInfo]::InvariantCulture)

            # Fast rename: 10 newer stable releases over 5 days (plus newer draft and prerelease ignored)
            $fastReleases = [System.Collections.Generic.List[object]]::new()
            $fastReleases.Add([pscustomobject]@{ tag_name = '3.7.200'; draft = $true; prerelease = $false; published_at = $base.AddHours(2).ToString('o'); assets = @([pscustomobject]@{ name = 'draft.zip' }) })
            $fastReleases.Add([pscustomobject]@{ tag_name = '3.7.199'; draft = $false; prerelease = $true; published_at = $base.AddHours(1).ToString('o'); assets = @([pscustomobject]@{ name = 'pre.zip' }) })
            for ($n = 195; $n -ge 186; $n--) {
                $fastReleases.Add([pscustomobject]@{
                        tag_name     = "3.7.$n"
                        draft        = $false
                        prerelease   = $false
                        published_at = $base.AddHours(-12 * (195 - $n)).ToString('o')
                        assets       = @([pscustomobject]@{ name = 'SumatraPDF-Plus-portable.zip' })
                    })
            }
            $fastReleases.Add([pscustomobject]@{
                    tag_name     = '3.7.185'
                    draft        = $false
                    prerelease   = $false
                    published_at = $base.AddDays(-5).ToString('o')
                    assets       = @([pscustomobject]@{ name = 'Sumatra.PDF.Plus.MainProgram+dictionary.zip' })
                })

            $fastFinding = Get-StaleCheckverFinding -App 'sumatrapdf-plus' -RepoKey 'dengxibo/sumatrapdf-plus' -MatchedVersion '3.7.185' -Releases $fastReleases.ToArray() -ReleaseThreshold 10 -DaysThreshold 14
            $fastFinding | Should -Not -BeNullOrEmpty
            $fastFinding.LatestStableTag | Should -Be '3.7.195'
            $fastFinding.NewerStableCount | Should -Be 10
            $fastFinding.Reason | Should -Match 'SumatraPDF-Plus-portable\.zip'

            # Up-to-date release (matching latest stable with 'v' prefix) must pass cleanly
            $upToDate = @(
                [pscustomobject]@{ tag_name = 'v1.2.3'; draft = $false; prerelease = $false; published_at = $base.UtcDateTime; assets = @([pscustomobject]@{ name = 'app.exe' }) }
            )
            Get-StaleCheckverFinding -App 'demo' -RepoKey 'org/demo' -MatchedVersion '1.2.3' -Releases $upToDate | Should -BeNullOrEmpty

            # Single newer release even after 30 days must NOT trigger false positive
            $singleNewer = @(
                [pscustomobject]@{ tag_name = 'v1.2.4'; draft = $false; prerelease = $false; published_at = $base.ToString('o'); assets = @([pscustomobject]@{ name = 'renamed.exe' }) },
                [pscustomobject]@{ tag_name = 'v1.2.3'; draft = $false; prerelease = $false; published_at = $base.AddDays(-30).ToString('o'); assets = @([pscustomobject]@{ name = 'old.exe' }) }
            )
            Get-StaleCheckverFinding -App 'demo' -RepoKey 'org/demo' -MatchedVersion '1.2.3' -Releases $singleNewer | Should -BeNullOrEmpty

            # Slow rename: 2 newer stable releases spanning 15 days must trigger (supports PS 7 DateTime objects)
            $slowRename = @(
                [pscustomobject]@{ tag_name = 'v2.0.1'; draft = $false; prerelease = $false; published_at = $base.UtcDateTime; assets = @([pscustomobject]@{ name = 'new.zip' }) },
                [pscustomobject]@{ tag_name = 'v2.0.0'; draft = $false; prerelease = $false; published_at = $base.AddDays(-5).UtcDateTime; assets = @([pscustomobject]@{ name = 'new.zip' }) },
                [pscustomobject]@{ tag_name = 'v1.9.9'; draft = $false; prerelease = $false; published_at = $base.AddDays(-15).UtcDateTime; assets = @([pscustomobject]@{ name = 'old.zip' }) }
            )
            $slowFinding = Get-StaleCheckverFinding -App 'slow' -RepoKey 'org/slow' -MatchedVersion '1.9.9' -Releases $slowRename -ReleaseThreshold 10 -DaysThreshold 14
            $slowFinding | Should -Not -BeNullOrEmpty
            $slowFinding.NewerStableCount | Should -Be 2
            $slowFinding.LagDays | Should -Be 15

            # Missing matched version must trigger immediately
            $missingFinding = Get-StaleCheckverFinding -App 'gone' -RepoKey 'org/gone' -MatchedVersion '0.1.0' -Releases $slowRename
            $missingFinding | Should -Not -BeNullOrEmpty
            $missingFinding.Reason | Should -Match 'not found'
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

    It 'accepts a valid manifest including Start Menu parent shortcut names like ..\Flix and Set-Content on non-JSON files' {
        $path = Join-Path $script:LintRoot 'good.json'
        $content = @(
            '{',
            '    "version": "1.0.0",',
            '    "description": "Valid app",',
            '    "homepage": "https://example.com",',
            '    "license": {',
            '        "identifier": "MIT",',
            '        "url": "https://example.com/license"',
            '    },',
            '    "url": "https://example.com/app.zip",',
            '    "hash": "0000000000000000000000000000000000000000000000000000000000000000",',
            '    "pre_install": [',
            '        "Set-Content -Path \"$dir\\readme.txt\" -Value ''see config.json'' -Encoding Ascii"',
            '    ],',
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

    It 'rejects architecture-scoped issues, indirect JSON BOM writes (variable/alias/redirection/pipeline), duplicate keys, empty architecture, and non-license objects' {
        $path = Join-Path $script:LintRoot 'arch_bad.json'
        $content = @(
            '{',
            '    "version": { "identifier": "1.0.0" },',
            '    "description": "Arch bad app",',
            '    "description": "Duplicate description",',
            '    "homepage": "https://example.com",',
            '    "license": "MIT",',
            '    "architecture": {',
            '        "64bit": {',
            '            "url": "https://example.com/x64.zip",',
            '            "pre_install": [',
            '                "$cfg = Join-Path $dir ''config.json''",',
            '                "sc $cfg ''{}''",',
            '                "''{}'' > \"$dir\\redir.json\""',
            '            ],',
            '            "shortcuts": [',
            '                [',
            '                    "sub/app.exe",',
            '                    "App"',
            '                ]',
            '            ]',
            '        }',
            '    }',
            '}',
            ''
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($path, $content, [System.Text.UTF8Encoding]::new($false))

        $errs = @(Test-ScoopManifest -Path $path)
        $joined = $errs -join "`n"

        $joined | Should -Match "Required field 'version' must be a string"
        $joined | Should -Match "Duplicate JSON property key 'description'"
        $joined | Should -Match "architecture\.64bit\.shortcuts.*forward slashes"
        $joined | Should -Match "architecture\.64bit\.pre_install.*uses 'sc' to write JSON"
        $joined | Should -Match "architecture\.64bit\.pre_install.*uses file redirection"

        $emptyArchPath = Join-Path $script:LintRoot 'empty_arch.json'
        $emptyArchContent = @(
            '{',
            '    "version": "1.0.0",',
            '    "description": "Empty arch",',
            '    "homepage": "https://example.com",',
            '    "license": "MIT",',
            '    "architecture": {}',
            '}',
            ''
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($emptyArchPath, $emptyArchContent, [System.Text.UTF8Encoding]::new($false))
        (@(Test-ScoopManifest -Path $emptyArchPath) -join "`n") | Should -Match "Field 'architecture' must define at least one"
    }
}

Describe 'bin/*.ps1 Scoop wrappers' {
    It 'binds positional argument 0 on auto-pr.ps1 to -App while keeping -Upstream defaulted to this repository' {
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

    It 'propagates non-zero exit codes from underlying Scoop scripts under -File invocation' {
        $fakeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("scoop_exit_test_" + [guid]::NewGuid().ToString('N'))
        $fakeHome = Join-Path $fakeRoot 'apps\scoop\current'
        New-Item -Path (Join-Path $fakeHome 'bin') -ItemType Directory -Force | Out-Null
        foreach ($w in @('auto-pr.ps1', 'checkver.ps1', 'checkurls.ps1', 'checkhashes.ps1', 'formatjson.ps1', 'missing-checkver.ps1')) {
            Write-Utf8NoBom -Path (Join-Path $fakeHome "bin\$w") -Content 'exit 7'
        }

        $savedHome = $env:SCOOP_HOME
        $savedScoop = $env:SCOOP
        try {
            $env:SCOOP_HOME = $fakeHome
            $env:SCOOP = $fakeRoot
            foreach ($w in @('auto-pr.ps1', 'checkver.ps1', 'checkurls.ps1', 'checkhashes.ps1', 'formatjson.ps1', 'missing-checkver.ps1')) {
                $global:LASTEXITCODE = 0
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:RepoRoot "bin\$w")
                $LASTEXITCODE | Should -Be 7
            }
        } finally {
            $env:SCOOP_HOME = $savedHome
            $env:SCOOP = $savedScoop
            Remove-Item -LiteralPath $fakeRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
