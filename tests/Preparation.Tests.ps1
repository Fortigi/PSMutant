# What happens before the first mutant: the baseline, the check of every worker, and the refusal of
# code that cannot be loaded again.
#
# The Pester runs and the worker processes are mocked: every mutant of src/PSMutation.Preparation.ps1
# runs this file. The real ones are in Pester.Tests.ps1, Mutant.Tests.ps1 and EndToEnd.Tests.ps1.

BeforeAll {
    # UNIQUE PER RUN, not per process. $PID was unique enough while one process ran one suite;
    # `workers` runs several mutants of the same file at once, in separate runspaces of ONE
    # process, each running THIS file -- so a pid-named fixture is a fixture two of them share,
    # and one's cleanup deletes the other's file mid-test. Measured: it killed a mutant declared
    # equivalent, which the report then shows as a stale declaration rather than as a race.
    $script:tag = [System.Guid]::NewGuid().ToString('N')
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Config.ps1')
    . (Join-Path $src 'PSMutation.Operators.ps1')
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    . (Join-Path $src 'PSMutation.Operators.ps1')
    . (Join-Path $src 'PSMutation.Pester.ps1')
    . (Join-Path $src 'PSMutation.Output.ps1')
    . (Join-Path $src 'PSMutation.Coverage.ps1')
    . (Join-Path $src 'PSMutation.Verdict.ps1')
    . (Join-Path $src 'PSMutation.Schedule.ps1')
    . (Join-Path $src 'PSMutation.Runner.ps1')
    . (Join-Path $src 'PSMutation.Preparation.ps1')

    # A set of files with a class or enum in them, as Get-PSMutationTypeFile gives it.
    function TypeFileOf([string[]]$Path = @()) { return , [System.Collections.Generic.HashSet[string]]$Path }

    # What Start-PSMutationWorkerCall gives, with the call already made here, where Pester can be mocked.
    function CallHere([int]$WorkerId, [string]$Function, [hashtable]$Arguments) {
        $answer = & $Function @Arguments
        $ps = [powershell]::Create().AddScript('param($a) $a').AddArgument($answer)
        $async = $ps.BeginInvoke()
        [void]$async.AsyncWaitHandle.WaitOne()
        [pscustomobject]@{ WorkerId = $WorkerId; Shell = $ps; Async = $async }
    }

    $script:fixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-preparation-$PID-$($script:tag).ps1"
    @'
function Test-Fixture {
    param($x)
    if ($x -eq 1) { return $true }
    return $false
}
'@ | Set-Content $script:fixture

    # Stands in for the sandbox, which is where the baseline's coverage XML now goes. A real
    # directory rather than temp itself, so a test can assert the file lands INSIDE it.
    $script:coverageDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-cov-$([System.Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:coverageDir -Force | Out-Null
}

AfterAll {
    Remove-Item $script:fixture -ErrorAction SilentlyContinue
    Remove-Item $script:coverageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-PSMutationBaselineFile' {
    # The run of one test file, in a worker process. What it returns crosses a process boundary, so it is plain data: Pester's result object does
    # not survive serialization whole.
    BeforeAll {
        $script:key = [System.IO.Path]::GetFullPath($script:fixture)
    }

    It 'gives the result, the covered lines by full path, the failures with their reasons, and its time' {
        Mock Invoke-PSMutationIsolatedPester {
            $cmd = { param($l) [pscustomobject]@{ File = $script:fixture; Line = $l; StartLine = $l; StartColumn = 5; EndLine = $l } }
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @((& $cmd 3), (& $cmd 7)); CommandsMissed = @((& $cmd 5)) }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'A.one'; ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = "bad a`nat line 2" } }) }
                    [pscustomobject]@{ ExpandedPath = 'A.two'; ErrorRecord = @() }
                )
            }
        }
        $r = Invoke-PSMutationBaselineFile -TestPath 'a.Tests.ps1' -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir -Coverage
        $r.Result | Should-Be 'Failed'
        @($r.Covered[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
        # With the lines of the commands that did not run.
        @($r.Coverable[$script:key] | Sort-Object) -join ',' | Should-Be '3,5,7'
        @($r.Failed | ForEach-Object { "$($_.Name)=$($_.Why)" }) -join ' | ' | Should-Be 'A.one=bad a | A.two='
        $r.Seconds | Should-BeGreaterThanOrEqual 0
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.Run.Path.Value -eq 'a.Tests.ps1' -and $Configuration.CodeCoverage.Enabled.Value -eq $true -and
            $Configuration.CodeCoverage.OutputPath.Value -eq (Join-Path $script:coverageDir 'coverage.xml')
        }
    }

    It 'gives the errors Pester kept on a block or on the file, with where each was' {
        Mock Invoke-PSMutationIsolatedPester {
            $rec = { param($m) [pscustomobject]@{ Exception = [pscustomobject]@{ Message = $m } } }
            [pscustomobject]@{
                Result = 'Failed'; CodeCoverage = $null; Failed = @()
                FailedBlocks = @([pscustomobject]@{ ExpandedPath = 'C'; ErrorRecord = @((& $rec "setup broke`nat line 2"), (& $rec 'teardown broke')) })
                Containers   = @(
                    [pscustomobject]@{ Item = [pscustomobject]@{ Name = 'd.Tests.ps1' }; ErrorRecord = @(& $rec 'cannot load') }
                    [pscustomobject]@{ Item = [pscustomobject]@{ Name = 'e.Tests.ps1' }; ErrorRecord = @() }
                )
            }
        }
        $r = Invoke-PSMutationBaselineFile -TestPath 'a.Tests.ps1' -MutateFiles @() -SandboxRoot $script:coverageDir
        $r.Errors | Should-BeCollection @('C: setup broke', 'C: teardown broke', 'd.Tests.ps1: cannot load')
    }

    It 'times the run it makes' {
        Mock Invoke-PSMutationIsolatedPester { Start-Sleep -Milliseconds 300; [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        $r = Invoke-PSMutationBaselineFile -TestPath 'a.Tests.ps1' -MutateFiles @() -SandboxRoot $script:coverageDir
        $r.Seconds | Should-BeGreaterThanOrEqual 0.3
        $r.Covered.Count | Should-Be 0
        @($r.Failed).Count | Should-Be 0
    }
}

Describe 'Join-PSMutationBaselineRun' {
    BeforeAll {
        function script:RunOf([string]$Result = 'Passed', [double]$Seconds = 0, $Covered = @{}, [object[]]$Failed = @(), $Coverable = @{}) {
            [pscustomobject]@{ Result = $Result; Seconds = $Seconds; Covered = $Covered; Coverable = $Coverable; Failed = $Failed }
        }
        function script:FailureOf([string]$Name, [string]$Why) { [pscustomobject]@{ Name = $Name; Why = $Why } }
    }

    It 'covers a line that any run covered, from a set or from the list a worker process sends back' {
        # The run itself makes a HashSet; one that came from a worker holds what PowerShell made
        # of it on the way, a list.
        $here = RunOf -Covered @{ 'f1' = [System.Collections.Generic.HashSet[int]]@(3, 5) } -Coverable @{ 'f1' = @(3, 5, 8) }
        $there = RunOf -Covered @{ 'f1' = [System.Collections.ArrayList]@(5, 9); 'f2' = [System.Collections.ArrayList]@() } -Coverable @{ 'f1' = [System.Collections.ArrayList]@(5, 9) }
        $b = Join-PSMutationBaselineRun -Run $here, $there -WallSeconds 1 -Processes 2
        @($b.CoveredLines['f1'] | Sort-Object) -join ',' | Should-Be '3,5,9'
        $b.CoveredLines['f1'] -is [System.Collections.Generic.HashSet[int]] | Should-BeTrue
        $b.CoveredLines['f2'].Count | Should-Be 0
        @($b.CoverableLines['f1'] | Sort-Object) -join ',' | Should-Be '3,5,8,9'
        $b.CoveredLines['f2'] -is [System.Collections.Generic.HashSet[int]] | Should-BeTrue
    }

    It 'hands on what failed outside the tests, and nothing for a run without it' {
        $broken = RunOf 'Failed'
        $broken | Add-Member -NotePropertyName Errors -NotePropertyValue @('d.Tests.ps1: cannot load')
        $clean = RunOf
        $clean | Add-Member -NotePropertyName Errors -NotePropertyValue $null
        (Join-PSMutationBaselineRun -Run $clean, $broken -WallSeconds 1 -Processes 1).Errors |
            Should-BeCollection @('d.Tests.ps1: cannot load')
    }

    It 'is green only when every run passed' {
        (Join-PSMutationBaselineRun -Run (RunOf), (RunOf) -WallSeconds 1 -Processes 1).Passed | Should-BeTrue
        (Join-PSMutationBaselineRun -Run (RunOf), (RunOf 'Failed') -WallSeconds 1 -Processes 1).Passed | Should-BeFalse
        (Join-PSMutationBaselineRun -Run (RunOf 'Failed'), (RunOf) -WallSeconds 1 -Processes 1).Passed | Should-BeFalse
    }

    It 'names the failures in the order of the runs, with their reasons, and counts those without one' {
        $b = Join-PSMutationBaselineRun -WallSeconds 1 -Processes 2 -Run @(
            (RunOf 'Failed' -Failed (FailureOf 'A.one' 'bad a'), (FailureOf 'A.two' ''))
            (RunOf 'Failed' -Failed (FailureOf 'B.one' 'bad b'))
        )
        $b.FailedTest -join ' | ' | Should-Be 'A.one -- bad a | A.two | B.one -- bad b'
        $b.Unexplained | Should-Be 1
    }

    It 'keeps the errors outside the tests of every run, in the order of the runs' {
        $runs = @(foreach ($e in @('a: one', 'a: two'), @(), @('b: three')) {
                $run = RunOf 'Failed'
                $run | Add-Member -NotePropertyName Errors -NotePropertyValue $e -PassThru
            })
        (Join-PSMutationBaselineRun -Run $runs -WallSeconds 1 -Processes 1).Errors | Should-BeCollection @('a: one', 'a: two', 'b: three')
    }

    It 'gives the time of the test files, which is the wall clock of a serial baseline' {
        # One after another, the wall clock holds every run and the moments between them.
        $b = Join-PSMutationBaselineRun -Run (RunOf -Seconds 2), (RunOf -Seconds 3) -WallSeconds 6 -Processes 1
        $b.DurationSeconds | Should-Be 6
        $b.WallSeconds | Should-Be 6
        $b.Processes | Should-Be 1
    }

    It 'gives the time of the test files, which is their sum in a parallel baseline' {
        # Side by side, the wall clock is shorter than the test files took. Both are carried: the
        # report gives the test files' time, and the per-mutant timeout is sized on the wall clock.
        $b = Join-PSMutationBaselineRun -Run (RunOf -Seconds 3), (RunOf -Seconds 5) -WallSeconds 5.5 -Processes 2
        $b.DurationSeconds | Should-Be 8
        $b.WallSeconds | Should-Be 5.5
        $b.Processes | Should-Be 2
    }
}

Describe 'Get-PSMutationBaselineText' {
    It 'says how long a serial baseline took, as it always did' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 12.34; WallSeconds = 12.34; Processes = 1 } -TimeoutSeconds 49 |
            Should-Be '  Baseline green in 12.3s (per-mutant timeout 49s)'
    }

    It 'says how long a parallel baseline took, in how many processes, and the time its test files took' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 40.04; WallSeconds = 12.34; Processes = 4 } -TimeoutSeconds 641 |
            Should-Be '  Baseline green in 12.3s, 4 test files at a time (40.0s of test time; per-mutant timeout 641s)'
    }

    It 'says how long a parallel baseline of two processes took' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 3.0; WallSeconds = 2.0; Processes = 2 } -TimeoutSeconds 15 |
            Should-Be '  Baseline green in 2.0s, 2 test files at a time (3.0s of test time; per-mutant timeout 15s)'
    }

    It 'says what it always did for a baseline that does not say how it ran' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 2.0 } -TimeoutSeconds 15 |
            Should-Be '  Baseline green in 2.0s (per-mutant timeout 15s)'
    }
}

