@{
    RootModule        = 'PSMutant.psm1'
    ModuleVersion     = '0.10.0'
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
            ReleaseNotes = 'PSMutant 0.10.0

- killersFirst is now off by default, because it could count a surviving mutant as killed.
- A run with a survivor no longer scores 100%, so it no longer passes thresholds.break: 100.
- PSMutant''s own Pester runs no longer put error annotations on a pull request.
- A worker process that ends, does not answer, or starts without a debugger no longer stops the run.
- On Linux, a damaged PowerShell startup cache no longer stops a run with workers.
- The report says where each uncovered mutant is.
- testsWithoutKills no longer lists test files that killed mutants.
- A killed mutant names the test files that killed it.
- A report that a recheck was merged into now matches the report schema.
- A report that a recheck was merged into no longer keeps old numbers.
- A merged verdict no longer reaches another mutant with the same description.
- An argument of [Parameter()] or [CmdletBinding()] is no longer always uncovered.
- A suite that fails only in a worker, with no failed test, is refused with what failed.
- A suite that fails only in a worker gives the error of each failed test.
- A kill that no test made says what failed.
- -ChangedLine narrows a -ChangedFile run to the lines a pull request changed.
- A -ChangedFile run no longer fails on accepted survivors in files it did not mutate.
- A line that a test ran is no longer dropped as uncovered in a large suite.
- The baseline runs its test files side by side when workers is above one.
- A mutate path may be written as ./src/a.ps1 or src\a.ps1.
- A source file with [ or ] in its name is now mutated.

Full release notes: https://github.com/Fortigi/PSMutant/releases/tag/v0.10.0'
        }
    }
}
