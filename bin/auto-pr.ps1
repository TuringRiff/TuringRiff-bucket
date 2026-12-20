# Wrapper: defaults -Dir to this bucket and -Upstream to this repository.
# Usage: .\bin\auto-pr.ps1 [-Push | -Request] [-Upstream <user>/<repo>:<branch>] [app]
#Requires -Version 5.1

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Wrapper parameters mirror Scoop auto-pr.ps1 and are forwarded dynamically via $PSBoundParameters.')]
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)]
    [String] $App = '*',

    [String] $Upstream = 'TuringRiff/TuringRiff-bucket:master',
    [String] $OriginBranch = 'master',
    [String] $CommitMessageFormat = '<app>: Update to version <version>',

    [String] $Dir,

    [Switch] $Push,
    [Switch] $Request,
    [Switch] $Help,
    [string[]] $SpecialSnowflakes,
    [Switch] $SkipUpdated,
    [Switch] $ThrowError
)

if (-not $Dir) {
    $Dir = Join-Path $PSScriptRoot '..\bucket'
}

$global:LASTEXITCODE = 0
. "$PSScriptRoot\_forward-dir.ps1"
$null = Initialize-ScoopEnvironment

$params = @{}
$PSBoundParameters.GetEnumerator() | ForEach-Object { $params[$_.Key] = $_.Value }
$params['Dir'] = $Dir
$params['Upstream'] = $Upstream
& "$env:SCOOP_HOME/bin/auto-pr.ps1" @params
if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
