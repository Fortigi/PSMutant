# Unit tests for Invoke-PSMutation.ps1, which is now one function: the entry point's
# wiring, driven directly rather than through a real run.
#
# The Pester guard and the recheck orchestrator used to be tested here because they used
# to LIVE here. They moved to the files that own their subject (#45), and their tests
# went with them -- Pester.Tests.ps1 and Recheck.Tests.ps1.
#
# WHY THIS FILE EXISTS, given EndToEnd.Tests.ps1 already runs the whole thing: the
# self-mutation sandbox copies only src/ and tests/, so a covering suite that reaches
# for PSMutant.psd1 at the repo root -- as the end-to-end suite does -- finds nothing
# there and silently proves nothing. Anything that has to KILL a mutant in this file
# must therefore be reachable from a self-contained, dot-sourced test, which is this.

BeforeAll {
    # This file starts REAL mutation runs, and a run under a CI annotates. Its fixtures are
    # throwaway files in a temp directory, so those annotations point at paths that do not
    # exist in this repository -- GitHub resolves them against the checkout and decorates the
    # pull request with warnings a reviewer cannot open, sitting beside the real ones the gate
    # produces. Seventeen of them, before this.
    #
    # NOTHING HERE WRITES $env:. This file used to clear GITHUB_ACTIONS so a run under CI would
    # not annotate, and restore it afterwards. That is unsafe the moment a covering suite runs
    # beside another one: `$env:` is PROCESS state and every runspace in a process shares it, so
    # this file's clear and Output.Tests.ps1's writes would reach into each other -- and the
    # symptom is a failing assertion, which is scored as a KILLED mutant rather than as an error.
    #
    # Every Describe below mocks Get-PSMutationAnnotationHost to $null instead. That is the
    # thing this file actually wanted -- do not annotate -- said as a mock rather than as a
    # write to a variable somebody else is reading.
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    foreach ($f in 'PSMutation.Operators.ps1', 'PSMutation.Sandbox.ps1', 'PSMutation.Pester.ps1',
        'shared/Link.ps1', 'shared/Document.ps1',
        'PSMutation.Config.ps1', 'PSMutation.Output.ps1', 'PSMutation.Coverage.ps1', 'PSMutation.Verdict.ps1',
        'PSMutation.Schedule.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Preparation.ps1', 'PSMutation.Report.ps1',
        'PSMutation.Sarif.ps1', 'PSMutation.MutationTestingReport.ps1', 'PSMutation.Recheck.ps1', 'PSMutation.Inline.ps1', 'PSMutation.Glob.ps1', 'PSMutation.Incremental.ps1', 'Invoke-PSMutation.ps1') {
        . (Join-Path $src $f)
    }
    # The unmutated suite check (#248) runs real suites in real runspaces, and every run here is
    # driven with stub candidates and a mocked loop. Stubbed for the whole file; the tests that are
    # ABOUT it say so and assert it.
    Mock Assert-PSMutationWorkerGreen { @{} }
    # And the reload refusal (#249), which parses real files and reads each candidate's File --
    # the candidates here are placeholder strings. Its own test below overrides this.
    Mock Get-PSMutationReloadFault { $null }
    # The mutants these tests make up name no file that could be read.
    Mock Get-PSMutationTypeFile { , [System.Collections.Generic.HashSet[string]]::new() }
}


