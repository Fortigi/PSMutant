# Unit tests for the job runner: starting and collecting a mutant, the schedule, and the bounds.
#
# Get-PSMutationPesterPath and Get-PSMutationWarmPesterScript are MOCKED here and
# tested in Pester.Tests.ps1. That is what keeps this file cheap enough to be the
# covering suite: mutating a timeout necessarily produces mutants that DISABLE it, and
# against a real child runspace each one burns the whole per-mutant deadline.

BeforeAll {
    # UNIQUE PER RUN, not per process. $PID was unique enough while one process ran one suite;
    # `workers` runs several mutants of the same file at once, in separate runspaces of ONE
    # process, each running THIS file -- so a pid-named fixture is a fixture two of them share,
    # and one's cleanup deletes the other's file mid-test. Measured: it killed a mutant declared
    # equivalent, which the report then shows as a stale declaration rather than as a race.
    $script:tag = [System.Guid]::NewGuid().ToString('N')
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Operators.ps1')
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    . (Join-Path $src 'PSMutation.Pester.ps1')
    . (Join-Path $src 'PSMutation.Output.ps1')
    . (Join-Path $src 'PSMutation.Coverage.ps1')
    . (Join-Path $src 'PSMutation.Verdict.ps1')
    . (Join-Path $src 'PSMutation.Schedule.ps1')
    . (Join-Path $src 'PSMutation.Runner.ps1')

    # Where every fixture is, and what the tests name as the sandbox. Never the temp folder itself: the
    # code under test removes sandboxes, and a mutant of it then removes everything in temp.
    $script:box = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-runner-$($script:tag)"
    New-Item -ItemType Directory -Path $script:box -Force | Out-Null
    $script:fixture = Join-Path $script:box 'fixture.ps1'
    @'
function Test-Fixture {
    param($x)
    if ($x -eq 1) { return $true }
    return $false
}
'@ | Set-Content $script:fixture

    # What a FINISHED job looks like from the scheduler's side. Dispatch is asynchronous, so a
    # test that wants to control a mutant's verdict mocks the PAIR: Start hands back a job whose
    # handle is already signalled, and Complete answers with the verdict under test. Nothing here
    # touches a runspace, which is what keeps this file cheap enough to be Runner.ps1's covering
    # suite -- mutating a timeout necessarily produces mutants that DISABLE it, and against a real
    # child each one burns the whole per-mutant deadline.
    # ABSOLUTE, and under temp. A stub candidate's File is a path something eventually WRITES:
    # Complete-PSMutantEvaluation restores it in a `finally`, and while the unmutated sweep never
    # reaches that for a running job, a MUTANT of the sweep does. Spelled relatively -- 'a.ps1' --
    # that write lands in the process working directory, which is the repo root, and a stray empty
    # a.ps1 appears in the working tree during self-mutation and nowhere else.
    #
    # The sandbox does not cover this. It protects tracked source from the mutants of a RUN; this
    # is a unit test's own fixture, and its path never went through the sandbox mapper at all.
    $script:stubFile = Join-Path $script:box 'stub.ps1'

    function StubJob {
        param($Source, [int]$Index = 0, [double]$Seconds = 0, $Original = '', [bool]$Completed = $true,
            [int]$WorkerId = 0, [int]$TimeoutSeconds = 5)
        return [pscustomobject]@{
            WorkerId        = $WorkerId
            Shell           = $null
            Async           = [pscustomobject]@{
                IsCompleted     = $Completed
                AsyncWaitHandle = [System.Threading.ManualResetEvent]::new($Completed)
            }
            Candidate       = $Source
            Source          = $Source
            Index           = $Index
            OriginalContent = $Original
            Clock           = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds($Seconds) }
            TimeoutSeconds  = $TimeoutSeconds
            # A check passed right before it, unless a test says otherwise.
            Proven          = $true
        }
    }

    # The holder the loop puts its sandbox copies in. Beside `Mock Copy-PSMutationSpareSandbox { $From }`
    # nothing is copied: these tests run no covering suite, so there is nothing to keep apart.
    function NewSpare { New-PSMutationSpareSandbox }

    # What the sweep reads of the run.
    function SweepContext([string]$SandboxRoot) {
        [pscustomobject]@{ TimeoutSeconds = 3600; SandboxRoot = $SandboxRoot; Quiet = $true; Worn = [System.Collections.Generic.HashSet[int]]::new()
            TestsByFile = @{}; AllTests = @((Join-Path $SandboxRoot 't.Tests.ps1')) }
    }

    # A schedule of nine mutants with the same tests, of which the first -Taken were taken.
    function NewSchedule([object[]]$InFlight, [int]$Taken = 0, [object[]]$Again = @()) {
        $s = New-PSMutationSchedule -Workers $InFlight.Count -Suite (@('t') * 9)
        $s.InFlight = $InFlight
        $s.Pending.RemoveRange(0, $Taken)
        foreach ($a in $Again) { $s.Again.Add($a) }
        $s
    }

    # Every check of the unmutated tests passes at once, without a run.
    function StubCheck {
        Mock Start-PSMutationCheckJob { StubJob -Source $null -Index $Index -WorkerId $WorkerId | Add-Member IsCheck $true -PassThru }
        Mock Receive-PSMutationCheckJob { [pscustomobject]@{ Result = 'Passed'; Ran = 1 } }
    }
}

AfterAll {
    Remove-Item -LiteralPath $script:box -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-PSMutationProgressLine' {
    It 'marks a survivor with . as Warn and a kill with x as Muted' -ForEach @(
        @{ Status = 'Survived'; Glyph = '.'; Role = 'Warn' }
        @{ Status = 'Killed'; Glyph = 'x'; Role = 'Muted' }
        @{ Status = 'TimedOut'; Glyph = 'x'; Role = 'Muted' }
        # No verdict: neither a survivor's '.' nor a kill's 'x', and worth a reader's eye.
        @{ Status = 'CompileError'; Glyph = '!'; Role = 'Warn' }
        @{ Status = 'RuntimeError'; Glyph = '!'; Role = 'Warn' }
    ) {
        # The glyph is how a long run is read at a glance; swapping them would invert the
        # meaning of every line of output while still "reporting progress".
        $line = Get-PSMutationProgressLine -Index 3 -Total 10 `
            -Result ([pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = $Status }) -DisplayFile 'calc.ps1'
        # -Match with an escaped pattern, NOT -BeLike: in a wildcard, "[3/10]" is a
        # character class matching one of 3 / 1 0, so the obvious assertion silently tests
        # something else entirely.
        $line.Text | Should-MatchString ([regex]::Escape("[3/10] $Glyph "))
        $line.Role | Should-Be $Role
    }

    It 'shows the file, line and the change being tried' {
        $line = Get-PSMutationProgressLine -Index 1 -Total 2 `
            -Result ([pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = 'Killed' }) -DisplayFile 'calc.ps1'
        $line.Text | Should-BeLikeString '*calc.ps1:42*-eq -> -ne*'
    }

    It 'carries the mutant row as data' {
        # So a renderer other than the console has the values without parsing the text.
        $row = [pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = 'Survived' }
        $line = Get-PSMutationProgressLine -Index 1 -Total 2 -Result $row -DisplayFile 'calc.ps1'
        $line.Data.Line | Should-Be 42
    }
}

# The pure scheduler decisions come FIRST in this file, and the order is load-bearing. Several
# mutants of them do not produce a wrong answer but an INFINITE LOOP in Invoke-PSMutationLoop --
# a sweep that never collects anything, a dispatch that never dispatches. Reached through a loop
# test, each costs the whole per-mutant budget and is scored TimedOut; reached through the unit
# tests below, each fails in milliseconds. Pester stops a mutant's suite at the first failure, so
# whichever Describe runs first decides which of those two happens.

Describe 'Get-PSMutationJobState' {
    It 'asks whether the child FINISHED before it asks the clock' {
        # A child that finished a hair before its budget ran out has a verdict, and reading the
        # clock first would throw that verdict away and score the mutant Killed on a timeout it
        # did not have -- toward the flattering answer.
        Get-PSMutationJobState -Completed $true -ElapsedSeconds 99 -TimeoutSeconds 5 | Should-Be 'Complete'
    }

    It 'expires a child that is still running past its budget' {
        Get-PSMutationJobState -Completed $false -ElapsedSeconds 5 -TimeoutSeconds 5 | Should-Be 'Expired'
    }

    It 'leaves a child inside its budget running' {
        Get-PSMutationJobState -Completed $false -ElapsedSeconds 4.9 -TimeoutSeconds 5 | Should-Be 'Running'
    }

    It 'calls a job whose worker process died Crashed, whatever its clock, unless it finished (#256)' {
        Get-PSMutationJobState -Completed $false -Exited $true -ElapsedSeconds 1 -TimeoutSeconds 5 | Should-Be 'Crashed'
        Get-PSMutationJobState -Completed $false -Exited $true -ElapsedSeconds 99 -TimeoutSeconds 5 | Should-Be 'Crashed'
        Get-PSMutationJobState -Completed $true -Exited $true -ElapsedSeconds 1 -TimeoutSeconds 5 | Should-Be 'Complete'
    }
}

Describe 'Get-PSMutationWaitBudget' {
    It 'waits only as long as the SOONEST budget still has left' {
        # The least, not the average and not a fixed poll interval: a mutant is cut off on its own
        # budget, and one that expires while the scheduler is asleep on somebody else's clock has
        # overrun by however long the nap was.
        Get-PSMutationWaitBudget -RemainingSeconds @(9.0, 0.5, 7.0) -TimeoutSeconds 10 | Should-Be 500
    }

    It 'never returns zero, however far past its budget a mutant is' {
        # A zero timeout makes WaitAny a non-blocking poll, so a mutant already past its budget
        # would spin the scheduler at full speed until the sweep reached it.
        Get-PSMutationWaitBudget -RemainingSeconds @(-89) -TimeoutSeconds 10 | Should-Be 1
    }

    It 'falls back to the whole budget when nothing has started yet' {
        Get-PSMutationWaitBudget -RemainingSeconds @() -TimeoutSeconds 7 | Should-Be 7000
    }

    It 'is capped by the run-wide deadline when a per-file one is longer (#253)' {
        # A longer per-file deadline only means the scheduler looks again sooner; it must never
        # sleep past the run-wide one.
        Get-PSMutationWaitBudget -RemainingSeconds @(40.0) -TimeoutSeconds 10 | Should-Be 10000
    }
}