Describe 'Receive-PSMutationBaselineJob' {
    BeforeAll {
        $script:primary = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-primary-$($script:tag)"
        $script:copy = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-copy-$($script:tag)"
        Mock Close-PSMutationWarmRunspace { }
        function script:FinishedJob([string]$Root, $Run, [string]$State = 'Complete') {
            $ps = [PowerShell]::Create().AddScript('param($run) $run').AddParameter('run', $Run)
            $async = $ps.BeginInvoke()
            [void]$async.AsyncWaitHandle.WaitOne()
            [pscustomobject]@{ WorkerId = 1; Index = 0; Root = $Root; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async }
        }
    }

    It 'names the covered files as the primary sandbox names them' {
        # A worker ran the copy of the source in its own sandbox. The candidates are files of the
        # primary sandbox, and a covered line keyed by the copy would leave every one uncovered.
        $inCopy = [System.IO.Path]::GetFullPath((Join-Path $script:copy 'src/a.ps1'))
        $run = [pscustomobject]@{ Result = 'Passed'; Seconds = 1.5; Covered = @{ $inCopy = @(3, 4) }; Coverable = @{ $inCopy = @(3, 4, 9) }; Failed = @() }
        $r = Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $run) -SandboxRoot $script:primary -State 'Complete'
        $key = [System.IO.Path]::GetFullPath((Join-Path $script:primary 'src/a.ps1'))
        @($r.Covered.Keys) -join ',' | Should-Be $key
        @($r.Covered[$key]) -join ',' | Should-Be '3,4'
        @($r.Coverable.Keys) -join ',' | Should-Be $key
        @($r.Coverable[$key]) -join ',' | Should-Be '3,4,9'
        $r.Result | Should-Be 'Passed'
        $r.Seconds | Should-Be 1.5
    }

    It 'hands on what failed outside the tests' {
        $run = [pscustomobject]@{ Result = 'Failed'; Seconds = 1; Covered = @{}; Failed = @(); Errors = @('d.Tests.ps1: cannot load') }
        $r = Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $run) -SandboxRoot $script:primary -State 'Complete'
        $r.Errors | Should-BeCollection @('d.Tests.ps1: cannot load')
    }

    It 'reads the LAST object the worker wrote as the result of its run' {
        # An object written ahead of the result -- by a source file as the worker loads it, say --
        # read as part of the result would join its verdict to the run's: a green file read red.
        $stray = [pscustomobject]@{ Result = 'Failed'; Seconds = 9.0; Covered = @{}; Failed = @() }
        $run = [pscustomobject]@{ Result = 'Passed'; Seconds = 1.5; Covered = @{}; Failed = @() }
        $ps = [PowerShell]::Create().AddScript('param($stray, $run) $stray; $run').AddParameter('stray', $stray).AddParameter('run', $run)
        $async = $ps.BeginInvoke()
        [void]$async.AsyncWaitHandle.WaitOne()
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async
        }
        $r = Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete'
        $r.Result | Should-Be 'Passed'
        $r.Seconds | Should-Be 1.5
    }

    It 'refuses the baseline when the process of a worker ended under a test file, and names the file' {
        { Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $null) -SandboxRoot $script:primary -State 'Crashed' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 ended the worker process running it*'
        # Ended at once: a runspace whose process is gone can wait for it forever.
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'refuses the baseline when the pipe to a worker broke under a test file' {
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1')
            Shell = [pscustomobject]@{ InvocationStateInfo = [pscustomobject]@{ Reason = [System.Management.Automation.Remoting.PSRemotingTransportException]::new('pipe') } }
        }
        { Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 ended the worker process running it*'
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'names the test file when its run threw in the worker' {
        $ps = [PowerShell]::Create().AddScript('throw "Pester returned no result"')
        $async = $ps.BeginInvoke()
        [void]$async.AsyncWaitHandle.WaitOne()
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async
        }
        { Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 failed in its worker: Pester returned no result'
        # Its shell gives nothing for the next call, although that one runs.
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'refuses a worker that gave no result rather than reading it as a red suite' {
        { Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $null) -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 gave no result*'
    }
}

Describe 'Invoke-PSMutationWorkerFunction' {
    It 'loads its sources, takes over the location and the culture, and calls the function with the arguments' {
        # Its TEXT is what a worker process runs, where this module is not loaded.
        $source = Join-Path $TestDrive 'stand-in.ps1'
        Set-Content -LiteralPath $source -Value @'
function Invoke-StandIn {
    param($TestPath, [switch]$Coverage)
    [pscustomobject]@{ TestPath = $TestPath; Coverage = [bool]$Coverage; Location = (Get-Location).ProviderPath
        Culture = "$([cultureinfo]::CurrentCulture.Name) $([cultureinfo]::CurrentUICulture.Name)" }
}
'@
        $was = [cultureinfo]::CurrentCulture, [cultureinfo]::CurrentUICulture
        Push-Location ([System.IO.Path]::GetTempPath())
        try {
            $r = Invoke-PSMutationWorkerFunction -Source $source -Location $TestDrive -Culture 'nl-NL' -UICulture 'fr-FR' `
                -Function 'Invoke-StandIn' -Arguments @{ TestPath = 't'; Coverage = $true }
        }
        finally { Pop-Location; [cultureinfo]::CurrentCulture, [cultureinfo]::CurrentUICulture = $was }
        $r.TestPath | Should-Be 't'
        $r.Coverage | Should-BeTrue
        $r.Location | Should-Be (Get-Item $TestDrive).FullName
        $r.Culture | Should-Be 'nl-NL fr-FR'
    }
}

Describe 'Get-PSMutationExecutedFile' {
    BeforeAll {
        function script:Ran([string]$Result) {
            [pscustomobject]@{ Result = $Result; CodeCoverage = [pscustomobject]@{
                    CommandsExecuted = @(foreach ($f in 'x.ps1', 'y.ps1', 'x.ps1') { [pscustomobject]@{ File = $f } })
                    CommandsMissed = @([pscustomobject]@{ File = 'z.ps1' }) } }
        }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Mock Close-PSMutationWarmRunspace { }
    }

    It 'gives each file that ran once, from one run with coverage over all the test files' {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Invoke-PSMutationIsolatedPester { Ran 'Passed' }
        Get-PSMutationExecutedFile -TestPath 'a[1].Tests.ps1', 'b.Tests.ps1' -Source 'x.ps1', 'y.ps1', 'z.ps1' -SandboxRoot $script:coverageDir |
            Should-BeCollection @('x.ps1', 'y.ps1')
        # The worker that is watched, and that the caller closes.
        Should-Invoke Start-PSMutationWorkerCall -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            ($Configuration.Run.Path.Value -join ',') -eq 'a`[1`].Tests.ps1,b.Tests.ps1' -and $Configuration.CodeCoverage.Enabled.Value -and
            ($Configuration.CodeCoverage.Path.Value -join ',') -eq 'x.ps1,y.ps1,z.ps1'
        }
    }

    It 'throws when the suite did not pass, because it can have run less then' {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Invoke-PSMutationIsolatedPester { Ran 'Failed' }
        { Get-PSMutationExecutedFile -TestPath 'a.Tests.ps1' -Source 'x.ps1' -SandboxRoot $script:coverageDir } |
            Should-Throw -ExceptionMessage "the suite's run ended 'Failed'"
    }

    It 'waits for the run, and resumes it at a breakpoint' {
        Mock Start-PSMutationWorkerCall {
            $ps = [powershell]::Create().AddScript('Start-Sleep -Milliseconds 300; [pscustomobject]@{ Result = "Passed"; File = @("x.ps1") }')
            [pscustomobject]@{ WorkerId = $WorkerId; Shell = $ps; Async = $ps.BeginInvoke() }
        }
        Get-PSMutationExecutedFile -TestPath 'a.Tests.ps1' -Source 'x.ps1' -SandboxRoot $script:coverageDir | Should-Be 'x.ps1'
        Should-Invoke Resume-PSMutationWorkerBreakpoint -ParameterFilter { $WorkerId -eq 0 }
    }

    It 'does not wait for a worker whose process ended' {
        Mock Start-PSMutationWorkerCall { [pscustomobject]@{ WorkerId = 0; Shell = $null; Async = [pscustomobject]@{ IsCompleted = $false } } }
        Mock Wait-PSMutationBaselineJob { throw 'waited' }
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 0 }
        { Get-PSMutationExecutedFile -TestPath 'a.Tests.ps1' -Source 'x.ps1' -SandboxRoot $script:coverageDir } |
            Should-Throw -ExceptionMessage 'the run ended the worker process running it*'
    }
}

Describe 'Start-PSMutationBaselineJob' {
    # The text of Invoke-PSMutationWorkerFunction, run as a worker runs it, over a stand-in for the
    # sources that hands back what it was given -- in a runspace of this process, with no Pester run,
    # because every mutant of this file runs this suite. A real run in a worker process, with
    # coverage, is proven in EndToEndProjects.Tests.ps1.
    BeforeAll {
        $script:sproot = Join-Path $TestDrive 'primary'
        $script:wroot = Join-Path $TestDrive 'worker'
        $script:standIn = Join-Path $TestDrive 'stand-in.ps1'
        Set-Content -LiteralPath $script:standIn -Value @'
function Invoke-PSMutationBaselineFile {
    param($TestPath, $MutateFiles, $SandboxRoot, [switch]$Coverage)
    [pscustomobject]@{
        TestPath = $TestPath; MutateFiles = @($MutateFiles); SandboxRoot = $SandboxRoot
        Coverage = [bool]$Coverage; Location = (Get-Location).ProviderPath
    }
}
'@
    }

    It 'starts one test file of the primary sandbox in the sandbox of its worker, with coverage, at this location' {
        Mock Get-PSMutationWarmShell { [PowerShell]::Create() }
        $real = $script:PSMutationBaselineSource
        $script:PSMutationBaselineSource = @($script:standIn)
        # Somewhere a fresh runspace does not start, so the location is the one handed over.
        Push-Location -LiteralPath $TestDrive
        try {
            $job = Start-PSMutationBaselineJob -WorkerId 1 -WorkerRoot $script:wroot -SandboxRoot $script:sproot -Index 4 `
                -TestPath (Join-Path $script:sproot 'tests/b.Tests.ps1') -MutateFiles @(Join-Path $script:sproot 'src/b.ps1') -Coverage
        }
        finally { Pop-Location; $script:PSMutationBaselineSource = $real }
        try {
            $run = $job.Shell.EndInvoke($job.Async) | Select-Object -Last 1
            $job.WorkerId | Should-Be 1
            $job.Index | Should-Be 4
            $job.Root | Should-Be $script:wroot
            $job.TestPath | Should-Be (Join-Path $script:sproot 'tests/b.Tests.ps1')
            $run.TestPath | Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:wroot 'tests/b.Tests.ps1')))
            @($run.MutateFiles) -join ',' | Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:wroot 'src/b.ps1')))
            $run.SandboxRoot | Should-Be $script:wroot
            $run.Coverage | Should-BeTrue
            $run.Location | Should-Be ((Get-Item -LiteralPath $TestDrive).FullName)
            Should-Invoke Get-PSMutationWarmShell -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
        }
        finally { $job.Shell.Dispose() }
    }

    It 'has a worker load the files of this module that a baseline run calls into' {
        @(foreach ($s in $script:PSMutationBaselineSource) { Split-Path -Leaf $s }) -join ',' |
            Should-Be 'PSMutation.Preparation.ps1,PSMutation.Coverage.ps1,PSMutation.Verdict.ps1,PSMutation.Pester.ps1'
        foreach ($s in $script:PSMutationBaselineSource) { Test-Path -LiteralPath $s | Should-BeTrue }
    }
}

Describe 'Complete-PSMutationBaselineSweep' {
    It 'receives a run that finished and one whose process ended, and leaves one that still runs' {
        # Before every test that runs a baseline for real: one that is never received holds such a test
        # until the run cuts it off.
        Mock Resume-PSMutationWorkerBreakpoint { }
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 2 }
        Mock Receive-PSMutationBaselineJob { "$($Job.WorkerId):$State" }
        $inFlight = foreach ($id in 0, 1, 2) {
            [pscustomobject]@{ WorkerId = $id; Index = $id; Async = [pscustomobject]@{ IsCompleted = $id -eq 0 } }
        }
        $schedule = [pscustomobject]@{ InFlight = @($inFlight); Runs = @($null, $null, $null); Received = 0; SandboxRoot = 'root' }
        Complete-PSMutationBaselineSweep -Schedule $schedule
        $schedule.Runs -join ',' | Should-Be '0:Complete,,2:Crashed'
        $schedule.Received | Should-Be 2
        @($schedule.InFlight | Where-Object { $null -ne $_ }).WorkerId | Should-Be 1
        # The slots that are free now are no worker 0: only the one that still runs is looked at again.
        Complete-PSMutationBaselineSweep -Schedule $schedule
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 4
    }
}

