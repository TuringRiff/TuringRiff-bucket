@{
    # Enforce Error and Warning diagnostics across bucket helper scripts
    # (bin/, scripts/, tests/, and Scoop-Bucket.Tests.ps1).
    Severity = @('Error', 'Warning')

    # Explicitly document intentional exceptions rather than silently dropping
    # all Warning-level diagnostics.
    ExcludeRules = @(
        # Bucket helper scripts (lint, test wrappers, health checks) use Write-Host
        # for colored CLI output, matching Scoop's own conventions.
        'PSAvoidUsingWriteHost'

        # Manifest lifecycle helpers (New-PersistDirectory, Remove-Junction, etc.)
        # are invoked non-interactively by Scoop and do not expose -WhatIf/-Confirm.
        'PSUseShouldProcessForStateChangingFunctions'

        # Wrapper scripts (bin/checkver.ps1, bin/auto-pr.ps1, etc.) mirror Scoop's
        # parameter signatures and forward them via $PSBoundParameters; unused
        # declared parameters are forwarded dynamically.
        'PSReviewUnusedParameter'

        # Legacy Windows PowerShell 5.1 helper scripts intentionally keep simple
        # positional/untyped catches only where explicitly handled; keep empty catch
        # checks enabled, but allow plain singular/plural helper names if needed.
        'PSUseSingularNouns'
    )
}