Describe 'Get-PSMutationLoopFault' {
    It 'reports a STALLED mutant ahead of an over-budget run' {
        # The order is the answer's quality. A mutant whose own clock says its bound never fired
        # names the CAUSE; a run past its total budget names only the symptom, and both are true
        # at once on a machine that slept mid-run.
        Get-PSMutationLoopFault -MutantSeconds 52500 -ElapsedSeconds 60000 -TimeoutSeconds 15 `
            -DeadlineSeconds 100 -Index 3 -Total 9 -Left 6 | Should-MatchString 'suspended or wedged'
    }

    It 'falls through to the run budget when no single mutant is to blame' {
        Get-PSMutationLoopFault -MutantSeconds 2 -ElapsedSeconds 600 -TimeoutSeconds 15 `
            -DeadlineSeconds 100 -Index 3 -Total 9 -Left 6 | Should-MatchString 'passed its wall-clock budget'
    }

    It 'says nothing about a run that is merely working' {
        Should-BeNull -Actual (Get-PSMutationLoopFault -MutantSeconds 2 -ElapsedSeconds 30 `
                -TimeoutSeconds 15 -DeadlineSeconds 100 -Index 3 -Total 9 -Left 6)
    }
}

Describe 'the scheduler retires in candidate order' {
    BeforeAll {
        $script:rowCand = [pscustomobject]@{ Id = 1; Function = 'F'; File = $script:stubFile; Line = 1
            Operator = 'BinaryOperator'; Description = 'x' }
        function StubContext {
            param($Sink, [int]$Total = 3)
            return [pscustomobject]@{
                Candidates = @(); Total = $Total; Roots = @('/s'); SandboxRoot = '/s'
                TestsByFile = @{}; AllTests = @('t.ps1'); TimeoutSeconds = 15
                RecordAllKillers = $false; Quiet = $true; DeadlineSeconds = 0
                Originals = @{}; Sink = $Sink
                RunClock = [System.Diagnostics.Stopwatch]::StartNew()
            }
        }
        function StubParked {
            param([string]$Id)
            return [pscustomobject]@{
                Row = [pscustomobject]@{ Id = $Id; File = $script:stubFile; Line = 1; Description = 'x'; Status = 'Killed' }
                Seconds = 0.0
            }
        }
    }

    It 'records finished mutants in candidate order, not completion order' {
        # Workers finish out of order -- a killed mutant stops at the first failing test and a
        # survivor runs the whole suite, a 6x spread measured on this repo's sibling -- and a
        # report whose row order depended on that would differ between two runs of one config.
        $sink = [System.Collections.Generic.List[object]]::new()
        $sched = [pscustomobject]@{
            InFlight = [object[]]::new(3)
            Parked = @{ 2 = (StubParked -Id 'third'); 0 = (StubParked -Id 'first')
                1 = (StubParked -Id 'second') }
            Next = 3; Retired = 0
        }
        Complete-PSMutationRetirement -Schedule $sched -Context (StubContext -Sink $sink)
        @($sink | ForEach-Object { $_.Id }) | Should-BeCollection @('first', 'second', 'third')
        $sched.Retired | Should-Be 3
    }

    It 'holds a finished mutant back while an earlier one is still running' {
        # Which is what makes the partial report an interrupted run writes a genuine PREFIX of
        # the full one, rather than whichever mutants happened to land first.
        $sink = [System.Collections.Generic.List[object]]::new()
        $sched = [pscustomobject]@{
            InFlight = [object[]]::new(3); Parked = @{ 1 = (StubParked -Id 'second') }
            Next = 2; Retired = 0
        }
        Complete-PSMutationRetirement -Schedule $sched -Context (StubContext -Sink $sink)
        $sink.Count | Should-Be 0
        $sched.Retired | Should-Be 0
        # And it is still parked, not dropped: the run would otherwise report fewer mutants than
        # it evaluated, which is the one arithmetic error a mutation score must never make.
        $sched.Parked.ContainsKey(1) | Should-BeTrue
    }
}

Describe 'the scheduler sweep' {
    It 'passes over an idle worker and one whose mutant is still running' {
        # Two `continue`s, and neither is decoration: sweeping an idle slot would collect a $null
        # job, and collecting a running one would EndInvoke a pipeline that has not finished.
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; File = $script:stubFile; Line = 1
            Operator = 'BinaryOperator'; Description = 'x' }
        $running = StubJob -Source $cand -Index 0 -Completed $false -WorkerId 1
        $sched = [pscustomobject]@{
            InFlight = [object[]]@($null, $running); Parked = @{}; Next = 1; Retired = 0
        }
        $ctx = [pscustomobject]@{ TimeoutSeconds = 3600; SandboxRoot = '/s' }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Complete-PSMutationSweep -Schedule $sched -Context $ctx
        $sched.Parked.Count | Should-Be 0
        [object]::ReferenceEquals($sched.InFlight[1], $running) | Should-BeTrue
        # And a worker process stopped at a breakpoint is resumed, once per sweep (#256).
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'PARKS a worker whose mutant has finished, and says it was not expired' {
        # The other arm, and the one the idle/running test cannot reach. Forcing the guard so that
        # every job looks Running leaves nothing ever swept -- which is not a wrong answer but an
        # infinite loop, so it has to be caught here rather than by a loop test discovering it as
        # a timeout.
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path $script:box 'a.ps1') }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $sched = NewSchedule -InFlight @((StubJob -Source $cand -Index 4 -WorkerId 0)) -Taken 5
        Complete-PSMutationSweep -Schedule $sched -Context (SweepContext $script:box)
        # Parked under its CANDIDATE index, not the worker's, or the retirement order is scheduling.
        $sched.Parked.ContainsKey(4) | Should-BeTrue
        $sched.InFlight[0] | Should-BeNull
        # A finished job is collected for its verdict, never stopped. Reversed, every completed
        # mutant would be scored TimedOut -- which counts with the kills, so the run would look
        # fine and the report would say the suite never finished.
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { -not $Expired -and -not $Crashed }
    }

    It 'EXPIRES a worker whose mutant outlived its budget a second time' {
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path $script:box 'a.ps1') }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
        $sched = NewSchedule -InFlight @((StubJob -Source $cand -Index 0 -WorkerId 0 -Seconds 99 -Completed $false)) -Taken 1 `
            -Again @((New-PSMutationAgain -Index 0 -WorkerId 0 -Alone -Unnamed))
        Complete-PSMutationSweep -Schedule $sched -Context (SweepContext $script:box)
        $sched.Parked[0].Row.Status | Should-Be 'TimedOut'
        # No longer waiting, or the run would start it a third time.
        $sched.Again.Count | Should-Be 0
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Expired -and -not $Crashed }
    }

    It 'collects a job whose worker PROCESS died as crashed, well inside its budget (#256)' {
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path $script:box 'a.ps1') }
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 1 }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $sched = NewSchedule -InFlight @($null, (StubJob -Source $cand -Index 0 -WorkerId 1 -Seconds 1 -Completed $false)) -Taken 1 `
            -Again @((New-PSMutationAgain -Index 0 -WorkerId 1 -Unnamed))
        Complete-PSMutationSweep -Schedule $sched -Context (SweepContext $script:box)
        $sched.Parked.ContainsKey(0) | Should-BeTrue
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Crashed -and -not $Expired }
    }
}

Describe 'the check of the unmutated tests' {
    BeforeAll {
        $script:ckFile = Join-Path $script:box 'ck.ps1'
        function script:CheckContext([switch]$Mark, [hashtable]$ByFile = @{}) {
            $cand = foreach ($id in 1..9) {
                [pscustomobject]@{ Id = $id; Function = 'F'; File = $script:ckFile; Line = $id; Operator = 'BinaryOperator'; Description = "m$id" }
            }
            [pscustomobject]@{ Candidates = @($cand); Total = 9; Roots = [string[]]@($script:box, $TestDrive); SandboxRoot = $script:box; Quiet = $true
                TestsByFile = @{}; AllTests = @((Join-Path $script:box 'tests/t.Tests.ps1')); TimeoutSeconds = 30; TimeoutByFile = $ByFile
                TypeFile = [string[]]($Mark ? @(Join-Path $script:box 'tests/t.Tests.ps1') : @()); Process = $true; Worn = [System.Collections.Generic.HashSet[int]]::new() }
        }
        function script:CheckJob([int]$Index = 0, [int]$WorkerId = 0) { [pscustomobject]@{ IsCheck = $true; Index = $Index; WorkerId = $WorkerId; TestOriginals = @() } }
        # A mutant that a test killed, and that waits for the check of its worker.
        function script:Wait($Schedule, [int]$Index, [int]$WorkerId = 0) {
            $null = Register-PSMutationStart -Schedule $Schedule -WorkerId $WorkerId -Index $Index
            Add-PSMutationFinished -Schedule $Schedule -Job ([pscustomobject]@{ Index = $Index; WorkerId = $WorkerId; Proven = $false }) `
                -Finished ([pscustomobject]@{ Row = [pscustomobject]@{ Status = 'Killed'; KilledBy = @('t') } })
        }
    }

    It 'runs the worker''s own copy of the tests as a mutant would, and asks for every failed one' {
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript('1')
            Mock Get-PSMutationSuiteShell { $shell }
            $job = Start-PSMutationCheckJob -Context (CheckContext -ByFile @{ $script:ckFile = 7 }) -Index 4 -WorkerId 1 -Keep
            Should-Invoke Get-PSMutationSuiteShell -Exactly 1 -ParameterFilter {
                $WorkerId -eq 1 -and $SandboxRoot -eq $TestDrive -and $Tests[0] -eq (Join-Path $TestDrive 'tests/t.Tests.ps1') -and
                    $RecordAllKillers -and $Process -and $Keep
            }
            $job.IsCheck | Should-BeTrue
            $job.TimeoutSeconds | Should-Be 7
            "$($job.Index) $($job.WorkerId)" | Should-Be '4 1'
            @($job.TestOriginals).Count | Should-Be 0
            $job.Async.AsyncWaitHandle.WaitOne(20000) | Should-BeTrue
        }
        finally { $shell.Dispose() }
    }

    It 'marks the tests where a mutant''s are marked, each time in another way, and puts them back' {
        $file = Join-Path $TestDrive 'tests/t.Tests.ps1'
        $null = New-Item -ItemType Directory -Path (Split-Path $file) -Force
        Set-Content -LiteralPath $file -Value 'x' -NoNewline
        Mock Receive-PSMutationJob { throw 'no verdict' }
        $seen = foreach ($n in 1, 2) {
            $shell = [powershell]::Create()
            try {
                $null = $shell.AddScript('1')
                Mock Get-PSMutationSuiteShell { $shell }
                $job = Start-PSMutationCheckJob -Context (CheckContext -Mark) -Index 0 -WorkerId 1
                Get-Content -LiteralPath $file -Raw
                { Receive-PSMutationCheckJob -Job $job -State 'Complete' } | Should-Throw -ExceptionMessage 'no verdict'
                Get-Content -LiteralPath $file -Raw | Should-Be 'x'
            }
            finally { $shell.Dispose() }
        }
        $seen[0] | Should-BeLikeString '*# psmutant mutant none *'
        $seen[0] | Should-NotBe $seen[1]
    }

    It 'is <Expected> when its job is <State>' -ForEach @(
        @{ State = 'Complete'; Expected = 'Passed' }
        @{ State = 'Expired'; Expected = 'TimedOut' }
        @{ State = 'Crashed'; Expected = 'Crashed' }
    ) {
        Mock Receive-PSMutationJob { [pscustomobject]@{ Result = 'Passed' } }
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome } }
        (Receive-PSMutationCheckJob -Job (CheckJob) -State $State).Result | Should-Be $Expected
    }

    It 'records what waited when it passed, and keeps the worker' {
        Mock Receive-PSMutationCheckJob { [pscustomobject]@{ Result = 'Passed'; Ran = 1 } }
        $s = NewSchedule -InFlight @($null)
        Wait $s 0
        $context = CheckContext
        Complete-PSMutationCheck -Schedule $s -Context $context -Job (CheckJob) -State 'Complete'
        $s.Parked.ContainsKey(0) | Should-BeTrue
        $context.Worn.Count | Should-Be 0
    }

    It 'replaces the worker and says so after <Name>' -ForEach @(
        @{ Name = 'a failure'; Run = [pscustomobject]@{ Result = 'Failed'; Ran = 1; KillerReason = @('T.a -- left') }; Why = 'Failed: T.a -- left.' }
        # The tests are all skipped or not found: nothing was proven.
        @{ Name = 'a run of no test'; Run = [pscustomobject]@{ Result = 'Passed'; Ran = 0 }; Why = 'No test failed, and Pester reported no error of a block or a test file: run the file alone in a new session to see it.' }
    ) {
        $script:ckRun = $Run
        $script:ckWhy = $Why
        Mock Receive-PSMutationCheckJob { $script:ckRun }
        Mock Write-PSMutationOutput { }
        $s = NewSchedule -InFlight @($null, $null)
        Wait $s 2 1
        Wait $s 3 1
        $context = CheckContext
        Complete-PSMutationCheck -Schedule $s -Context $context -Job (CheckJob -Index 3 -WorkerId 1) -State 'Complete'
        $s.Parked.Count | Should-Be 0
        @($context.Worn) | Should-BeCollection @(1)
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter {
            $Quiet -and $Lines.Role -eq 'Muted' -and $Lines.Text -eq ("  A mutant left something behind that fails the unmutated tests tests/t.Tests.ps1, " +
                "so its worker is replaced and 2 mutant(s) run again, one by one. $script:ckWhy The last mutant there was ck.ps1:4 m4.")
        }
    }

    It 'stops the run at its second failure in a new worker' {
        Mock Receive-PSMutationCheckJob { [pscustomobject]@{ Result = 'Failed'; Ran = 1; KillerReason = @('T.a') } }
        Mock Write-PSMutationOutput { }
        $s = NewSchedule -InFlight @($null)
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        $context = CheckContext
        Complete-PSMutationCheck -Schedule $s -Context $context -Job (CheckJob) -State 'Complete'
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter {
            $Lines.Text -eq '  The unmutated tests tests/t.Tests.ps1 also fail in a new worker, so they run once more with nothing beside them. Failed: T.a.'
        }
        { Complete-PSMutationCheck -Schedule $s -Context $context -Job (CheckJob) -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The unmutated tests tests/t.Tests.ps1 passed before the first mutant and fail now, also in a new worker with nothing beside them. Failed: T.a. So something changed outside*AfterEach or AfterAll block, which also runs after a failed test. It can also be a test that fails now and then, that is sometimes too slow, or that needs a file in the temp folder: a new worker has an empty one of its own.'
    }

    It 'names <Why>, and only what there is to name' -ForEach @(
        @{ Result = 'TimedOut'; Why = 'They ran out of time.' }
        @{ Result = 'Crashed'; Why = 'They ended the worker process.' }
    ) {
        $text = "  A mutant left something behind that fails the unmutated tests a, b, so its worker is replaced"
        $run = [pscustomobject]@{ Result = $Result }
        Get-PSMutationCheckText -Result 'Failed' -Run $run -Suite 'a', 'b' -Waiting 0 -Last '' | Should-Be "$text. $Why"
        Get-PSMutationCheckText -Result 'Failed' -Run $run -Suite 'a', 'b' -Waiting 1 -Last 'm' |
            Should-Be "$text and 1 mutant(s) run again, one by one. $Why The last mutant there was m."
    }

    It 'names the last mutant only when one ran since the check before: <Ran>' -ForEach @(
        @{ Ran = $true; Expected = '*The last mutant there was ck.ps1:1 m1.' }
        @{ Ran = $false; Expected = '*its worker is replaced. Failed: T.a.' }
    ) {
        $script:ckExpected = $Expected
        Mock Receive-PSMutationCheckJob { [pscustomobject]@{ Result = 'Failed'; Ran = 1; KillerReason = @('T.a') } }
        Mock Write-PSMutationOutput { }
        $s = NewSchedule -InFlight @($null)
        # The first mutant, whose number 0 is easily taken for none.
        if ($Ran) { $null = Register-PSMutationStart -Schedule $s -WorkerId 0 -Index 0 }
        Complete-PSMutationCheck -Schedule $s -Context (CheckContext) -Job (CheckJob) -State 'Complete'
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -like $script:ckExpected }
    }
}