Describe 'the baseline coverage XML' {
    BeforeEach {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Start-PSMutationNextProcess { }
    }
    It 'points Pester at the sandbox, not at shared temp' {
        # It used to be "psmut-coverage-$PID.xml" in temp, and nothing ever deleted it: the startup
        # sweep matched DIRECTORIES named psmut-sandbox-*, so it could not match this file by
        # construction, and they accumulated for the life of the machine -- 67 of them on the box
        # this was found on. Inside the sandbox it is removed by the cleanup that already exists.
        #
        # Pester is MOCKED, as everywhere else in this Describe. The first draft of this
        # test let the real one run, and -TestPath @('tests') is the whole suite -- which contains
        # EndToEnd.Tests.ps1, which starts real mutation runs of its own. The suite went from 33
        # seconds to not finishing.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.CodeCoverage.OutputPath.Value -eq (Join-Path $script:coverageDir 'coverage.xml')
        }
    }

    It 'no longer names the file after the process, anywhere' {
        # The other half. Asserting only where it DOES point would pass just as well if the path
        # were built from both -- and the whole complaint is the temp-shaped name.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.CodeCoverage.OutputPath.Value -notlike '*psmut-coverage-*'
        }
    }
}

Describe 'Invoke-PSMutationBaseline, on a red suite' {
    BeforeEach {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Start-PSMutationNextProcess { }
    }
    It 'carries the first line of each failure, without a stray carriage return' {
        # Two claims on one fixture, because the line does two things. A Pester message is an
        # expectation, then the actual, then a stack -- index 1 would report "at <ScriptBlock>"
        # as the reason, which is a fact about nothing.
        #
        # And the fixture uses CRLF on purpose: splitting on "`n" alone leaves the carriage
        # return on the end of the first line, which then travels into the exception the gate
        # throws and prints as a stray break in the middle of its one line of output.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Recheck.annotates under a CI'
                        ErrorRecord  = [pscustomobject]@{
                            Exception = [pscustomobject]@{
                                Message = "Expected 1 call, but was 0.`r`nat <ScriptBlock>, Recheck.Tests.ps1:389"
                            }
                        }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeFalse
        @($r.FailedTest).Count | Should-Be 1
        $r.FailedTest[0] | Should-Be 'Recheck.annotates under a CI -- Expected 1 call, but was 0.'
    }

    It 'skips a LEADING BLANK line rather than reporting an empty reason' {
        # A Pester message can begin with a blank line -- it does on the CI runners and did not on
        # the machine the original was written on, so the first form of this took index 0 and the
        # gate printed "Failed: Some.Test -- ." on CI only.
        #
        # That empty reason is the bare test name this field exists to improve on: a -Quiet gate
        # prints one line, and a name with no reason sends the reader to reproduce a failure that
        # is not happening on their machine. Found by an end-to-end test going red on both legs.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Get-Sign.is pos'
                        ErrorRecord  = [pscustomobject]@{
                            Exception = [pscustomobject]@{
                                Message = "`r`n   `r`nThe term 'Get-Sign' is not recognized.`r`nat <ScriptBlock>, calc.Tests.ps1:2"
                            }
                        }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be "Get-Sign.is pos -- The term 'Get-Sign' is not recognized."
    }

    It 'reports a message that is ONE line, blank-padded, as just that line' {
        # The commonest real shape, and the one no other fixture here has: exactly one non-empty
        # line. The two-line fixtures above cannot distinguish `-gt 0` from `-gt 1` -- both take
        # index 0 when there are two -- so the boundary was unpinned and the mutation gate found
        # it. With one line and `-gt 1`, the guard falls through to the whole raw message, blank
        # padding and all.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Solo.Test'
                        ErrorRecord  = [pscustomobject]@{ Exception = [pscustomobject]@{ Message = "`r`nonly this line`r`n" } }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Solo.Test -- only this line'
    }

    It 'names the test ALONE when there is no reason to give' {
        # A dangling "Some.Test -- " reads as a reason that was lost; the bare name reads as one
        # that never existed, which is the truth. This happens for real: when a BeforeAll dies
        # under ErrorActionPreference = Stop -- which is how CI runs the suite and how a developer
        # machine usually does not -- Pester marks every test in the block Failed and attaches the
        # error to the CONTAINER, so the test carries no error record at all.
        #
        # The container's record is deliberately not reached for: it holds Pester's own
        # break/continue guard text, which says nothing about the consumer's failure.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Some.Test'
                        ErrorRecord  = [pscustomobject]@{ Exception = [pscustomobject]@{ Message = "`r`n  `r`n" } }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Some.Test'
    }

    It 'names the test alone when Pester attaches no error record at all' {
        # The shape that actually occurs, rather than the degenerate all-blank message above: an
        # EMPTY ErrorRecord collection. ErrorRecord is a List, and reading .Exception.Message off
        # the list works only by member enumeration -- which yields the inner value for one element
        # and nothing for zero or many. That is why this is read as a collection.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'Blocked.Test'; ErrorRecord = @() }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Blocked.Test'
        $r.Unexplained | Should-Be 1
    }

    It 'counts only the failures that came back with nothing to say' {
        # One of each, so a count that included every failure, or none, is wrong here. The blank
        # message is the second shape of "nothing": an error record whose text is only whitespace.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'Blocked.Test'; ErrorRecord = @() }
                    [pscustomobject]@{ ExpandedPath = 'Blank.Test'
                        ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = " `r`n " } }) }
                    [pscustomobject]@{ ExpandedPath = 'Said.Test'
                        ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = 'Expected 1, got 2' } }) }
                )
            }
        }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        $r.Unexplained | Should-Be 2
    }

    It 'counts no unexplained failure on a green run' {
        # Failed is null when nothing failed. A pipeline over it runs once with $null and would
        # count a phantom failure -- harmless today, because the guard reads it only when the run
        # is red, and exactly the kind of harmless that stops being so.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }; Failed = $null }
        }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        $r.Unexplained | Should-Be 0
    }
}

Describe 'Get-PSMutationFailedTestReason' {
    BeforeAll {
        function Rec([string]$Message) { [pscustomobject]@{ Exception = [pscustomobject]@{ Message = $Message } } }
    }

    It 'gives the first non-blank line of the first record, trimmed' {
        $t = [pscustomobject]@{ ErrorRecord = @((Rec "`r`n  Expected 1, got 2  `r`nat <ScriptBlock>")) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be 'Expected 1, got 2'
    }

    It 'takes the FIRST record of several, not a later one' {
        $t = [pscustomobject]@{ ErrorRecord = @((Rec 'first'), (Rec 'second')) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be 'first'
    }

    It 'does not fall through to a later record when the first one is blank' {
        # The first record is the reason; a later one is usually cascade from it, and promoting it
        # would name a consequence as the cause.
        $t = [pscustomobject]@{ ErrorRecord = @((Rec " `r`n "), (Rec 'cascade')) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be ''
    }

    It 'answers empty for a test with no record, under StrictMode' {
        # The BeforeAll-died case. Indexing an empty collection throws under StrictMode, so this is
        # the shape the function must walk rather than index.
        $r = & {
            Set-StrictMode -Version Latest
            Get-PSMutationFailedTestReason -Test ([pscustomobject]@{ ErrorRecord = @() })
        }
        $r | Should-Be ''
    }
}

Describe 'Assert-PSMutationBaselineGreen' {
    It 'refuses to mutate against a red suite' {
        # The most misleading result this tool could produce: against a failing
        # suite every mutant "dies" for the reason the suite was already red, and
        # the run reports a perfect score.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false }) } |
            Should-Throw -ExceptionMessage '*Baseline suite is not green*'
    }
    It 'lets a green baseline through' {
        # A guard that lets the run continue emits nothing at all. Calling it directly
        # covers the refusal case too: an exception here fails the test on its own,
        # which is why v6 offers no "does not throw" assertion to wrap it in.
        Should-BeNull -Actual (Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $true }))
    }

    It 'names the tests that failed' {
        # The gate that reports a red baseline runs -Quiet, so the whole run prints one line.
        # "Not green" without a name sends the reader to reproduce a failure that, by
        # definition, is not happening on the machine they are standing on -- which is exactly
        # what it cost when this message had no detail.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Output.annotates a survivor', 'Recheck.still surviving')
                }) } | Should-Throw -ExceptionMessage '*Failed: Output.annotates a survivor; Recheck.still surviving.*'
    }

    It 'caps the list and says how many it left out' {
        # A wholly broken suite would otherwise paste hundreds of names into one exception and
        # bury the first, which is the one most likely to explain the rest.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @(1..14 | ForEach-Object { "T$_" })
                }) } | Should-Throw -ExceptionMessage '*T10 (and 4 more).*'
    }

    It 'names a single failure rather than losing it' {
        # Exactly ONE. The guard reads `-gt 0`, and as `-gt 1` a lone failure loses its name
        # while the run still fails -- putting the reader back to reproducing something they
        # cannot see, which is the whole cost this message exists to remove. Two names or more
        # pass under either reading, so only a fixture of one discriminates.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Only.one -- Expected 1, got 0')
                }) } | Should-Throw -ExceptionMessage '*Failed: Only.one -- Expected 1, got 0.*'
    }

    It 'says where to look when NO failure carried a reason' {
        # Anchored at the refusal's first word and running through the hint, so the hint is shown
        # to be part of THIS message rather than matched somewhere inside a quoted one.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.One', 'Blocked.Two'); Unexplained = 2
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: Blocked.One; Blocked.Two. None of them carried an error.*Install-Module Pester*-Force.'
    }

    It 'gives the hint for a single unexplained failure too' {
        # Exactly one, so a guard that wanted "more than one" before speaking is caught: a single
        # dead BeforeAll in a one-test file is the commonest way to land here.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.Only'); Unexplained = 1
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: Blocked.Only. None of them carried an error.*'
    }

    It 'gives no hint when any failure did carry a reason' {
        # One failure explained itself, so the reader has somewhere to start and the hint would
        # send them away from it.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.One', 'Said.Two -- Expected 1'); Unexplained = 1
                })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*Failed: Blocked.One; Said.Two -- Expected 1.'
        $message | Should-NotBeLikeString '*None of them*'
    }

    It 'names a file that did not load beside the tests that failed' {
        # Left out, the reader fixes the test and only then hears of the file.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('E.one -- Expected 1.', 'C.x'); Unexplained = 1; Errors = @('C: setup broke', 'd.Tests.ps1: cannot load.')
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green - fix the tests before mutating. Failed: E.one -- Expected 1.; C.x. Outside the tests, Pester reported: C: setup broke; d.Tests.ps1: cannot load.'
    }

    It 'names a file that did not load when no test failed' {
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @(); Unexplained = 0; Errors = @('d.Tests.ps1: cannot load') }) } |
            Should-Throw -ExceptionMessage 'Baseline suite is not green - fix the tests before mutating. Outside the tests, Pester reported: d.Tests.ps1: cannot load.'
    }

    It 'gives the error of a failed setup instead of the hint about where to look for it' {
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @('C.x'); Unexplained = 1; Errors = @('C: setup broke') }) } |
            Should-Throw -ExceptionMessage 'Baseline suite is not green - fix the tests before mutating. Failed: C.x. Outside the tests, Pester reported: C: setup broke.'
    }

    It 'keeps the hint when all Pester reported is its own guard for break and continue' {
        $guard = "C: A 'break' or 'continue' statement was used outside of a loop"
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @('C.x'); Unexplained = 1; Errors = @($guard) }) } |
            Should-Throw -ExceptionMessage 'Baseline suite is not green - fix the tests before mutating. Failed: C.x. None of them carried an error.*'
    }

    It 'caps the errors outside the tests at ten as well' {
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @(); Errors = @(1..12 | ForEach-Object { "E$_" }) }) } |
            Should-Throw -ExceptionMessage '*reported: E1; *E10 (and 2 more).'
    }

    It 'says that each test file runs on its own when there were several' {
        # Two, the fewest that can depend on each other. Such a suite is green in the consumer's CI,
        # so without this the refusal reads as wrong.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('B.two -- Expected 1'); TestFiles = 2
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: B.two -- Expected 1. Each test file runs on its own here, so one that passes only after another file has run fails. Run the file alone to check.'
    }

    It 'does not say so for a single test file' {
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('B.two -- Expected 1'); TestFiles = 1
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: B.two -- Expected 1.'
    }

    It 'gives no hint when it has no names at all' {
        # Zero of zero is "every failure unexplained" by arithmetic and by nothing else: there is
        # no failure to explain, and a hint about failures that were never named reads as noise.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @(); Unexplained = 0 })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-NotBeLikeString '*None of them*'
    }

    It 'says nothing about names it does not have' {
        # The refusal is the point and the names are a courtesy -- but a courtesy that fires on
        # an empty list reads " Failed: ." which is worse than silence. Asserted as an ABSENCE,
        # because a message that merely still contains the refusal passes either way.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @() })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*fix the tests before mutating*'
        $message | Should-NotBeLikeString '*Failed:*'
    }

    It 'claims no remainder when it showed every name' {
        # Exactly ten, the cap itself. Read as at-or-over, the message ends "(and 0 more)" --
        # a remainder that does not exist, on the one input where the two readings differ.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @(1..10 | ForEach-Object { "T$_" })
                })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*T10.*'
        $message | Should-NotBeLikeString '*more)*'
    }
}