Describe 'Invoke-PSMutation' {
    BeforeEach {
        # Do not annotate. Said as a mock rather than by clearing $env:GITHUB_ACTIONS, which every
        # runspace in the process shares -- see this file's header. An It that wants the annotation
        # path mocks it back to $true and overrides this one.
        Mock Get-PSMutationAnnotationHost { $null }
        $script:root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        $script:configFile = Join-Path $script:root 'psmutant.json'
        [ordered]@{
            mutate     = @('src/a.ps1')
            tests      = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
            operators  = @('BinaryOperator')
            thresholds = @{ high = 85; low = 70; break = $null }
            reportPath = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8

        function script:UseBaselineConfig {
            # The fixture config plus the one key that turns the gate on. Written here rather than
            # in BeforeEach so the default tests keep proving the gate stays off without it.
            [ordered]@{
                mutate           = @('src/a.ps1')
                tests            = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
                operators        = @('BinaryOperator')
                thresholds       = @{ high = 85; low = 70; break = $null }
                reportPath       = 'reports/run.json'
                survivorBaseline = 'baseline.json'
            } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        }

        # Everything touching a real Pester run, the clock or the sandbox is mocked.
        # What is left executing is the orchestration this file is responsible for.
        Mock Assert-PSMutationPester { }
        Mock Clear-PSMutationStaleSandbox { }
        # Creates the files it claims to have copied. A mocked sandbox that returns a path
        # and leaves it empty is lying about what a sandbox is, and the orchestrator now
        # checks -- before the baseline -- that the config's paths actually arrived. Mocking
        # that check away instead would leave its application untested, which is the gap
        # where a predicate is covered and its caller can be deleted with the suite green.
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'tests/a.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        Mock Get-PSMutationSourceHashMap { @{ 'src/a.ps1' = 'hash' } }
        # Returns candidates AND the per-file tally the coverage filter produced. A bare
        # array here binds $null to -PerFile downstream, which is the shape the real function
        # no longer has.
        Mock Select-PSMutationCandidate {
            [pscustomobject]@{
                Candidates = @('cand-1', 'cand-2')
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                # ByOperator too: the real function attaches it on every row, and a preview
                # rendering a $null map would pass here and print nothing there.
                PerFile    = @([pscustomobject]@{ File = 'src/a.ps1'; Produced = 2; Kept = 2
                        ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 2; Kept = 2 } }
                    })
            }
        }
        Mock Invoke-PSMutationLoop {
            , @(
                [pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'; Description = 'eq to ne'; Status = 'Killed' }
                [pscustomobject]@{ Id = 2; File = 'src/a.ps1'; Line = 2; Operator = 'BinaryOperator'; Description = 'gt to le'; Status = 'Survived' }
            )
        }
    }

    It 'scores the run and returns the public result shape' {
        # One killed of two on purpose: a summary that dropped a bucket, or swapped
        # killed for survived, would still pass at either extreme.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        $r.Total    | Should-Be 2
        $r.Killed   | Should-Be 1
        $r.Survived | Should-Be 1
        $r.Score    | Should-Be 50
        $r.ExitCode | Should-Be 0
    }

    It 'runs -Incremental: evaluates only what it leaves, joins the reused rows back, says so even under -Quiet, and records it (#255)' {
        $script:inc = $null
        $script:loud = @()
        Mock Get-PSMutationIncrementalState {
            $script:inc = @{ On = $Incremental; ReportPath = $ReportPath; Basis = $Basis; Candidates = $Candidates }
            [pscustomobject]@{
                Candidates = @('cand-2')
                Reused     = @([pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'; Description = 'eq to ne'; Status = 'Killed'; Reused = $true })
                Record     = [ordered]@{ basis = $Basis; files = [ordered]@{} }
                Lines      = @(New-PSMutationLine -Role 'Muted' -Text 'INCREMENTAL notice')
            }
        }
        Mock Invoke-PSMutationLoop {
            $script:loopCands = @($Candidates)
            , @([pscustomobject]@{ Id = 2; File = 'src/a.ps1'; Line = 2; Operator = 'BinaryOperator'; Description = 'gt to le'; Status = 'Survived' })
        }
        Mock Join-PSMutationIncrementalRow { $script:joinAll = @($Candidates); , @(@($Reused) + @($Results)) }
        Mock Write-PSMutationOutput { if (-not $Quiet) { $script:loud += @($Lines | ForEach-Object { $_.Text }) } }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -Incremental
        Should-BeTrue -Actual $script:inc.On
        $script:inc.ReportPath | Should-Be (Join-Path $script:root 'reports/run.json')
        @($script:inc.Candidates) | Should-BeCollection @('cand-1', 'cand-2')
        $script:loopCands | Should-BeCollection @('cand-2')
        $script:joinAll | Should-BeCollection @('cand-1', 'cand-2')
        $script:loud | Should-ContainCollection 'INCREMENTAL notice'
        $r.Total | Should-Be 2
        $json = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $json.reused | Should-Be 1
        $b = $script:inc.Basis
        $b.pester | Should-Be "$((Get-PSMutationLoadedPester).Version)"
        $b.powershell | Should-Be "$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)"
        $b.timeoutFactor | Should-Be 4.0
        $b.timeoutFloorSeconds | Should-Be 15.0
        Should-BeFalse -Actual $b.recordAllKillers
    }

    It 'asks for no reuse on an ordinary run, and writes no incremental record' {
        Mock Get-PSMutationIncrementalState {
            $script:incOff = $Incremental
            [pscustomobject]@{ Candidates = $Candidates; Reused = @(); Record = $null; Lines = @() }
        }
        $null = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        Should-BeFalse -Actual $script:incOff
        $json = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $json.PSObject.Properties.Name | Should-NotContainCollection 'incremental'
    }

    It 'refuses -Incremental with -ListOnly before building anything' {
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -Incremental -ListOnly } |
            Should-Throw -ExceptionMessage '-Incremental reuses*-ListOnly*'
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }

    It 'expands a pattern in mutate before anything reads the list, and says what it became (#265)' {
        New-Item -ItemType Directory -Path (Join-Path $script:root 'src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:root 'src/a.ps1') -Value '1' -Encoding utf8
        [ordered]@{
            mutate     = @('src/*.ps1')
            tests      = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
            operators  = @('BinaryOperator')
            thresholds = @{ high = 85; low = 70; break = $null }
            reportPath = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root | Out-Null
        Should-Invoke Select-PSMutationCandidate -Exactly 1 -ParameterFilter {
            @($MutateFiles).Count -eq 1 -and $MutateFiles[0] -like '*a.ps1'
        }
        Should-Invoke Write-PSMutationOutput -ParameterFilter {
            @($Lines | Where-Object { $_.Text -eq "  mutate 'src/*.ps1' -> src/a.ps1" }).Count -eq 1
        }
    }

    It 'writes the report where the config asked for it' {
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Test-Path (Join-Path $script:root 'reports/run.json') | Should-BeTrue
    }

    It 'writes a SARIF log of the survivors when sarifPath is set' {
        # The fixture loop has one killed and one survived mutant; the log carries the survivor
        # alone, at its own line, which is the projection this file wires up.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName sarifPath -NotePropertyValue 'reports/run.sarif'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        $sarif = Get-Content (Join-Path $script:root 'reports/run.sarif') -Raw | ConvertFrom-Json
        @($sarif.runs[0].results).Count | Should-Be 1
        $sarif.runs[0].results[0].locations[0].physicalLocation.region.startLine | Should-Be 2
        # The run's own numbers beside the findings, from the same summary the report uses.
        $sarif.runs[0].properties.mutationScore | Should-Be 50
        # The operators the RUN applied, which is what decides the rules.
        @($sarif.runs[0].tool.driver.rules).id | Should-BeCollection @('PSMutant/BinaryOperator')
    }

    It 'says where the SARIF log went, unless quiet' {
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName sarifPath -NotePropertyValue 'reports/run.sarif'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root } 6>&1 | Out-String
        $out | Should-BeLikeString '*SARIF: *run.sarif (1 finding(s))*'
        $quiet = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } 6>&1 | Out-String
        $quiet | Should-NotBeLikeString '*SARIF:*'
    }

    It 'writes no SARIF log when the config does not ask for one' {
        # Opt-in. A file nobody asked for is one nobody uploads and somebody commits.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        @(Get-ChildItem $script:root -Recurse -Filter '*.sarif').Count | Should-Be 0
    }

    It 'writes no SARIF log for a recheck, which would close alerts it never re-examined' {
        Mock Invoke-PSMutationRecheckRun { [pscustomobject]@{ Mode = 'Recheck'; Rechecked = 2 } }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName sarifPath -NotePropertyValue 'reports/run.sarif'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -RecheckFrom 'prior.json' -Quiet | Out-Null
        @(Get-ChildItem $script:root -Recurse -Filter '*.sarif').Count | Should-Be 0
    }

    It 'writes no SARIF log for an interrupted run' {
        # A partial log uploaded would read every unevaluated mutant's alert as fixed.
        Mock Invoke-PSMutationLoop {
            $Sink.Add([pscustomobject]@{ Id = 'm2'; Status = 'Survived'; File = 'src/a.ps1'; Line = 2 })
            throw 'interrupted'
        }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName sarifPath -NotePropertyValue 'reports/run.sarif'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        @(Get-ChildItem $script:root -Recurse -Filter '*.sarif').Count | Should-Be 0
    }

    It 'hands the mutation testing report every row and candidate, and prints its line unless quiet (#261)' {
        # The export itself is pinned in tests/MutationTestingReport.Tests.ps1 and against real
        # files in EndToEnd; what this file owns is that the run calls it, and with what.
        Mock Export-PSMutationMutationTestingReport {
            $script:mtr = @{ Path = $Path; Results = @($Results); Candidates = @($Candidates); High = $High; Low = $Low }
            [pscustomobject]@{ Role = 'Muted'; Text = 'MTR-LINE' }
        }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName mutationTestingReportPath -NotePropertyValue 'reports/run.mte.json'
        $cfg | Add-Member -NotePropertyName thresholds -NotePropertyValue ([pscustomobject]@{ high = 91; low = 72 }) -Force
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root } 6>&1 | Out-String
        $out | Should-BeLikeString '*MTR-LINE*'
        $script:mtr.Path | Should-BeLikeString '*reports*run.mte.json'
        @($script:mtr.Candidates) | Should-BeCollection @('cand-1', 'cand-2')
        @($script:mtr.Results).Count | Should-Be 2
        $script:mtr.High | Should-Be 91
        $script:mtr.Low | Should-Be 72
        $quiet = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } 6>&1 | Out-String
        $quiet | Should-NotBeLikeString '*MTR-LINE*'
    }

    It 'asks for no mutation testing report unasked, for a recheck, or for an interrupted run' {
        Mock Export-PSMutationMutationTestingReport { $script:mtrPaths.Add([string]$Path) }
        $script:mtrPaths = [System.Collections.Generic.List[string]]::new()
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        @($script:mtrPaths) | Should-BeCollection @('')
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName mutationTestingReportPath -NotePropertyValue 'reports/run.mte.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Mock Invoke-PSMutationRecheckRun { [pscustomobject]@{ Mode = 'Recheck'; Rechecked = 2 } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -RecheckFrom 'prior.json' -Quiet | Out-Null
        Mock Invoke-PSMutationLoop {
            $Sink.Add([pscustomobject]@{ Id = 'm2'; Status = 'Survived'; File = 'src/a.ps1'; Line = 2 })
            throw 'interrupted'
        }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        @($script:mtrPaths) | Should-BeCollection @('')
    }

    It 'removes the sandbox even when the run blows up half way through' {
        # A sandbox is a full subtree copy in temp. Leaking one per failed run is how a
        # developer temp directory fills up, and the startup sweep only reclaims
        # sandboxes whose owning process has already exited.
        Mock Invoke-PSMutationLoop { $Spare.Made.Add('a copy the loop made'); throw 'mutation exploded' }
        Mock Remove-PSMutationDoneSandbox { }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        # What could not be removed at once is tried again before the run ends.
        Should-Invoke Remove-PSMutationDoneSandbox -Exactly 1 -ParameterFilter { $Attempts -ne 1 }
        Should-Invoke Remove-PSMutationSandbox -Exactly 2
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'a copy the loop made' }
    }

    It 'writes a PARTIAL report when the run is interrupted, rather than nothing' {
        # A run is long enough that losing one to Ctrl-C or a cancelled CI job is an ordinary
        # event, and everything used to be discarded: the rows lived in a list inside the loop
        # and the report was written only after the last mutant. A cancelled job produced no
        # picture at all.
        Mock Invoke-PSMutationLoop {
            # Rows reach the caller through the SINK, not the return value -- which is the whole
            # mechanism. A loop that throws returns nothing, so anything it had already
            # evaluated is only recoverable because the accumulator belongs to the caller.
            $Sink.Add([pscustomobject]@{ Id = 'm1'; Status = 'Killed'; File = 'a.ps1' })
            $Sink.Add([pscustomobject]@{ Id = 'm2'; Status = 'Survived'; File = 'a.ps1' })
            throw 'interrupted'
        }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw

        $path = Join-Path $script:root 'reports/run.json'
        Test-Path $path | Should-BeTrue -Because 'an interrupted run must still say what it got through'
        $doc = Get-Content $path -Raw | ConvertFrom-Json
        $doc.mode | Should-Be 'Partial'
        $doc.evaluated | Should-Be 2
        $doc.mutants.Count | Should-Be 2
    }

    It 'never puts a SCORE on an interrupted run' {
        # The point of the separate mode. `evaluated` of `planned` is progress: the loop
        # evaluates in candidate order, so an interrupted run has seen whichever files sort
        # earliest, and a percentage over those is not a measurement of anything. Asserted
        # here as well as in the schema because the schema only refuses a document somebody
        # thought to validate.
        Mock Invoke-PSMutationLoop {
            $Sink.Add([pscustomobject]@{ Id = 'm1'; Status = 'Killed'; File = 'a.ps1' })
            throw 'interrupted'
        }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw

        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $doc.PSObject.Properties.Name | Should-NotContainCollection 'mutationScore'
        $doc.PSObject.Properties.Name | Should-NotContainCollection 'thresholds'
    }

    It 'proves the suites green where the mutants run, BEFORE the loop and outside its partial report' {
        # A refusal is not an interruption. Inside the loop's try it would write a partial report
        # saying "Interrupted after 0 of N", which is the wrong account of a run nothing was
        # evaluated in -- so the check sits before that try, and the loop never starts.
        Mock Assert-PSMutationWorkerGreen { throw 'not green in a clean runspace' }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage 'not green in a clean runspace'
        Should-Invoke Assert-PSMutationWorkerGreen -Exactly 1 -ParameterFilter { @($Candidates).Count -eq 2 -and $TimeoutSeconds -gt 0 }
        Should-Invoke Invoke-PSMutationLoop -Exactly 0
        Test-Path (Join-Path $script:root 'reports/run.json') | Should-BeFalse
        Should-Invoke Remove-PSMutationSandbox -Exactly 1
    }

    It 'refuses code the process cannot reload, before any mutant runs (#249)' {
        Mock Get-PSMutationReloadFault { 'cannot reload this' }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage 'cannot reload this'
        Should-Invoke Get-PSMutationReloadFault -Exactly 1 -ParameterFilter { @($Candidates).Count -eq 2 }
        Should-Invoke Invoke-PSMutationLoop -Exactly 0
    }

    It 'records the other files the project has, and not its own report or one that a test makes, <When>' -ForEach @(
        @{ When = 'when the run ends'; Stop = $false }
        @{ When = 'when it is stopped'; Stop = $true }
    ) {
        # Under a random name such a script would be new in every run, and no verdict would be carried over.
        $tests = Join-Path $script:root 'sandbox/tests'
        New-Item -ItemType Directory -Path $tests -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tests 'helper.ps1') -Value '# a helper'
        # An earlier report, in a folder that the sandbox copies.
        New-Item -ItemType Directory -Path (Join-Path $script:root 'sandbox/reports') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:root 'sandbox/reports/run.json') -Value '{}'
        $script:made = Join-Path $tests 'made.ps1'
        Mock Invoke-PSMutationBaseline {
            Set-Content -LiteralPath $script:made -Value '# made by a test'
            @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} }
        }
        if ($Stop) { Mock Invoke-PSMutationLoop { throw 'stopped' } }
        try { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null }
        catch { $_.Exception.Message | Should-Be 'stopped' }
        Test-Path -LiteralPath $script:made | Should-BeTrue
        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $doc.mode | Should-Be ($Stop ? 'Partial' : $null)
        $doc.otherFiles.file | Should-Be 'tests/helper.ps1'
    }

    It 'takes a folder that tests names for the test files in it' {
        # As one file it has no length and no statement to refuse, and its test files would be scripts that may
        # not change: then no test could be added before a merge.
        $tests = Join-Path $script:root 'sandbox/tests'
        New-Item -ItemType Directory -Path $tests -Force | Out-Null
        foreach ($f in 'b.Tests.ps1', 'helper.ps1') { Set-Content -LiteralPath (Join-Path $tests $f) -Value '# twelve' -NoNewline }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg.tests.'src/a.ps1' = @('tests')
        $config = Join-Path $script:root "folder-$([System.Guid]::NewGuid().ToString('N')).json"
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $config -Encoding utf8
        Invoke-PSMutation -ConfigFile $config -SourceRoot $script:root -Quiet | Out-Null
        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $doc.testFiles.PSObject.Properties.Name | Should-BeCollection @('tests/a.Tests.ps1', 'tests/b.Tests.ps1') -IgnoreOrder
        $doc.testFiles.'tests/b.Tests.ps1' | Should-Be 8
        $doc.otherFiles.file | Should-Be 'tests/helper.ps1'
        Should-Invoke Get-PSMutationReloadFault -Exactly 1 -ParameterFilter {
            (($TestFiles | Split-Path -Leaf | Sort-Object) -join ' ') -eq 'a.Tests.ps1 b.Tests.ps1'
        }
    }

    It 'writes the ORDINARY report when a run legitimately evaluates nothing' {
        # The case a naive "did we get any rows" check would misread. A config whose files
        # contribute no covered candidates completes normally and must produce a full report
        # with a score, not a partial one -- so the flag is "did the loop return", never "is
        # the sink empty".
        # The comma is load-bearing and the real function has it for the same reason: a
        # PowerShell function returning an empty collection unrolls it to NOTHING, so a mock
        # written `@()` hands back $null and tests a shape the loop cannot produce. That is
        # #158 in miniature.
        Mock Invoke-PSMutationLoop { , @() }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null

        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        Should-BeNull -Actual $doc.mode -Because 'a completed run is a full report however few mutants it had'
        $doc.PSObject.Properties.Name | Should-ContainCollection 'mutationScore'
    }

    It 'calls its killer lists complete only when its own rows and the carried ones are: <Record>, <Carried>' -ForEach @(
        @{ Record = $true; Carried = $true; Expected = $true }
        @{ Record = $true; Carried = $false; Expected = $false }
        @{ Record = $false; Carried = $true; Expected = $false }
    ) {
        # A run resumed with recordAllKillers on, from one that ran with it off, holds truncated rows.
        $script:carriedComplete = $Carried
        Mock Get-PSMutationResumeState {
            [pscustomobject]@{ IsResume = $false; Candidates = $Candidates; PriorRows = @(); KillersComplete = $script:carriedComplete; Lines = @() }
        }
        Mock Invoke-PSMutationLoop { , @() }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName recordAllKillers -NotePropertyValue $Record -Force
        $config = Join-Path $script:root "killers-$([System.Guid]::NewGuid().ToString('N')).json"
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $config -Encoding utf8
        Invoke-PSMutation -ConfigFile $config -SourceRoot $script:root -Quiet | Out-Null
        (Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json).killersComplete | Should-Be $Expected
    }

    It 'does not even REACH the partial writer when the run completes' {
        # Asserted on the call, not on the file, and the difference is why this test exists.
        # The full report is written straight after the loop and OVERWRITES whatever the
        # interrupted path left, so a partial written by mistake on the success path is
        # invisible on disk -- measured: forcing the completion flag false leaves every
        # file-based assertion above passing.
        Mock Write-PSMutationPartialReport { 'unused' }
        Mock Invoke-PSMutationLoop { , @() }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Write-PSMutationPartialReport -Exactly 0
    }

    It 'says it was interrupted even under -Quiet' {
        # -Quiet exists so a CI log is not filled with progress lines. This is not progress:
        # it is the only notice that a file was written somewhere, in the one situation where
        # nobody is watching a return value because the run is being torn down. Silenced, the
        # partial report is a file nobody is told about.
        Mock Invoke-PSMutationLoop { $Sink.Add([pscustomobject]@{ Id = 'm1'; Status = 'Killed' }); throw 'interrupted' }
        Mock Write-PSMutationOutput { }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        # Both halves in one filter, because either alone passes for the wrong reason: the text
        # alone is satisfied by a call that -Quiet then swallows, and the flag alone is satisfied
        # by any of the several other unsilenced writes this run makes.
        Should-Invoke Write-PSMutationOutput -Times 1 -ParameterFilter {
            $Quiet -eq $false -and (($Lines | ForEach-Object { $_.Text }) -join ' ') -like '*PARTIAL report*'
        }
    }

    It 'ignores the survivor baseline entirely when the config names none' {
        # The default. Presence of the key is the switch, so an ordinary config must not acquire
        # a new way to fail -- nor a new file on disk.
        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 1; Function = 'F'; File = 'src/a.ps1'
                    Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Survived'; KilledBy = @() }) }
        # Asserted on the CALL, not only on the absence of a file. Forcing the "is a baseline
        # configured" guard true leaves no file behind either -- there is nothing to write -- so a
        # file-based assertion alone passes for a run that read and evaluated a baseline it was
        # never given.
        Mock Get-PSMutationSurvivorBaselineFault { @() }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        $r.FailureReason | Should-Be 'None'
        Should-BeFalse -Actual (Test-Path (Join-Path $script:root '.psmutant-survivors.json'))
        Should-Invoke Get-PSMutationSurvivorBaselineFault -Exactly 0
    }

    It 'treats a configured baseline that does not exist yet as empty, not as unreadable' {
        # The ordinary FIRST run, before -UpdateBaseline has written anything. It must report the
        # survivors as new rather than failing to read a file nobody has created.
        script:UseBaselineConfig
        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 1; Function = 'F'; File = 'src/a.ps1'
                    Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Survived'; KilledBy = @() }) }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        $r.FailureReason | Should-Be 'SurvivorBaseline'
    }

    It 'says why it failed even under -Quiet' {
        # -Quiet silences the progress log; a finding is not log. The faults name the mutants a
        # reader has to act on, and in CI this is the only place they appear.
        script:UseBaselineConfig
        '{ "schemaVersion": 1, "survivors": {} }' | Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8
        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 1; Function = 'F'; File = 'src/a.ps1'
                    Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Survived'; KilledBy = @() }) }
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Write-PSMutationOutput -Times 1 -ParameterFilter {
            $Quiet -eq $false -and (($Lines | ForEach-Object { $_.Text }) -join ' ') -like '*NEW survivor*'
        }
    }

    It 'writes the baseline under -UpdateBaseline, even on a run with survivors' {
        # PHPStan's stance for --generate-baseline: accepting today's mess on a codebase that is
        # already red is the whole use case, and refusing would make the first run impossible.
        script:UseBaselineConfig
        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 1; Function = 'F'; File = 'src/a.ps1'
                    Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Survived'; KilledBy = @() }) }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -UpdateBaseline
        $r.ExitCode | Should-Be 0
        $doc = Get-Content (Join-Path $script:root 'baseline.json') -Raw | ConvertFrom-Json
        @($doc.survivors.PSObject.Properties.Name) | Should-BeCollection @('src/a.ps1:F:d')
    }

    It 'passes when every survivor is recorded, and fails when one is not' {
        # The two halves in one test because the second is only meaningful against the first:
        # a gate that failed on everything would satisfy the failing half on its own.
        script:UseBaselineConfig
        '{ "schemaVersion": 1, "survivors": { "src/a.ps1:F:d": "" } }' |
            Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8

        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 1; Function = 'F'; File = 'src/a.ps1'
                    Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Survived'; KilledBy = @() }) }
        (Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet).FailureReason |
            Should-Be 'None'

        Mock Invoke-PSMutationLoop { , @([pscustomobject]@{ Id = 2; Function = 'G'; File = 'src/a.ps1'
                    Line = 2; Operator = 'BinaryOperator'; Description = 'new'; Status = 'Survived'; KilledBy = @() }) }
        $bad = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        $bad.FailureReason | Should-Be 'SurvivorBaseline'
        $bad.ExitCode | Should-Be 1
    }

    It 'checks Pester and sweeps stale sandboxes before it starts' {
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Assert-PSMutationPester -Exactly 1
        Should-Invoke Clear-PSMutationStaleSandbox -Exactly 1
    }

    It 'refuses the temp folder before the sweep reads it' {
        # The sweep fails on an unclosed bracket itself, with an error that does not name the folder.
        Mock Assert-PSMutationTempFolder { throw "refused $Path" }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage "refused $([WildcardPattern]::Escape([System.IO.Path]::GetTempPath()))"
        Should-Invoke Clear-PSMutationStaleSandbox -Exactly 0
    }

    It 'refuses the execution policy of the session before anything is copied' {
        Mock Get-ExecutionPolicy { 'AllSigned' }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage "PSMutant cannot run under the execution policy 'AllSigned'*"
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }

    It 'hands -RecheckFrom to the recheck path and never writes the full report' {
        # A partial run overwriting the baseline would destroy the survivor list it was
        # derived from and hand CI a truncated number.
        Mock Invoke-PSMutationRecheckRun { [pscustomobject]@{ Mode = 'Recheck'; Rechecked = 2 } }

        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -RecheckFrom 'prior.json' -Quiet

        $r.Mode | Should-Be 'Recheck'
        Should-Invoke Invoke-PSMutationRecheckRun -Exactly 1 -ParameterFilter { $null -ne $Exclusion.IgnoredRow }
        Should-Invoke Invoke-PSMutationLoop -Exactly 0
        Test-Path (Join-Path $script:root 'reports/run.json') | Should-BeFalse
    }

    It 'prints the banner, the baseline, the mutant count and the summary unless quiet' {
        # Four separate -not Quiet guards. Drop any one and a human sees a run that
        # looks like it did nothing. Every other test here passes -Quiet, so without
        # this the whole console layer ships unexercised.
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root } 6>&1 | Out-String
        $out | Should-BeLikeString '*PSMutant*'
        $out | Should-BeLikeString '*Baseline green*'
        $out | Should-BeLikeString '*Mutants to evaluate: 2*'
        $out | Should-BeLikeString '*Mutation score*'
    }

    It 'annotates a survivor onto the diff under a CI, even with -Quiet' {
        # The whole point of the feature, and the reason it does not forward -Quiet. CI runs
        # quiet so the log is not several hundred progress lines; suppressing the findings too
        # leaves a failed gate printing a score and nothing else, which is a backstop that
        # cannot say what failed.
        #
        # The file and line come from the mutant row, so this also proves the annotation is
        # built from Data rather than from the console text.
        Mock Get-PSMutationAnnotationHost { 'GitHub' }
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } 6>&1 | Out-String
        $out | Should-BeLikeString '*::warning file=src/a.ps1,line=2::*'
        # And only the survivor. The killed mutant has a file and a line too, so a renderer
        # that annotated every row would pass the assertion above and bury the one finding.
        $out | Should-NotBeLikeString '*line=1*'
    }

    It 'annotates in Azure DevOps syntax under Azure Pipelines' {
        # The format travels from the host check to the renderer. Without this, a call site that
        # dropped -Format would annotate in GitHub syntax everywhere, and Azure Pipelines prints
        # '::warning' as an ordinary log line nobody sees.
        Mock Get-PSMutationAnnotationHost { 'AzureDevOps' }
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } 6>&1 | Out-String
        $out | Should-BeLikeString '*##vso`[task.logissue type=warning;sourcepath=src/a.ps1;linenumber=2`]*'
        $out | Should-NotBeLikeString '*::warning*'
    }

    It 'annotates nothing when it is not running under a CI' {
        # The paired half. Without it the test above passes against a run that annotates
        # unconditionally, putting workflow-command noise in front of every developer.
        Mock Get-PSMutationAnnotationHost { $null }
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root } 6>&1 | Out-String
        $out | Should-NotBeLikeString '*::warning*'
    }

    It 'prints nothing at all with -Quiet' {
        # CI-neutral: this asserts silence, and under a real CI the annotation path speaks by
        # design. Mocked rather than cleared from $env:, which is shared with every other file.
        Mock Get-PSMutationAnnotationHost { $null }
        # Every one of the four guards is named, not just the banner and the summary:
        # a guard that stopped honouring -Quiet would otherwise ship unnoticed.
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } 6>&1 | Out-String
        $out | Should-NotBeLikeString '*PSMutant*'
        $out | Should-NotBeLikeString '*Baseline green*'
        $out | Should-NotBeLikeString '*Mutants to evaluate*'
        $out | Should-NotBeLikeString '*Mutation score*'
    }

    It 'defaults SourceRoot to the current directory' {
        Push-Location $script:root
        try {
            (Invoke-PSMutation -ConfigFile $script:configFile -Quiet).Total | Should-Be 2
        }
        finally { Pop-Location }
    }

    It 'refuses to mutate against a red baseline' {
        # Every mutant would "die" for the reason the suite was already failing, and the
        # run would report a perfect score that means nothing.
        Mock Invoke-PSMutationBaseline { @{ Passed = $false; DurationSeconds = 1.0; CoveredLines = @{}; CoverableLines = @{} } }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage '*Baseline suite is not green*'
    }

    It 'refuses a hidden test file that is named itself, BEFORE running the baseline' {
        # The real check over a real file, so that a run which stops asking it is noticed.
        New-Item -ItemType Directory -Path (Join-Path $script:root 'src'), (Join-Path $script:root 'tests') | Out-Null
        '1' | Set-Content -LiteralPath (Join-Path $script:root 'src/a.ps1')
        $hidden = Join-Path $script:root 'tests/.a.Tests.ps1'
        '1' | Set-Content -LiteralPath $hidden
        [System.IO.File]::SetAttributes($hidden, [System.IO.FileAttributes]::Hidden)
        (Get-Content -LiteralPath $script:configFile -Raw).Replace('tests/a.Tests.ps1', 'tests/.a.Tests.ps1') | Set-Content -LiteralPath $script:configFile
        Mock Get-PSMutationMissingSandboxPath { }
        Mock New-PSMutationSandbox { $script:root }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage "'tests' names hidden test files: tests/.a.Tests.ps1.*"
        Should-NotInvoke Invoke-PSMutationBaseline
    }

    It 'refuses a config path that never reached the sandbox, BEFORE running the baseline' {
        # An empty sandbox: the subtrees copied nothing the config points at, which is what a
        # consumer-shaped layout does when sandboxSubtrees still names this module's own.
        # Pester then cannot resolve the coverage paths, the baseline comes back not-green,
        # and the run used to say "Baseline suite is not green - fix the tests before
        # mutating." The suite is green. That message sends the reader to debug the wrong
        # files, and it is the config that is wrong.
        Mock New-PSMutationSandbox { Join-Path $script:root 'emptysandbox' }
        # A baseline that WOULD pass, so a failure here cannot be blamed on the suite: this
        # asserts the check runs first, not merely that something threw.
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } |
            Should-Throw -ExceptionMessage '*sandboxSubtrees*'
        # And it never got as far as the baseline.
        Should-NotInvoke Invoke-PSMutationBaseline
    }

    It 'says which mutate files will run the whole suite, before the loop starts' {
        # Through the real entry point, and BEFORE the loop, because the cost it names is paid
        # on every mutant that follows -- afterwards it is an explanation, not a warning.
        Mock Get-PSMutationSandboxPlan {
            $sb = Join-Path $script:root 'sandbox'
            @{
                Mutate      = @((Join-Path $sb 'src/a.ps1'))
                TestsByFile = @{}      # no entry for a.ps1 -- the fallback fires
                AllTests    = @((Join-Path $sb 'tests/a.Tests.ps1'))
            }
        }
        $out = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root 6>&1
        ($out -join "`n") | Should-MatchString 'no tests entry'
    }

    It 'says nothing about the fallback when every mutate file is mapped' {
        # The kept half. Without it, a line printed unconditionally would pass the test above
        # and put a warning on every correct config.
        $out = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root 6>&1
        ($out -join "`n") | Should-NotMatchString 'no tests entry'
    }

    It 'sizes each file''s deadline from the check''s timing, and records the largest (#253)' {
        # 10s for x.ps1's suite, factor 4, one worker: 40s. The run-wide deadline here is the 15s
        # floor, so the report's perMutantTimeoutSeconds moving to 40 is this wiring and nothing else.
        Mock Assert-PSMutationWorkerGreen { @{ 'x.ps1' = 10.0; 'y.ps1' = 0.1 } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationLoop -Exactly 1 -ParameterFilter {
            $TimeoutByFile['x.ps1'] -eq 40 -and $TimeoutByFile['y.ps1'] -eq 15 -and $TimeoutSeconds -eq 15 -and
            # The limit of the whole run follows the longest one: 2 + 2 mutants x 40 x 3.
            $DeadlineSeconds -eq 242 -and $DeadlineGrows
        }
        (Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json).durations.perMutantTimeoutSeconds |
            Should-Be 40
    }

    It 'multiplies the deadline from the solo baseline by the workers, and not one that was measured in them (#310)' {
        # Two workers. The 2s baseline ran alone: max(15, 2 x 4 x 2) = 16. x.ps1's 10s ran in both
        # workers at once, so the load is in it already: 10 x 4 = 40, where 0.9.0 gave 80.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName workers -NotePropertyValue 2
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Mock New-PSMutationWorkerSandbox { @(Join-Path $script:root 'sandbox-1') }
        Mock Assert-PSMutationWorkerGreen { @{ 'x.ps1' = 10.0 } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationLoop -Exactly 1 -ParameterFilter { $TimeoutByFile['x.ps1'] -eq 40 -and $TimeoutSeconds -eq 16 }
    }

    It 'takes the longer limit for the whole run when the files have shorter ones, and lets one of the config stand' {
        # Factor 4: 10s in the baseline gives 40, 0.1s in a worker the floor of 15. 10 + 2 x 40 x 3 = 250.
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 10.0; WallSeconds = 10.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Assert-PSMutationWorkerGreen { @{ 'x.ps1' = 0.1 } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationLoop -Exactly 1 -ParameterFilter { $DeadlineSeconds -eq 250 -and $DeadlineGrows }
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName runTimeoutSeconds -NotePropertyValue 0
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationLoop -Exactly 1 -ParameterFilter { $DeadlineSeconds -eq 0 -and -not $DeadlineGrows }
    }

    It 'passes the resolved operator list and timeout down to the mutation loop' {
        # The orchestrator is wiring, so what can break here is a crossed wire: the
        # right values computed and then handed to the wrong parameter.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        # A 2.0s baseline times the default factor of 4 is under the 15s floor.
        Should-Invoke Invoke-PSMutationLoop -Exactly 1 -ParameterFilter { $TimeoutSeconds -eq 15 }
        Should-Invoke Select-PSMutationCandidate -Exactly 1 -ParameterFilter {
            @($Operators).Count -eq 1 -and $Operators -contains 'BinaryOperator'
        }
        # The config sets no ignoreCalls, so the logging commands (#263).
        Should-Invoke Select-PSMutationCandidate -Exactly 1 -ParameterFilter {
            @($IgnoreCall).Count -eq 5 -and $IgnoreCall -contains 'Write-Verbose'
        }
    }
}

Describe 'Invoke-PSMutation -ListOnly' {
    BeforeEach {
        # Do not annotate. Said as a mock rather than by clearing $env:GITHUB_ACTIONS, which every
        # runspace in the process shares -- see this file's header. An It that wants the annotation
        # path mocks it back to $true and overrides this one.
        Mock Get-PSMutationAnnotationHost { $null }
        $script:root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        $script:configFile = Join-Path $script:root 'psmutant.json'

        function script:WriteListConfig {
            param([bool]$Covered)
            $c = [ordered]@{
                mutate     = @('src/a.ps1')
                tests      = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
                operators  = @('BinaryOperator')
                thresholds = @{ high = 85; low = 70; break = $null }
                reportPath = 'reports/run.json'
            }
            # Written EXPLICITLY in both directions. coveredLinesOnly defaults to TRUE, so
            # omitting the key is the covered case, not the uncovered one -- a fixture that
            # left it out would prove the cheap path against a config that does not take it.
            $c['coveredLinesOnly'] = $Covered
            $c | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        }
        WriteListConfig -Covered $false

        Mock Assert-PSMutationPester { }
        Mock Clear-PSMutationStaleSandbox { }
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'tests/a.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        Mock Get-PSMutationSourceHashMap { @{ 'src/a.ps1' = 'hash' } }
        Mock Select-PSMutationCandidate {
            [pscustomobject]@{
                Candidates = @('cand-1', 'cand-2')
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @(
                    [pscustomobject]@{ File = (Join-Path $script:root 'sandbox/src/a.ps1'); Produced = 2; Kept = 2
                        ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 2; Kept = 2 } }
                    }
                    [pscustomobject]@{ File = (Join-Path $script:root 'sandbox/src/empty.ps1'); Produced = 0; Kept = 0
                        ByOperator = [ordered]@{}
                    }
                )
            }
        }
        Mock Invoke-PSMutationLoop { , @() }
    }

    It 'evaluates nothing and returns the list shape' {
        # The whole promise of the mode. A preview that started the loop would be a slower run,
        # not a preview.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet
        $r.Mode | Should-Be 'List'
        $r.ExitCode | Should-Be 0
        Should-Invoke Invoke-PSMutationLoop -Exactly 0
    }

    It 'writes no report' {
        # A preview measures nothing, so it must not overwrite the artifact a real run left --
        # the convention -RecheckFrom already established.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet | Out-Null
        Test-Path (Join-Path $script:root 'reports/run.json') | Should-BeFalse
    }

    It 'does not run the baseline suite when there is no coverage filter to satisfy' {
        # The cost claim in the help. With coveredLinesOnly off nothing downstream reads a
        # duration or a covered line, so a suite run would buy nothing.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationBaseline -Exactly 0
    }

    It 'DOES run it when the config filters on coverage' {
        # The filter is part of what would actually be mutated. Skipping it would answer a
        # different question than the run does -- confidently, and low.
        WriteListConfig -Covered $true
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1
        $r.BaselineMeasured | Should-BeTrue
    }

    It 'says so when the counts are an upper bound rather than a filtered set' {
        WriteListConfig -Covered $true
        (Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet).BaselineMeasured | Should-BeTrue
        WriteListConfig -Covered $false
        (Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet).BaselineMeasured | Should-BeFalse
    }

    It 'names the file that produced no candidate, with a repo-relative path' {
        # Both halves. The set is the point of the mode; the path is what makes it usable --
        # the rows come out of a temp sandbox whose name changes every run.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet
        $r.FilesWithNoCandidate | Should-Be 'src/empty.ps1'
    }

    It 'removes the sandbox' {
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet | Out-Null
        Should-Invoke Remove-PSMutationSandbox -Exactly 1
    }

    It 'never claims a green baseline it did not measure' {
        # The guard on the "Baseline green in 0.0s (per-mutant timeout 15s)" line. Forced true it
        # prints for a preview that ran no suite -- a statement about a measurement nobody took,
        # in the one mode that takes none, with a duration and a budget to make it convincing.
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'Baseline green' }
        # And the preview's own lines DID reach the renderer, so the assertion above is not
        # passing because nothing was rendered at all.
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -match 'mutant set preview' }
    }

    It 'reports the green baseline on a run that DID measure' {
        # The true arm, so the guard is pinned in both directions rather than only against a
        # false claim -- a condition forced to $false would otherwise silence a real run.
        Mock Write-PSMutationOutput { }
        Mock Invoke-PSMutationLoop { , @() }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -match 'Baseline green' }
    }

    It 'refuses a switch that acts on verdicts, before building anything' -ForEach @(
        @{ Extra = @{ UpdateBaseline = $true }; Named = 'UpdateBaseline' }
        @{ Extra = @{ MergeIntoBaseline = $true }; Named = 'MergeIntoBaseline' }
        @{ Extra = @{ RecheckFrom = './prior.json' }; Named = 'RecheckFrom' }
    ) {
        # BEFORE the sandbox: the answer needs nothing a tree copy could tell us, and a
        # refusal that first copies a repository is a slower way to say no.
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ListOnly -Quiet @Extra } |
            Should-Throw -ExceptionMessage "*$Named*"
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }
}

