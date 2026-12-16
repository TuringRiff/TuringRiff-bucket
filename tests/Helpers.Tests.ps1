#Requires -Version 5.1

BeforeAll {
    $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
    . (Join-Path $script:RepoRoot 'scripts\utils.ps1')
    . (Join-Path $script:RepoRoot 'bin\_forward-dir.ps1')
    . (Join-Path $script:RepoRoot 'bin\lint.ps1')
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
        It 'strips trailing separators and device prefixes while preserving drive roots' {
            Resolve-NormalizedPath -Path 'C:\' | Should -Be 'C:\'
            Resolve-NormalizedPath -Path 'C:\Foo\Bar\' | Should -Be 'C:\Foo\Bar'
            Resolve-NormalizedPath -Path '\\?\C:\Foo\Bar\' | Should -Be 'C:\Foo\Bar'
            Resolve-NormalizedPath -Path 'C:\Foo\..\Bar\' | Should -Be 'C:\Bar'
        }
    }

    Context 'Copy-DirectoryMerge' {
        It 'migrates hidden files and merges into existing subdirectories without overwriting persisted files' {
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
            [System.IO.File]::ReadAllText((Join-Path $dst 'normal.txt')) | Should -Be 'from-src'
            [System.IO.File]::ReadAllText((Join-Path $dst '.hidden.txt')) | Should -Be 'hidden-src'
            [System.IO.File]::ReadAllText((Join-Path $dst '.hiddenDir\secret.txt')) | Should -Be 'secret'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\new.txt')) | Should -Be 'sub-new'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\conflict.txt')) | Should -Be 'dst-version'
            [System.IO.File]::ReadAllText((Join-Path $dst 'sub\keep.txt')) | Should -Be 'dst-keep'
        }

        It 'reports unresolved conflict when a file and directory collide by name' {
            $src = Join-Path $script:TestRoot 'src_conflict'
            $dst = Join-Path $script:TestRoot 'dst_conflict'
            New-Item -Path (Join-Path $src 'clash'), $dst -ItemType Directory -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $src 'clash\inside.txt'), 'data')
            [System.IO.File]::WriteAllText((Join-Path $dst 'clash'), 'existing-file')

            $unmigrated = Copy-DirectoryMerge -SourcePath $src -DestinationPath $dst -WarningAction SilentlyContinue

            $unmigrated | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $src 'clash\inside.txt') | Should -BeTrue
            [System.IO.File]::ReadAllText((Join-Path $dst 'clash')) | Should -Be 'existing-file'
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