Describe 'what a worker starts' {
    BeforeAll {
        Mock Start-PSMutationCheckJob { StubJob -Source $null -Index $Index -WorkerId $WorkerId | Add-Member IsCheck $true -PassThru }
        Mock Start-PSMutationWorkerJob { StubJob -Source $null -Index $Index -WorkerId $WorkerId }
        Mock Reset-PSMutationWorker { }
        $script:stContext = [pscustomobject]@{ Roots = @('a', 'b'); Spare = 'spare'; Worn = [System.Collections.Generic.HashSet[int]]::new() }
        function script:Killed($Schedule, [int]$WorkerId = 0) {
            $i = $Schedule.Pending[0]
            $null = Register-PSMutationStart -Schedule $Schedule -WorkerId $WorkerId -Index $i
            Add-PSMutationFinished -Schedule $Schedule -Job ([pscustomobject]@{ Index = $i; WorkerId = $WorkerId; Proven = $false }) `
                -Finished ([pscustomobject]@{ Row = [pscustomobject]@{ Status = 'Killed'; KilledBy = @('t') } })
        }
    }

    It 'is the next mutant, and says whether a check passed right before it' {
        Mock Restore-PSMutationSandbox { $true }
        $s = NewSchedule -InFlight @($null)
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        $s.InFlight[0].Proven | Should-BeFalse
        Should-Invoke Start-PSMutationWorkerJob -Exactly 1 -ParameterFilter { $Index -eq 0 -and -not $Keep }
        $s.InFlight[0] = $null
        $s.Worker[0].Green = 't'
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        $s.InFlight[0].Proven | Should-BeTrue
        $s.InFlight[0].Index | Should-Be 1
    }

    It 'stays in the same runspace or process while mutants wait there, for a mutant and for the check' {
        Mock Restore-PSMutationSandbox { $true }
        $s = NewSchedule -InFlight @($null)
        Killed $s
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        Should-Invoke Start-PSMutationWorkerJob -Exactly 1 -ParameterFilter { $Keep }
        $s.InFlight[0] = $null
        $s.Pending.Clear()
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        Should-Invoke Start-PSMutationCheckJob -Exactly 1 -ParameterFilter { $Keep -and $Index -eq 1 }
        $s.InFlight[0].IsCheck | Should-BeTrue
        Should-Invoke Start-PSMutationWorkerJob -Exactly 1
    }

    It 'is decided again when its sandbox cannot be put back, because nothing can be checked there any more' {
        Mock Restore-PSMutationSandbox { $false }
        $s = NewSchedule -InFlight @($null)
        Killed $s
        Killed $s
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        Should-Invoke Reset-PSMutationWorker -Exactly 1
        # The last one can have done it, so it runs right after a check. The other starts over.
        Should-Invoke Start-PSMutationCheckJob -Exactly 1 -ParameterFilter { $Index -eq 1 -and -not $Keep }
        $s.Pending[0] | Should-Be 0
        $s.Worker[0].New | Should-BeTrue
    }

    It 'is decided again when its process ended while it was idle, and never checked in the next one' {
        Mock Restore-PSMutationSandbox { $true }
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 0 }
        $s = NewSchedule -InFlight @($null)
        Killed $s
        Killed $s
        $s.Pending.Clear()
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        Should-Invoke Reset-PSMutationWorker -Exactly 1
        $s.Pending | Should-BeCollection @(0)
        @($s.Again.Index) | Should-BeCollection @(1)
        $s.Worker[0].Open.Count | Should-Be 0
    }

    It 'gives the <Kind> no waiting mutants when its shell is a new one after all' -ForEach @(@{ Kind = 'check' }, @{ Kind = 'mutant' }) {
        # The process ends between the look at it and the start of the run.
        Mock Restore-PSMutationSandbox { $true }
        $shell = [object]::new()
        Mock Start-PSMutationCheckJob { $j = StubJob -Source $null -Index $Index -WorkerId $WorkerId; $j.Shell = $shell; $j | Add-Member IsCheck $true -PassThru }
        Mock Start-PSMutationWorkerJob { $j = StubJob -Source $null -Index $Index -WorkerId $WorkerId; $j.Shell = $shell; $j }
        $s = NewSchedule -InFlight @($null)
        $s.Worker[0].Shell = [object]::new()
        Killed $s
        if ($Kind -eq 'check') { $s.Pending.Clear() }
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        [bool]$s.InFlight[0].PSObject.Properties['IsCheck'] | Should-Be ($Kind -eq 'check')
        $s.Worker[0].Open.Count | Should-Be 0
        @($s.Again.Index) | Should-BeCollection @(0)
    }

    It 'is nothing for a worker with nothing to do, which is not made ready either' {
        Mock Restore-PSMutationSandbox { $true }
        $s = NewSchedule -InFlight @($null) -Taken 9
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        $s.InFlight[0] | Should-BeNull
        Should-Invoke Restore-PSMutationSandbox -Exactly 0
    }

    It 'starts the check that must run alone when the worker it waited for is replaced instead of checked' {
        # Worker 1 ran a mutant, so worker 0 waits for its check. Worker 1 is then replaced, and has none.
        Mock Restore-PSMutationSandbox { $SandboxRoot -eq 'a' }
        $s = NewSchedule -InFlight @($null, $null)
        $null = Register-PSMutationStart -Schedule $s -WorkerId 1 -Index 1
        $s.Worker[0].Suspect = 0
        Start-PSMutationDispatch -Schedule $s -Context $script:stContext
        $s.InFlight[0].IsCheck | Should-BeTrue
        $s.InFlight[1] | Should-BeNull
    }
}

Describe 'what a finished mutant means for the others in its worker' {
    BeforeEach {
        $script:fmSchedule = NewSchedule -InFlight @($null)
        foreach ($i in 0, 1) {
            $null = Register-PSMutationStart -Schedule $script:fmSchedule -WorkerId 0 -Index $i
            if ($i -eq 0) { $script:fmSchedule.Worker[0].Open.Add([pscustomobject]@{ Index = 0; Done = $null }) }
        }
        $cand = [pscustomobject]@{ Id = 2; Function = 'F'; File = $script:stubFile; Line = 1; Operator = 'BinaryOperator'; Description = 'm' }
        $script:fmJob = StubJob -Source $cand -Index 1
        $script:fmJob.Proven = $false
    }

    It 'starts them over when it ended without a failed test' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
        Complete-PSMutationMutant -Schedule $script:fmSchedule -Context (SweepContext $script:box) -Job $script:fmJob -State 'Expired'
        $script:fmSchedule.Pending[0] | Should-Be 0
        @($script:fmSchedule.Again.Index) | Should-BeCollection @(1)
    }

    It 'starts them over when it cost the worker its Pester, and itself in a run of its own' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'RuntimeError'; Killers = @(); WorkerClosed = $true } }
        Complete-PSMutationMutant -Schedule $script:fmSchedule -Context (SweepContext $script:box) -Job $script:fmJob -State 'Complete'
        $script:fmSchedule.Pending[0] | Should-Be 0
        @($script:fmSchedule.Again.Index) | Should-BeCollection @(1)
        $script:fmSchedule.Worker[0].Open.Count | Should-Be 0
    }

    It 'lets them wait on after an ordinary kill, which waits with them' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        Complete-PSMutationMutant -Schedule $script:fmSchedule -Context (SweepContext $script:box) -Job $script:fmJob -State 'Complete'
        @($script:fmSchedule.Worker[0].Open.Index) | Should-BeCollection @(0, 1)
    }
}

Describe 'a worker that is replaced' {
    # What a cut-off test left in the sandbox copy would fail every later mutant of that worker.
    BeforeEach {
        # Named as sandboxes are, because nothing else is ever removed.
        $script:base, $script:other = foreach ($n in 1, 2) { Join-Path $TestDrive "psmut-sandbox-$n-$([System.Guid]::NewGuid().ToString('N'))" }
        foreach ($r in $script:base, $script:other) {
            $null = New-Item -ItemType Directory -Path (Join-Path $r 'src')
            Set-Content -LiteralPath (Join-Path $r 'src/a.ps1') -Value 'original' -NoNewline
        }
        $script:spare = New-PSMutationSpareSandbox
        $script:spare.Root = Copy-PSMutationSpareSandbox -Spare $script:spare -From $script:base
        $script:spare.State = Get-PSMutationFolderState -Root $script:spare.Root
        $script:replace = [pscustomobject]@{ Roots = [string[]]@($script:base, $script:other); SandboxRoot = $script:base; Spare = $script:spare
            Env = [System.Environment]::GetEnvironmentVariables(); Process = $false }
        Mock Close-PSMutationWarmRunspace { }
    }
    AfterEach { foreach ($d in $script:spare.Made) { Remove-PSMutationSandbox -SandboxRoot $d } }

    It 'gets a new process and a copy without what was left behind, and the old copy goes' {
        Set-Content -LiteralPath (Join-Path $script:other 'src/left.txt') -Value 'x'
        Reset-PSMutationWorker -Context $script:replace -WorkerId 1
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
        $new = $script:replace.Roots[1]
        @(Get-ChildItem -LiteralPath $new -Recurse -File | ForEach-Object Name) | Should-BeCollection @('a.ps1')
        $new | Should-NotBe $script:spare.Root
        Test-Path -LiteralPath $script:other | Should-BeFalse
        # Named to the caller, who removes them when the run ends.
        @($script:spare.Made) | Should-BeCollection @($script:spare.Root, $new)
        $script:replace.Roots[0] | Should-Be $script:base
    }

    It 'goes on in a process of its own, which inherits no variable that a cut-off test left' {
        # A single worker's tests run in this process, and one that cannot be stopped is still in it.
        $new, $old, $gone = foreach ($n in 'New', 'Old', 'Gone') { "PSMut$n$([System.Guid]::NewGuid().ToString('N'))" }
        foreach ($n in $old, $gone) { [System.Environment]::SetEnvironmentVariable($n, 'before') }
        try {
            $script:replace.Env = [System.Environment]::GetEnvironmentVariables()
            [System.Environment]::SetEnvironmentVariable($new, 'left')
            [System.Environment]::SetEnvironmentVariable($old, 'BEFORE')
            [System.Environment]::SetEnvironmentVariable($gone, [NullString]::Value)
            Reset-PSMutationWorker -Context $script:replace -WorkerId 0
            $script:replace.Process | Should-BeTrue
            $seen = foreach ($n in $new, $old, $gone) { "[$([System.Environment]::GetEnvironmentVariable($n))]" }
            $seen -join '' | Should-BeString -CaseSensitive '[][before][before]'
            # Gone, and not there with an empty value.
            [System.Environment]::GetEnvironmentVariables().Contains($new) | Should-BeFalse
        }
        finally { foreach ($n in $new, $old, $gone) { [System.Environment]::SetEnvironmentVariable($n, [NullString]::Value) } }
    }

    It 'keeps the primary sandbox, which the report is made from' {
        Reset-PSMutationWorker -Context $script:replace -WorkerId 0
        $script:replace.Roots[0] | Should-NotBe $script:base
        Test-Path -LiteralPath $script:base | Should-BeTrue
    }

    It 'is replaced once, before its next run, whose text comes from the spare copy' {
        Mock Start-PSMutantEvaluation { $script:ran = $Candidate.File; $script:text = $OriginalContent; StubJob -Source $Source -WorkerId $WorkerId }
        # A cut-off test rewrote another source file of the primary sandbox.
        Set-Content -LiteralPath (Join-Path $script:base 'src/a.ps1') -Value 'damaged' -NoNewline
        $cand = [pscustomobject]@{ Id = 1; File = (Join-Path $script:base 'src/a.ps1'); StartOffset = 0; EndOffset = 1; Mutated = 'O' }
        $context = [pscustomobject]@{ Candidates = @($cand); Originals = @{}; Roots = $script:replace.Roots; SandboxRoot = $script:base
            TestsByFile = @{}; AllTests = @((Join-Path $script:base 't.ps1')); TimeoutSeconds = 5; TimeoutByFile = @{}; TypeFile = @()
            Spare = $script:spare; Env = $script:replace.Env; Process = $false; Worn = [System.Collections.Generic.HashSet[int]]@(1) }
        Initialize-PSMutationWorker -Context $context -WorkerId 1 | Should-BeFalse
        $null = Start-PSMutationWorkerJob -Context $context -Index 0 -WorkerId 1
        $first = $context.Roots[1]
        $script:ran | Should-Be (Join-Path $first 'src/a.ps1')
        $script:text | Should-Be 'original'
        $first | Should-NotBe $script:other
        # And kept after that, without what the tests of an ordinary mutant left there.
        $left = Join-Path $first 'src/left.txt'
        Set-Content -LiteralPath $left -Value 'x'
        Initialize-PSMutationWorker -Context $context -WorkerId 1 | Should-BeTrue
        $context.Roots[1] | Should-Be $first
        Test-Path -LiteralPath $left | Should-BeFalse
        # Unless that cannot be put back.
        Remove-Item -LiteralPath (Join-Path $first 'src') -Recurse
        Initialize-PSMutationWorker -Context $context -WorkerId 1 | Should-BeFalse
        $context.Roots[1] | Should-NotBe $first
        Test-Path -LiteralPath (Join-Path $context.Roots[1] 'src/a.ps1') | Should-BeTrue
    }
}

Describe 'Invoke-PSMutationLoop' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    It 'accepts an empty candidate set and returns no results' {
        # Reachable two ways: a mutate file with no covered candidates, and a
        # -RecheckFrom run whose previous survivors are all dead. Both are ordinary
        # outcomes, so neither may throw.
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @() -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet
        @($r).Count | Should-Be 0
    }

    It 'uses the per-file test mapping when the candidate file has one' {
        # The paired case below covers the fallback. This is the mapping actually
        # being honoured -- get it wrong and every mutant runs the entire suite,
        # which is correct but turns a minutes-long run into an hours-long one.
        $script:seenTests = $null
        Mock Start-PSMutantEvaluation { $script:seenTests = $CoveringTests; $script:seenOneProcess = [bool]$Process; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }
        $map = @{ $script:fixture = @('specific.Tests.ps1') }

        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile $map -AllTests @('all-tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet

        $script:seenTests | Should-BeCollection @('specific.Tests.ps1')
        $r[0].Status | Should-Be 'Killed'
        # One worker runs in this process (#256).
        Should-BeFalse -Actual $script:seenOneProcess
    }

    It 'renders a progress line naming the mutant it just finished' {
        # Every other test here passes -Quiet, so this branch would otherwise never run.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        Mock Write-PSMutationOutput { }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }

        Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box | Out-Null

        # [[]1/1] escapes the bracket: in a wildcard a bare [1/1] is a character class.
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -like '*[[]1/1]*' }
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { -not $Quiet }
    }

    It 'hands -Quiet to the renderer rather than skipping the call' {
        # The loop no longer decides whether to speak. It always renders and passes the
        # switch on, because Write-PSMutationOutput is the single place -Quiet is honoured
        # -- so what has to be proven here is that the switch is FORWARDED. A loop that
        # dropped it would print for real while any "was not called" assertion stayed green.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        Mock Write-PSMutationOutput { }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }

        Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet | Out-Null

        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Quiet }
    }

    It 'falls back to the whole test set for a file with no per-file mapping' {
        # An unmapped file must still be evaluated against SOMETHING; running zero
        # tests would mark every one of its mutants Survived and quietly tank the
        # score for a config typo.
        # CLEARED first, and that is the assertion's whole validity. $script:seenTests is written
        # by the sibling test above, so without this the check below can pass on the PREVIOUS
        # test's value -- with the mock never firing at all, which is exactly the case it exists
        # to catch.
        $script:seenTests = $null
        Mock Start-PSMutantEvaluation { $script:seenTests = $CoveringTests; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('all-tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet
        $script:seenTests | Should-BeCollection @('all-tests.ps1')
        $r[0].Status     | Should-Be 'Killed'
    }
}

Describe 'one mutant, started and completed' {
    BeforeEach {
        $script:target = Join-Path $TestDrive 'mutable.ps1'
        $script:before = "function Get-Thing { return 1 }`n"
        [System.IO.File]::WriteAllText($script:target, $script:before)
        $script:candidate = [pscustomobject]@{ File = $script:target }
        $script:stub = [pscustomobject]@{
            WorkerId = 0; Shell = $null; Async = $null
            Candidate = $script:candidate; Source = $script:candidate; Index = 0
            OriginalContent = $script:before
            Clock = [pscustomobject]@{ Elapsed = [timespan]::Zero }
        }
    }

    It 'writes the mutant into the file, and puts it back when the job is collected' {
        # The restore is what lets the next mutant on this worker start from clean source. Miss
        # it and every later mutant is evaluated against an accumulating pile of earlier ones.
        # Split across the pair now, so both halves are asserted where they happen.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }' }

        $job = Start-PSMutantEvaluation -Candidate $script:candidate -Source $script:candidate -Index 0 `
            -MutatedContent 'MUTATED' -OriginalContent $script:before -CoveringTests @('t.Tests.ps1') -WorkerId 0 -SandboxRoot $TestDrive
        [System.IO.File]::ReadAllText($script:target) | Should-Be 'MUTATED'

        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        (Complete-PSMutantEvaluation -Job $job).Status | Should-Be 'Survived'
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'restores the file even when the covering run throws' {
        # A child that cannot be evaluated throws rather than scoring a kill, so the restore has
        # to survive that path too -- otherwise one broken mutant leaves the sandbox corrupted
        # for every mutant after it.
        [System.IO.File]::WriteAllText($script:target, 'MUTATED')
        Mock Receive-PSMutationJob { throw 'child exploded' }
        { Complete-PSMutantEvaluation -Job $script:stub } | Should-Throw
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'collects an EXPIRED job by stopping it, not by asking it for a verdict' {
        # The scheduler decides which of the two happened, because only it knows what else is in
        # flight. Asking here would mean a second clock reading and a second answer to a question
        # already settled -- and a job that is still running has no verdict to end-invoke for.
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = 'TimedOut'; Killers = @() } }
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        (Complete-PSMutantEvaluation -Job $script:stub -Expired).Status | Should-Be 'TimedOut'
        Should-Invoke Stop-PSMutationJob -Exactly 1
    }

    It 'collects a job whose worker died by ending the worker, scores it Killed, and restores the file (#256)' {
        [System.IO.File]::WriteAllText($script:target, 'MUTATED')
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome; Killers = @() } }
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        (Complete-PSMutantEvaluation -Job $script:stub -Crashed).Status | Should-Be 'Killed'
        Should-Invoke Stop-PSMutationJob -Exactly 1 -ParameterFilter { $Outcome -eq 'Crashed' }
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'stops a job as TimedOut unless told its worker died, and ends that worker either way (#256)' {
        Mock Stop-PSMutationWarmRunspace { }
        (Stop-PSMutationJob -Job ([pscustomobject]@{ WorkerId = 3 })).Result | Should-Be 'TimedOut'
        (Stop-PSMutationJob -Job ([pscustomobject]@{ WorkerId = 3 }) -Outcome Crashed).Result | Should-Be 'Crashed'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 2 -ParameterFilter { $WorkerId -eq 3 }
    }
}

Describe 'a mutant whose worker died (#256)' {
    It 'collects a finished mutant as crashed only when it crashed' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1; Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path $script:box 'a.ps1') }
        $null = Get-PSMutationFinishedMutant -Job (StubJob -Source $cand) -State 'Crashed' -SandboxRoot $script:box
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Crashed -and -not $Expired }
    }
}

Describe 'the mutant row the report publishes' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    It 'carries exactly the fields the report contract names' {
        # Built here, not by Write-PSMutationReport, which serialises whatever it is handed
        # -- so this is the only place the shape is really decided.
        #
        # It is a PROJECTION of the internal candidate: StartOffset, EndOffset, Original and
        # Mutated are deliberately absent. Widening it to project the whole candidate would
        # re-publish the undeclared nine-field object #48 just withdrew, through the report
        # instead of through an export.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cand = [pscustomobject]@{
            Id = 7; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = '-eq -> -ne'; StartOffset = 0; EndOffset = 1; Mutated = ' '
            Original = '-eq'
        }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet

        # Function joined this list in #3, deliberately: an equivalence declaration keyed on
        # a line number goes stale whenever anything above the mutant is edited, so the row
        # carries the function it lives in. Widening the contract is what this assertion is
        # for -- it failed when the field was added, which is the pin working.
        @($r)[0].PSObject.Properties.Name |
            Should-BeCollection @('Id', 'Function', 'File', 'Line', 'Operator', 'Description', 'Status', 'KilledBy')
    }
}

Describe 'the mutate file is read once per FILE, not twice per mutant' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    # It used to be read twice for every mutant: once in the loop to splice against, and again
    # inside Invoke-PSMutant to restore from -- the same unchanged bytes off disk twice, producing
    # two strings equal by construction. A file contributes MANY candidates (125 for the largest in
    # this repo's sibling), so that was per mutant, not per file.
    #
    # Asserted as a CONTRACT rather than by counting reads: [System.IO.File] is a .NET type and
    # cannot be mocked, and a wall-clock assertion could not tell 0.16 ms from noise on Linux --
    # issue #101 reports a far larger cost on Windows. What makes one read enough is that every
    # mutant is HANDED the original text instead of fetching it, and that is observable.
    It 'hands every mutant of a file the same original text, read by the loop' {
        $script:seenOriginals = @()
        Mock Start-PSMutantEvaluation { $script:seenOriginals += $OriginalContent; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cands = 1..5 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = ''; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) -TestsByFile @{} -AllTests @('t.Tests.ps1', 'u.Tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet

        @($r).Count | Should-Be 5
        # They have the same tests, both files together, so one check at the end is enough.
        Should-Invoke Start-PSMutationCheckJob -Exactly 1
        # Five mutants, five identical originals -- and each is the file's real text, so the loop
        # read it rather than passing something it happened to have.
        @($script:seenOriginals).Count | Should-Be 5
        $expected = [System.IO.File]::ReadAllText($script:fixture)
        @($script:seenOriginals | Sort-Object -Unique) | Should-BeCollection @($expected)
    }

    It 'splices every mutant against the ORIGINAL text even if the file changes mid-run' {
        # The half that makes the cache a CORRECTNESS property rather than a speed one, and the
        # only thing that tells a cached read from a repeated one -- re-reading returns the same
        # bytes and is invisible, which is exactly what the mutation gate reported.
        #
        # The scenario is a restore that did not happen: Invoke-PSMutant writes the mutant, runs,
        # and restores in a finally, but a process killed between the write and the restore leaves
        # the sandbox mutated. A loop that re-read the file would then splice the NEXT mutant onto
        # the previous one -- mutants stacking, and a score describing code that never existed.
        $original = [System.IO.File]::ReadAllText($script:fixture)
        $script:seenOriginals = @()
        $script:calls = 0
        Mock Start-PSMutantEvaluation {
            $script:calls++
            $script:seenOriginals += $OriginalContent
            # Corrupt the file behind the loop's back, once, after the first mutant.
            if ($script:calls -eq 1) { [System.IO.File]::WriteAllText($script:fixture, 'CORRUPTED') }
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId
        }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cands = 1..2 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = ''; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        try {
            $null = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) -TestsByFile @{} -AllTests @('t.Tests.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet
            # The second mutant must have been handed the original, not what was on disk by then.
            @($script:seenOriginals).Count | Should-Be 2
            $script:seenOriginals[1] | Should-Be $original
            $script:seenOriginals[1] | Should-NotBe 'CORRUPTED'
        }
        finally { [System.IO.File]::WriteAllText($script:fixture, $original) }
    }
}

Describe 'Get-PSMutationStalledFault' {
    It 'says nothing for a mutant that merely ran, or merely timed out' -ForEach @(
        @{ Seconds = 2; Why = 'an ordinary mutant' }
        @{ Seconds = 16; Why = 'one that hit its own timeout' }
        @{ Seconds = 50; Why = 'a slow one on a loaded machine' }
    ) {
        # The bound must not fire on a working run, or it is switched off within a week. A
        # timed-out mutant already costs its full budget plus discarding and rebuilding the
        # runspace, so the limit sits well clear of it.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $Seconds -TimeoutSeconds 15 -Index 3 -Total 9)
    }

    It 'reports a mutant whose wall clock says the bound did not fire' {
        # What an overnight hang looks like from inside: the child is given a budget and its
        # handle is waited on for exactly that, so a mutant far past it did not run slowly -- the
        # mechanism that should have stopped it never fired. The observed case was 875 minutes of
        # wall clock against 333 seconds of CPU.
        $f = Get-PSMutationStalledFault -MutantSeconds 52500 -TimeoutSeconds 15 -Index 3 -Total 9
        $f | Should-MatchString 'took 52500s against a per-mutant budget of 15s'
        # It must name the CAUSE, not just the number, or the reader is sent to tune a timeout.
        $f | Should-MatchString 'suspended or wedged'
    }

    It 'scales its limit with the budget rather than fixing a number' {
        # A repo with a slow suite has a large per-mutant budget, and a fixed limit would either
        # fire on its ordinary mutants or never fire on a fast repo's hang.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds 300 -TimeoutSeconds 120 -Index 1 -Total 2)
        Should-NotBeNull -Actual (Get-PSMutationStalledFault -MutantSeconds 300 -TimeoutSeconds 5 -Index 1 -Total 2)
    }
}

Describe 'the run bounds at their boundaries' {
    It 'treats a mutant exactly AT the stall limit as fine, and one second past it as stalled' -ForEach @(
        @{ Budget = 15; At = 60; Past = 61; Which = 'the four-times-budget arm' }
        @{ Budget = 5; At = 35; Past = 36; Which = 'the plus-thirty floor' }
    ) {
        # Two rows because the limit is a max() of two arms and only one wins at a time. With a
        # 15s budget the multiple wins (60 > 45); with a 5s budget the floor does (35 > 20). A
        # fixture on one arm cannot see the other change at all -- measured: every mutant of the
        # multiplier, the addend and the comparison survived tests that used only round numbers
        # far from either boundary.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $At -TimeoutSeconds $Budget -Index 1 -Total 2) `
            -Because "exactly at the limit is not yet stalled, on $Which"
        Should-NotBeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $Past -TimeoutSeconds $Budget -Index 1 -Total 2) `
            -Because "one second past it is, on $Which"
    }

    It 'treats elapsed exactly AT the run budget as fine, and past it as over' {
        # The reason this decision was extracted from the loop: elapsed wall-clock never lands
        # exactly on the budget, so inline nothing could tell -gt from -ge.
        Should-BeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 100 -DeadlineSeconds 100 -Index 1 -Total 2 -Left 1)
        Should-NotBeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 100.5 -DeadlineSeconds 100 -Index 1 -Total 2 -Left 1)
    }

    It 'does not stop a run in which every mutant has its verdict, and stops one that still has a mutant to do (<Waiting> waiting to be recorded)' -ForEach @(
        @{ Waiting = 0 }, @{ Waiting = 1 }
    ) {
        # Two mutants. The first is recorded long past the limit, while the second has its verdict or not.
        $row = [pscustomobject]@{ Id = 1; File = 'a.ps1'; Line = 1; Description = 'x'; Status = 'Survived' }
        $context = [pscustomobject]@{ Total = 2; Quiet = $true; Sink = [System.Collections.Generic.List[object]]::new(); DeadlineSeconds = 100
            RunClock = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds(200) } }
        $schedule = New-PSMutationSchedule -Workers 2 -Suite 't', 't'
        for ($i = 0; $i -le $Waiting; $i++) { $schedule.Parked[$i] = [pscustomobject]@{ Row = $row; Seconds = 1; TimeoutSeconds = 5 } }
        $retire = { Complete-PSMutationRetirement -Schedule $schedule -Context $context }
        if ($Waiting) { & $retire; $context.Sink.Count | Should-Be 2 }
        else { $retire | Should-Throw -ExceptionMessage '*after 1 of 2*' }
    }

    It 'never fires when the budget is zero or negative' {
        # Zero is "disabled". Without this arm a disabled budget would read as a budget of zero
        # seconds, which every run exceeds immediately.
        foreach ($d in 0, -1) {
            Should-BeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 9999 -DeadlineSeconds $d -Index 1 -Total 2 -Left 1)
        }
    }

    It 'says what to do about it, in the part of the message built last' {
        # Asserted against the LAST operand of the concatenation, not the first. PowerShell fails
        # a string subtraction by converting to Int32 and quotes the whole left operand back, so a
        # wildcard matching early text still passes for a message that was never built -- the trap
        # this repo has already paid for once.
        $f = Get-PSMutationOverBudgetFault -ElapsedSeconds 200 -DeadlineSeconds 100 -Index 7 -Total 9 -Left 2
        $f | Should-MatchString 'set it to 0 if something else already kills wedged runs'
        $f | Should-MatchString 'after 7 of 9'
    }
}

Describe 'the worker pool the loop is given' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    It 'spreads mutants across every worker, each in its OWN sandbox' {
        # The isolation the whole feature rests on. Two workers writing the same file would
        # splice one mutant over another and score both against source neither chose -- and the
        # TESTS are re-rooted too, which is the half that is easy to forget: a worker running the
        # primary sandbox's test files would dot-source unmutated source and every mutant would
        # survive.
        $root = $script:box
        $script:seenWorkers = @()
        $script:seenFiles = @()
        $script:seenSuites = @()
        $script:seenProcess = @()
        Mock Start-PSMutantEvaluation {
            $script:seenProcess += [bool]$Process
            $script:seenWorkers += $WorkerId
            $script:seenFiles += $Candidate.File
            $script:seenSuites += $CoveringTests[0]
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId
        }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cands = 1..3 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = 'F'; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $w1 = Join-Path $root 'psmut-w1'
        $w2 = Join-Path $root 'psmut-w2'

        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) `
            -TestsByFile @{} -AllTests @((Join-Path $root 'all.Tests.ps1')) -TimeoutSeconds 5 `
            -SandboxRoot $root -WorkerSandbox @($w1, $w2) -Quiet

        @($r).Count | Should-Be 3
        @($script:seenWorkers | Sort-Object) | Should-BeCollection @(0, 1, 2)
        # Three workers: each runs in a process of its own (#256).
        @($script:seenProcess | Sort-Object -Unique) | Should-BeCollection @($true)
        # Worker 0 mutates the PRIMARY sandbox -- that identity is what keeps a serial run
        # byte-identical to what it was before workers existed -- and the other two do not.
        $script:seenFiles[0] | Should-Be $script:fixture
        $script:seenFiles[1] | Should-Be (Join-Path $w1 (Split-Path $script:fixture -Leaf))
        $script:seenSuites[2] | Should-Be (Join-Path $w2 'all.Tests.ps1')
    }

    It 'still reports every row against the PRIMARY sandbox, whichever worker ran it' {
        # Which worker ran a mutant is scheduling, and scheduling must not be visible in the
        # answer: a row naming a per-worker temp directory would differ between two runs of the
        # same config, and a consumer diffing reports would see churn that means nothing.
        $root = $script:box
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $cands = 1..2 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = 'F'; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) `
            -TestsByFile @{} -AllTests @((Join-Path $root 'all.Tests.ps1')) -TimeoutSeconds 5 `
            -SandboxRoot $root -WorkerSandbox @((Join-Path $root 'psmut-w1')) -Quiet

        @($r | ForEach-Object { $_.File } | Sort-Object -Unique) |
            Should-BeCollection @((Split-Path $script:fixture -Leaf))
    }
}

Describe 'a hard link that a test left in place of a file of the sandbox' {
    # To the original in the repository, say: the same length and time, so no listing sees it.
    BeforeEach {
        $script:mine = Join-Path $TestDrive "mine-$([System.Guid]::NewGuid().ToString('N')).ps1"
        $script:linked = Join-Path $TestDrive "linked-$([System.Guid]::NewGuid().ToString('N')).ps1"
        Set-Content -LiteralPath $script:mine -Value 'mine' -NoNewline
        New-Item -ItemType HardLink -Path $script:linked -Target $script:mine | Out-Null
    }
    AfterEach { Get-Content -LiteralPath $script:mine -Raw | Should-Be 'mine' }

    It 'is replaced by a file of its own when <Name> is written' -ForEach @(
        @{ Name = 'text'; Content = 'mutant' }, @{ Name = 'a row of bytes'; Content = [byte[]](0x6D, 0x75, 0x74, 0x61, 0x6E, 0x74) }
    ) {
        Write-PSMutationFile -Path $script:linked -Content $Content
        Get-Content -LiteralPath $script:linked -Raw | Should-Be 'mutant'
    }

    It 'is replaced when the test file it stands in for is marked' {
        # The attributes belong to the file behind it too.
        [System.IO.File]::SetAttributes($script:mine, [System.IO.FileAttributes]::Archive)
        $before = [System.IO.File]::GetAttributes($script:mine)
        $kept = Set-PSMutationCompileMarker -Path @($script:linked) -Id '3'
        Get-Content -LiteralPath $script:linked -Raw | Should-BeLikeString 'mine*# psmutant mutant 3 *'
        [System.IO.File]::GetAttributes($script:mine) | Should-Be $before
        Undo-PSMutationSandboxWrite -Path $kept[0].Path -Content $kept[0].Bytes
        Get-Content -LiteralPath $script:linked -Raw | Should-Be 'mine'
    }

    It 'is told from an ordinary file and a file that is not there' {
        Remove-PSMutationLink -Path $script:linked
        Test-Path -LiteralPath $script:linked | Should-BeFalse
        Remove-PSMutationLink -Path $script:linked
        Remove-PSMutationLink -Path $script:mine
        Test-Path -LiteralPath $script:mine | Should-BeTrue
    }

    It 'is replaced when the mutated file is put back in a sandbox' {
        $root = Join-Path $TestDrive "psmut-sandbox-1-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $root | Out-Null
        $file = Join-Path $root 'a.ps1'
        New-Item -ItemType HardLink -Path $file -Target $script:mine | Out-Null
        Undo-PSMutationSandboxWrite -Path $file -Content 'original'
        Get-Content -LiteralPath $file -Raw | Should-Be 'original'
    }
}

Describe 'Undo-PSMutationSandboxWrite' {
    It 'puts a file back, but not through a link that a test left' {
        $root = Join-Path $TestDrive "psmut-sandbox-1-$([System.Guid]::NewGuid().ToString('N'))"
        $outside = Join-Path $TestDrive "outside-$([System.Guid]::NewGuid().ToString('N'))"
        foreach ($d in "$root/src", $outside) { New-Item -ItemType Directory -Path $d | Out-Null; Set-Content -LiteralPath "$d/a.ps1" -Value 'mine' -NoNewline }
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path "$root/linked" -Target $outside | Out-Null
        foreach ($d in 'src', 'linked') { Undo-PSMutationSandboxWrite -Path "$root/$d/a.ps1" -Content 'original' }
        Get-Content -LiteralPath "$root/src/a.ps1" | Should-Be 'original'
        Get-Content -LiteralPath "$outside/a.ps1" | Should-Be 'mine'
    }
}

Describe 'Invoke-PSMutationSandboxWrite' {
    # Each write of a sandbox file waits while another process holds the file open: on Windows the
    # write fails at once with a sharing violation, and a mutant's restore that failed stopped the run.
    BeforeEach {
        $script:savedAttempts = $script:PSMutationSandboxWriteAttempts
        $script:calls = 0
        Mock Start-Sleep { }
    }
    AfterEach { $script:PSMutationSandboxWriteAttempts = $script:savedAttempts }

    It 'writes the text, or the bytes, once when nothing holds the file' {
        $text = Join-Path $TestDrive 'w-text.ps1'
        $bytes = Join-Path $TestDrive 'w-bytes.ps1'
        $empty = Join-Path $TestDrive 'w-empty.ps1'
        Invoke-PSMutationSandboxWrite -Path $text -Content "function $([char]0xC4) { 1 }"
        Invoke-PSMutationSandboxWrite -Path $bytes -Content ([byte[]](0xEF, 0xBB, 0xBF, 0x31))
        Invoke-PSMutationSandboxWrite -Path $empty -Content ''
        # UTF-8 without a BOM, as the file was read; the bytes exactly, a BOM included.
        [System.IO.File]::ReadAllBytes($text) -join ',' | Should-Be (([System.Text.UTF8Encoding]::new($false)).GetBytes("function $([char]0xC4) { 1 }") -join ',')
        [System.IO.File]::ReadAllBytes($bytes) -join ',' | Should-Be '239,187,191,49'
        (Get-Item -LiteralPath $empty).Length | Should-Be 0
        Should-Invoke Start-Sleep -Exactly 0
    }

    It 'waits while another process holds the file (Windows error <Code>), then writes' -ForEach @(
        @{ Code = 32; HResult = -2147024864 }
        @{ Code = 33; HResult = -2147024863 }
    ) {
        $script:hresult = $HResult
        # As a .NET call throws it into PowerShell: wrapped.
        Mock Write-PSMutationFile {
            if (++$script:calls -lt 3) {
                throw [System.Management.Automation.MethodInvocationException]::new('Exception calling "WriteAllText"',
                    [System.IO.IOException]::new('The file is in use.', $script:hresult))
            }
        }
        Invoke-PSMutationSandboxWrite -Path 'a.ps1' -Content 'x'
        $script:calls | Should-Be 3
        Should-Invoke Write-PSMutationFile -Exactly 3 -ParameterFilter { $Path -eq 'a.ps1' -and $Content -eq 'x' }
        Should-Invoke Start-Sleep -Exactly 2 -ParameterFilter { $Milliseconds -eq $script:PSMutationSandboxWriteWaitMs }
    }

    It 'stops after its attempts, naming the file and why the run cannot go on' {
        $script:PSMutationSandboxWriteAttempts = 3
        Mock Write-PSMutationFile { $script:calls++; throw [System.IO.IOException]::new('The file is in use.', -2147024864) }
        # Ends the test when nothing else stops the attempts, instead of waiting for a time limit.
        Mock Start-Sleep { if ($script:calls -gt 5) { throw 'It never stops writing.' } }
        { Invoke-PSMutationSandboxWrite -Path 'C:\box\a.ps1' -Content 'x' } |
            Should-Throw -ExceptionMessage 'Another process held the sandbox file C:\box\a.ps1 through 3 attempts to write it, so the sandbox cannot be put back, and the mutants after it would run against the wrong code: The file is in use.'
        $script:calls | Should-Be 3
    }

    It 'throws at once an error that is not a file in use' {
        { Invoke-PSMutationSandboxWrite -Path (Join-Path -Path $TestDrive -ChildPath 'no-such-folder' -AdditionalChildPath 'a.ps1') -Content 'x' } |
            Should-Throw -ExceptionType ([System.Management.Automation.MethodInvocationException])
        Mock Write-PSMutationFile { $script:calls++; throw 'not a file error' }
        { Invoke-PSMutationSandboxWrite -Path 'a.ps1' -Content 'x' } | Should-Throw -ExceptionMessage 'not a file error'
        $script:calls | Should-Be 1
        Should-Invoke Start-Sleep -Exactly 0
    }

    It 'tries three hundred times, a tenth of a second apart' {
        # Decisions, pinned: the tests above are written in terms of the variables. Thirty seconds
        # cover a worker that ends and a child of its tests; the scheduler waits for them.
        $script:savedAttempts | Should-Be 300
        $script:PSMutationSandboxWriteWaitMs | Should-Be 100
    }
}

Describe 'a mutant that does not parse (#252)' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    # Parsed before it is written. One that does not parse fails its tests for a reason that has
    # nothing to do with them, and was scored a kill; now it is recorded CompileError without a
    # test run, through the same retirement as every other mutant.
    BeforeEach {
        $script:brokenFile = Join-Path $TestDrive "broken-$([System.Guid]::NewGuid().ToString('N')).ps1"
        $script:brokenText = 'function F { if ($x) { 1 } }'
        Set-Content -LiteralPath $script:brokenFile -Value $script:brokenText -NoNewline
        # Removes the closing brace of the function: what a statement-deletion operator gone
        # wrong would leave.
        $at = $script:brokenText.LastIndexOf('}')
        $script:brokenCand = [pscustomobject]@{
            Id = 1; File = $script:brokenFile; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '} -> '; StartOffset = $at; EndOffset = $at + 1; Mutated = ''
        }
    }

    It 'is recorded CompileError, with no test run and the file never written' {
        Mock Start-PSMutantEvaluation { throw 'a mutant that does not parse must not be run' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($script:brokenCand) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet
        $r[0].Status | Should-Be 'CompileError'
        # Collected AT ONCE, not when its 5s budget runs out: a decided job is complete when it is
        # made. A job left incomplete, or a handle never set, would be found only by the clock.
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2
        @($r[0].KilledBy).Count | Should-Be 0
        Should-Invoke Start-PSMutantEvaluation -Exactly 0
        [System.IO.File]::ReadAllText($script:brokenFile) | Should-Be $script:brokenText
    }

    It 'still runs a mutant that DOES parse' {
        # The pairing: a guard that refused everything would satisfy the case above.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $ok = $script:brokenCand.PSObject.Copy()
        $ok.Mutated = ' }'
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($ok) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $script:box -Quiet
        $r[0].Status | Should-Be 'Killed'
        Should-Invoke Start-PSMutantEvaluation -Exactly 1
    }

    It 'is collected by its verdict, without asking a runspace' {
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        Mock Stop-PSMutationJob { throw 'must not be asked' }
        $job = New-PSMutationDecidedJob -Candidate $script:brokenCand -Source $script:brokenCand -Index 0 -WorkerId 0 `
            -OriginalContent $script:brokenText -Status 'CompileError'
        $job.Async.IsCompleted | Should-BeTrue
        $job.Async.AsyncWaitHandle.WaitOne(0) | Should-BeTrue
        Should-BeNull -Actual $job.Shell
        (Complete-PSMutantEvaluation -Job $job).Status | Should-Be 'CompileError'
        # Expired or not, a decided job's verdict stands: there is nothing running to stop.
        (Complete-PSMutantEvaluation -Job $job -Expired).Status | Should-Be 'CompileError'
    }
}

