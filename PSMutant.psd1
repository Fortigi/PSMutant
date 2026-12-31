@{
    RootModule        = 'PSMutant.psm1'
    ModuleVersion     = '0.12.0'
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
            ReleaseNotes = 'PSMutant 0.12.0

- Your score can go down without a change in your code: the list of a foreach now gets mutants.
- -RecheckFrom, -MergeIntoBaseline and -ResumeFrom refuse a report made by an older version.
- Your tests no longer run in your own PowerShell session, also with one worker.
- Mutants in a class or enum take less time with one worker.
- A run no longer hangs when a worker process ends while it starts.
- A run with -ChangedFile or -RecheckFrom no longer runs all your tests first.
- What you set up by hand in your session is not there for the tests any more.
- One worker now also needs pwsh beside the PowerShell that runs PSMutant.
- After a cd, a test that reads a file by a relative path passes for the mutants too.
- A run that is started from Env: or Function: works.
- A second run in the same session finds the mutants in a class or enum again.
- With several workers, tests run under the culture of your session.
- PSMutant also works on Windows when PowerShell itself is in a folder with [ ] in its name.
- -Incremental no longer reuses an old verdict after a change in a hidden script, a class or an enum.
- A run under the execution policy AllSigned is refused at the start.
- On a drive made with subst, a link in sandboxSubtrees to a folder above the project is refused in two more cases.
- New operator PipelineStageRemoval, off by default.
- New operator SwitchParameter, off by default.
- Add-Type is recognised also when it is written with its module.

Full release notes: https://github.com/Fortigi/PSMutant/releases/tag/v0.12.0'
        }
    }
}
