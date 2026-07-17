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
        'PSUseSingularNouns'
    )
}
