@{
    RootModule        = 'PSMutant.psm1'
    ModuleVersion     = '0.11.1'
    GUID              = '9c19f399-e58d-4087-829a-22e5a7ec3282'
    Author            = 'Fortigi'
    CompanyName       = 'Fortigi'
    Copyright         = '(c) Fortigi. MIT licensed.'
    Description       = 'Mutation testing for PowerShell. Injects small faults (flip -eq to -ne, $true to $false, N to N+1, drop -not) into your scripts using the PowerShell AST and reports how many your Pester suite catches - the metric line coverage cannot give you. Runs mutants in a throwaway sandbox so your source is never modified. Requires Pester 5.2.0 or later AT RUN TIME, and deliberately does not declare it as a RequiredModule: PSMutant runs under whichever Pester >= 5.2.0 you have loaded rather than importing one for you. Install Pester yourself if you do not already have it.'
    PowerShellVersion = '7.0'

    # One function. Get-PSMutationCandidate and Set-PSMutationText used to be exported too,
    # and between them they trafficked a nine-field [pscustomobject] that nothing declared,
    # tested as a contract or versioned -- discoverable only by running the function and
    # inspecting the output, and unchangeable once someone had. Neither was ever mentioned in
    # the README, and Set-PSMutationText had exactly one caller, inside this module (#48).
    #
    # "What would you mutate?" is a fair question to ask, and the answer should be a rendering
    # this module controls -- see #10's -ListOnly -- not a raw AST walker handing out its
    # internals.
    FunctionsToExport = @('Invoke-PSMutation')
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()

    # NO RequiredModules entry for Pester, deliberately. ModuleVersion there is a MINIMUM
    # and PowerShell satisfies it by importing the NEWEST installed version -- at import
    # time, before Assert-PSMutationPester or Get-PSMutationPesterPath can have a say. That
    # made `Import-Module PSMutant` followed by `Import-Module Pester -RequiredVersion 5.7.1`
    # fail on an assembly collision and leave the caller on 6.1.0, while the same two lines
    # in the other order worked -- issue #16's failure one layer up, with no diagnostic.
    #
    # Pester is needed at RUN time, not import time, and Assert-PSMutationPester is the single
    # point that enforces it: it accepts an already-loaded Pester >= 5, imports one only when
    # none is loaded, and refuses with an actionable message otherwise. The cost is that
    # Install-Module PSMutant no longer pulls Pester in for you; that is stated in the
    # description, the README and the error message.

    PrivateData = @{
        PSData = @{
            Tags         = @('mutation-testing', 'testing', 'pester', 'ast', 'quality', 'test-quality', 'coverage')
            LicenseUri   = 'https://github.com/Fortigi/PSMutant/blob/main/LICENSE'
            ProjectUri   = 'https://github.com/Fortigi/PSMutant'
            ReleaseNotes = 'PSMutant 0.11.1

- What a failed test leaves behind no longer makes later mutants count as killed.
- A run stops when a test leaves something that stays, such as a file at a fixed path in the temp folder.
- A run with tests that hang before the first mutant stops sooner with several workers.
- A small project on a slow machine is no longer stopped as if it hangs.
- A run no longer deletes the files of another run after the system clock was set back.
- Removing the sandbox no longer changes a file of yours that a test linked to.
- A project with read-only source files can be mutated on Windows.
- A test that fails under another Pester than yours is no longer a kill.
- Folders that a run could not remove from the temp folder go at the next run in the same session.
- A hidden test file named in tests gives a message that says what to do.
- The messages about a damaged survivor baseline fit in more cases.
- On PowerShell 7.0 and 7.1 on Linux a run no longer stops when the console has no width.
- On PowerShell 7.0 and 7.1 a mutant that ends its worker process no longer stops the run.
- On PowerShell 7.0 and 7.1 a run with worker processes no longer hangs now and then.
- On Windows with PowerShell 7.0 to 7.3 the message about a worker that did not start gives its exit code.
- On PowerShell 7.0 ConditionForcing works on a switch with a default.
- On PowerShell 7.0 and 7.1 the mutation testing report also works for files with Windows line endings.
- -ChangedFile no longer misses a file behind a link with .. in its target.
- On Windows, a changed file behind a junction that names its volume by an id is no longer passed over.

Full release notes: https://github.com/Fortigi/PSMutant/releases/tag/v0.11.1'
        }
    }
}
