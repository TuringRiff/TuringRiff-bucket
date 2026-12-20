#Requires -Version 5.1

. (Join-Path $PSScriptRoot 'bin\_forward-dir.ps1')
$null = Initialize-ScoopEnvironment
. (Join-Path $env:SCOOP_HOME 'test\Import-Bucket-Tests.ps1') -BucketPath $PSScriptRoot
