# Wrapper: defaults -Dir to this bucket. Usage: .\bin\missing-checkver.ps1 [-SkipSupported] [app]
#Requires -Version 5.1

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Wrapper parameters mirror Scoop missing-checkver.ps1 and are forwarded dynamically via $PSBoundParameters.')]
param(
    [String] $App = '*',

    [String] $Dir,

    [Switch] $SkipSupported
)

if ($args.Count -gt 0) {
    throw "Unexpected argument(s): $($args -join ' ')."
}
if (-not $Dir) {
    $Dir = Join-Path $PSScriptRoot '..\bucket'
}

$global:LASTEXITCODE = 0
. "$PSScriptRoot\_forward-dir.ps1"
$null = Initialize-ScoopEnvironment

$params = @{}
$PSBoundParameters.GetEnumerator() | ForEach-Object { $params[$_.Key] = $_.Value }
$params['Dir'] = $Dir
& "$env:SCOOP_HOME/bin/missing-checkver.ps1" @params
if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
