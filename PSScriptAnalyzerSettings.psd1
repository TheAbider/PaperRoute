@{
    Severity = @('Error', 'Warning')

    # Plaintext credential handling is deliberate: workgroup clients have no
    # machine identity to authenticate with, so a low-privilege shared secret
    # is the design. See docs/SECURITY.md.
    ExcludeRules = @(
        'PSAvoidUsingPlainTextForPassword',
        'PSAvoidUsingConvertToSecureStringWithPlainText',
        'PSAvoidUsingUsernameAndPasswordParams',
        'PSAvoidUsingWriteHost',
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseSingularNouns',
        # The GUI and deploy code probe a lot of state best-effort; a bare
        # catch that intentionally ignores a failed probe is the design.
        'PSAvoidUsingEmptyCatchBlock',
        # False-positive-prone against Invoke-Command blocks that correctly
        # take their inputs via param()/-ArgumentList. Runspace bodies here
        # receive state via SessionStateProxy.SetVariable, not $using:.
        'PSUseUsingScopeModifierInNewRunspaces'
    )
}