Describe 'Get-PSMutationRunBaseline' {
    BeforeAll {
        $script:plan = @{ AllTests = @('t.Tests.ps1'); Mutate = @('a.ps1') }
    }

    It 'reports no time taken and no coverage when it did not measure' {
        # Asserted DIRECTLY, which is the reason this is a function at all. The zeros reach the
        # timeout through Get-PSMutationTimeout, where the floor swallows any small value -- so
        # a mutant turning 0.0 into 1.0 produces the identical budget and would survive every
        # test that only looks at the run.
        $b = Get-PSMutationRunBaseline -Plan $script:plan -TestPath $script:plan.AllTests -SandboxRoot $script:coverageDir -Workers 1 -Subtrees @('tests')
        $b.DurationSeconds | Should-Be 0
        $b.WallSeconds | Should-Be 0
        $b.CoveredLines.Count | Should-Be 0
    }

    It 'carries no Passed flag when it did not measure' {
        # The one thing a skipped baseline did not establish. Fabricating a green verdict here
        # is the "a number nobody measured, reported as one" failure this module exists to catch.
        $b = Get-PSMutationRunBaseline -Plan $script:plan -TestPath $script:plan.AllTests -SandboxRoot $script:coverageDir -Workers 1 -Subtrees @('tests')
        # The exact field list, not an absence: an absence certifies whatever the code happens
        # to return, and would still pass if the function stopped returning anything at all.
        @($b.PSObject.Properties.Name) | Should-BeCollection @('DurationSeconds', 'WallSeconds', 'CoveredLines', 'CoverableLines')
    }

    It 'measures, and refuses a red suite, when asked to' {
        Mock Invoke-PSMutationBaseline { @{ Passed = $false; DurationSeconds = 3.0; CoveredLines = @{} } }
        { Get-PSMutationRunBaseline -Plan $script:plan -TestPath $script:plan.AllTests -SandboxRoot $script:coverageDir -Workers 1 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1
    }

    It 'returns the measured baseline when the suite is green' {
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 7.5; CoveredLines = @{ 'a.ps1' = @(1) } } }
        $b = Get-PSMutationRunBaseline -Plan $script:plan -TestPath $script:plan.AllTests -SandboxRoot $script:coverageDir -Workers 1 -Subtrees @('tests') -Measure -Quiet
        $b.DurationSeconds | Should-Be 7.5
        $b.CoveredLines.Count | Should-Be 1
    }

    It 'makes no worker copy when it does not measure' {
        Mock New-PSMutationWorkerSandbox { throw 'a baseline that does not run made a sandbox copy' }
        $b = Get-PSMutationRunBaseline -Plan $script:plan -TestPath 't1.Tests.ps1', 't2.Tests.ps1' -SandboxRoot $script:coverageDir -Workers 3 -Subtrees @('tests')
        $b.DurationSeconds | Should-Be 0
    }

    It 'runs the test files it is given over a copy for each worker past the first, no more than there are files, and removes the copies' {
        # The copies of the baseline are its own. Two test files that ran side by side in one tree
        # could meet in a file they both write, and a run that fails for that is not one the
        # consumer's CI ever shows.
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1', 'copy2') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 1.0; CoveredLines = @{} } }
        Get-PSMutationRunBaseline -Plan $script:plan -TestPath 't1.Tests.ps1', 't2.Tests.ps1', 't3.Tests.ps1' -SandboxRoot $script:coverageDir -Workers 5 -Subtrees 'src', 'tests' -Measure -Quiet | Out-Null
        Should-Invoke New-PSMutationWorkerSandbox -Exactly 1 -ParameterFilter {
            $Count -eq 2 -and $SandboxRoot -eq $script:coverageDir -and ($Subtrees -join ',') -eq 'src,tests'
        }
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1 -ParameterFilter { ($WorkerRoot -join ',') -eq 'copy1,copy2' -and $TestPath.Count -eq 3 }
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy2' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 2
    }

    It 'removes its worker copies when the baseline is red' {
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $false; DurationSeconds = 1.0; CoveredLines = @{}; FailedTest = @('T') } }
        { Get-PSMutationRunBaseline -Plan $script:plan -TestPath 't1.Tests.ps1', 't2.Tests.ps1' -SandboxRoot $script:coverageDir -Workers 2 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw -ExceptionMessage 'Baseline suite is not green*'
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
    }

    It 'removes its worker copies when the baseline throws' {
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { throw 'a worker process ended' }
        { Get-PSMutationRunBaseline -Plan $script:plan -TestPath 't1.Tests.ps1', 't2.Tests.ps1' -SandboxRoot $script:coverageDir -Workers 2 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw -ExceptionMessage 'a worker process ended'
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
    }
}

Describe 'Get-PSMutationMeasuredSelection' {
    BeforeAll {
        $script:msDir = Join-Path $TestDrive 'measured'
        $null = New-Item -ItemType Directory -Path $script:msDir
        $script:msA = Join-Path $script:msDir 'a.ps1'
        # Line 2 is a default, which no command spans.
        "function Get-A {`n    param([int]`$n = 1)`n    `$n -gt 1`n    `$n -eq 2`n}" | Set-Content -LiteralPath $script:msA
        $script:msB = Join-Path $script:msDir 'b.ps1'
        'function Get-B { 1 -gt 1 }' | Set-Content -LiteralPath $script:msB
        $script:msTest = @{}
        foreach ($n in 'a', 'b', 'c') {
            $script:msTest[$n] = Join-Path $script:msDir "$n.Tests.ps1"
            '' | Set-Content -LiteralPath $script:msTest[$n]
        }
        function script:Measured([string[]]$Files, [switch]$NoCoverage, [switch]$NoMeasure, [string[]]$Operators = 'BinaryOperator') {
            Get-PSMutationMeasuredSelection -Scope $Files -SandboxRoot $script:msDir -Subtrees 'src' -Workers 2 -Quiet `
                -Plan @{ Mutate = $Files; AllTests = [string[]]@($script:msTest.b, $script:msTest.a, $script:msTest.c)
                    TestsByFile = @{ $script:msA = @($script:msTest.a); $script:msB = @($script:msTest.b, $script:msTest.c) } } `
                -Select @{ MutateFiles = $Files; Operators = $Operators; IgnoreCall = @() } -Measure:(-not $NoMeasure) -Coverage:(-not $NoCoverage)
        }
        function script:TestsOf([object[]]$Names) { @($Names | ForEach-Object { $script:msTest[$_] }) -join ',' }
    }

    BeforeEach {
        $script:ran = [System.Collections.Generic.List[string]]::new()
        $script:said = [System.Collections.Generic.List[string]]::new()
        Mock Write-PSMutationOutput { foreach ($l in $Lines) { $script:said.Add($l.Text) } }
        Mock New-PSMutationWorkerSandbox { , [string[]]@() }
        $script:first = @{ $script:msA = @(3) }
        Mock Invoke-PSMutationBaseline {
            $script:ran.Add($TestPath -join ',')
            $all = @{ $script:msA = [System.Collections.Generic.HashSet[int]]@(3, 4); $script:msB = [System.Collections.Generic.HashSet[int]]@(1) }
            $hit = @{}
            if ($script:ran.Count -eq 1) { foreach ($f in $script:first.Keys) { $hit[$f] = [System.Collections.Generic.HashSet[int]][int[]]$script:first[$f] } }
            else { $hit[$script:msA] = [System.Collections.Generic.HashSet[int]]@(4) }
            @{ Passed = $true; DurationSeconds = 3.0; WallSeconds = 2.0; Processes = $script:ran.Count; CoveredLines = $hit; CoverableLines = $all }
        }
    }

    It 'runs only the tests that cover the files, when these reach every line with a mutant' {
        $script:first = @{ $script:msA = @(3, 4) }
        $m = Measured $script:msA
        $script:ran | Should-BeCollection @(TestsOf 'a')
        $m.Measured | Should-BeTrue
        $m.Selection.Candidates.Count | Should-Be 2
        $m.Baseline.DurationSeconds | Should-Be 3
        $script:said | Should-BeCollection @("`nPSMutant - PowerShell mutation testing (sandboxed)`n  Running baseline suite...")
    }

    It 'runs the others too, each once, when a mutant is on a line these do not reach, and keeps that mutant' {
        $m = Measured $script:msA
        $script:ran | Should-BeCollection @((TestsOf 'a'), (TestsOf 'b', 'c'))
        $m.Selection.Candidates.Line | Should-BeCollection @(3, 4)
        $m.Selection.Uncovered.Count | Should-Be 0
        $m.Measured | Should-BeTrue
        "$($m.Baseline.DurationSeconds) $($m.Baseline.WallSeconds) $($m.Baseline.Processes)" | Should-Be '6 4 2'
        $script:said[1] | Should-Be '  Some mutants are on lines that these tests do not reach. Running the other 2 test file(s), which may reach them...'
    }

    It 'runs the one other test file, and leaves out a mutant that it does not reach either' {
        $m = Measured $script:msB
        $script:ran | Should-BeCollection @((TestsOf 'b', 'c'), (TestsOf 'a'))
        $m.Selection.Uncovered.Count | Should-Be 1
        $m.Selection.Candidates.Count | Should-Be 0
    }

    It 'does not run them for a mutant on a line that no command spans' {
        $script:first = @{ $script:msA = @(3, 4) }
        $m = Measured $script:msA -Operators 'BinaryOperator', 'NumberLiteral'
        $m.Selection.Uncovered.Count | Should-BeGreaterThan 0
        $script:ran.Count | Should-Be 1
    }

    It 'does not run them without the filter on covered lines' {
        $m = Measured $script:msA -NoCoverage
        $script:ran.Count | Should-Be 1
        $m.Selection.Candidates.Count | Should-Be 2
    }

    It 'runs everything once, in the order of the config, for all the files' {
        $null = Measured $script:msA, $script:msB
        $script:ran | Should-BeCollection @(TestsOf 'b', 'a', 'c')
    }

    It 'runs no test with nothing to mutate, or when not asked to measure' {
        (Measured @() -NoCoverage).Measured | Should-BeFalse
        (Measured $script:msA -NoMeasure -NoCoverage).Measured | Should-BeFalse
        $script:ran.Count | Should-Be 0
    }
}

