# Lint settings for every PowerShell file in the repository. CI fails on any remaining
# Error or Warning. Runtime scripts carry Authenticode signatures, so a rule that flags
# intentional behavior in them is excluded here instead of being suppressed in code.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # Console menus and progress lines are interactive output, not pipeline data.
        'PSAvoidUsingWriteHost',
        # Names such as Read-Events and Get-NativeDrivers describe collections.
        'PSUseSingularNouns',
        # Test doubles replace cmdlets such as Restart-Service and Set-Printer, and
        # New-PrintCase writes only local evidence after the caller's confirmation.
        'PSUseShouldProcessForStateChangingFunctions',
        'PSAvoidOverwritingBuiltInCmdlets',
        # Reports assignments that keep stream readers alive or feed dot-sourced scopes.
        'PSUseDeclaredVarsMoreThanAssignments'
    )
}