Describe 'each mutant runs under its own file''s deadline (#253)' {
    BeforeEach {
        Mock Restore-PSMutationSandbox { $true }
        $script:dlFile = Join-Path $TestDrive "dl-$([System.Guid]::NewGuid().ToString('N')).ps1"
        Set-Content -LiteralPath $script:dlFile -Value 'function F { 1 -eq 1 }' -NoNewline
        $script:dlCand = [pscustomobject]@{ Id = 1; File = $script:dlFile; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '-eq -> -ne'; StartOffset = 15; EndOffset = 18; Mutated = '-ne' }
        function script:New-DeadlineContext { param([hashtable]$ByFile)
            [pscustomobject]@{ Candidates = @($script:dlCand); Originals = @{}; Roots = @($TestDrive); SandboxRoot = $TestDrive
                TestsByFile = @{}; AllTests = @('t.ps1'); TimeoutSeconds = 3600; TimeoutByFile = $ByFile; RecordAllKillers = $false; TypeFile = @()
                Worn = [System.Collections.Generic.HashSet[int]]::new(); Spare = [pscustomobject]@{ Root = $TestDrive } }
        }
    }

    It 'gives a dispatched mutant <Name>' -ForEach @(
        @{ Name = 'its file''s measured deadline'; ByFile = 'own'; Expected = 7 }
        @{ Name = 'the run-wide deadline when its file was not measured'; ByFile = 'none'; Expected = 3600 }
    ) {
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        $map = ($ByFile -eq 'own') ? @{ $script:dlFile = 7 } : @{}
        $job = Start-PSMutationWorkerJob -Index 0 -Context (New-DeadlineContext -ByFile $map) -WorkerId 0
        $job.TimeoutSeconds | Should-Be $Expected
    }

    It 'gives a mutant that does not parse a deadline too, so the sweep can read one' {
        $broken = $script:dlCand.PSObject.Copy()
        $broken.Mutated = '-ne ('
        $ctx = New-DeadlineContext -ByFile @{ $script:dlFile = 7 }
        $ctx.Candidates = @($broken)
        (Start-PSMutationWorkerJob -Index 0 -Context $ctx -WorkerId 0).TimeoutSeconds | Should-Be 7
    }

    It 'expires a mutant on ITS deadline, not the run-wide one' {
        # 6 seconds in, under a 5-second deadline of its own and a run-wide one of an hour.
        $job = StubJob -Source $script:dlCand -Index 0 -Completed $false -Seconds 6 -TimeoutSeconds 5
        $sched = NewSchedule -InFlight @($job) -Taken 1
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
        Complete-PSMutationSweep -Schedule $sched -Context (SweepContext $TestDrive)
        $sched.InFlight[0] | Should-BeNull
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Expired }
    }

    It 'carries the deadline a finished mutant ran under, for the stall check' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $job = StubJob -Source $script:dlCand -Index 0 -TimeoutSeconds 9
        (Get-PSMutationFinishedMutant -Job $job -State 'Complete' -SandboxRoot $TestDrive).TimeoutSeconds | Should-Be 9
    }
}