Describe 'Get-PSMutationSuiteGroup' {
    It 'yields each distinct suite once, in the order candidates first use it' {
        # Two files mapped to the same tests are ONE suite to prove, and every candidate of a file
        # shares its file's -- so without the dedupe the check would run a suite once per mutant.
        $c = @(
            [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'a.ps1' },
            [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'c.ps1' }
        )
        $map = @{ 'a.ps1' = @('a.Tests.ps1'); 'b.ps1' = @('b.Tests.ps1', 'x.Tests.ps1'); 'c.ps1' = @('a.Tests.ps1') }
        $groups = Get-PSMutationSuiteGroup -Candidates $c -TestsByFile $map -AllTests @('all.Tests.ps1')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'b.Tests.ps1+x.Tests.ps1 | a.Tests.ps1'
    }

    It 'tells two suites apart that would read alike run together with spaces' {
        # A path may hold a space: 'a b' + 'c' and 'a' + 'b c' are two suites.
        $c = @([pscustomobject]@{ File = 'p.ps1' }, [pscustomobject]@{ File = 'q.ps1' })
        $map = @{ 'p.ps1' = @('a b', 'c'); 'q.ps1' = @('a', 'b c') }
        $groups = Get-PSMutationSuiteGroup -Candidates $c -TestsByFile $map -AllTests @('all')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'a b+c | a+b c'
    }

    It 'falls back to the whole suite for an unmapped file, as a mutant of it would' {
        $groups = Get-PSMutationSuiteGroup -Candidates @([pscustomobject]@{ File = 'z.ps1' }) -TestsByFile @{} `
            -AllTests @('one.Tests.ps1', 'two.Tests.ps1')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'one.Tests.ps1+two.Tests.ps1'
    }

    It 'yields nothing for no candidates' {
        # Not wrapped in @(): the result is comma-returned, and @() would count the empty array as one.
        (Get-PSMutationSuiteGroup -Candidates @() -TestsByFile @{} -AllTests @('t.ps1')).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationWorkerGreenFault' {
    It 'says nothing about a suite that passed' {
        Should-BeNull -Actual (Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }) `
                -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5)
    }

    It 'refuses a suite that passed by running no test (#251)' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 0; Killers = @() }) `
            -Suite @('tests/a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5
        $f | Should-Be 'The unmutated covering suite ran no test in a clean runspace: tests/a.Tests.ps1 in worker 1. Every test in it was skipped or never discovered, so it cannot pass a verdict on any mutant it covers.'
    }

    It 'names the suite, the worker and the failed tests, and what may differ between the two' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one', 'A.two') }) `
            -Suite @('tests/a.Tests.ps1', 'tests/b.Tests.ps1') -WorkerId 2 -TimeoutSeconds 5
        # Anchored at both ends, so a broken concatenation -- which QUOTES the text so far -- cannot match.
        $f | Should-BeLikeString 'The covering suite passed the baseline but fails in a worker*'
        $f | Should-BeLikeString '*: tests/a.Tests.ps1, tests/b.Tests.ps1 in worker 2. Failed: A.one; A.two. Both are clean runspaces*'
        $f | Should-BeLikeString '*a worker runs its own copy, so an absolute path into another copy*'
        $f | Should-BeLikeString '*scored Killed by that failure rather than by a test.'
    }

    It 'says an unmutated suite that ended its worker process would kill every mutant (#256)' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 7
        $f | Should-Be 'The unmutated covering suite ended the worker process running it: a.Tests.ps1 in worker 1. Something in it calls [Environment]::Exit or overflows the stack, and every mutant it covers would be scored Killed by that rather than by a test.'
    }

    It 'says an unmutated suite that overran would time out every mutant' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 7
        $f | Should-Be 'The unmutated covering suite did not finish within the per-mutant timeout of 7 s: a.Tests.ps1 in worker 1. Every mutant it covers would time out, and a timeout scores with the kills. When it is only slow here, raise timeoutFloorSeconds or timeoutFactor.'
    }

    It 'says of a <Result> suite that passed before that something may have been left behind' -ForEach @(
        @{ Result = 'TimedOut'; End = 'raise timeoutFloorSeconds or timeoutFactor.' }
        @{ Result = 'Crashed'; End = 'scored Killed by that rather than by a test.' }
    ) {
        # Without it the reader looks for a limit that is too short, or for an exit call.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = $Result; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 7 -Again
        $f | Should-BeLikeString "The unmutated covering suite *$End It passed there before, so a test file may leave something behind that causes this, such as a process, a lock or a file -- this suite itself or another one."
    }
}

Describe 'Get-PSMutationWorkerGreenFault, for a suite that runs again' {
    It 'says that something was left behind, not that the sandbox differs' {
        # The suite passed in a worker before, so the sandbox is not what broke it.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked') }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5 -Again
        $f | Should-Be ('The covering suite passed in a worker but fails when it runs again after the other covering suites, as it does between mutants: ' +
            'a.Tests.ps1 in worker 1. Failed: A.one -- locked. Either a test file leaves something behind, such as a file, a lock or a static property of a .NET class -- this suite itself or another one -- ' +
            'or two suites need the same port or file at the same moment. ' +
            'Every mutant it covers would be scored Killed by that failure rather than by a test.')
    }

    It 'refuses nothing when the suite passes again' {
        Should-BeNull -Actual (Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }) `
                -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5 -Again)
    }
}

Describe 'Get-PSMutationTestFileMap' {
    It 'gives a folder its test files, hidden ones too and nothing else, and a file itself' {
        $root = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path "$root/all/deep", "$root/empty" -Force | Out-Null
        foreach ($f in 'one.ps1', 'all/z.Tests.ps1', 'all/deep/b.Tests.ps1', 'all/.h.Tests.ps1', 'all/helper.ps1') { Set-Content -LiteralPath "$root/$f" -Value '1' }
        [System.IO.File]::SetAttributes("$root/all/.h.Tests.ps1", [System.IO.FileAttributes]::Hidden)
        $file, $folder, $empty = (Join-Path $root 'one.ps1'), (Join-Path $root 'all'), (Join-Path $root 'empty')
        $map = Get-PSMutationTestFileMap -Path $file, $folder, $empty
        $map[$file] | Should-BeCollection @($file)
        $map[$folder] | Should-BeCollection @((Join-Path $folder '.h.Tests.ps1'), (Join-Path $folder 'deep/b.Tests.ps1'), (Join-Path $folder 'z.Tests.ps1'))
        $map[$empty].Count | Should-Be 0
    }

    It 'keeps a file that is not there, and keeps apart two names that differ only in capitals' {
        # The run itself refuses a missing one, in a message that says what to do.
        $map = Get-PSMutationTestFileMap -Path 'x/a.Tests.ps1', 'x/A.Tests.ps1'
        $map['x/a.Tests.ps1'] | Should-BeCollection @('x/a.Tests.ps1')
        $map['x/A.Tests.ps1'] | Should-BeCollection @('x/A.Tests.ps1')
    }
}

Describe 'Get-PSMutationReloadFault (#249)' {
    # Two things PowerShell keeps for the life of the PROCESS, measured: a module loaded with
    # `using module <path>` (stale even in a fresh runspace) and a type compiled by Add-Type.
    # Every mutant runs in this one process, so their mutants would be judged on code that did
    # not run. The rest -- Import-Module with or without -Force -- is unloaded per mutant.
    BeforeEach {
        $script:box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:box 'src'), (Join-Path $script:box 'tests') -Force | Out-Null
        $script:mod = Join-Path $script:box 'src/M.psm1'
        'class K { }' | Set-Content -LiteralPath $script:mod
        function script:Put { param([string]$Rel, [string]$Text)
            $p = Join-Path $script:box $Rel; Set-Content -LiteralPath $p -Value $Text; return $p }
    }

    It 'says nothing when nothing is loaded that way' {
        $t = Put 'tests/a.Tests.ps1' "BeforeAll { Import-Module `$PSScriptRoot/../src/M.psm1 }"
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box)
    }

    It 'refuses `using module` of a path inside the sandbox, naming file, line and statement' -ForEach @(
        @{ Spelling = '../src/M.psm1' }
        @{ Spelling = '..\src\M.psm1' }
    ) {
        $t = Put 'tests/a.Tests.ps1' "# header`nusing module $Spelling`nDescribe 'a' { }"
        $f = Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box
        $f | Should-BeLikeString 'PSMutant evaluates many mutants in each PowerShell process, and PowerShell keeps these for a process''s whole life*'
        # ? for each backtick: in a -like pattern a backtick is the escape character. And ${Spelling}
        # braced, because PowerShell 7 allows ? in a variable name: "$Spelling?" names another variable.
        $f | Should-BeLikeString "*`n  tests/a.Tests.ps1:2 loads the code under test with ?using module ${Spelling}?, which the process keeps*Import it with Import-Module, or dot-source it, in a BeforeAll."
    }

    It 'refuses a manifest by path too' {
        $psd = Put 'src/M.psd1' "@{ RootModule = 'M.psm1'; ModuleVersion = '1.0' }"
        $t = Put 'tests/a.Tests.ps1' "using module ./../src/M.psd1"
        (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box) |
            Should-BeLikeString '*tests/a.Tests.ps1:1 loads*'
        Test-Path $psd | Should-BeTrue
    }

    It 'leaves alone <Name>' -ForEach @(
        @{ Name = 'a module by bare name, which is installed and never mutated'; Code = 'using module Pester' }
        @{ Name = 'a path that resolves outside the sandbox'; Code = 'using module ../../elsewhere/Other.psm1' }
        @{ Name = 'using namespace, which loads nothing'; Code = 'using namespace System.Text' }
    ) {
        $t = Put 'tests/a.Tests.ps1' $Code
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box)
    }

    It 'checks the mutate files as well as the tests' {
        $m = Put 'src/user.ps1' 'using module ./M.psm1'
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @() -SandboxRoot $script:box) |
            Should-BeLikeString '*src/user.ps1:1 loads*'
    }

    It 'refuses a mutant INSIDE an Add-Type call, and only that one' {
        $src = "function Get-T { 1 }`nAdd-Type -TypeDefinition 'public class T249 { }'`n`$x = 'after'"
        $m = Put 'src/t.ps1' $src
        $inside = $src.IndexOf("'public")
        $after = $src.IndexOf("'after'")
        $cands = @(
            [pscustomobject]@{ File = $m; Line = 2; StartOffset = $inside; EndOffset = $inside + 5; Description = 'inside'; Operator = 'StringLiteral' }
            [pscustomobject]@{ File = $m; Line = 3; StartOffset = $after; EndOffset = $after + 7; Description = 'outside' }
        )
        $f = Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates $cands -SandboxRoot $script:box
        $f | Should-BeLikeString "*`n  src/t.ps1:2 has a mutant inside an Add-Type call (inside), and a compiled type cannot be compiled again in the process. Leave StringLiteral out of 'operators' for this file's run."
        $f | Should-NotBeLikeString '*(outside)*'
        # The operator that made it, which is not always the one for texts.
        $cands[0].Operator = 'SwitchParameter'
        Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates $cands -SandboxRoot $script:box |
            Should-BeLikeString "*Leave SwitchParameter out of 'operators'*"
    }

    It 'finds an Add-Type call inside a function body, where it usually lives, also with its module' {
        # Nested script blocks are searched: a function body is one, and a search of the top level
        # alone would miss every Add-Type that is not at the top of the file.
        $src = "function Initialize-T {`n    Microsoft.PowerShell.Utility\Add-Type -TypeDefinition 'public class T249n { }'`n}"
        $m = Put 'src/nested.ps1' $src
        $at = $src.IndexOf("'public")
        $c = [pscustomobject]@{ File = $m; Line = 2; StartOffset = $at; EndOffset = $at + 5; Description = 'nested' }
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($c) -SandboxRoot $script:box) |
            Should-BeLikeString '*src/nested.ps1:2 has a mutant inside an Add-Type call (nested)*'
    }

    It 'counts a mutant at either edge of the Add-Type call as inside' {
        # The two comparisons are inclusive: a mutant spanning the whole call still changes it.
        $src = "Add-Type -TypeDefinition 'x'"
        $m = Put 'src/edge.ps1' $src
        $whole = [pscustomobject]@{ File = $m; Line = 1; StartOffset = 0; EndOffset = $src.Length; Description = 'whole' }
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($whole) -SandboxRoot $script:box) |
            Should-BeLikeString '*(whole)*'
        $past = [pscustomobject]@{ File = $m; Line = 1; StartOffset = 0; EndOffset = $src.Length + 1; Description = 'past' }
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($past) -SandboxRoot $script:box)
    }

    It 'lists every fault, one per line' {
        $t1 = Put 'tests/a.Tests.ps1' 'using module ../src/M.psm1'
        $t2 = Put 'tests/b.Tests.ps1' 'using module ../src/M.psm1'
        $f = Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t1, $t2) -Candidates @() -SandboxRoot $script:box
        @($f -split "`n" | Where-Object { $_ -like '  tests/*' }).Count | Should-Be 2
    }
}

Describe 'Get-PSMutationFileSecond (#253)' {
    It 'gives each file its covering suite''s time, shared where files share a suite' {
        $c = @([pscustomobject]@{ File = 'a.ps1' }, [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'c.ps1' })
        $map = @{ 'a.ps1' = @('x.Tests.ps1'); 'b.ps1' = @('x.Tests.ps1') }
        $by = Get-PSMutationFileSecond -Candidates $c -TestsByFile $map -AllTests @('all.Tests.ps1', 'x.Tests.ps1') `
            -SuiteSeconds @{ 'x.Tests.ps1' = 2.5; "all.Tests.ps1`nx.Tests.ps1" = 9.0 }
        "$($by['a.ps1'])/$($by['b.ps1'])/$($by['c.ps1'])" | Should-Be '2.5/2.5/9'
    }
}

