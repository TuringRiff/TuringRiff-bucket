@{
    # Enforce Error and Warning diagnostics across bucket helper scripts
    # (bin/, scripts/, tests/, and Scoop-Bucket.Tests.ps1).
    Severity = @('Error', 'Warning')

    # Explicitly document intentional exceptions rather than silently dropping
    # all Warning-level diagnostics. Note: PSReviewUnusedParameter is intentionally
    # NOT excluded globally; only the 6 thin Scoop wrapper scripts in bin/ suppress
    # it locally via SuppressMessageAttribute because they forward $PSBoundParameters.
    ExcludeRules = @(
        # Bucket helper scripts (lint, test wrappers, health checks) use Write-Host
        # for colored CLI output, matching Scoop's own conventions.
        'PSAvoidUsingWriteHost'

        # Manifest lifecycle helpers (New-PersistDirectory, Remove-Junction, etc.)
        # are invoked non-interactively by Scoop and do not expose -WhatIf/-Confirm.
        'PSUseShouldProcessForStateChangingFunctions'

        # Batch and collection helper functions (e.g. ConvertTo-CheckverLines,
        # Get-ManifestUrls, Test-UrlsConcurrent, New-HashSubstitutions) intentionally
        # use plural nouns where they operate on or return collections.
        'PSUseSingularNouns'
    )
}