Describe 'covering tests marked per mutant where a class is under test (#270)' {
    BeforeAll { Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck }
    # PowerShell caches a compiled script by its TEXT, and a type literal in it stays bound to the
    # first class it saw. Marking each covering test file per mutant changes the text, so the test
    # is recompiled against the class that mutant defines.
    BeforeEach {
        $script:mk = Join-Path $TestDrive "mk-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:mk | Out-Null
        function script:Put { param([string]$Name, [string]$Text)
            $p = Join-Path $script:mk $Name; [System.IO.File]::WriteAllText($p, $Text); return $p }
    }

    It 'finds the script itself when it defines <Name>' -ForEach @(
        @{ Name = 'a class'; Code = 'class K { }'; Expected = 1 }
        @{ Name = 'an enum'; Code = 'enum E { A }'; Expected = 1 }
        @{ Name = 'a class inside a function body'; Code = 'function F { class N { } }'; Expected = 1 }
        @{ Name = 'functions only'; Code = 'function F { 1 }'; Expected = 0 }
    ) {
        $f = Put 'm.ps1' $Code
        $found = Get-PSMutationTypeFile -MutateFile @((Put 'other.ps1' 'function G { 2 }'), $f) -SandboxRoot $script:mk
        Should-BeCollection -Actual $found -Expected @(@($f) | Select-Object -First $Expected)
    }

    It 'finds none for no files, and for a file that is not there, as an array, and reads no other script' {
        # A run without classes must not pay for a search through its whole sandbox.
        Mock Get-ChildItem { throw 'must not look' }
        $null = Put 'user.ps1' '[K]::new()'
        foreach ($files in @(), @(Join-Path $script:mk 'missing.ps1')) {
            $found = Get-PSMutationTypeFile -MutateFile $files -SandboxRoot $script:mk
            Should-HaveType -Actual $found -Expected ([string[]])
            $found.Length | Should-Be 0
        }
    }

    It 'follows a type from script to script, and leaves out a script that names none of them' {
        # One step is not enough: Use names only the derived class, and keeps the first one, which
        # keeps the original class.
        New-Item -ItemType Directory -Path (Join-Path $script:mk 'deep') | Out-Null
        $def = Put 'thing.ps1' 'class Thing { }'
        $bound = @($def
            (Put 'derived.psm1' 'class Holder : thing { }')
            (Put 'deep/use.ps1' 'function Get-It { [Holder]::new() }')
            (Put '.hidden.ps1' 'function Show-It([Thing]$t) { 1 }'))
        if ($IsWindows) { (Get-Item -LiteralPath $bound[3]).Attributes = 'Hidden' }
        $null = Put 'part.ps1' 'function Get-Thingy { SomeThing }'
        $null = Put 'notes.txt' '[Thing]'
        $found = Get-PSMutationTypeFile -MutateFile @($def) -SandboxRoot $script:mk
        Should-BeCollection -Actual $found -Expected $bound -IgnoreOrder
    }

    It 'marks the bound scripts of the worker''s own copy beside the tests, but not the mutated file' {
        $one = Join-Path $script:mk 'one'; $two = Join-Path $script:mk 'two'
        New-Item -ItemType Directory -Path $one, $two | Out-Null
        foreach ($n in 'thing.ps1', 'use.ps1', 'a.Tests.ps1') { $null = Put "one/$n" 'x'; $null = Put "two/$n" 'x' }
        $kept = Set-PSMutationWorkerMarker -TypeFile @("$one/thing.ps1", "$one/use.ps1", "$one/a.Tests.ps1") -Tests @(Join-Path $two 'a.Tests.ps1') `
            -SandboxRoot $one -WorkerRoot $two -Id '6' -Except (Join-Path $two 'thing.ps1')
        # The test names the class too, and is marked once.
        @($kept.Path) | Should-BeCollection @((Join-Path $two 'a.Tests.ps1'), (Join-Path $two 'use.ps1'))
        foreach ($k in $kept) { [System.IO.File]::ReadAllText($k.Path) | Should-BeLikeString '*# psmutant mutant 6 *' }
        foreach ($p in "$two/thing.ps1", "$one/thing.ps1", "$one/use.ps1", "$one/a.Tests.ps1") { [System.IO.File]::ReadAllText($p) | Should-Be 'x' }
    }

    It 'marks nothing, not even the tests, when no script can be bound to a type' {
        $t = Put 'a.Tests.ps1' 'x'
        $kept = Set-PSMutationWorkerMarker -TypeFile @() -Tests @($t) -SandboxRoot $script:mk -WorkerRoot $script:mk -Id '6'
        Should-HaveType -Actual $kept -Expected ([object[]])
        $kept.Length | Should-Be 0
        [System.IO.File]::ReadAllText($t) | Should-Be 'x'
    }

    It 'writes the marker in the encoding of a <Name> file' -ForEach @(
        @{ Name = 'UTF-16'; Encoding = [System.Text.Encoding]::Unicode }
        @{ Name = 'big-endian UTF-16'; Encoding = [System.Text.Encoding]::BigEndianUnicode }
        @{ Name = 'UTF-8'; Encoding = [System.Text.UTF8Encoding]::new($true) }
    ) {
        # Read back as PowerShell reads it, by its byte-order mark.
        $t = Join-Path $script:mk 'enc.ps1'
        [System.IO.File]::WriteAllText($t, 'function F { 1 }', $Encoding)
        $null = Set-PSMutationCompileMarker -Path @($t) -Id '4'
        [System.IO.File]::ReadAllText($t) | Should-Be "function F { 1 }`n# psmutant mutant 4 -- appended so PowerShell recompiles this file`n"
    }

    It 'marks an empty file' {
        $t = Put 'empty.ps1' ''
        $null = Set-PSMutationCompileMarker -Path @($t) -Id '4'
        [System.IO.File]::ReadAllText($t) | Should-BeLikeString '*# psmutant mutant 4 *'
    }

    It 'appends the marker at the END, on its own line, and keeps the original bytes' {
        $t = Put 'a.Tests.ps1' "Describe 'a' {`n  It 'x' { 1 }`n}"
        $kept = Set-PSMutationCompileMarker -Path @($t) -Id '42'
        $now = [System.IO.File]::ReadAllText($t)
        $now | Should-BeLikeString "Describe 'a' {*  It 'x' { 1 }*}*# psmutant mutant 42 -- appended so PowerShell recompiles this file*"
        # Every original line is where it was, so no failure message points at another line.
        ($now -split "`n")[0..2] -join "`n" | Should-Be "Describe 'a' {`n  It 'x' { 1 }`n}"
        @($kept).Count | Should-Be 1
        $kept[0].Path | Should-Be $t
        [System.Text.Encoding]::UTF8.GetString($kept[0].Bytes) | Should-Be "Describe 'a' {`n  It 'x' { 1 }`n}"
    }

    It 'marks every covering file, each with the mutant''s own id' {
        $one = Put 'one.Tests.ps1' 'x'
        $two = Put 'two.Tests.ps1' 'y'
        $kept = Set-PSMutationCompileMarker -Path @($one, $two) -Id '7'
        @($kept).Count | Should-Be 2
        foreach ($p in $one, $two) { [System.IO.File]::ReadAllText($p) | Should-BeLikeString '*# psmutant mutant 7 *' }
    }

    It 'marks every test file of a folder, hidden ones too, and nothing else in it' {
        # A folder with a hidden test file runs whole, so an unmarked one there still runs.
        New-Item -ItemType Directory -Path (Join-Path $script:mk 'sub') | Out-Null
        $files = @((Put 'top.Tests.ps1' 'a'), (Put 'sub/deep.Tests.ps1' 'b'), (Put '.hidden.Tests.ps1' 'c'))
        if ($IsWindows) { (Get-Item -LiteralPath $files[2]).Attributes = 'Hidden' }
        $helper = Put 'helper.ps1' 'd'
        $kept = Set-PSMutationCompileMarker -Path @($script:mk) -Id '8'
        @($kept.Path) | Should-BeCollection $files -IgnoreOrder
        foreach ($p in $files) { [System.IO.File]::ReadAllText($p) | Should-BeLikeString '*# psmutant mutant 8 *' }
        [System.IO.File]::ReadAllText($helper) | Should-Be 'd'
    }

    It 'marks a test file that the project reaches through a linked folder' {
        # The sandbox holds what the link led to, and no link, which a listing would not go into.
        New-Item -ItemType Directory -Path "$($script:mk)/real", "$($script:mk)/tests" | Out-Null
        $null = Put 'real/x.Tests.ps1' 'x'
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path "$($script:mk)/tests/linked" -Target "$($script:mk)/real" | Out-Null
        $sb = New-PSMutationSandbox -RepoRoot $script:mk -Subtrees @('tests')
        try { @(Get-PSMutationMarkedFile -Path @("$sb/tests")) | Should-BeCollection @([System.IO.Path]::Combine($sb, 'tests', 'linked', 'x.Tests.ps1')) }
        finally { Remove-PSMutationSandbox -SandboxRoot $sb }
    }

    It 'marks a file that is named itself, whatever its name' {
        $t = Put 'check.ps1' 'x'
        @((Set-PSMutationCompileMarker -Path @($t) -Id '5').Path) | Should-BeCollection @($t)
        [System.IO.File]::ReadAllText($t) | Should-BeLikeString '*# psmutant mutant 5 *'
    }

    It 'stops on a covering file that is gone, rather than marking the others only' {
        # Listed as a folder, a missing path gives no files at all, and the mutant goes on unmarked.
        $gone = Join-Path $script:mk 'gone.Tests.ps1'
        { Set-PSMutationCompileMarker -Path @((Put 'here.Tests.ps1' 'x'), $gone) -Id '5' } | Should-Throw -ExceptionMessage '*ReadAllBytes*gone.Tests.ps1*'
    }

    It 'keeps the original of a file that is named beside its folder' {
        # Restored in this order, a second copy that already holds the marker would stay in the file.
        $t = Put 'both.Tests.ps1' 'x'
        $kept = Set-PSMutationCompileMarker -Path @($script:mk, $t) -Id '9'
        @($kept).Count | Should-Be 2
        foreach ($k in $kept) { [System.Text.Encoding]::UTF8.GetString($k.Bytes) | Should-Be 'x' }
    }

    It 'restores a marked test file byte for byte when the mutant is collected, even if it threw' {
        # A byte-order mark and no final newline: what ReadAllText/WriteAllText would not round-trip.
        $t = Join-Path $script:mk 'bom.Tests.ps1'
        $orig = [byte[]](@(0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::ASCII.GetBytes("Describe 'b' { }"))
        [System.IO.File]::WriteAllBytes($t, $orig)
        $kept = Set-PSMutationCompileMarker -Path @($t) -Id '1'
        $src = Put 'src' 'b.ps1' 'function F { 1 }'
        $job = [pscustomobject]@{ WorkerId = 0; Shell = $null; Async = $null
            Candidate = [pscustomobject]@{ File = $src }; Source = $null; Index = 0; OriginalContent = 'function F { 1 }'
            Clock = $null; TestOriginals = @($kept) }
        Mock Receive-PSMutationJob { throw 'child exploded' }
        { Complete-PSMutantEvaluation -Job $job } | Should-Throw
        ([System.IO.File]::ReadAllBytes($t) -join ',') | Should-Be ($orig -join ',')
    }

    It 'marks the tests a dispatched mutant runs only when the run asks for it' -ForEach @(
        @{ Mark = $true }
        @{ Mark = $false }
    ) {
        $t = Put 'c.Tests.ps1' 'Describe c { }'
        $f = Put 'c.ps1' 'function F { 1 -eq 1 }'
        $cand = [pscustomobject]@{ Id = 3; File = $f; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '-eq -> -ne'; StartOffset = 15; EndOffset = 18; Mutated = '-ne' }
        $script:seenTest = $null
        Mock Start-PSMutantEvaluation { $script:seenTest = [System.IO.File]::ReadAllText($CoveringTests[0]); StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        $ctx = [pscustomobject]@{ Candidates = @($cand); Originals = @{}; Roots = @($script:mk); SandboxRoot = $script:mk
            Worn = [System.Collections.Generic.HashSet[int]]::new(); Spare = [pscustomobject]@{ Root = $script:mk }
            TestsByFile = @{ $f = @($t) }; AllTests = @($t); TimeoutSeconds = 30; TimeoutByFile = @{}; RecordAllKillers = $false; TypeFile = [string[]]($Mark ? @($f) : @()) }
        $job = Start-PSMutationWorkerJob -Index 0 -Context $ctx -WorkerId 0
        if ($Mark) {
            $script:seenTest | Should-BeLikeString '*# psmutant mutant 3 *'
            @($job.TestOriginals).Count | Should-Be 1
        }
        else {
            $script:seenTest | Should-Be 'Describe c { }'
            @($job.TestOriginals).Count | Should-Be 0
        }
    }

    It 'decides to mark from the candidates the loop is given' {
        $cls = Put 'cls.ps1' 'class Q { [int] V() { return 1 -eq 1 } }'
        $cand = [pscustomobject]@{ Id = 1; File = $cls; Line = 1; Operator = 'BinaryOperator'; Function = 'V'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = 'c' }
        Mock Start-PSMutationWorkerJob { $script:ctxSeen = $Context; StubJob -Source $cand -Index 0 }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $null = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $script:mk -Quiet
        $script:ctxSeen.TypeFile | Should-BeCollection @($cls)
    }
}

Describe 'Get-PSMutationSuiteShell' {
    It 'runs the child in a scope of its own' {
        # In the global scope the child would remove its own variables when it puts the global ones back.
        $shell = [powershell]::Create()
        try {
            Mock Get-PSMutationWarmShell { $shell }
            $ps = Get-PSMutationSuiteShell -WorkerId 0 -Tests 'a.Tests.ps1' -SandboxRoot 'box'
            $ps.Commands.Commands[0].UseLocalScope | Should-BeTrue
        }
        finally { $shell.Dispose() }
    }
}

# From here on the tests wait for a clock, a runspace or a process. They come last, the slowest at the end: Pester
# stops at the first failure, so a mutant that a test above kills costs seconds and not the whole file.

Describe 'Wait-PSMutationWorker wakes for the soonest OWN deadline (#253)' {
    It 'looks again when a mutant''s own deadline runs out, not after the run-wide one' {
        # 0.9s into a 1s deadline of its own, under a run-wide one of 30s, and still running: the
        # scheduler must be back within a fraction of a second to cut it off, not 30 -- or 1.9,
        # which is what reading the deadline the wrong way round would give.
        $cand = [pscustomobject]@{ File = $script:stubFile }
        $job = StubJob -Source $cand -Completed $false -Seconds 0.9 -TimeoutSeconds 1
        $sched = [pscustomobject]@{ InFlight = [object[]]@($job) }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 30 })
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 0.8
    }

    It 'waits out the soonest deadline when its one worker runs in this process' {
        $job = StubJob -Source ([pscustomobject]@{ File = $script:stubFile }) -Completed $false -Seconds 0.5 -TimeoutSeconds 2
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule ([pscustomobject]@{ InFlight = [object[]]@($job) }) `
            -Context ([pscustomobject]@{ TimeoutSeconds = 30; Process = $false })
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 1.3
    }

    It 'looks again within a second when its workers are processes, whose death signals nothing (#256)' {
        $job = StubJob -Source ([pscustomobject]@{ File = $script:stubFile }) -Completed $false -Seconds 0 -TimeoutSeconds 5
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule ([pscustomobject]@{ InFlight = [object[]]@($job) }) `
            -Context ([pscustomobject]@{ TimeoutSeconds = 30; Process = $true })
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 0.9
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2
    }
}