Describe 'Invoke-PSMutationBaseline' {
    BeforeEach {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Start-PSMutationNextProcess { }
    }
    # The baseline run is what decides (a) whether mutation may proceed at all and
    # (b) which lines are covered, i.e. which mutants are even worth evaluating. It
    # was only ever exercised end-to-end, so its result-shaping was unpinned. Pester
    # itself is mocked here: the point is what this function does with the result.
    It 'reports a passing suite and collapses covered lines per file' {
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Passed'
                CodeCoverage = [pscustomobject]@{
                    # The shape Pester reports: Line is StartLine, and the extent travels with it.
                    CommandsExecuted = @(
                        [pscustomobject]@{ File = $script:fixture; Line = 3; StartLine = 3; StartColumn = 5; EndLine = 3 }
                        [pscustomobject]@{ File = $script:fixture; Line = 7; StartLine = 7; StartColumn = 5; EndLine = 7 }
                        # Same line reported twice -- one command per statement means
                        # this is normal, and the line must not be counted twice.
                        [pscustomobject]@{ File = $script:fixture; Line = 3; StartLine = 3; StartColumn = 20; EndLine = 3 }
                    )
                    CommandsMissed   = @(
                        [pscustomobject]@{ File = $script:fixture; Line = 5; StartLine = 5; StartColumn = 5; EndLine = 5 }
                    )
                }
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeTrue
        $key = [System.IO.Path]::GetFullPath($script:fixture)
        $r.CoveredLines[$key].Count     | Should-Be 2
        $r.CoveredLines[$key].Contains(3) | Should-BeTrue
        $r.CoveredLines[$key].Contains(7) | Should-BeTrue
        # The missed command reaches the collector too, and leaves its line uncovered.
        $r.CoveredLines[$key].Contains(5) | Should-BeFalse
        $r.DurationSeconds | Should-BeGreaterThanOrEqual 0
    }

    It 'runs the suite in a runspace of its own, never through Invoke-Pester in this module (#322)' {
        # Called from here, Pester runs the suite in this module's session state: a consumer's
        # `Mock -ModuleName $null` captures nothing and a parameter filter can read our variables.
        Mock Invoke-Pester { throw 'the baseline called Invoke-Pester from inside the module' }
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        (Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir).Passed |
            Should-BeTrue
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1
        Should-Invoke Invoke-Pester -Exactly 0
    }

    It 'measures coverage with breakpoints, which survive a class where the tracer does not (#270)' {
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }
        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.CodeCoverage.UseBreakpoints.Value -eq $true }
    }

    It 'asks Pester for no CI output of its own' {
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.Output.CIFormat.Value -eq 'None' }
    }

    It 'turns CI output off where the Pester has the setting, and adds nothing where it does not' {
        # Both arms against stand-ins: every Pester CI installs for the suite has CIFormat, so the
        # false arm would otherwise never run. Pester 5.2.2 does not have it (measured).
        $new = [pscustomobject]@{ Verbosity = 'None'; CIFormat = 'Auto' }
        Set-PSMutationCiFormatOff -Output $new
        $new.CIFormat | Should-Be 'None'
        $old = [pscustomobject]@{ Verbosity = 'None' }
        Set-PSMutationCiFormatOff -Output $old
        $old.PSObject.Properties['CIFormat'] | Should-BeNull
    }

    It 'leaves the setting alone on a Pester that does not have it' {
        # Pester 5.2.2 has no UseBreakpoints (measured): it only ever had breakpoints, and
        # assigning a property that is not there would fail the run for nothing.
        $old = [pscustomobject]@{ Enabled = $true }
        Set-PSMutationCoverageBreakpoint -CodeCoverage $old
        $old.PSObject.Properties['UseBreakpoints'] | Should-BeNull
        $new = [pscustomobject]@{ Enabled = $true; UseBreakpoints = $false }
        Set-PSMutationCoverageBreakpoint -CodeCoverage $new
        $new.UseBreakpoints | Should-BeTrue
    }

    It 'asks Pester for the result object and for coverage' {
        # Both flags are invisible to a mocked test unless the configuration itself is
        # asserted, and both are load-bearing: without PassThru there is no result
        # object to read at all, and without CodeCoverage enabled every candidate looks
        # uncovered -- so coveredLinesOnly would quietly reduce the run to nothing and
        # report a perfect score over zero mutants.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.Run.PassThru.Value -eq $true -and $Configuration.CodeCoverage.Enabled.Value -eq $true
        }
    }

    It 'leaves the tracer OFF unless asked, and still returns a usable baseline' {
        # The tracer is a +24% surcharge on this repo's own suite, and two run shapes never read
        # a covered line -- a config with coveredLinesOnly off, and any recheck. Off by default
        # so paying for it is a decision rather than the absence of one.
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.CodeCoverage.Enabled.Value -eq $false }
        # An EMPTY map, which is the true answer -- nothing was measured. Reaching this line at
        # all is half the test: Pester reports no CommandsExecuted with the tracer off, and
        # `$null | ForEach-Object` runs its body ONCE with $_ = $null, so the collector used to
        # hand GetFullPath an empty string and the whole run died inside the baseline.
        $r.CoveredLines.Count | Should-Be 0
        $r.Passed | Should-BeTrue
    }

    It 'keys covered lines by FULL path, whatever Pester reported' {
        # Candidates carry absolute paths, so a relative key here would match nothing
        # and every mutant would look uncovered -- an empty run reported as success.
        Push-Location ([System.IO.Path]::GetTempPath())
        try {
            $leaf = Split-Path $script:fixture -Leaf
            Mock Invoke-PSMutationIsolatedPester {
                [pscustomobject]@{
                    Result       = 'Passed'
                    CodeCoverage = [pscustomobject]@{ CommandsExecuted = @([pscustomobject]@{ File = $leaf; Line = 1; StartLine = 1; StartColumn = 1; EndLine = 1 }) }
                }
            }
            $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
            @($r.CoveredLines.Keys)[0] | Should-Be ([System.IO.Path]::GetFullPath($leaf))
        }
        finally { Pop-Location }
    }

    It 'reports a failing suite so the run can refuse to start' {
        # Mutating against a red suite is meaningless: every mutant "dies" for the
        # reason the suite was already failing.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Failed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeFalse
        $r.CoveredLines.Count | Should-Be 0
    }
}

Describe 'Invoke-PSMutationBaselineSet' {
    # The scheduler alone: Start and Receive are mocked, so no process starts here. Each worker runs
    # one test file at a time, the runs come back in the order of the test files whichever finishes
    # first, and every worker it used is ended when it returns or throws.
    BeforeAll {
        # The two members of an invocation's async result that the scheduler reads: the handle it
        # waits on, and whether the run is over. The second is read off the first, as a real one
        # sets both together.
        function script:AsyncOf([System.Threading.WaitHandle]$Handle) {
            $async = [pscustomobject]@{ AsyncWaitHandle = $Handle }
            $async | Add-Member -MemberType ScriptProperty -Name IsCompleted -Value { $this.AsyncWaitHandle.WaitOne(0) }
            $async
        }
        function script:BaselineJob([int]$WorkerId, [int]$Index, [System.Threading.ManualResetEvent]$Done) {
            [pscustomobject]@{
                WorkerId = $WorkerId; Index = $Index; Root = "root$WorkerId"; TestPath = "t$Index"
                Async = (AsyncOf -Handle $Done)
            }
        }
    }

    BeforeEach {
        $script:busy = [System.Collections.Generic.HashSet[int]]::new()
        $script:started = [System.Collections.Generic.List[string]]::new()
        $script:events = @{}
        $script:states = [System.Collections.Generic.List[string]]::new()
        Mock Start-PSMutationBaselineJob {
            # A worker that already has a job in flight is never handed another.
            if (-not $script:busy.Add($WorkerId)) { throw "worker $WorkerId was given a second test file" }
            $script:started.Add("$($WorkerId):$TestPath")
            $index = [array]::IndexOf($script:paths, $TestPath)
            # The first test file finishes only once the second has been collected: out of order.
            $script:events[$index] = [System.Threading.ManualResetEvent]::new($index -ne 0)
            BaselineJob -WorkerId $WorkerId -Index $index -Done $script:events[$index]
        }
        Mock Receive-PSMutationBaselineJob {
            [void]$script:busy.Remove($Job.WorkerId)
            $script:states.Add("$($Job.Index):$State")
            if ($Job.Index -eq 1) { [void]$script:events[0].Set() }
            [pscustomobject]@{ Result = 'Passed'; Seconds = 1; Covered = @{}; Failed = @(); Index = $Job.Index }
        }
        Mock Close-PSMutationWarmRunspace { }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Mock Test-PSMutationWorkerExited { $false }
        $script:ahead = [System.Collections.Generic.HashSet[string]]::new()
        Mock Start-PSMutationNextProcess { [void]$script:ahead.Add("$($WorkerId) after $($script:started.Count)") }
    }

    It 'runs every test file once, one at a time in each worker, and returns the runs in the order of the test files' {
        # A schedule that stops receiving waits forever. Bounded here, it fails this test at once,
        # where it would otherwise hold the suite until the run cut it off.
        $script:waits = 0
        Mock Wait-PSMutationBaselineJob {
            if (++$script:waits -gt 20) { throw 'the baseline kept waiting and received no run' }
            $handles = [System.Threading.WaitHandle[]]@(foreach ($j in $Schedule.InFlight) { if ($null -ne $j) { $j.Async.AsyncWaitHandle } })
            [void][System.Threading.WaitHandle]::WaitAny($handles, 100)
        }
        $script:paths = [string[]]@('t0', 't1', 't2')
        $runs = Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @('m') -SandboxRoot 'root0' -WorkerRoot 'root1'
        @($runs | ForEach-Object { $_.Index }) -join ',' | Should-Be '0,1,2'
        $script:started.Count | Should-Be 3
        @($script:started | ForEach-Object { $_.Split(':')[1] } | Sort-Object) -join ',' | Should-Be 't0,t1,t2'
        # Both workers took a file at the start, before either had finished one.
        $script:started[0] | Should-Be '0:t0'
        $script:started[1] | Should-Be '1:t1'
        # Each was read once it had finished, and not before: the first only after the second.
        $script:states -join ',' | Should-Be '1:Complete,0:Complete,2:Complete'
        # The process each worker needs for its mutants starts beside the last test files, and not before
        # them: it would take time from the baseline.
        ($script:ahead | Sort-Object) -join ',' | Should-Be '0 after 3,1 after 3'
    }

    It 'keeps waiting, a second at a time, for a test file still running, and resumes its worker at each look' {
        # Finishes 1.7s in: after the first one-second slice, also on a slow machine. A worker process that ends completes
        # no handle, so the scheduler must look again at least that often.
        Mock Start-PSMutationBaselineJob {
            $late = [System.Threading.Tasks.Task]::Delay(1700)
            [pscustomobject]@{
                WorkerId = $WorkerId; Index = 0; Root = 'root0'; TestPath = $TestPath
                Async = (AsyncOf -Handle ([System.IAsyncResult]$late).AsyncWaitHandle)
            }
        }
        $script:paths = [string[]]@('t0')
        $runs = Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1'
        @($runs).Count | Should-Be 1
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 2 -ParameterFilter { $WorkerId -eq 0 }
        $script:states -join ',' | Should-Be '0:Complete'
    }

    It 'gives each worker its own sandbox and the primary sandbox to worker 0' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @('m') -SandboxRoot 'root0' -WorkerRoot 'root1' -Coverage | Out-Null
        Should-Invoke Start-PSMutationBaselineJob -Exactly 1 -ParameterFilter {
            $WorkerId -eq 0 -and $WorkerRoot -eq 'root0' -and $SandboxRoot -eq 'root0' -and $TestPath -eq 't0' -and $Coverage -and ($MutateFiles -join ',') -eq 'm'
        }
        Should-Invoke Start-PSMutationBaselineJob -Exactly 1 -ParameterFilter {
            $WorkerId -eq 1 -and $WorkerRoot -eq 'root1' -and $SandboxRoot -eq 'root0' -and $TestPath -eq 't1'
        }
    }

    It 'starts no more workers than there are test files, and ends every worker it started' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1', 'root2' | Out-Null
        Should-Invoke Start-PSMutationBaselineJob -Exactly 0 -ParameterFilter { $WorkerId -eq 2 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 2
    }

    It 'resumes a worker stopped at a breakpoint while its test file runs' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' | Out-Null
        Should-Invoke Resume-PSMutationWorkerBreakpoint -ParameterFilter { $WorkerId -eq 0 }
    }

    It 'hands a worker whose process ended to Receive as Crashed' {
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 1 }
        Mock Receive-PSMutationBaselineJob {
            [void]$script:busy.Remove($Job.WorkerId)
            if ($State -eq 'Crashed') { throw "crashed: $($Job.TestPath)" }
            [pscustomobject]@{ Result = 'Passed'; Seconds = 1; Covered = @{}; Failed = @() }
        }
        # Never finishes on its own: only the ended process can let the scheduler go on.
        Mock Start-PSMutationBaselineJob {
            BaselineJob -WorkerId $WorkerId -Index ([array]::IndexOf($script:paths, $TestPath)) -Done ([System.Threading.ManualResetEvent]::new($WorkerId -eq 0))
        }
        $script:paths = [string[]]@('t0', 't1')
        { Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' } |
            Should-Throw -ExceptionMessage 'crashed: t1'
    }

    It 'ends every worker when a run fails, the one still running too' {
        $script:paths = [string[]]@('t0', 't1')
        Mock Start-PSMutationBaselineJob {
            $index = [array]::IndexOf($script:paths, $TestPath)
            BaselineJob -WorkerId $WorkerId -Index $index -Done ([System.Threading.ManualResetEvent]::new($index -eq 1))
        }
        Mock Receive-PSMutationBaselineJob { throw 'the run of t1 failed' }
        { Invoke-PSMutationBaselineSet -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' } |
            Should-Throw -ExceptionMessage 'the run of t1 failed'
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }
}