Describe 'Invoke-PSMutation pipeline binding' {
    BeforeEach {
        # Do not annotate. Said as a mock rather than by clearing $env:GITHUB_ACTIONS, which every
        # runspace in the process shares -- see this file's header. An It that wants the annotation
        # path mocks it back to $true and overrides this one.
        Mock Get-PSMutationAnnotationHost { $null }
        $script:root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        foreach ($n in 'one', 'two') {
            $cfg = Join-Path $script:root "$n.json"
            [ordered]@{
                mutate     = @('src/a.ps1')
                tests      = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
                operators  = @('BinaryOperator')
                thresholds = @{ high = 85; low = 70; break = $null }
                reportPath = "reports/$n.json"
            } | ConvertTo-Json -Depth 6 | Set-Content $cfg -Encoding utf8
        }

        Mock Assert-PSMutationPester { }
        Mock Clear-PSMutationStaleSandbox { }
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'tests/a.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        Mock Get-PSMutationSourceHashMap { @{ 'src/a.ps1' = 'hash' } }
        Mock Select-PSMutationCandidate {
            [pscustomobject]@{
                Candidates = @('cand-1')
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @([pscustomobject]@{ File = 'src/a.ps1'; Produced = 1; Kept = 1
                        ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 1; Kept = 1 } }
                    })
            }
        }
        Mock Invoke-PSMutationLoop {
            , @([pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'
                    Description = 'd'; Status = 'Killed'
                })
        }
    }

    It 'runs once per config piped by VALUE, and returns one result each' {
        # The monorepo case the issue names. Two objects out, not one -- a `process` block that
        # was written as `end` would run only the last config and return a single result.
        $r = @((Join-Path $script:root 'one.json'), (Join-Path $script:root 'two.json')) |
            Invoke-PSMutation -SourceRoot $script:root -Quiet
        @($r).Count | Should-Be 2
        # And each wrote its OWN report, which is what makes them independent runs rather than
        # one run reported twice.
        Test-Path (Join-Path $script:root 'reports/one.json') | Should-BeTrue
        Test-Path (Join-Path $script:root 'reports/two.json') | Should-BeTrue
    }

    It 'binds ConfigFile and SourceRoot from an object by PROPERTY NAME' {
        # The ordinary shape once anything upstream is building or filtering objects. Binding by
        # coercion would reach ConfigFile through ToString() and leave SourceRoot defaulted.
        $r = [pscustomobject]@{ ConfigFile = (Join-Path $script:root 'one.json'); SourceRoot = $script:root } |
            Invoke-PSMutation -Quiet
        @($r).Count | Should-Be 1
        $r.Total | Should-Be 1
    }

    It 'binds SourceRoot from FullName, so a directory object means "mutate this"' {
        $r = Get-Item $script:root | Invoke-PSMutation -ConfigFile (Join-Path $script:root 'one.json') -Quiet
        @($r).Count | Should-Be 1
    }

    It 'refuses a FILE as SourceRoot before building anything' {
        # Piping files binds -ConfigFile by value AND -SourceRoot from the same object's
        # FullName, so this is the shape a caller reaches by accident. Refused at the source
        # rather than several steps later by the sandbox check, whose message names a temp
        # directory the reader has never seen.
        { Invoke-PSMutation -ConfigFile (Join-Path $script:root 'one.json') `
                -SourceRoot (Join-Path $script:root 'one.json') -Quiet } |
            Should-Throw -ExceptionMessage '*is a file, not a directory*'
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }
}

Describe 'Invoke-PSMutation -ChangedFile' {
    BeforeEach {
        # Do not annotate. Said as a mock rather than by clearing $env:GITHUB_ACTIONS, which every
        # runspace in the process shares -- see this file's header. An It that wants the annotation
        # path mocks it back to $true and overrides this one.
        Mock Get-PSMutationAnnotationHost { $null }
        $script:root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        $script:configFile = Join-Path $script:root 'psmutant.json'
        [ordered]@{
            mutate           = @('src/a.ps1', 'src/b.ps1')
            tests            = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            operators        = @('BinaryOperator')
            coveredLinesOnly = $true
            thresholds       = @{ high = 85; low = 70; break = 50 }
            reportPath       = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8

        Mock Assert-PSMutationPester { }
        Mock Clear-PSMutationStaleSandbox { }
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'src/b.ps1', 'tests/a.Tests.ps1', 'tests/b.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        Mock Get-PSMutationSourceHashMap { @{ 'src/a.ps1' = 'hash' } }
        # Returns one candidate per mutate file it is GIVEN, so the scoped set is visible in the
        # counts rather than only in a Should-Invoke filter.
        Mock Select-PSMutationCandidate {
            $rows = foreach ($f in $MutateFiles) {
                [pscustomobject]@{ File = $f; Produced = 1; Kept = 1
                    ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 1; Kept = 1 } }
                }
            }
            [pscustomobject]@{
                Candidates = @($MutateFiles | ForEach-Object { "cand-$_" })
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @($rows)
            }
        }
        Mock Invoke-PSMutationLoop {
            , @($Candidates | ForEach-Object {
                    [pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'
                        Description = 'd'; Status = 'Killed'
                    }
                })
        }
    }

    It 'mutates only the changed file, not the whole mutate list' {
        # The count is the observable half of the scoping. Unscoped this fixture yields two.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') -Quiet
        $r.Total | Should-Be 1
        $r.Mode | Should-Be 'Changed'
    }

    It 'mutates a file whose name git quoted, and records the name it has on disk' {
        # Unread, the quoted name matches nothing and the run passes over the file. \141 is an a:
        # escaped as git escapes a letter outside ASCII, which this file cannot hold.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('"src/\141.ps1"') -Quiet
        $r.Total | Should-Be 1
        $r.ChangedFiles | Should-BeCollection @('src/a.ps1')
    }

    It 'mutates a file git named from the repository root, when the source root is a folder in it' {
        # Matched against the source root alone, the name selects nothing and the run passes.
        $package = Split-Path -Leaf $script:root
        $git = Join-Path $TestDrive '.git'
        New-Item -ItemType Directory -Path $git | Out-Null
        try {
            $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet `
                -ChangedFile @("$package/src/a.ps1", 'other/src/b.ps1') -ChangedLine @{ "$package/src/a.ps1" = @(1) }
        } finally { Remove-Item -LiteralPath $git -Force }
        $r.Total | Should-Be 1
    }

    It 'finds a file git named from the repository root, when the source root is on a PowerShell drive' {
        # The folders above such a path are those of the drive, so the name selected nothing.
        $drive = 'psm' + [System.Guid]::NewGuid().ToString('N')
        $package = Split-Path -Leaf $script:root
        $git = Join-Path $TestDrive '.git'
        New-Item -ItemType Directory -Path $git | Out-Null
        New-PSDrive -Name $drive -PSProvider FileSystem -Root $script:root | Out-Null
        try {
            $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot "${drive}:/" -Quiet `
                -ChangedFile @("$package/src/a.ps1") -ChangedLine @{ "$package/src/a.ps1" = 1 }
        } finally {
            Remove-PSDrive -Name $drive
            Remove-Item -LiteralPath $git -Force
        }
        $r.Total | Should-Be 1
    }

    It 'records a Windows path in quotes as the file it names, and names the entries that are no file' {
        # Read as git means it, the \a in it is a control character.
        New-Item -ItemType Directory -Path (Join-Path $script:root 'src') | Out-Null
        '1' | Set-Content -LiteralPath (Join-Path $script:root 'src/a.ps1')
        $out = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ChangedFile @('"src\a.ps1"', 'gone.md') 6>&1
        $r = @($out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[0]
        $r.Total | Should-Be 1
        $r.ChangedFiles | Should-BeCollection @('src\a.ps1', 'gone.md')
        @($out | Where-Object { "$_" -like '*names no file on disk*for: gone.md.*' }).Count | Should-Be 1
    }

    It 'names no entry when every one is a file, and one that is not with -Quiet too' {
        New-Item -ItemType Directory -Path (Join-Path $script:root 'src') | Out-Null
        '1' | Set-Content -LiteralPath (Join-Path $script:root 'src/a.ps1')
        $run = @{ ConfigFile = $script:configFile; SourceRoot = $script:root }
        $out = @(Invoke-PSMutation @run -ChangedFile @('src/a.ps1') 6>&1)
        @($out | Where-Object { "$_" -like '*names no file on disk*' }).Count | Should-Be 0
        @($out | Where-Object { "$_" -like '*SCOPED run*' }).Count | Should-Be 1
        $quiet = @(Invoke-PSMutation @run -ChangedFile @('src/a.ps1', 'gone.md') -Quiet 6>&1)
        @($quiet | Where-Object { "$_" -like '*names no file on disk*for: gone.md.*' }).Count | Should-Be 1
        @($quiet | Where-Object { "$_" -like '*SCOPED run*' }).Count | Should-Be 0
    }

    It 'mutates everything when -ChangedFile is omitted' {
        # The other arm, so the scoping cannot pass by the fixture only ever producing one.
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet
        $r.Total | Should-Be 2
        $r.Mode | Should-Be 'Full'
        $null -eq $r.ChangedFiles | Should-BeTrue
    }

    It 'writes to the scoped report path and leaves the project one alone' {
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') -Quiet | Out-Null
        Test-Path (Join-Path $script:root 'reports/run.changed.json') | Should-BeTrue
        Test-Path (Join-Path $script:root 'reports/run.json') | Should-BeFalse
    }

    It 'writes a scoped SARIF log beside the project one, never over it' {
        # Uploaded under the project's name, a log of two files' survivors closes every alert in
        # every other file.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName sarifPath -NotePropertyValue 'reports/run.sarif'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') -Quiet | Out-Null
        Test-Path (Join-Path $script:root 'reports/run.changed.sarif') | Should-BeTrue
        Test-Path (Join-Path $script:root 'reports/run.sarif') | Should-BeFalse
    }

    It 'refuses an empty list, and does not refuse an omitted one' {
        # The pair. $null and @() are indistinguishable once bound to [string[]], so the question
        # is asked of $PSBoundParameters -- and forcing that guard either way has to be visible.
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ChangedFile @() -Quiet } |
            Should-Throw -ExceptionMessage '*empty list*'
        # No Should-NotThrow in this assertion family, so the outcome is captured as a value.
        try { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null; $ran = $true }
        catch { $ran = $false }
        $ran | Should-BeTrue
    }

    It 'says on the console that the run was scoped' {
        # A passing gate is otherwise silent about having measured part of the tree, and a number
        # over part of a tree that nobody knows is partial is the one to worry about.
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') | Out-Null
        # The name of the report, without its folder.
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -match 'SCOPED run.* goes to run\.changed\.json' }
    }

    It 'says nothing about scope on a whole-tree run' {
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'SCOPED run' }
    }

    It 'passes a pull request that touched no mutable file, and says so' {
        # 0 of 0 under break=50. Both halves: the verdict, and the line that explains it.
        Mock Write-PSMutationOutput { }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('README.md')
        $r.ExitCode | Should-Be 0
        $r.Total | Should-Be 0
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -match 'nothing to mutate' }
    }

    It 'instruments coverage for a single changed file' {
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') -Quiet | Out-Null
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1 -ParameterFilter { $Coverage }
    }

    It 'still fails a scoped run whose score is below the threshold' {
        # The empty-scope pass must not leak into an ordinary scoped run. `-or` in place of `-and`
        # makes every scoped run look empty, so a pull request with surviving mutants passes.
        Mock Invoke-PSMutationLoop {
            , @([pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'
                    Description = 'd'; Status = 'Survived'
                })
        }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') -Quiet
        $r.Score | Should-Be 0
        $r.ExitCode | Should-Be 1
        $r.FailureReason | Should-Be 'BelowThreshold'
    }

    It 'does not claim there was nothing to mutate when there was' {
        # The notice's false arm. Forced true it tells a reviewer their pull request touched no
        # mutable file, over a run that just evaluated one.
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1') | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'nothing to mutate' }
    }

    It 'does not call an accepted survivor fixed in a file the run left out, and does on a whole run' {
        # The scope has to reach the survivor baseline, and it must not on a whole-tree run: there
        # b.ps1 WAS mutated and its entry matches no survivor, which is the ratchet's own finding.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'baseline.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        '{ "schemaVersion": 1, "survivors": { "src/b.ps1:G:d": "" } }' |
            Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8
        (Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
                -ChangedFile @('src/a.ps1') -Quiet).FailureReason | Should-Be 'None'
        (Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet).FailureReason |
            Should-Be 'SurvivorBaseline'
    }

    It 'judges an accepted survivor of a file that mutate spells <Spelling>' -ForEach @(
        @{ Spelling = './src/a.ps1' }
        @{ Spelling = 'src\a.ps1' }
        @{ Spelling = 'src/../src/a.ps1' }
    ) {
        # The baseline and the mutant rows say src/a.ps1 whatever the config says. Compared with the
        # config's spelling, the accepted survivor is reported as a file dropped from `mutate`; and
        # with only that comparison corrected, a scoped run takes the file for one it left out and
        # passes over a survivor that somebody killed.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg.mutate = @($Spelling, 'src/b.ps1')
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'baseline.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        '{ "schemaVersion": 1, "survivors": { "src/a.ps1:F:d": "" } }' |
            Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8
        $run = @{ ConfigFile = $script:configFile; SourceRoot = $script:root }
        Mock Write-PSMutationOutput { }

        # Killed: the ratchet's own finding, on a whole run and on a scoped one.
        (Invoke-PSMutation @run).FailureReason | Should-Be 'SurvivorBaseline'
        (Invoke-PSMutation @run -ChangedFile @('src/a.ps1')).FailureReason | Should-Be 'SurvivorBaseline'
        Should-Invoke Write-PSMutationOutput -Exactly 2 -ParameterFilter { $Lines.Text -match 'no longer survives' }
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'no longer in mutate' }

        # Still surviving, beside a kill that keeps the score over the threshold: accepted.
        Mock Invoke-PSMutationLoop {
            , @(foreach ($status in 'Survived', 'Killed') {
                    [pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Function = 'F'; Line = 1; Operator = 'BinaryOperator'
                        Description = $status -eq 'Survived' ? 'd' : 'e'; Status = $status
                    }
                })
        }
        (Invoke-PSMutation @run).FailureReason | Should-Be 'None'
        (Invoke-PSMutation @run -ChangedFile @('src/a.ps1')).FailureReason | Should-Be 'None'
    }

    It 'calls a stale declaration stale on a scoped run when mutate spells its file <Spelling>' -ForEach @(
        @{ Spelling = './src/a.ps1' }
        @{ Spelling = 'src\a.ps1' }
    ) {
        # A declaration has to say src/a.ps1 to match a mutant. Compared with the config's spelling
        # it looks like one about a file outside the scope, and is skipped without a word.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg.mutate = @($Spelling, 'src/b.ps1')
        $cfg | Add-Member -NotePropertyName equivalents -NotePropertyValue ([pscustomobject]@{
                'src/a.ps1:F:gone' = 'about a mutant that does not exist'
                'src/b.ps1:G:gone' = 'about a file this run leaves out'
            })
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ChangedFile @('src/a.ps1') -Quiet -ErrorAction Stop
        $r.FailureReason | Should-Be 'StaleEquivalents'
        @($r.StaleEquivalents).Count | Should-Be 1
        @($r.StaleEquivalents)[0] | Should-BeLikeString 'src/a.ps1:F:gone*'
    }

    It 'prints no fixed survivor on a run that touched no mutable file' {
        # Such a run passes whatever the baseline says, so only the console shows the difference: a
        # red line per accepted survivor above a pass.
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'baseline.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        '{ "schemaVersion": 1, "survivors": { "src/b.ps1:G:d": "" } }' |
            Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ChangedFile @('README.md') | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -match 'nothing to mutate' }
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'no longer survives' }
    }

    It 'runs no test when the scope matched nothing, and passes' {
        # A pull request that changes only documentation. The tests of the project are checked elsewhere.
        Mock Invoke-PSMutationBaseline { throw 'a test ran' }
        Mock Write-PSMutationOutput { }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -ChangedFile @('README.md') -Quiet
        $r.ExitCode | Should-Be 0
        Should-Invoke Write-PSMutationOutput -Exactly 0 -ParameterFilter { $Lines.Text -match 'Baseline green' }
    }

    It 'runs only the tests of the files that a recheck still has survivors in' {
        Mock Invoke-PSMutationRecheckRun { }
        Mock Get-PSMutationRecheckFile { , [string[]]@($Mutate | Where-Object { $_ -like '*b.ps1' }) }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -RecheckFrom 'prior.json' -Quiet | Out-Null
        Should-Invoke Get-PSMutationRecheckFile -Exactly 1 -ParameterFilter { $RecheckFrom -eq 'prior.json' }
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1 -ParameterFilter { $TestPath.Count -eq 1 -and $TestPath[0] -like '*b.Tests.ps1' -and -not $Coverage }
    }

    It 'hands the selection the changed lines of each mutated file, by its sandbox path' {
        # src/b.ps1 has no key and tests/a.Tests.ps1 is not in mutate: neither gets a filter.
        $script:sawLines = $null
        Mock Select-PSMutationCandidate {
            $script:sawLines = $ChangedLines
            [pscustomobject]@{
                Candidates = @($MutateFiles | ForEach-Object { "cand-$_" })
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @($MutateFiles | ForEach-Object { [pscustomobject]@{ File = $_; Produced = 1; Kept = 1; Unchanged = 3; ByOperator = [ordered]@{} } })
            }
        }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet `
            -ChangedFile @('src/a.ps1', 'src/b.ps1', 'tests/a.Tests.ps1') `
            -ChangedLine @{ 'src/a.ps1' = @(4, 2); 'tests/a.Tests.ps1' = @(1) } | Out-Null
        $a = [System.IO.Path]::GetFullPath((Join-Path $script:root 'sandbox/src/a.ps1'))
        @($script:sawLines.Keys) | Should-BeCollection @($a)
        @($script:sawLines[$a] | Sort-Object) | Should-BeCollection @(2, 4)
        $doc = Get-Content (Join-Path $script:root 'reports/run.changed.json') -Raw | ConvertFrom-Json
        @($doc.changedLines.PSObject.Properties.Name) | Should-BeCollection @('src/a.ps1')
        ($doc.changedLines.'src/a.ps1' -join ',') | Should-Be '2,4'
        $doc.skippedAsUnchanged | Should-Be 6
    }

    It 'hands the stale check the mutants the line filter took out, named as the report names files' {
        $script:sawUnexamined = 'not called'
        Mock Select-PSMutationCandidate {
            $out = [pscustomobject]@{ File = (Join-Path $script:root 'sandbox/src/a.ps1'); Function = 'Get-A'; Line = 9; Description = 'x -> y' }
            [pscustomobject]@{
                Candidates = @('cand-1')
                Unchanged  = @($out)
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @([pscustomobject]@{ File = $MutateFiles[0]; Produced = 1; Kept = 1; Unchanged = 1; ByOperator = [ordered]@{} })
            }
        }
        Mock Get-PSMutationDeclarationCoverageFault { $script:sawUnexamined = $Unexamined; @() }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet `
            -ChangedFile @('src/a.ps1') -ChangedLine @{ 'src/a.ps1' = @(2) } | Out-Null
        @($script:sawUnexamined).Count | Should-Be 1
        "$($script:sawUnexamined[0].File)|$($script:sawUnexamined[0].Function)|$($script:sawUnexamined[0].Line)|$($script:sawUnexamined[0].Description)" |
            Should-Be 'src/a.ps1|Get-A|9|x -> y'
    }

    It 'tells the baseline check which mutants the coverage filter and ignoreCalls took out' {
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'baseline.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        '{ "schemaVersion": 1, "survivors": { "src/a.ps1:Get-A:x -> y": "", "src/a.ps1:Get-B:x -> y": "" } }' |
            Set-Content (Join-Path $script:root 'baseline.json') -Encoding utf8
        Mock Select-PSMutationCandidate {
            $row = { param($Name) [pscustomobject]@{ Id = 1; File = (Join-Path $script:root 'sandbox/src/a.ps1'); Function = $Name; Line = 9; Operator = 'o'; Description = 'x -> y' } }
            [pscustomobject]@{
                Candidates  = @('cand-1')
                Unchanged   = @()
                Uncovered   = @(& $row 'Get-A')
                IgnoredCall = @(& $row 'Get-B')
                PerFile     = @([pscustomobject]@{ File = $MutateFiles[0]; Produced = 2; Kept = 1; Ignored = 1; ByOperator = [ordered]@{} })
            }
        }
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { "$($Lines.Text)" -like '*Get-A:x -> y*not evaluated: no covering test*' }
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { "$($Lines.Text)" -like '*Get-B:x -> y*not evaluated: it is inside a call*' }
    }

    It 'hands the selection no line filter, and records none, without -ChangedLine' {
        $script:sawLines = 'not called'
        Mock Select-PSMutationCandidate {
            $script:sawLines = $ChangedLines
            [pscustomobject]@{ Candidates = @('cand-1'); Unchanged = @(); Uncovered = @(); IgnoredCall = @(); PerFile = @([pscustomobject]@{ File = 'src/a.ps1'; Produced = 1; Kept = 1; ByOperator = [ordered]@{} }) }
        }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -ChangedFile @('src/a.ps1') | Out-Null
        $null -eq $script:sawLines | Should-BeTrue
        $names = (Get-Content (Join-Path $script:root 'reports/run.changed.json') -Raw | ConvertFrom-Json).PSObject.Properties.Name
        $names | Should-NotContainCollection 'changedLines'
        $names | Should-NotContainCollection 'skippedAsUnchanged'
    }

    It 'says on the console how many files were limited to their changed lines' {
        Mock Write-PSMutationOutput { }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root `
            -ChangedFile @('src/a.ps1', 'src/b.ps1') -ChangedLine @{ 'src/b.ps1' = @(1) } | Out-Null
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter {
            $Lines.Text -match ([regex]::Escape('2 of them in mutate, 1 of those limited to their changed lines.'))
        }
    }

    It 'refuses -ChangedLine without -ChangedFile before building anything' {
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -ChangedLine @{ 'src/a.ps1' = @(1) } } |
            Should-Throw -ExceptionMessage '-ChangedLine was given without -ChangedFile*'
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }

    It 'refuses a -ChangedLine key that -ChangedFile does not name, before building anything' {
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -ChangedFile @('src/a.ps1') `
                -ChangedLine @{ 'src/b.ps1' = @(1) } } |
            Should-Throw -ExceptionMessage "*names 'src/b.ps1', which is not in -ChangedFile*"
        Should-Invoke New-PSMutationSandbox -Exactly 0
    }

    It 'previews the line-limited set with -ListOnly' {
        $script:sawLines = $null
        Mock Select-PSMutationCandidate {
            $script:sawLines = $ChangedLines
            [pscustomobject]@{ Candidates = @('cand-1'); Unchanged = @(); Uncovered = @(); IgnoredCall = @(); PerFile = @([pscustomobject]@{ File = $MutateFiles[0]; Produced = 1; Kept = 1; Unchanged = 2; ByOperator = [ordered]@{} }) }
        }
        $r = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet -ListOnly `
            -ChangedFile @('src/a.ps1') -ChangedLine @{ 'src/a.ps1' = @(3) }
        $r.Mode | Should-Be 'List'
        $r.Unchanged | Should-Be 2
        @($script:sawLines.Keys).Count | Should-Be 1
    }
}

Describe 'Get-PSMutationRunContext' {
    BeforeEach {
        # Do not annotate. Said as a mock rather than by clearing $env:GITHUB_ACTIONS, which every
        # runspace in the process shares -- see this file's header. An It that wants the annotation
        # path mocks it back to $true and overrides this one.
        Mock Get-PSMutationAnnotationHost { $null }
        $script:root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        $script:configFile = Join-Path $script:root 'psmutant.json'
        [ordered]@{
            mutate     = @('src/a.ps1')
            tests      = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
            operators  = @('BinaryOperator')
            thresholds = @{ high = 85; low = 70; break = $null }
            reportPath = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8

        Mock Assert-PSMutationPester { }
        Mock Clear-PSMutationStaleSandbox { }
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'tests/a.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 2.0; CoveredLines = @{}; CoverableLines = @{} } }
        Mock Get-PSMutationRecheckFile { , $Mutate }
        Mock Get-PSMutationSourceHashMap { @{ 'src/a.ps1' = 'hash' } }
        Mock Select-PSMutationCandidate {
            [pscustomobject]@{
                Candidates = @('cand-1', 'cand-2')
                Unchanged  = @()
                Uncovered  = @()
                IgnoredCall = @()
                PerFile    = @([pscustomobject]@{ File = (Join-Path $script:root 'sandbox/src/a.ps1'); Produced = 2; Kept = 2
                        ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 2; Kept = 2 } }
                    })
            }
        }
        Mock Invoke-PSMutationLoop {
            , @([pscustomobject]@{ Id = 1; File = 'src/a.ps1'; Line = 1; Operator = 'BinaryOperator'; Description = 'd'; Status = 'Killed' })
        }
    }

    It 'removes the sandbox when the PRELUDE throws, not only when the loop does' {
        # The prelude is created outside the try and runs inside it, which is the only reason a
        # red baseline does not leak a full tree copy. Reversed -- sandbox inside the try -- the
        # two failures that happen BEFORE the loop are exactly the ones that leak.
        Mock Assert-PSMutationBaselineGreen { throw 'baseline red' }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        Should-Invoke Remove-PSMutationSandbox -Exactly 1
    }

    It 'records the baseline duration in the report provenance' {
        # The guard on a scoping trap that fails SILENTLY. A PowerShell scriptblock resolves an
        # unbound variable in the scope that INVOKES it, walking the call stack -- not the scope
        # that created it. Built inside the context and invoked after it returned, every value
        # in here would be $null and the report would still be written.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $doc.durations.baselineSeconds | Should-Be 2.0
        $doc.durations.perMutantTimeoutSeconds | Should-Be 15
    }

    It 'reports the run duration, which can only be read after the loop' {
        # totalSeconds is the one value the context cannot bind: read early it records how long
        # the run took to START. The clock object travels; the reading happens at the call site.
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        $doc = Get-Content (Join-Path $script:root 'reports/run.json') -Raw | ConvertFrom-Json
        $doc.durations.totalSeconds | Should-BeGreaterThanOrEqual 0
    }

    It 'traces each list it resolved as one comma-separated line' {
        # Several of each, so a list that lost its separator, or came out as a .NET type name,
        # shows: two subtrees, three mutate files, one of them mapped to two suites, two unmapped.
        [ordered]@{
            mutate          = @('src/a.ps1', 'src/b.ps1', 'src/c.ps1')
            tests           = @{ 'src/a.ps1' = @('tests/a.Tests.ps1', 'tests/b.Tests.ps1') }
            sandboxSubtrees = @('src', 'tests')
            operators       = @('BinaryOperator')
            reportPath      = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'src/b.ps1', 'src/c.ps1', 'tests/a.Tests.ps1', 'tests/b.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        $script:said = [System.Collections.Generic.List[string]]::new()
        Mock Write-PSMutationOutput { foreach ($l in @($Lines)) { $script:said.Add($l.Text) } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        $script:said | Should-ContainCollection 'subtrees copied: src, tests'
        $script:said | Should-ContainCollection 'mutate set resolved to 3 file(s): a.ps1, b.ps1, c.ps1'
        $script:said | Should-ContainCollection '  a.ps1 -> a.Tests.ps1, b.Tests.ps1'
        @($script:said | Where-Object { $_ -like '*no tests entry*: b.ps1, c.ps1' }).Count | Should-Be 1
    }

    It 'hands the baseline the workers and every test file, and each mutant worker past the first a copy' {
        [ordered]@{
            mutate          = @('src/a.ps1', 'src/b.ps1')
            tests           = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/a.Tests.ps1', 'tests/b.Tests.ps1') }
            sandboxSubtrees = @('src', 'tests')
            operators       = @('BinaryOperator')
            workers         = 3
            reportPath      = 'reports/run.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8
        Mock New-PSMutationSandbox {
            $sb = Join-Path $script:root 'sandbox'
            foreach ($rel in 'src/a.ps1', 'src/b.ps1', 'tests/a.Tests.ps1', 'tests/b.Tests.ps1') {
                $dest = Join-Path $sb $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Set-Content -LiteralPath $dest -Value '# copied by the sandbox'
            }
            $sb
        }
        Mock Select-PSMutationCandidate {
            [pscustomobject]@{ Candidates = @('cand-1', 'cand-2', 'cand-3'); Unchanged = @(); Uncovered = @(); IgnoredCall = @(); PerFile = @() }
        }
        Mock Get-PSMutationRunBaseline {
            [pscustomobject]@{ Passed = $true; DurationSeconds = 2.0; WallSeconds = 1.5; Processes = 2; CoveredLines = @{}; CoverableLines = @{} }
        }
        Mock New-PSMutationWorkerSandbox { , [string[]]@(for ($i = 1; $i -le $Count; $i++) { Join-Path $script:root "copy$i" }) }
        Mock Assert-PSMutationWorkerGreen { @{} }
        $script:said = [System.Collections.Generic.List[string]]::new()
        Mock Write-PSMutationOutput { foreach ($l in @($Lines)) { $script:said.Add($l.Text) } }
        Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet | Out-Null
        Should-Invoke Get-PSMutationRunBaseline -Exactly 1 -ParameterFilter {
            $Workers -eq 3 -and $TestPath.Count -eq 3 -and ($Subtrees -join ',') -eq 'src,tests' -and $SandboxRoot -eq (Join-Path $script:root 'sandbox')
        }
        Should-Invoke New-PSMutationWorkerSandbox -Exactly 1 -ParameterFilter { $Count -eq 2 }
        # The wall clock of 1.5s, times the factor of 4 and the 3 workers, is over the 15s floor. The 2s
        # of test time would give 24: it holds the load of the other test files already.
        $script:said | Should-ContainCollection '  Baseline green in 1.5s, 2 test files at a time (2.0s of test time; per-mutant timeout 18s)'
    }

    It 'checks the config paths reached the sandbox before running anything' {
        # Before the baseline, because after it the answer is a false statement about the tests
        # rather than a true one about the config.
        Mock New-PSMutationSandbox { Join-Path $script:root 'empty-sandbox' }
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:root -Quiet } | Should-Throw
        Should-Invoke Invoke-PSMutationBaseline -Exactly 0
    }
}