Describe 'the derived limit of a whole run' {
    BeforeAll {
        function LimitContext([bool]$Grows = $true) {
            [pscustomobject]@{ DeadlineSeconds = 100; DeadlineGrows = $Grows; Runs = @{} }
        }
    }

    It 'grows with every start, every check and every run of a mutant after its second' {
        $c = LimitContext
        $mutant = [pscustomobject]@{ Index = 0; TimeoutSeconds = 5 }
        # A worker that was replaced and then had nothing to do.
        Add-PSMutationRunTime -Context $c -Job $null -StartSeconds 0.25
        Add-PSMutationRunTime -Context $c -Job $mutant -StartSeconds 0.25
        $c.DeadlineSeconds | Should-Be 100.5
        # The limit already has room for a second run.
        Add-PSMutationRunTime -Context $c -Job $mutant -StartSeconds 0
        $c.DeadlineSeconds | Should-Be 100.5
        Add-PSMutationRunTime -Context $c -Job $mutant -StartSeconds 0
        $c.DeadlineSeconds | Should-Be 105.5
        # Of a mutant that did not run yet, so only the check itself can be what counts.
        Add-PSMutationRunTime -Context $c -Job ([pscustomobject]@{ IsCheck = $true; Index = 1; TimeoutSeconds = 7 }) -StartSeconds 0
        $c.DeadlineSeconds | Should-Be 112.5
        # Nor does a check count as a run of that mutant, which still has room for two.
        Add-PSMutationRunTime -Context $c -Job ([pscustomobject]@{ Index = 1; TimeoutSeconds = 5 }) -StartSeconds 0
        Add-PSMutationRunTime -Context $c -Job ([pscustomobject]@{ Index = 1; TimeoutSeconds = 5 }) -StartSeconds 0
        $c.DeadlineSeconds | Should-Be 112.5
    }

    It 'stays as it is when the caller set it' {
        $c = LimitContext $false
        Add-PSMutationRunTime -Context $c -Job ([pscustomobject]@{ IsCheck = $true; Index = 0; TimeoutSeconds = 5 }) -StartSeconds 3
        $c.DeadlineSeconds | Should-Be 100
    }

    It 'lets a run with slow starts end, and stops the same run under a limit of the caller' -ForEach @(@{ Grows = $true }, @{ Grows = $false }) {
        Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck
        $file = Join-Path $TestDrive 'g.ps1'
        Set-Content -LiteralPath $file -Value 'x'
        $cand = [pscustomobject]@{ Id = 1; File = $file; Line = 1; Operator = 'BinaryOperator'; Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '; Function = 'F' }
        # Survivors, which are recorded one by one.
        Mock Start-PSMutantEvaluation { Start-Sleep -Milliseconds 600; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Survived'; Killers = @() } }
        $sink = [System.Collections.Generic.List[object]]::new()
        $run = { Invoke-PSMutationLoop -Spare (NewSpare) -Sink $sink -Candidates @($cand, $cand, $cand) -TestsByFile @{} -AllTests @('t.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $TestDrive -Quiet -DeadlineSeconds 1 -DeadlineGrows:$Grows }
        if ($Grows) { $null = & $run; $sink.Count | Should-Be 3 }
        else { $run | Should-Throw -ExceptionMessage '*passed its wall-clock budget*'; $sink.Count | Should-BeLessThan 3 }
    }
}

Describe 'the loop is bounded as a whole' {
    BeforeAll {
        Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck
        $script:dCand = [pscustomobject]@{ Id = 1; File = (Join-Path $TestDrive 'd.ps1'); Line = 1
            Operator = 'BinaryOperator'; Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '; Function = 'F' }
        Set-Content -LiteralPath $script:dCand.File -Value 'x'
    }

    It 'stops when the run passes its wall-clock budget, naming how far it got' {
        # Checked BETWEEN mutants, so it can never interrupt one mid-flight and leave a spliced
        # file behind. A deadline of 0 elapsed seconds fires on the first check.
        # 600ms a mutant against a 1s budget: the check after the first passes, the one after the
        # second does not. Three candidates so the throw is demonstrably mid-loop rather than
        # something that only happens once there is nothing left to do.
        # Survivors, because kills wait for one check and are then all done at once.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { Start-Sleep -Milliseconds 600; [pscustomobject]@{ Status = 'Survived'; Killers = @() } }
        { Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) `
                -Candidates @($script:dCand, $script:dCand, $script:dCand) -TestsByFile @{} -AllTests @('t.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $TestDrive -Quiet -DeadlineSeconds 1 } |
            Should-Throw -ExceptionMessage '*passed its wall-clock budget*'
    }

    It 'leaves the rows it finished in the caller''s sink, so a stopped run still has evidence' {
        # The whole point of stopping BETWEEN mutants rather than at the end. The orchestrator's
        # finally writes a partial report from this list, so a hang now says how far it got
        # instead of leaving the zero-byte report the observed case did.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { Start-Sleep -Milliseconds 600; [pscustomobject]@{ Status = 'Survived'; Killers = @() } }
        $sink = [System.Collections.Generic.List[object]]::new()
        try {
            Invoke-PSMutationLoop -Spare (NewSpare) -Sink $sink -Candidates @($script:dCand, $script:dCand, $script:dCand) `
                -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $TestDrive `
                -Quiet -DeadlineSeconds 1
        }
        catch {
            # Swallowed on purpose: the throw is asserted by the test above, and what THIS test
            # is about is what the sink holds afterwards. Re-throwing here would fail the test
            # for the behaviour it is checking.
            Write-Verbose "expected: $($_.Exception.Message)"
        }
        $sink.Count | Should-BeGreaterThan 0
    }

    It 'stops on a stalled mutant, and keeps what it finished' {
        # The detector is tested directly above; what this covers is the loop ACTING on it. It
        # is mocked rather than provoked because the real limit has a 30-second floor -- there so
        # an ordinary overrun cannot trip it -- and waiting that out would buy nothing this
        # assertion does not already say.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        Mock Get-PSMutationStalledFault { 'the handle never came back' }
        $sink = [System.Collections.Generic.List[object]]::new()
        { Invoke-PSMutationLoop -Spare (NewSpare) -Sink $sink -Candidates @($script:dCand, $script:dCand) `
                -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $TestDrive `
                -Quiet -DeadlineSeconds 0 } | Should-Throw -ExceptionMessage '*handle never came back*'
        # Checked AFTER the first mutant, so the row it finished is already recorded -- which is
        # what lets the partial report say how far a hung run got.
        $sink.Count | Should-Be 1
    }

    It 'runs to completion when the budget is zero' {
        # Zero disables the bound, for a harness that already kills wedged jobs. Without this arm
        # a caller who does not want the bound would have to invent a number they do not care about.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @('t') } }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates @($script:dCand, $script:dCand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $TestDrive -Quiet -DeadlineSeconds 0
        $r.Count | Should-Be 2
    }
}

Describe "a worker's child runspace" {
    # Get-PSMutationPesterPath is NOT mocked here. The runspace is warmed once per worker and
    # reused, and warming it means really importing Pester -- so a fake path would break the
    # import rather than being ignored the way it was when the child script carried it.
    BeforeAll {
        $script:childCand = [pscustomobject]@{ File = (Join-Path $TestDrive 'child.ps1') }
        Set-Content -LiteralPath $script:childCand.File -Value 'x'

        # Defined in BeforeAll, not beside it. A bare `function` inside a Describe is declared
        # during DISCOVERY and is gone by the time a test runs, so every test here failed with
        # "not recognized" while the file read perfectly well.
        function Invoke-ChildForTest {
            param([int]$TimeoutSeconds = 10)
            $job = Start-PSMutantEvaluation -Candidate $script:childCand -Source $script:childCand -Index 0 `
                -MutatedContent 'x' -OriginalContent 'x' -CoveringTests @('t.Tests.ps1') -WorkerId 0 -SandboxRoot $TestDrive
            $done = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds($TimeoutSeconds))
            return $done ? (Receive-PSMutationJob -Job $job) : (Stop-PSMutationJob -Job $job)
        }
    }

    It 'hands back the verdict the child produced' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 4; Killers = @() }' }
        $r = Invoke-ChildForTest
        $r.Result | Should-Be 'Passed'
        # And how many tests it ran, which is what tells a pass from a pass over nothing (#251).
        $r.Ran | Should-Be 4
    }

    It 'closes the worker after a run that left it with another Pester, and only then' {
        # Every later mutant there would fail on that Pester, and count as killed.
        Mock Close-PSMutationWarmRunspace { }
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; Killers = @("t"); PesterReplaced = $false }' }
        (Get-PSMutationVerdict -Run (Invoke-ChildForTest)).Status | Should-Be 'Killed'
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 0
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; Killers = @("t"); PesterReplaced = $true }' }
        # And this one gets no verdict: whatever its test checks, the next Should fails there.
        $run = Invoke-ChildForTest
        $run.Killers | Should-Be 't'
        (Get-PSMutationVerdict -Run $run).Status | Should-Be 'RuntimeError'
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
    }

    It 'counts the failed tests that gave no reason' {
        # Two without and one with, so neither the other group nor all of them gives the same count.
        # What a refusal adds about a failed BeforeAll depends on this number.
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 3; KillerError = @(foreach ($m in "", "locked", "`n ") { [pscustomobject]@{ Name = "t"; Message = $m } }) }'
        }
        $r = Invoke-ChildForTest
        $r.Unexplained | Should-Be 2
        ($r.KillerReason -join '|') | Should-Be 't|t -- locked|t'
    }

    It 'fails loudly when the child returns no verdict, and says what the child said' {
        # A child that returned nothing proved nothing, but the verdict reader takes
        # anything-but-Passed as a kill -- so silence used to score as a caught fault.
        # That is how the Pester version collision produced a fake 100%.
        #
        # Both halves of the message are asserted deliberately. Matching only the
        # literal prefix is not discriminating: if the concatenation breaks, the
        # resulting conversion error QUOTES the prefix, so a prefix-only pattern still
        # matches and the diagnosis is silently lost.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Write-Error "child said no"' }
        { Invoke-ChildForTest } | Should-Throw -ExceptionMessage '*produced no result*child said no*'
    }

    It 'takes the LAST thing the child emitted as the verdict' {
        # A covering test file can write its own output before Pester's result -- a
        # stray Write-Output, a warning surfacing as an object. Only the final value is
        # the verdict; carrying any of the noise with it stops the string ever matching
        # 'Passed', which silently turns every survivor into a kill.
        # TWO records, not noise-then-record. Since the child began returning an object, taking
        # more than the last one no longer concatenates into an unusable string -- PowerShell
        # enumerates .Result across the collection and the first value can still look like a
        # verdict. Two records with DIFFERENT verdicts is what distinguishes "last" from "any":
        # take both and the outcome is 'Failed Passed', which no known outcome matches.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Killers = @() }; [pscustomobject]@{ Result = "Passed"; Killers = @() }' }
        (Invoke-ChildForTest).Result | Should-Be 'Passed'
    }

    It 'cuts off a child that overruns and reports TimedOut' {
        # The real non-terminating case is proven in tests/Mutant.Tests.ps1. Here the
        # child merely sleeps, so the deadline is reached in seconds rather than by
        # spinning a mutated loop -- same branch, a fraction of the wall clock.
        #
        # ONE second, not two, and the second matters more than it looks. This file is the
        # covering suite for src/PSMutation.Runner.ps1, so every one of that file's mutants
        # re-runs this test and waits out the deadline.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outcome = (Invoke-ChildForTest -TimeoutSeconds 1).Result
        $sw.Stop()

        $outcome | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20   # cut off, not waited out
    }

    It 'cuts off a child stuck in a BLOCKING .NET call without waiting for the call (#250)' {
        # Start-Sleep above is a cmdlet, which a stop interrupts. Thread.Sleep is not: a synchronous
        # Stop() waited the whole call out, and every other worker waited with it.
        # Sized to stay cheap -- this file covers Runner.ps1, so every one of its mutants that gets
        # here pays for it. A 4s sleep with a 1s budget: a waiting stop returns after 4s, a
        # non-waiting one after the budget plus the warm-up. The parked runspace is NOT waited out:
        # it finishes its sleep in the background and is disposed by a later sweep, which is the
        # behaviour under test, and waiting here cost 9s of every run of this file.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [System.Threading.Thread]::Sleep(4000)' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outcome = (Invoke-ChildForTest -TimeoutSeconds 1).Result
        $sw.Stop()
        $outcome | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 3.5
    }

    It 'discards the worker whose child it had to stop' {
        # Stop() leaves a runspace unusable, so handing it to the next mutant would fail every
        # one of them -- and anything-but-Passed is a kill, so the run would report a perfect
        # score after the first timeout.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }
        $null = Invoke-ChildForTest -TimeoutSeconds 1
        $script:PSMutationWarmShell.ContainsKey(0) | Should-BeFalse
    }
}