Describe 'Invoke-PSMutationBaseline, one Pester run for each test file' {
    BeforeEach {
        Mock Start-PSMutationWorkerCall { CallHere -WorkerId $WorkerId -Function $Function -Arguments $Arguments }
        Mock Start-PSMutationNextProcess { }
    }
    # PowerShell clears its cache of compiled script files at about 1024 entries, and a breakpoint
    # does not bind to a compile made after the clear. A Pester run of its own for each test file
    # sets the breakpoints again. The real cache clear is in EndToEndProjects.Tests.ps1; here Pester is
    # mocked, and the point is how the runs are split and joined.
    BeforeAll {
        function script:Run([string]$Result, [int[]]$Hit, [int[]]$Miss, [object[]]$Failed) {
            $cmd = { param($l) [pscustomobject]@{ File = $script:fixture; Line = $l; StartLine = $l; StartColumn = 5; EndLine = $l } }
            [pscustomobject]@{
                Result       = $Result
                CodeCoverage = [pscustomobject]@{
                    CommandsExecuted = @(foreach ($l in $Hit) { & $cmd $l })
                    CommandsMissed   = @(foreach ($l in $Miss) { & $cmd $l })
                }
                Failed       = $Failed
            }
        }
        function script:Failure([string]$Name, [string]$Message) {
            [pscustomobject]@{ ExpandedPath = $Name; ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = $Message } }) }
        }
        $script:key = [System.IO.Path]::GetFullPath($script:fixture)
    }

    It 'runs each test file in a Pester run of its own, and each test file once' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'a.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 2
        foreach ($name in 'a.Tests.ps1', 'b.Tests.ps1') {
            Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
                (@($Configuration.Run.Path.Value) | Split-Path -Leaf) -join ',' -eq $name
            }
        }
    }

    It 'covers a line that any of the runs covered' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' -Hit 3 -Miss 5, 7 } -ParameterFilter { $Configuration.Run.Path.Value -like '*a.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' -Hit 7 -Miss 3, 5 } -ParameterFilter { $Configuration.Run.Path.Value -like '*b.Tests.ps1' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage
        @($r.CoveredLines[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
    }

    It 'is green only when every run is green, and runs no file a second time' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Failed' -Failed (Failure 'A.one' 'bad a') } -ParameterFilter { $Configuration.Run.Path.Value -like '*a.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Failed' -Failed (Failure 'B.two' '') } -ParameterFilter { $Configuration.Run.Path.Value -like '*b.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' } -ParameterFilter { $Configuration.Run.Path.Value -like '*c.Tests.ps1' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'c.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir
        $r.Passed | Should-BeFalse
        $r.FailedTest -join ' | ' | Should-Be 'A.one -- bad a | B.two'
        $r.Unexplained | Should-Be 1
        $r.TestFiles | Should-Be 3
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 3
    }

    It 'splits a folder into its test files, and runs a file that is named beside it once' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'sub'), (Join-Path $dir 'none'), (Join-Path $dir 'folder.Tests.ps1') | Out-Null
        foreach ($n in 'one.Tests.ps1', 'helper.ps1', 'sub/two.Tests.ps1') { Set-Content -LiteralPath (Join-Path $dir $n) -Value '#' }
        $one = Join-Path $dir 'one.Tests.ps1'
        $none = Join-Path $dir 'none'
        # The error stream too: a path that is not there is Pester's to report, and is not looked into here.
        $got = @(Get-PSMutationBaselineTestFile -Path $dir, $one, $none, 'gone.Tests.ps1', 'gone.Tests.ps1' 2>&1)
        $got -join '|' | Should-Be (@($one, (Join-Path (Join-Path $dir 'sub') 'two.Tests.ps1'), 'gone.Tests.ps1') -join '|')
        # Nothing to run at all: the folder stays, and Pester says that it holds no test file.
        @(Get-PSMutationBaselineTestFile -Path $none) -join '|' | Should-Be $none
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        Invoke-PSMutationBaseline -TestPath $dir -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 2
    }

    It 'keeps a folder with a hidden test file whole' {
        # Pester runs a hidden file as part of its folder and refuses to open it by its own path.
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($n in 'one.Tests.ps1', '.two.Tests.ps1') { Set-Content -LiteralPath (Join-Path $dir $n) -Value '#' }
        # On Windows a leading dot hides nothing.
        if ($IsWindows) { (Get-Item -LiteralPath (Join-Path $dir '.two.Tests.ps1')).Attributes = 'Hidden' }
        @(Get-PSMutationBaselineTestFile -Path $dir) -join '|' | Should-Be $dir
    }

    It 'hands Pester a path with [ ] in it as that path, not as a wildcard' {
        # Real, because Pester is what reads the path: unescaped it finds no test file here.
        $dir = Join-Path $TestDrive 'odd[x]'
        [void][System.IO.Directory]::CreateDirectory($dir)
        [System.IO.File]::WriteAllText((Join-Path $dir 'a[1].Tests.ps1'), "Describe 'd' { It 'i' { 1 | Should -Be 1 } }")
        $r = Invoke-PSMutationBaseline -TestPath $dir -MutateFiles @() -SandboxRoot $script:coverageDir
        $r.Passed | Should-BeTrue
    }

    It 'covers a source file with [ ] in its name, and not the one its wildcard would match' {
        $dir = Join-Path $TestDrive 'oddsource'
        [void][System.IO.Directory]::CreateDirectory($dir)
        $odd = Join-Path $dir 'a[1].ps1'
        $decoy = Join-Path $dir 'a1.ps1'
        foreach ($f in $odd, $decoy) { [System.IO.File]::WriteAllText($f, "function Get-It {`n    'it'`n}") }
        $test = Join-Path $dir 'a.Tests.ps1'
        [System.IO.File]::WriteAllText($test, "Describe 'd' { It 'i' { . '$odd'; Get-It | Should -Be 'it' } }")
        $r = Invoke-PSMutationBaseline -TestPath $test -MutateFiles @($odd, $decoy) -SandboxRoot $script:coverageDir -Coverage
        $r.Passed | Should-BeTrue
        @($r.CoveredLines[$odd]) -join ',' | Should-Be '2'
        @($r.CoveredLines[$decoy] | Where-Object { $_ }).Count | Should-Be 0
    }

    It 'runs them one after another in one worker process, over the sandbox itself, when it has no worker sandbox' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir
        Should-Invoke Start-PSMutationWorkerCall -Exactly 2 -ParameterFilter {
            $WorkerId -eq 0 -and $Function -eq 'Invoke-PSMutationBaselineFile' -and $Arguments.SandboxRoot -eq $script:coverageDir
        }
        $r.Processes | Should-Be 1
    }

    It 'runs them in worker processes, each test file once, when it has worker sandboxes' {
        # A worker process clears only its own script cache, so each run keeps its breakpoints. The
        # runs come back as plain data.
        Mock Invoke-PSMutationBaselineSet {
            , @(
                [pscustomobject]@{ Result = 'Passed'; Seconds = 1.0; Covered = @{ $script:key = @(3) }; Failed = @() }
                [pscustomobject]@{ Result = 'Passed'; Seconds = 2.0; Covered = @{ $script:key = @(7) }; Failed = @() }
            )
        }
        # One copy is enough: worker 0 runs over the primary sandbox.
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'a.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage -WorkerRoot 'w1'
        Should-Invoke Invoke-PSMutationBaselineSet -Exactly 1 -ParameterFilter {
            ($TestPath -join ',') -eq 'a.Tests.ps1,b.Tests.ps1' -and ($WorkerRoot -join ',') -eq 'w1' -and
            $SandboxRoot -eq $script:coverageDir -and ($MutateFiles -join ',') -eq $script:fixture -and $Coverage
        }
        @($r.CoveredLines[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
        $r.Passed | Should-BeTrue
        $r.Processes | Should-Be 2
    }
}

Describe 'Wait-PSMutationGreenJob' {
    BeforeAll {
        # A job that finishes after this many milliseconds, or never.
        function script:GreenStub([int]$WorkerId, [int]$Milliseconds = -1) {
            [pscustomobject]@{ WorkerId = $WorkerId; Async = [System.IAsyncResult][System.Threading.Tasks.Task]::Delay($Milliseconds)
                Clock = [System.Diagnostics.Stopwatch]::StartNew(); Run = $null }
        }
        Mock Receive-PSMutationJob { [pscustomobject]@{ Result = "Passed $($Job.WorkerId)" } }
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = "$Outcome $($Job.WorkerId)" } }
        # Fails a wait that never ends. Without it such a mutant runs to the time limit, twice.
        Mock Resume-PSMutationWorkerBreakpoint { if (++$script:looks -gt 60) { throw 'The wait does not end.' } }
        Mock Test-PSMutationWorkerExited { $false }
    }
    BeforeEach { $script:looks = 0 }

    It 'keeps waiting, slice after slice, for a job that is still running inside its timeout' {
        # The second finishes in the second one-second slice, also when the wait starts half a second late.
        $jobs = (GreenStub 4 0), (GreenStub 5 1700)
        Wait-PSMutationGreenJob -Job $jobs -TimeoutSeconds 10
        $jobs.Run.Result | Should-BeCollection @('Passed 4', 'Passed 5')
        Should-Invoke Receive-PSMutationJob -Exactly 1 -ParameterFilter { $Job.WorkerId -eq 4 }
        # Resumed at every slice, so a worker stopped at a breakpoint does not wait out the timeout.
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 3 -ParameterFilter { $WorkerId -eq 5 }
    }

    It 'lets the time limits of all workers run at the same moment, and none sooner' {
        $jobs = (GreenStub 4), (GreenStub 5), (GreenStub 6)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationGreenJob -Job $jobs -TimeoutSeconds 1
        $jobs.Run.Result | Should-BeCollection @('TimedOut 4', 'TimedOut 5', 'TimedOut 6')
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 0.9
        # One after another they take 3 seconds.
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2.7
    }

    It 'notices a worker that died while one before it still runs' {
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 5 }
        $script:order = @()
        Mock Stop-PSMutationJob { $script:order += "$Outcome $($Job.WorkerId)"; [pscustomobject]@{ Result = $Outcome } }
        Wait-PSMutationGreenJob -Job (GreenStub 4), (GreenStub 5) -TimeoutSeconds 2
        $script:order | Should-BeCollection @('Crashed 5', 'TimedOut 4')
    }
}

Describe 'the schedule of the unmutated check' {
    # No process and no Pester: each job is a stub, so these say which worker runs which suite, in
    # which order, and nothing about running one.
    BeforeAll {
        $script:schedRoot = Join-Path $TestDrive 'sched'
        $script:schedMap = @{}
        $script:schedCand = @(foreach ($n in 'a', 'b', 'c') {
                $f = Join-Path $script:schedRoot "src/$n.ps1"
                $script:schedMap[$f] = @(Join-Path $script:schedRoot "tests/$n.Tests.ps1")
                [pscustomobject]@{ File = $f }
            })
        # Suite b has two test files: its time is found by both names together, not by each alone.
        $script:schedMap[(Join-Path $script:schedRoot 'src/b.ps1')] += Join-Path $script:schedRoot 'tests/b2.Tests.ps1'
        $script:realOrder = ${function:Get-PSMutationSlowestFirst}
        function Invoke-ScheduleForTest {
            param([string[]]$WorkerSandbox, [object[]]$Candidates = $script:schedCand)
            Assert-PSMutationWorkerGreen -TypeFile (TypeFileOf) -Candidates $Candidates -TestsByFile $script:schedMap -AllTests @() `
                -TimeoutSeconds 30 -SandboxRoot $script:schedRoot -WorkerSandbox $WorkerSandbox
        }
    }
    BeforeEach {
        $script:log = [System.Collections.Generic.List[string]]::new()
        Mock New-PSMutationGreenJob {
            $name = (Split-Path $Suite[0] -Leaf)[0]
            $script:log.Add("ready $name$WorkerId $(Split-Path $WorkerRoot -Leaf)")
            $shell = [pscustomobject]@{ Name = "$name$WorkerId" }
            $shell | Add-Member -MemberType ScriptMethod -Name BeginInvoke -Value { $script:log.Add("start $($this.Name)"); 'started' }
            [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = $shell; Async = $null; Clock = [System.Diagnostics.Stopwatch]::new(); Run = $null }
        }
        # The order is given, because a time measured here depends on how busy the machine is.
        Mock Get-PSMutationSlowestFirst { , (@($Suite | Select-Object -Skip 1) + , $Suite[0]) }
        Mock Wait-PSMutationGreenJob {
            foreach ($j in $Job) {
                $script:log.Add("read $($j.Shell.Name) $($j.Async) $($j.Clock.IsRunning)")
                $j.Run = [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }
            }
        }
    }

    It 'makes every worker ready before it starts the first one' {
        # A process takes about a second to come up. Started one by one, two copies of a short suite
        # that need the same port run one after the other, and the check passes.
        $null = Invoke-ScheduleForTest -WorkerSandbox @('w1') -Candidates @($script:schedCand[0])
        (@($script:log | Select-Object -First 6) -join ',') |
            Should-Be 'ready a0 sched,ready a1 w1,start a0,start a1,read a0 started True,read a1 started True'
    }

    It 'runs each suite in every worker, and then each suite once more, the slowest first' {
        # The second pass is what meets the state that a LATER suite left behind. Divided over the
        # workers, because by then each of them has run every suite.
        $null = Invoke-ScheduleForTest -WorkerSandbox @('w1')
        $started = @($script:log | Where-Object { $_ -like 'start *' } | ForEach-Object { $_ -replace 'start ' })
        ($started -join ',') | Should-Be 'a0,a1,b0,b1,c0,c1,b0,c1,a0'
        # By the times it measured, under the names that the order looks them up by.
        Should-Invoke Get-PSMutationSlowestFirst -Exactly 1 -ParameterFilter {
            $SuiteSeconds.Count -eq 3 -and @($Suite | Where-Object { $SuiteSeconds[$_ -join "`n"] -gt 0 }).Count -eq 3
        }
    }

    It 'puts the slowest suite first' {
        # Away from the mock above, which counts for the whole block.
        $order = & $script:realOrder -Suite @(@('a'), @('b', 'b2'), @('c')) -SuiteSeconds @{ 'a' = 1.0; "b`nb2" = 3.0; 'c' = 2.0 }
        (@($order | ForEach-Object { $_ -join '+' }) -join ',') | Should-Be 'b+b2,c,a'
        $none = & $script:realOrder -Suite @() -SuiteSeconds @{}
        $none.Count | Should-Be 0
    }

    It 'takes the time of a suite from the first pass only' {
        # In the second pass a suite runs in one worker, beside other suites: not the load that a
        # deadline is meant for.
        $script:reads = 0
        Mock Wait-PSMutationGreenJob {
            if (++$script:reads -eq 2) { Start-Sleep -Milliseconds 1500 }
            $Job[0].Run = [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }
        }
        $seconds = Invoke-ScheduleForTest -WorkerSandbox @() -Candidates @($script:schedCand[0])
        $script:reads | Should-Be 2
        @($seconds.Values)[0] | Should-BeLessThan 1
    }

    It 'refuses a suite that fails only in the second pass, and says that something was left behind' {
        $script:reads = 0
        Mock Wait-PSMutationGreenJob {
            $script:reads++
            $red = $script:reads -gt 3 -and $Job[0].Suite[0] -like '*a.Tests.ps1'
            $Job[0].Run = [pscustomobject]@{ Result = $red ? 'Failed' : 'Passed'; Ran = 1; KillerReason = @('A.empty') }
        }
        { Invoke-ScheduleForTest -WorkerSandbox @() } |
            Should-Throw -ExceptionMessage 'The covering suite passed in a worker but fails when it runs again*tests/a.Tests.ps1 in worker 0. Failed: A.empty. Either a test file leaves*'
    }

    It 'reads every job of a round before it refuses, and starts no other round' {
        Mock Wait-PSMutationGreenJob {
            foreach ($j in $Job) {
                $script:log.Add("read $($j.Shell.Name)")
                $j.Run = [pscustomobject]@{ Result = 'Failed'; Ran = 1; KillerReason = @("red.$($j.WorkerId)") }
            }
        }
        { Invoke-ScheduleForTest -WorkerSandbox @('w1') } | Should-Throw -ExceptionMessage '*tests/a.Tests.ps1 in worker 0. Failed: red.0.*'
        ($script:log -join ',') | Should-Be 'ready a0 sched,ready a1 w1,start a0,start a1,read a0,read a1'
    }
}

Describe 'the unmutated suite, in every worker, before any mutant' {
    # Real worker runspaces with Pester really imported, running stub child scripts -- the same
    # shape as "a worker's child runspace" above. The stub decides its verdict from the paths it
    # was handed, which is what shows each worker got ITS OWN re-rooted copy of the suite.
    BeforeAll {
        $script:primary = Join-Path $TestDrive 'primary'
        $script:second = Join-Path $TestDrive 'second'
        New-Item -ItemType Directory -Path (Join-Path $script:primary 'tests'), (Join-Path $script:second 'tests') -Force | Out-Null
        $script:greenCand = @(
            [pscustomobject]@{ File = (Join-Path $script:primary 'src/a.ps1') },
            [pscustomobject]@{ File = (Join-Path $script:primary 'src/b.ps1') }
        )
        $script:greenMap = @{
            (Join-Path $script:primary 'src/a.ps1') = @(Join-Path $script:primary 'tests/a.Tests.ps1')
            (Join-Path $script:primary 'src/b.ps1') = @(Join-Path $script:primary 'tests/b.Tests.ps1')
        }
        function Invoke-GreenForTest {
            param([int]$TimeoutSeconds = 30, [switch]$OneWorker)
            $extra = $OneWorker ? @() : @($script:second)
            Assert-PSMutationWorkerGreen -TypeFile (TypeFileOf) -Candidates $script:greenCand -TestsByFile $script:greenMap -AllTests @() `
                -TimeoutSeconds $TimeoutSeconds -SandboxRoot $script:primary -WorkerSandbox $extra
        }
    }
    # Closed once, after the block, not after every test: with two workers each is a process (#256),
    # and starting two per test cost every mutant of Preparation.ps1 about twenty seconds.
    AfterAll { Close-PSMutationWarmRunspacePool }

    It 'passes when every suite is green in every worker' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }' }
        $seconds = Invoke-GreenForTest
        # And it says how long each mutate file's suite took, which sizes its deadline (#253).
        (@($seconds.Keys | Sort-Object | ForEach-Object { Split-Path $_ -Leaf }) -join ',') | Should-Be 'a.ps1,b.ps1'
        foreach ($k in $seconds.Keys) { $seconds[$k] | Should-BeGreaterThan 0 }
    }

    It 'refuses a suite red in the PRIMARY worker, naming it and the failed tests' {
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = ($tests -like "*primary*b.Tests.ps1") ? "Failed" : "Passed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.needs the session"; Message = "`nExpected 1, but got 2.`nat <ScriptBlock>" }) }'
        }
        # Relative to the source root, as the report names files -- not the temp sandbox path.
        # With the first line of its error, which the worker hands back whole (#329).
        { Invoke-GreenForTest } | Should-Throw -ExceptionMessage '*runs: tests/b.Tests.ps1 in worker 0. Failed: B.needs the session -- Expected 1, but got 2. Both*'
    }

    It 'adds the error of the block only when no failed test carries one' {
        # A failed BeforeAll leaves its tests without an error. A test with its own error is the
        # cause, and the error of the block beside it is not.
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.x"; Message = "" }); Errors = @([pscustomobject]@{ Where = "B"; Message = "setup failed" }) }'
        }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: B.x. None of them carried an error, but Pester reported: B: setup failed. Both*'
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.x"; Message = "locked" }); Errors = @([pscustomobject]@{ Where = "B"; Message = "teardown failed" }) }'
        }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: B.x -- locked. Both*'
    }

    It 'refuses a suite red only in ANOTHER worker''s sandbox, after a worker where it passed' {
        # Every worker, not one: a suite red in one copy kills that worker's mutants only. And the
        # fault comes from the SECOND job, after a passing first -- so the first fault is found
        # past the empty answer a green worker gives.
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = ($tests -like "*second*a.Tests.ps1") ? "Failed" : "Passed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "A.copy"; Message = "" }) }'
        }
        # Named as the PRIMARY copy is: which sandbox a worker ran is scheduling, and the worker
        # number says it.
        { Invoke-GreenForTest } | Should-Throw -ExceptionMessage '*runs: tests/a.Tests.ps1 in worker 1. Failed: A.copy.*'
    }

    It 'refuses a suite that ends its worker PROCESS, without waiting out the timeout (#256)' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [System.Environment]::Exit(3)' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Invoke-GreenForTest -TimeoutSeconds 60 } | Should-Throw -ExceptionMessage '*ended the worker process running it: tests/a.Tests.ps1 in worker 0.*'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20
    }

    It 'asks for EVERY failing test, not the first' {
        # Paid once per run, and read by a person who has to act on it.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; KillerError = @([pscustomobject]@{ Name = "all=$recordAllKillers"; Message = "" }) }' }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: all=True.*'
    }

    It 'refuses a suite that overruns the per-mutant timeout, and ends its worker' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Invoke-GreenForTest -TimeoutSeconds 1 -OneWorker } | Should-Throw -ExceptionMessage '*did not finish within the per-mutant timeout of 1 s*'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20
        $script:PSMutationWarmShell.ContainsKey(0) | Should-BeFalse
    }

    It 'times the tests of a file with a class in a process of their own, and only those' {
        # In a process that ran them before, everything is compiled already. The limit is then too short
        # for the mutants, and one that runs out of time counts as killed.
        $script:rounds = [System.Collections.Generic.List[string]]::new()
        Mock New-PSMutationGreenJob {
            $script:rounds.Add("$((Split-Path $Suite[0] -Leaf)[0]) $([bool]$OwnProcess)")
            [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = [powershell]::Create().AddScript('1'); Async = $null; Clock = [System.Diagnostics.Stopwatch]::new(); Run = $null }
        }
        Mock Wait-PSMutationGreenJob { foreach ($j in $Job) { $j.Run = [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() } } }
        # Two test files cover the class, so the whole list has to match and not one name.
        $map = @{} + $script:greenMap
        $ofClass = $script:greenCand.File | Where-Object { $_ -like '*b.ps1' } | Select-Object -First 1
        $map[$ofClass] = @($map[$ofClass]) + @($map[$ofClass] -replace 'b\.Tests', 'c.Tests')
        $null = Assert-PSMutationWorkerGreen -TypeFile (TypeFileOf $ofClass) -Candidates $script:greenCand -TestsByFile $map -AllTests @() -TimeoutSeconds 30 -SandboxRoot $script:primary
        @($script:rounds | Select-Object -First 2) | Should-BeCollection @('a False', 'b True')
        # The second pass looks at what one suite leaves behind for another, so they share a process.
        @($script:rounds | Select-Object -Skip 2 | Sort-Object) | Should-BeCollection @('a False', 'b False')
    }

    It 'runs nothing for no candidates' {
        Mock Get-PSMutationSuiteShell { throw 'must not run' }
        (Assert-PSMutationWorkerGreen -TypeFile (TypeFileOf) -Candidates @() -TestsByFile @{} -AllTests @('t.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $script:primary).Count | Should-Be 0
    }
}