Describe 'a kill that names no failed test' {
    # One run is no evidence for it: a busy machine, or what an earlier mutant left behind, is enough.
    BeforeAll {
        Mock Write-PSMutationOutput { }
        function script:AgainCand([int]$Id) {
            [pscustomobject]@{ Id = $Id; Function = 'F'; File = $script:stubFile; Line = 7; Operator = 'BinaryOperator'
                Description = "m$Id"; StartOffset = 0; EndOffset = 1; Mutated = ' ' }
        }
    }

    It 'is stopped and put back after <Name>, but not recorded, and waits for a run on the same worker' -ForEach @(
        @{ Name = 'a timeout'; Status = 'TimedOut'; Completed = $false; Alone = $true; Says = 'ran out of its 5s, so it runs once more, alone' }
        @{ Name = 'a kill outside the tests'; Status = 'Killed'; Completed = $true; Alone = $false
            Says = 'was killed without a failed test, so it runs once more in a new worker' }
    ) {
        $script:status = $Status
        $script:says = $Says
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = $script:status; Killers = @() } }
        $sched = NewSchedule -Taken 2 -InFlight @($null, (StubJob -Source (AgainCand 1) -Index 4 -WorkerId 1 -Seconds 99 -Completed $Completed))
        $context = SweepContext $TestDrive
        Complete-PSMutationSweep -Schedule $sched -Context $context
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Expired -eq ($script:status -eq 'TimedOut') }
        $sched.Parked.Count | Should-Be 0
        $sched.InFlight[1] | Should-BeNull
        @($sched.Again | ForEach-Object { "$($_.Index) $($_.WorkerId) $($_.Alone)" }) | Should-BeCollection @("4 1 $Alone")
        # And that worker is replaced before anything runs in it again.
        @($context.Worn) | Should-BeCollection @(1)
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter {
            $Quiet -and $Lines.Role -eq 'Muted' -and $Lines.Text -eq "  $(Split-Path $script:stubFile -Leaf):7 m1 $script:says"
        }
    }

    It 'is decided by its second run, and leaves another one waiting' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Survived'; Killers = @() } }
        $sched = NewSchedule -Taken 2 -InFlight @((StubJob -Source (AgainCand 1) -Index 0)) `
            -Again @((New-PSMutationAgain -Index 0 -WorkerId 0 -Alone -Unnamed), (New-PSMutationAgain -Index 1 -WorkerId 0 -Alone -Unnamed))
        $context = SweepContext $TestDrive
        Complete-PSMutationSweep -Schedule $sched -Context $context
        $sched.Parked[0].Row.Status | Should-Be 'Survived'
        @($sched.Again.Index) | Should-BeCollection @(1)
        # A worker whose tests ran to their end is kept.
        $context.Worn.Count | Should-Be 0
    }

    It 'gives the loop''s answer from the second run, in the order of the candidates' {
        # The first run of m1 never ends; its second run finishes with every test passing.
        [System.IO.File]::WriteAllText($script:stubFile, 'x')
        Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck
        $script:runs = [System.Collections.Generic.List[string]]::new()
        Mock Start-PSMutantEvaluation {
            $script:runs.Add("$($Source.Id)@$WorkerId")
            $first = $Source.Id -eq 1 -and @($script:runs -match '^1@').Count -eq 1
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId -Completed (-not $first) -Seconds ($first ? 99 : 0)
        }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = ($Expired ? 'TimedOut' : 'Survived'); Killers = @() } }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -TestsByFile @{} -AllTests @((Join-Path $script:box 't.ps1')) `
            -Candidates @((AgainCand 1), (AgainCand 2), (AgainCand 3)) -TimeoutSeconds 5 -Quiet `
            -SandboxRoot $script:box -WorkerSandbox @((Join-Path $TestDrive 'w1'))
        @($r | ForEach-Object { "$($_.Id) $($_.Status)" }) | Should-BeCollection @('1 Survived', '2 Survived', '3 Survived')
        # 1 again before 3 is started, and right after a check in its new worker.
        @($script:runs) | Should-BeCollection @('1@0', '2@1', '1@0', '3@0')
        Should-Invoke Start-PSMutationCheckJob -Exactly 1 -ParameterFilter { $WorkerId -eq 0 -and $Index -eq 0 }
    }

    It 'is decided by the third run after a crash and then a timeout, each in a worker of its own' {
        [System.IO.File]::WriteAllText($script:stubFile, 'x')
        $script:dead = $false
        Mock Reset-PSMutationWorker { $script:dead = $false }; Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck
        $script:run = 0
        Mock Start-PSMutantEvaluation {
            $script:dead = ++$script:run -eq 1
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId -Completed ($script:run -gt 2) -Seconds ($script:run -eq 2 ? 99 : 0)
        }
        Mock Test-PSMutationWorkerExited { $script:dead }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = ($Expired ? 'TimedOut' : $Crashed ? 'Killed' : 'Survived'); Killers = @() } }
        $r = Invoke-PSMutationLoop -Spare (NewSpare) -Sink ([System.Collections.Generic.List[object]]::new()) -TestsByFile @{} `
            -AllTests @((Join-Path $script:box 't.ps1')) -Candidates @((AgainCand 1), (AgainCand 2)) -TimeoutSeconds 5 -Quiet -SandboxRoot $script:box
        @($r | ForEach-Object { "$($_.Id) $($_.Status)" }) | Should-BeCollection @('1 Survived', '2 Survived')
        $script:run | Should-Be 4
        Should-Invoke Reset-PSMutationWorker -Exactly 2
    }

    It 'is not recorded when the run stops before, or during, its second run' {
        # What a Ctrl-C leaves: the rows recorded so far. A timeout that a second run might have taken
        # back would sit in the partial report as a kill, and a resume would never run it again.
        [System.IO.File]::WriteAllText($script:stubFile, 'x')
        Mock Copy-PSMutationSpareSandbox { $From }; Mock Restore-PSMutationSandbox { $true }; StubCheck
        $script:second = $false
        Mock Start-PSMutantEvaluation {
            if ($script:second -and $script:stopAt -eq 'before') { throw 'stopped' }
            $hang = $Source.Id -eq 2
            $script:second = $script:second -or $hang
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId -Completed (-not $hang) -Seconds ($hang ? 99 : 0)
        }
        Mock Complete-PSMutantEvaluation {
            if ($Expired -and ++$script:timeouts -eq 2) { throw 'stopped' }
            [pscustomobject]@{ Status = ($Expired ? 'TimedOut' : 'Survived'); Killers = @() }
        }
        foreach ($at in 'before', 'during') {
            $script:stopAt = $at
            $script:second = $false
            $script:timeouts = 0
            $sink = [System.Collections.Generic.List[object]]::new()
            { Invoke-PSMutationLoop -Spare (NewSpare) -Sink $sink -TestsByFile @{} -AllTests @((Join-Path $TestDrive 't.ps1')) -Quiet `
                    -Candidates @((AgainCand 1), (AgainCand 2), (AgainCand 3)) -TimeoutSeconds 5 -SandboxRoot $script:box } |
                Should-Throw -ExceptionMessage 'stopped'
            @($sink | ForEach-Object { "$($_.Id) $($_.Status)" }) | Should-BeCollection @('1 Survived')
        }
    }

}

Describe 'a mutant that ends its worker process (#256)' {
    # Two real worker processes. The stub child reads its worker's copy of the mutated file and
    # ends its own process when the mutant asks it to -- as [Environment]::Exit in a mutant, or a
    # stack overflow, would.
    BeforeAll {
        $script:crashPrimary = Join-Path $TestDrive 'crash-primary'
        $script:crashSecond = Join-Path $TestDrive 'crash-second'
        foreach ($r in $script:crashPrimary, $script:crashSecond) {
            New-Item -ItemType Directory -Path (Join-Path $r 'src') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $r 'src/a.ps1') -Value 'function F { 1 }' -NoNewline
        }
    }
    BeforeEach { $script:crashSpare = New-PSMutationSpareSandbox }
    AfterEach {
        Close-PSMutationWarmRunspacePool
        foreach ($d in $script:crashSpare.Made) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'is scored Killed, its file is put back, and the run goes on in a new worker' {
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers, $sandboxRoot) if ((Get-Content -Raw -LiteralPath (Join-Path $sandboxRoot "src/a.ps1")) -match "EXIT") { [System.Environment]::Exit(3) }; [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }'
        }
        $file = Join-Path $script:crashPrimary 'src/a.ps1'
        $cands = @(1, 2, 3) | ForEach-Object {
            [pscustomobject]@{ Id = $_; Function = 'F'; File = $file; Line = 1; Operator = 'NumberLiteral'
                Description = "m$_"; StartOffset = 13; EndOffset = 14; Mutated = (($_ -eq 1) ? 'EXIT' : '2') }
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $rows = Invoke-PSMutationLoop -Spare $script:crashSpare -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates $cands -TestsByFile @{} -AllTests @((Join-Path $script:crashPrimary 'a.Tests.ps1')) -TimeoutSeconds 60 `
            -SandboxRoot $script:crashPrimary -WorkerSandbox @($script:crashSecond) -Quiet
        @($rows | ForEach-Object { $_.Status }) | Should-BeCollection @('Killed', 'Survived', 'Survived')
        @($rows[0].KilledBy).Count | Should-Be 0
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 30
        # In the primary sandbox, where the first of its two runs was.
        Get-Content -Raw -LiteralPath (Join-Path $script:crashPrimary 'src/a.ps1') | Should-Be 'function F { 1 }'
    }

    It 'is scored Killed, and the run goes on, when another process holds its file for a moment after the worker ended' {
        # The worker starts a process that opens the mutated file without write sharing, as a child
        # process of a test can, and then ends. On Windows the restore of the file then fails until
        # that process lets go. Measured on a run with four workers: the failed restore stopped the
        # run after 92 mutants. Elsewhere an open file can be written, and the run is the same.
        $holder = Join-Path $TestDrive 'hold.ps1'
        Set-Content -LiteralPath $holder -Value @'
param($File, $Marker)
$h = [System.IO.File]::Open($File, 'Open', 'Read', 'Read')
Set-Content -LiteralPath $Marker -Value 'held'
Start-Sleep -Milliseconds 1500
$h.Dispose()
'@
        $script:holderScript = $holder
        Mock Get-PSMutationWarmPesterScript {
            ('param($tests, $recordAllKillers, $sandboxRoot) $f = Join-Path $sandboxRoot "src/a.ps1"; if ((Get-Content -Raw -LiteralPath $f) -match "HOLD") { ' +
                '$m = Join-Path $sandboxRoot "held"; Start-Process -FilePath (Join-Path $PSHOME "pwsh") -NoNewWindow -ArgumentList "-NoLogo", "-NoProfile", "-NonInteractive", "-File", "HOLDER", $f, $m; ' +
                'while (-not (Test-Path -LiteralPath $m)) { Start-Sleep -Milliseconds 20 }; [System.Environment]::Exit(3) }; ' +
                '[pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }').Replace('HOLDER', $script:holderScript)
        }
        Mock Start-Sleep { [System.Threading.Thread]::Sleep($Milliseconds) }
        $file = Join-Path $script:crashPrimary 'src/a.ps1'
        $cands = @(1, 2, 3, 4) | ForEach-Object {
            [pscustomobject]@{ Id = $_; Function = 'F'; File = $file; Line = 1; Operator = 'NumberLiteral'
                Description = "m$_"; StartOffset = 13; EndOffset = 14; Mutated = (($_ -eq 1) ? 'HOLD' : '2') }
        }
        $rows = Invoke-PSMutationLoop -Spare $script:crashSpare -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates $cands -TestsByFile @{} -AllTests @((Join-Path $script:crashPrimary 'a.Tests.ps1')) -TimeoutSeconds 60 `
            -SandboxRoot $script:crashPrimary -WorkerSandbox @($script:crashSecond) -Quiet
        # Joined, because the order is part of the claim.
        @($rows | ForEach-Object { $_.Status }) -join ',' | Should-Be 'Killed,Survived,Survived,Survived'
        # In the primary sandbox, where the first of its two runs was.
        Get-Content -Raw -LiteralPath (Join-Path $script:crashPrimary 'src/a.ps1') | Should-Be 'function F { 1 }'
        # On Windows the restore met the held file and waited for it.
        if ($IsWindows) { Should-Invoke Start-Sleep -ParameterFilter { $Milliseconds -eq $script:PSMutationSandboxWriteWaitMs } }
    }
}
