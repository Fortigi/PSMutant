# The job runner: evaluates every mutant in a pool of workers, on sandbox paths only (see
# PSMutation.Sandbox.ps1); tracked source is never touched.
#
# Each mutant's covering tests run in a cancellable runspace under a wall-clock timeout. The
# loop-condition guard is a speed optimisation that avoids obviously-doomed condition mutants; the
# timeout is the real safety net -- a mutated loop *body* can still make a guarded loop never
# terminate, and the runspace is stopped so the run never hangs.
#
# A kill that names no failed test is a guess about the mutant, so it counts only when a second run,
# in a new worker over a new copy of the sandbox, says it too: a timeout, a worker that died, or a test
# file that failed outside its tests. A busy machine, or something an earlier mutant left behind, does
# all three. The second run after a timeout has no other mutant running beside it.
#
# Mutants are dispatched across a pool of WORKERS, each with its own sandbox copy and its own
# Pester-loaded runspace. A serial run is a pool of one through the same scheduler rather than
# a separate path, and finished mutants are retired in candidate order, so the report does not
# depend on which worker happened to finish first.
#
# What happens before the first mutant is in PSMutation.Preparation.ps1, which starts its own runs
# through this file's jobs. What an outcome means is in PSMutation.Verdict.ps1.

function Get-PSMutationSuiteShell {
    # One worker's warm shell, loaded with the child script and its arguments but NOT started.
    #
    # Shared by a mutant and by the green check before the loop, so the check runs the suite
    # exactly the way a mutant will: same runspace, same script, same parameters. Not started,
    # because a mutant must write its file between preparing the shell and invoking it -- see
    # Start-PSMutantEvaluation for why that order is load-bearing.
    [OutputType([powershell])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [string[]]$Tests,
        # The worker's own sandbox: modules loaded from it are removed before each run (#249).
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [switch]$RecordAllKillers,
        # In the worker's own process rather than this one (#256).
        [switch]$Process
    )
    $ps = Get-PSMutationWarmShell -WorkerId $WorkerId -Process:$Process
    $ps.Commands.Clear()
    [void]$ps.AddScript((Get-PSMutationWarmPesterScript).ToString(), $true).AddParameter('tests', $Tests).
        AddParameter('recordAllKillers', [bool]$RecordAllKillers).AddParameter('sandboxRoot', $SandboxRoot)
    return $ps
}

function Start-PSMutantEvaluation {
    <#
    .SYNOPSIS
        Splice one mutant into ITS WORKER'S sandbox file and set the covering tests running,
        without waiting for them.
    .DESCRIPTION
        One half of a start and a collect, and the split is what makes parallel
        evaluation possible: the caller can have one of these in flight per worker and collect
        whichever finishes first.

        There is exactly ONE execution path. A serial run is a pool of one worker through this
        same pair, rather than a second, simpler route -- two paths would be two places for the
        verdict to be decided, and they would disagree in whichever case nobody tests.

        The ORDER of the last two statements is load-bearing. The shell is obtained BEFORE the
        file is written, so a Pester import that fails leaves the sandbox exactly as it was
        found. The old shape wrote first and leaned on a `finally` to undo it; this needs no
        undo at all.
    .OUTPUTS
        The in-flight job: the worker it belongs to, its handle, and everything needed to
        collect it and put the file back.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # The mutant addressed in the WORKER'S sandbox -- this is the file that gets written.
        [Parameter(Mandatory)] $Candidate,
        # The same mutant addressed in the PRIMARY sandbox, which is what the report says. Carried
        # because a row must not name a per-worker temp directory: which worker ran a mutant is
        # scheduling, and scheduling must not be visible in the answer.
        [Parameter(Mandatory)] $Source,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [string]$MutatedContent,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$OriginalContent,
        [Parameter(Mandatory)] [string[]]$CoveringTests,
        [Parameter(Mandatory)] [int]$WorkerId,
        # The sandbox this worker mutates, whose modules the child unloads before running.
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [switch]$RecordAllKillers,
        # In the worker's own process (#256).
        [switch]$Process
    )
    $ps = Get-PSMutationSuiteShell -WorkerId $WorkerId -Tests $CoveringTests -SandboxRoot $SandboxRoot -RecordAllKillers:$RecordAllKillers -Process:$Process
    Invoke-PSMutationSandboxWrite -Path $Candidate.File -Content $MutatedContent
    # The clock starts at BeginInvoke rather than when the candidate was queued, so a mutant's
    # measured seconds are what it spent running and not what it spent waiting for a worker.
    # The per-mutant budget is a statement about the child, and a queue time folded into it would
    # turn a busy pool into a run full of timeouts.
    return [pscustomobject]@{
        WorkerId = $WorkerId; Shell = $ps; Async = $ps.BeginInvoke()
        Candidate = $Candidate; Source = $Source; Index = $Index
        OriginalContent = $OriginalContent
        Clock = [System.Diagnostics.Stopwatch]::StartNew()
    }
}

function Stop-PSMutationJob {
    # Cut off a mutant that outlived its budget, and discard the runspace it was using.
    #
    # Stop() leaves a runspace unusable, so it is discarded rather than handed to the next mutant.
    # A timeout is rare; paying a cold start after one is the cheap half of the trade -- and it is
    # now one WORKER'S cold start rather than the pool's.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Stops an in-process pipeline; there is no system state to confirm.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Job,
        # Why it is stopped: it ran out of time, or its worker process died under it (#256).
        [ValidateSet('TimedOut', 'Crashed')] [string]$Outcome = 'TimedOut'
    )
    # Requested, not awaited (#250): a synchronous Stop() waits for a blocking .NET call to return,
    # and while it waited every other worker stalled with it. A worker process is ended outright.
    Stop-PSMutationWarmRunspace -WorkerId $Job.WorkerId
    # No killers, and an EMPTY list rather than none: the caller reads .Killers unconditionally,
    # and a missing property would make "nothing killed it" and "we never looked" the same answer
    # at the one point where they differ most.
    return [pscustomobject]@{ Result = $Outcome; Killers = @() }
}

function Receive-PSMutationJob {
    # The finished child's verdict.
    #
    # A child that returned no verdict proved nothing about the mutant. Handing that back would
    # classify it Killed -- anything but 'Passed' is a kill -- so a broken child reads as a
    # perfect score. That is exactly how the Pester version collision stayed invisible for so
    # long. Fail the run instead of scoring it.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job)
    # A worker process that died under the job (#309). Over a named pipe the invocation FAILS with
    # a transport error as the process ends, where over its standard streams it stayed Running
    # (#256) -- so it reaches here as finished, and its only "verdict" is the broken pipe. That is
    # the crash the exited check would have reported a moment later, and is scored as one.
    if ($Job.Shell.InvocationStateInfo.Reason -is [System.Management.Automation.Remoting.PSRemotingTransportException]) {
        return Stop-PSMutationJob -Job $Job -Outcome Crashed
    }
    $result = $Job.Shell.EndInvoke($Job.Async) | Select-Object -Last 1
    $outcome = [string]$result.Result
    if (-not $outcome) {
        $why = Get-PSMutationRunspaceError -Runspace $Job.Shell
        Close-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        throw "The covering tests produced no result: $why"
    }
    # The run left the worker without the Pester it started with. A mutant that removes every loaded
    # module does that, and PowerShell then loads whichever Pester is newest, over the assembly of the
    # other one: every later mutant there fails, whatever its tests check. The next one gets a new worker.
    if ($result.PesterReplaced) { Close-PSMutationWarmRunspace -WorkerId $Job.WorkerId }
    return [pscustomobject]@{
        Result = $outcome; Ran = [int]$result.Ran; Killers = @($result.Killers)
        FailedFile = @($result.FailedFile)
        Errors = @(Get-PSMutationOutsideTestError -Errors $result.Errors)
        KillerReason = @(Get-PSMutationKillerReason -KillerError $result.KillerError)
        # How many failed tests gave no reason. All of them, when a BeforeAll failed.
        Unexplained = @(foreach ($k in $result.KillerError) { if (-not (Get-PSMutationFirstLine -Message $k.Message)) { $k } }).Count
    }
}

function Complete-PSMutantEvaluation {
    <#
    .SYNOPSIS
        Collect one dispatched mutant's verdict and put its sandbox file back.
    .DESCRIPTION
        -Expired is the SCHEDULER'S decision, not this function's, because only the scheduler
        knows what else is in flight: it waits on every handle at once and hands back whichever
        it found finished or past its budget. Asking here would mean a second clock reading and
        a second answer to a question already settled.
    .OUTPUTS
        @{ Status; Killers } -- see Get-PSMutationVerdict.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Job, [switch]$Expired,
        # Its worker process died before the tests finished (#256).
        [switch]$Crashed
    )
    try {
        # A job decided without a run carries its verdict; there is nothing to receive or stop.
        if ($Job.PSObject.Properties['Verdict']) { return $Job.Verdict }
        if ($Crashed) { return Get-PSMutationVerdict -Run (Stop-PSMutationJob -Job $Job -Outcome Crashed) }
        return Get-PSMutationVerdict -Run ($Expired ? (Stop-PSMutationJob -Job $Job) : (Receive-PSMutationJob -Job $Job))
    }
    finally {
        # Still restored per mutant, and deliberately. The next mutant on this worker writes the
        # whole file anyway, so this write is redundant between two mutants of the SAME file in
        # the SAME worker -- but it is what makes the pair self-contained: a mutant that throws,
        # or a run killed here, leaves the sandbox as it found it.
        Undo-PSMutationSandboxWrite -Path $Job.Candidate.File -Content $Job.OriginalContent
        # The covering tests too, when they were marked for this mutant (#270). A foreach STATEMENT,
        # so a job with none -- the ordinary case -- iterates zero times rather than once on $null.
        foreach ($o in $Job.TestOriginals) { Undo-PSMutationSandboxWrite -Path $o.Path -Content $o.Bytes }
    }
}

function Undo-PSMutationSandboxWrite {
    # Put one file back after its mutant ran. Not when a test left a link in place of a folder above it:
    # that writes to a file outside the sandbox. The next mutant then gets a new copy, because this one differs.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] $Content)
    if (-not (Test-PSMutationBehindLink -Path (Split-Path $Path -Parent))) { Invoke-PSMutationSandboxWrite -Path $Path -Content $Content }
}

# How many times a write of a sandbox file is tried while another process holds the file, and how
# long apart: thirty seconds in all. A worker that ends, a child process of its tests, or a virus
# scanner can hold a file of the sandbox for a moment after its mutant.
$script:PSMutationSandboxWriteAttempts = 300
$script:PSMutationSandboxWriteWaitMs = 100

function Remove-PSMutationFileLink {
    # Remove a file that is a link, hard or symbolic, and leave any other. A test can leave one in
    # place of a file of the sandbox. A hard link to the original in the repository has the same length
    # and time, so nothing else sees it, and a write to it puts the mutant in the user's own source.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Removes only a link in the throwaway sandbox; the file it leads to stays.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if ((Get-Item -LiteralPath $Path -Force -ErrorAction Ignore).LinkType) { [System.IO.File]::Delete($Path) }
}

function Write-PSMutationFile {
    # One write of a whole file: the bytes as they are, or the text as UTF-8 without a BOM. Never
    # through a link.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] $Content)
    Remove-PSMutationFileLink -Path $Path
    if ($Content -is [byte[]]) { [System.IO.File]::WriteAllBytes($Path, $Content) }
    else { [System.IO.File]::WriteAllText($Path, $Content) }
}

function Test-PSMutationFileInUse {
    # True for the error of a file that another process holds open: a sharing or a lock violation,
    # Windows errors 32 and 33, which .NET gives as the HResults 0x80070020 and 0x80070021. A .NET
    # call reaches PowerShell wrapped, so its base is asked. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Exception]$Exception)
    $io = $Exception.GetBaseException()
    return $io -is [System.IO.IOException] -and $io.HResult -in 0x80070020, 0x80070021
}

function Invoke-PSMutationSandboxWrite {
    <#
    .SYNOPSIS
        Write one file of a sandbox, and wait while another process holds it.
    .DESCRIPTION
        On Windows a file that another process holds open without write sharing cannot be written,
        and the write fails at once. After a worker process ended under its mutant, the restore of
        the mutated file met such a hold, and its error stopped the whole run. Measured on a run with
        four workers: interrupted after 92 mutants, and the same run passed the next time.

        A write that still fails after its attempts is thrown: the mutants after it would run
        against the code of another mutant, and their verdicts would be wrong.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        # Text, or the bytes of a marked test file (#270). Empty for an empty file.
        [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] $Content
    )
    for ($attempt = 1; ; $attempt++) {
        try {
            Write-PSMutationFile -Path $Path -Content $Content
            return
        }
        catch {
            if (-not (Test-PSMutationFileInUse -Exception $_.Exception)) { throw }
            if ($attempt -ge $script:PSMutationSandboxWriteAttempts) {
                throw ("Another process held the sandbox file $Path through $attempt attempts to write it, so the " +
                    "sandbox cannot be put back, and the mutants after it would run against the wrong code: " +
                    $_.Exception.GetBaseException().Message)
            }
            Start-Sleep -Milliseconds $script:PSMutationSandboxWriteWaitMs
        }
    }
}

function Get-PSMutationProgressLine {
    # One per-mutant progress line. Pure, and emitted as the loop goes rather than
    # collected: a run of several hundred mutants takes minutes, and a progress report
    # delivered at the end is not a progress report.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([int]$Index, [int]$Total, $Result, [string]$DisplayFile)
    $survived = $Result.Status -eq 'Survived'
    # '!' for a mutant with no verdict: neither the '.' of a survivor nor the 'x' of a kill.
    $unscored = $Result.Status -in 'CompileError', 'RuntimeError'
    $glyph = $unscored ? '!' : ($survived ? '.' : 'x')
    $role = ($survived -or $unscored) ? 'Warn' : 'Muted'
    return New-PSMutationLine -Role $role -Data $Result `
        -Text ("  [{0}/{1}] {2} {3}:{4} {5}" -f $Index, $Total, $glyph, $DisplayFile, $Result.Line, $Result.Description)
}

function Get-PSMutationStalledFault {
    <#
    .SYNOPSIS
        The fault, if any, when one mutant's wall clock says the run stopped running.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$MutantSeconds,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$Total
    )
    # The precise version of the run bound, and the one that fires within a single mutant instead
    # of at the end of a budget nobody wants to wait out. Every mutant is already bounded: the
    # child is given TimeoutSeconds and its handle is waited on for exactly that. So a mutant
    # whose WALL CLOCK is far past its own budget did not run slowly -- the mechanism that was
    # supposed to stop it did not fire.
    #
    # That is what an overnight hang looks like from inside: 875 minutes elapsed against 333
    # seconds of CPU, because the machine slept mid-run and the handle never came back. Comparing
    # the two numbers names the cause; a total-run deadline only reports the symptom, hours later.
    #
    # x4 and a +30s floor, so an ordinary overrun cannot trip it. A timed-out mutant already
    # costs its full budget plus the cost of discarding and rebuilding the runspace, and a loaded
    # machine can stretch that; four times the budget is not something a working run reaches.
    $limit = [math]::Max(($TimeoutSeconds * 4), ($TimeoutSeconds + 30))
    if ($MutantSeconds -le $limit) { return $null }
    return ("Mutant $Index of $Total took $([int]$MutantSeconds)s against a per-mutant budget of " +
        "${TimeoutSeconds}s. The bound on the child did not fire, which is what a suspended or " +
        'wedged run looks like rather than a slow one -- a machine that slept mid-run leaves the ' +
        'handle it was waiting on never signalling. Stopping here so the partial report says how ' +
        'far the run got.')
}

function Get-PSMutationOverBudgetFault {
    <#
    .SYNOPSIS
        The fault, if any, when the whole run has outlived its wall-clock budget.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$ElapsedSeconds,
        [Parameter(Mandatory)] [int]$DeadlineSeconds,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$Total
    )
    # A pure decision rather than an inline comparison on a stopwatch, so its BOUNDARY can be
    # tested. Written inline it could not: elapsed wall-clock never lands exactly on the budget,
    # so nothing could tell -gt from -ge and self-mutation said so.
    if ($DeadlineSeconds -le 0) { return $null }
    if ($ElapsedSeconds -le $DeadlineSeconds) { return $null }
    return ("This run passed its wall-clock budget of ${DeadlineSeconds}s after $Index of " +
        "$Total mutant(s). Every mutant is bounded and the run was not, so a suspended or wedged " +
        'run used to sit there indefinitely and look exactly like a slow one. Raise ' +
        'runTimeoutSeconds, or set it to 0 if something else already kills wedged runs.')
}

function Get-PSMutationFreeWorker {
    # The lowest-numbered worker with nothing in flight, or -1 when every worker is busy. Pure.
    #
    # LOWEST rather than any, so a serial run and a parallel one dispatch the same way for as
    # long as the pool is idle, and so the choice is a fact about the schedule rather than about
    # whichever enumeration order a hashtable felt like today.
    [OutputType([int])]
    [CmdletBinding()]
    # [AllowNull()] beside the mandatory, and it is not decoration. An IDLE POOL is an array whose
    # every element is $null, and PowerShell's mandatory check unwraps a single-element collection
    # before testing it: a one-worker pool with nothing in flight is `@($null)`, which binds as
    # null and is refused. So the serial case -- the only one every existing test exercises --
    # failed at the first dispatch while every parallel one bound fine.
    param([Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$InFlight)
    for ($i = 0; $i -lt $InFlight.Count; $i++) {
        if ($null -eq $InFlight[$i]) { return $i }
    }
    return -1
}

function Get-PSMutationJobState {
    <#
    .SYNOPSIS
        'Complete', 'Expired' or 'Running' for one in-flight mutant. Pure.
    .DESCRIPTION
        Completion is asked FIRST. A child that finished a hair before its budget ran out has
        a verdict, and reading the clock first would throw that verdict away and score the
        mutant Killed on a timeout it did not have -- toward the flattering answer, which is
        the direction this module refuses to guess in.

        'Crashed' before 'Expired': a worker process that died is dead whatever the clock says,
        and calling it a timeout would report a mutant that hung where one ended the process.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$Completed,
        [Parameter(Mandatory)] [double]$ElapsedSeconds,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        # The worker's process has ended (#256); never true for an in-process worker.
        [bool]$Exited = $false
    )
    if ($Completed) { return 'Complete' }
    if ($Exited) { return 'Crashed' }
    if ($ElapsedSeconds -ge $TimeoutSeconds) { return 'Expired' }
    return 'Running'
}

function Get-PSMutationWaitBudget {
    <#
    .SYNOPSIS
        How long the scheduler may block before it MUST look again, in MILLISECONDS: the least
        budget any in-flight mutant has left. Pure.
    .DESCRIPTION
        The least, not the average and not a fixed poll interval, because a mutant is cut off
        on its OWN budget and one that expires while the scheduler is asleep on somebody else's
        clock has overrun by however long the nap was. A fixed interval would answer the same
        question by waking up constantly and would still be wrong at the boundary.

        Floored at 1ms rather than 0: a zero timeout makes WaitAny a non-blocking poll, so a
        mutant already past its budget would spin the scheduler at full speed for as long as it
        takes the sweep to reach it.
    #>
    [OutputType([int])]
    [CmdletBinding()]
    param(
        # What each in-flight mutant has LEFT of its own deadline (#253). Deadlines differ per
        # covering suite, so the soonest expiry is no longer simply the oldest job's.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [double[]]$RemainingSeconds,
        # The run-wide deadline, which caps the wait: with nothing in flight it is the whole
        # answer, and a longer per-file deadline only means the scheduler looks again sooner.
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    # A minimum asked of Measure-Object rather than tracked in a loop -- and that is not tidiness.
    # `if ($left -lt $least)` and `-le` produce identical output for every input, because assigning
    # an equal value changes nothing: an equivalent mutant that would have to be argued for in the
    # config rather than killed by a test. Asking for a minimum has no boundary to get wrong.
    $least = (@($RemainingSeconds) + @([double]$TimeoutSeconds) | Measure-Object -Minimum).Minimum
    return [int][math]::Max(1, [math]::Ceiling($least * 1000))
}

function Wait-PSMutationWorker {
    <#
    .SYNOPSIS
        Block until an in-flight mutant finishes or the earliest per-mutant budget runs out.
    .DESCRIPTION
        There is ALWAYS something in flight when this is called, and that is an invariant of
        the loop rather than a hope. Every candidate is in exactly one of five states -- not
        yet dispatched, in flight, waiting for another run, parked, retired -- and the loop
        only reaches here with at least one not retired. While any waits for another run,
        dispatch starts it unless something else is in flight. With none waiting, the next one to
        retire is not parked, because retirement drains every parked mutant whose turn has come;
        so it is either in flight, or not yet dispatched -- and in the second case dispatch
        stopped because every worker was busy. Each leaves something in flight.

        It is not guarded, deliberately. A guard for a state the loop cannot reach is a branch
        no test can distinguish from its own absence, and it would quietly turn a future
        scheduling bug into a spin instead of an exception.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Context)
    $jobs = @($Schedule.InFlight | Where-Object { $null -ne $_ })
    $remaining = @($jobs | ForEach-Object { $_.TimeoutSeconds - $_.Clock.Elapsed.TotalSeconds })
    # A worker PROCESS that dies signals nothing its pipeline's handle carries (#256), so a run of
    # them looks again at least once a second rather than waiting out the dead job's deadline.
    if ($Context.Process) { $remaining += 1 }
    $budget = Get-PSMutationWaitBudget -TimeoutSeconds $Context.TimeoutSeconds -RemainingSeconds $remaining
    [void][System.Threading.WaitHandle]::WaitAny(
        [System.Threading.WaitHandle[]]@($jobs | ForEach-Object { $_.Async.AsyncWaitHandle }), $budget)
}

function New-PSMutationDecidedJob {
    # A job whose verdict was reached without running anything: already complete, holding the
    # verdict, and owning no runspace. The scheduler collects it like any finished job.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns an object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Candidate,
        [Parameter(Mandatory)] $Source,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$OriginalContent,
        [Parameter(Mandatory)] [string]$Status
    )
    return [pscustomobject]@{
        WorkerId = $WorkerId; Shell = $null
        Async = [pscustomobject]@{ IsCompleted = $true; AsyncWaitHandle = [System.Threading.ManualResetEvent]::new($true) }
        Candidate = $Candidate; Source = $Source; Index = $Index
        OriginalContent = $OriginalContent
        # RUNNING, though nothing runs: the sweep expires a job by its clock, so a decided job whose
        # completion was ever lost would otherwise wait out no deadline at all. Measured in the self
        # gate: a mutant forcing it incomplete hung its covering run to the 306s outer deadline.
        Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Verdict = [pscustomobject]@{ Status = $Status; Killers = @() }
    }
}

function Test-PSMutationDefinesType {
    # True when any of these files defines a PowerShell class or enum (#270). Those are the runs that
    # need their covering tests marked per mutant; every other run pays nothing.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path)
    foreach ($p in $Path) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$null)
        if ($ast.Find({ param($n) $n -is [System.Management.Automation.Language.TypeDefinitionAst] }, $true)) { return $true }
    }
    return $false
}

function Get-PSMutationMarkedFile {
    # The files to mark for these covering tests: a file as it is, a folder as the test files Pester
    # finds in it, hidden ones too. One left out keeps judging every mutant of a class by the original.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string[]]$Tests)
    foreach ($t in $Tests) {
        if (Test-Path -LiteralPath $t -PathType Container) {
            foreach ($f in Get-ChildItem -LiteralPath $t -Recurse -File -Force -Filter '*.Tests.ps1') { $f.FullName }
        }
        else { $t }
    }
}

function Set-PSMutationTestMarker {
    <#
    .SYNOPSIS
        Append a line naming this mutant to each covering test file, and hand back the bytes to
        restore (#270). A folder stands for every test file in it.
    .DESCRIPTION
        PowerShell caches a compiled script by its TEXT, process-wide, and a type literal such as
        [MyClass] in a cached script stays bound to the first class it saw. A consumer's test file
        never changes between mutants and the baseline compiles it first, so every mutant inside a
        class was judged against the original and survived. Measured: three class mutants survived
        unmarked and all three were killed marked. Functions are unaffected -- they are looked up
        by name when called.

        Appended at the END, on its own line, so no line number in a failure message moves. The
        original BYTES are kept rather than the text, so a byte-order mark or a missing final
        newline is restored exactly: the report records test-file lengths, and -ResumeFrom
        compares them.
    .OUTPUTS
        One { Path; Bytes } per file, to restore.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked tests are never touched.')]
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Tests,
        [Parameter(Mandatory)] [string]$Id
    )
    $marker = [System.Text.Encoding]::ASCII.GetBytes("`n# psmutant mutant $Id -- appended so PowerShell recompiles this file`n")
    # Everything is read before anything is written: a file that is named and also found in a named
    # folder comes twice, and read after the first write its marker would be restored as original.
    $kept = @(foreach ($p in Get-PSMutationMarkedFile -Tests $Tests) {
            [pscustomobject]@{ Path = $p; Bytes = [System.IO.File]::ReadAllBytes($p) }
        })
    foreach ($k in $kept) {
        # Windows refuses to overwrite a hidden or read-only file, here and at the restore. A link goes
        # first, because its attributes are those of the file it leads to; then there is no file here.
        Remove-PSMutationFileLink -Path $k.Path
        foreach ($f in Get-Item -LiteralPath $k.Path -Force -ErrorAction Ignore) { $f.Attributes = [System.IO.FileAttributes]::Normal }
        Write-PSMutationFile -Path $k.Path -Content ([byte[]]($k.Bytes + $marker))
    }
    return , $kept
}

function Restore-PSMutationEnvironment {
    # Make this process's environment variables as they were in -Was.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Puts back what a cut-off test changed in this process; nothing outside it is touched.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Collections.IDictionary]$Was)
    $now = [System.Environment]::GetEnvironmentVariables()
    foreach ($n in @($now.Keys) + @($Was.Keys)) {
        # Only what differs: before .NET 9, setting an empty value removes the variable.
        if ("$($now[$n])" -cne "$($Was[$n])") {
            [System.Environment]::SetEnvironmentVariable($n, ($Was.Contains($n) ? $Was[$n] : [NullString]::Value))
        }
    }
}

function Reset-PSMutationWorker {
    <#
    .SYNOPSIS
        Give one worker a new process and a new copy of the sandbox.
    .DESCRIPTION
        For a worker whose last mutant was killed without a failed test to name. Tests that were cut
        off never reached their AfterAll, so a file they made is still in the copy, and a test that
        fails when that file is there would fail for every later mutant of this worker.

        A NEW folder, not the old one emptied and filled again: a process that was just ended can
        still hold a file in the old one on Windows, and so can a test in this process that did not
        stop yet. The old folder is removed as far as it can be now, and by the run's own finally
        otherwise. The primary sandbox stays, because the report is still made from it.

        A single worker runs in this process until then. A test that hangs in a call that cannot be
        stopped is still in here, with whatever it set for the whole process, so the worker goes on in a
        process of its own. That one inherits the environment variables, so they are put back first.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Replaces a throwaway sandbox copy and a worker this module owns; tracked source is never touched.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)] [int]$WorkerId)
    Close-PSMutationWarmRunspace -WorkerId $WorkerId
    Restore-PSMutationEnvironment -Was $Context.Env
    $Context.Process = $true
    $old = $Context.Roots[$WorkerId]
    $Context.Roots[$WorkerId] = Copy-PSMutationSpareSandbox -Spare $Context.Spare -From $Context.Spare.Root
    if ($old -ne $Context.SandboxRoot) { Remove-PSMutationSandbox -SandboxRoot $old }
}

function Start-PSMutationWorkerJob {
    # Dispatch one candidate to one idle worker, addressed inside THAT worker's sandbox copy.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        # Which candidate. The caller's to say, because a second run is not the next one in line.
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$WorkerId
    )
    # Every mutant starts from the same files, whatever the one before it left behind.
    if ($Context.Worn.Remove($WorkerId) -or -not (Restore-PSMutationSandbox -SandboxRoot $Context.Roots[$WorkerId] -Spare $Context.Spare)) {
        Reset-PSMutationWorker -Context $Context -WorkerId $WorkerId
    }
    $c = $Context.Candidates[$Index]
    # One read per FILE, not per mutant. A file contributes many candidates -- 125 for the largest
    # in this repo's sibling -- and every one of them re-read the same unchanged bytes to splice
    # against. Keyed on the PRIMARY path, so every worker shares one read, and read from the spare
    # copy: no test ever runs there, so nothing a cut-off test wrote can be in it.
    if (-not $Context.Originals.ContainsKey($c.File)) {
        $Context.Originals[$c.File] = [System.IO.File]::ReadAllText(
            (Get-PSMutationWorkerPath -Path $c.File -SandboxRoot $Context.SandboxRoot -WorkerRoot $Context.Spare.Root))
    }
    $content = $Context.Originals[$c.File]
    $root = $Context.Roots[$WorkerId]
    # A COPY, because the candidate list is shared across workers and re-rooting in place would
    # point every later worker at whichever sandbox happened to run it last.
    $exec = $c.PSObject.Copy()
    $exec.File = Get-PSMutationWorkerPath -Path $c.File -SandboxRoot $Context.SandboxRoot -WorkerRoot $root
    $covering = Get-PSMutationCoveringSuite -File $c.File -TestsByFile $Context.TestsByFile -AllTests $Context.AllTests
    # The TESTS are re-rooted too, and that is the half that is easy to forget. A worker running
    # the primary sandbox's test files would dot-source the primary sandbox's source, so every
    # mutant would run against unmutated code and survive -- a score of zero, arrived at silently.
    $tests = [string[]]@($covering | ForEach-Object {
            Get-PSMutationWorkerPath -Path $_ -SandboxRoot $Context.SandboxRoot -WorkerRoot $root
        })
    # This mutant's OWN deadline (#253), sized from its covering suite; the run-wide one only
    # where none was measured.
    $timeout = $Context.TimeoutByFile.ContainsKey($c.File) ? $Context.TimeoutByFile[$c.File] : $Context.TimeoutSeconds
    $mutated = Set-PSMutationText -Content $content -Candidate $c
    # Parsed before it is written (#252). A mutant that does not parse is decided here, without a
    # test run, and goes through the same retirement as every other -- so the report keeps its
    # candidate order and the worker is free again on the next sweep.
    # Nothing to restore unless the run marks its tests and this mutant reaches a run.
    $marked = @()
    $job = if (-not (Test-PSMutationParsable -Content $mutated)) {
        New-PSMutationDecidedJob -Candidate $exec -Source $c -Index $Index -WorkerId $WorkerId `
            -OriginalContent $content -Status 'CompileError'
    }
    else {
        # Marked before the run and restored when it is collected (#270), only in a run whose
        # mutate files define a class or enum.
        $marked = $Context.MarkTests ? (Set-PSMutationTestMarker -Tests $tests -Id "$($c.Id)") : @()
        Start-PSMutantEvaluation -Candidate $exec -Source $c -Index $Index `
            -MutatedContent $mutated -OriginalContent $content `
            -CoveringTests $tests -WorkerId $WorkerId -SandboxRoot $root -RecordAllKillers:$Context.RecordAllKillers -Process:$Context.Process
    }
    $job | Add-Member -NotePropertyName TimeoutSeconds -NotePropertyValue $timeout -Force
    $job | Add-Member -NotePropertyName TestOriginals -NotePropertyValue @($marked) -Force
    return $job
}

function Start-PSMutationDispatch {
    # Hand the next candidate to every idle worker, until one of the two runs out. A mutant that waits
    # for another run goes first, on the worker it ran on. One that ran out of time runs ALONE: nothing
    # new starts until every worker is idle, and then nothing beside it until it is done.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Context)
    # An entry stays in the list while its run is in flight, and its worker is then busy.
    foreach ($a in $Schedule.Again) {
        if ($a.Alone -or $null -ne $Schedule.InFlight[$a.WorkerId]) { continue }
        $Schedule.InFlight[$a.WorkerId] = Start-PSMutationWorkerJob -Context $Context -Index $a.Index -WorkerId $a.WorkerId
    }
    $alone = @($Schedule.Again | Where-Object { $_.Alone })
    if ($alone.Count -gt 0) {
        if (@($Schedule.InFlight | Where-Object { $null -ne $_ }).Count -gt 0) { return }
        $a = $alone[0]
        $Schedule.InFlight[$a.WorkerId] = Start-PSMutationWorkerJob -Context $Context -Index $a.Index -WorkerId $a.WorkerId
        return
    }
    while ($Schedule.Next -lt $Context.Total) {
        $w = Get-PSMutationFreeWorker -InFlight $Schedule.InFlight
        if ($w -lt 0) { break }
        $Schedule.InFlight[$w] = Start-PSMutationWorkerJob -Context $Context -Index $Schedule.Next -WorkerId $w
        $Schedule.Next++
    }
}

function Get-PSMutationFinishedMutant {
    <#
    .SYNOPSIS
        One finished mutant, collected: its published row and the seconds it took.
    .DESCRIPTION
        The seconds are carried BESIDE the row rather than in it. The row's field list is the
        report's contract, and a wall clock is a fact about this run on this machine rather than
        about the mutant -- putting it in the row would make two identical runs produce different
        reports.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Job,
        [Parameter(Mandatory)] [string]$State,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$SandboxRoot
    )
    $verdict = Complete-PSMutantEvaluation -Job $Job -Expired:($State -eq 'Expired') -Crashed:($State -eq 'Crashed')
    return [pscustomobject]@{
        Row = New-PSMutationResultRow -Candidate $Job.Source -Verdict $verdict `
            -DisplayFile (ConvertFrom-PSMutationSandboxPath -Path $Job.Source.File -SandboxRoot $SandboxRoot)
        Seconds = $Job.Clock.Elapsed.TotalSeconds
        # The deadline it ran under, for the stall check, which asks whether THIS mutant's own
        # bound failed to fire. Only the run that decides is checked: a first run whose bound did not
        # fire, as after a machine slept, is made good by the second one, and nothing is wrong then.
        TimeoutSeconds = $Job.TimeoutSeconds
    }
}

function Get-PSMutationSecondRunLine {
    # Says why a mutant runs again, because the progress lines wait for it. Not numbered: earlier
    # mutants may still be unrecorded, and the numbers there only go up. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string]$State)
    $why = $State -eq 'Expired' ? "ran out of its $($Job.TimeoutSeconds)s, so it runs once more, alone" :
        'was killed without a failed test, so it runs once more in a new worker'
    return New-PSMutationLine -Role 'Muted' -Text ("  {0}:{1} {2} {3}" -f `
        (Split-Path $Job.Source.File -Leaf), $Job.Source.Line, $Job.Source.Description, $why)
}

function Add-PSMutationSecondRun {
    <#
    .SYNOPSIS
        Give a mutant whose run proved nothing yet another run. True when it gets one.
    .DESCRIPTION
        Two rules, and a mutant can meet both, so it runs at most three times:

        * A TIMEOUT counts only after a run ALONE. Beside other mutants a run can be slow for reasons
          the limit did not foresee, and then a mutant that would survive counts as killed.
        * Any other kill without a failed test counts only when a second run says it too. Something an
          earlier mutant left behind can end the worker, or fail a test file outside its tests.

        On the worker it ran on, which gets a new runspace or process and a new sandbox copy first
        (Reset-PSMutationWorker): the first run is cut off without cleaning up, and in the old copy the
        second run would fail on what it left there.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Schedule,
        [Parameter(Mandatory)] $Job,
        [Parameter(Mandatory)] [string]$State,
        # The row this run gave, from Get-PSMutationFinishedMutant.
        [Parameter(Mandatory)] $Row
    )
    $earlier = @($Schedule.Again | Where-Object { $_.Index -eq $Job.Index })
    foreach ($a in $earlier) { [void]$Schedule.Again.Remove($a) }
    if (-not (Test-PSMutationUnnamedKill -Row $Row)) { return $false }
    $alone = $State -eq 'Expired'
    # A run that ran out of time is only enough when it was alone already; any other is enough second.
    foreach ($a in $earlier) { if ($a.Alone -or -not $alone) { return $false } }
    $Schedule.Again.Add([pscustomobject]@{ Index = $Job.Index; WorkerId = $Job.WorkerId; Alone = $alone })
    return $true
}

function Complete-PSMutationSweep {
    # Collect every worker whose mutant has finished or run out of budget, and free its slot. A mutant
    # that gets another run is stopped and its file put back like any other, but not recorded.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Context)
    # Over the JOBS, not over slot indices, and the job says which slot it came from. Written as a
    # `for` over `0..Count-1` the bound is a boundary nothing can observe: reading one slot past
    # the end yields $null, which the idle-slot guard skips, so `-lt` and `-le` produce identical
    # output -- an equivalent mutant that would have to be argued for rather than killed.
    foreach ($job in @($Schedule.InFlight | Where-Object { $null -ne $_ })) {
        # A worker process stopped at a breakpoint waits for a debugger nobody attached (#256).
        Resume-PSMutationWorkerBreakpoint -WorkerId $job.WorkerId
        $state = Get-PSMutationJobState -Completed $job.Async.IsCompleted -Exited (Test-PSMutationWorkerExited -WorkerId $job.WorkerId) `
            -ElapsedSeconds $job.Clock.Elapsed.TotalSeconds -TimeoutSeconds $job.TimeoutSeconds
        if ($state -eq 'Running') { continue }
        # Freed BEFORE collecting, so a collection that throws cannot leave a slot pointing at a
        # job nobody will ever wait on again.
        $Schedule.InFlight[$job.WorkerId] = $null
        $finished = Get-PSMutationFinishedMutant -Job $job -State $state -SandboxRoot $Context.SandboxRoot
        # Replaced before its next mutant, and only then: after the last one nothing needs it.
        if (Test-PSMutationUnnamedKill -Row $finished.Row) { [void]$Context.Worn.Add($job.WorkerId) }
        if (Add-PSMutationSecondRun -Schedule $Schedule -Job $job -State $state -Row $finished.Row) {
            Write-PSMutationOutput -Quiet:$Context.Quiet -Lines (Get-PSMutationSecondRunLine -Job $job -State $state)
            continue
        }
        $Schedule.Parked[$job.Index] = $finished
    }
}

function Get-PSMutationLoopFault {
    <#
    .SYNOPSIS
        The fault, if any, that should stop the run after one mutant is retired.
    .DESCRIPTION
        Sequenced in ONE place because the two are different questions and the order is the
        answer's quality: a mutant whose own clock says its bound never fired names the cause,
        and a run past its total budget names only the symptom.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$MutantSeconds,
        [Parameter(Mandatory)] [double]$ElapsedSeconds,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [Parameter(Mandatory)] [int]$DeadlineSeconds,
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$Total
    )
    $stalled = Get-PSMutationStalledFault -MutantSeconds $MutantSeconds -TimeoutSeconds $TimeoutSeconds `
        -Index $Index -Total $Total
    if ($stalled) { return $stalled }
    return Get-PSMutationOverBudgetFault -ElapsedSeconds $ElapsedSeconds -DeadlineSeconds $DeadlineSeconds `
        -Index $Index -Total $Total
}

function Complete-PSMutationRetirement {
    <#
    .SYNOPSIS
        Record every finished mutant whose turn has come, IN CANDIDATE ORDER.
    .DESCRIPTION
        Workers finish out of order -- a killed mutant stops at the first failing test and a
        survivor runs the whole suite, which is a 6x spread measured on this repo's sibling --
        and a report whose row order depended on that would differ between two runs of the same
        config. So a finished mutant is parked under its candidate index and only recorded once
        every mutant before it has been.

        That is one mechanism answering three requirements at once. The report is deterministic,
        the progress line stays a monotonic [n/total] rather than jumping about, and the partial
        report an interrupted run writes is a genuine PREFIX of the full one instead of whichever
        mutants happened to land first. Nothing waits on it: at most one worker-count's worth of
        mutants can be finished and unrecorded, and they are still finished.

        A mutant waiting for another run holds its place too, so an interrupted run never records a
        kill that the other run might have taken back.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Context)
    while ($Schedule.Parked.ContainsKey($Schedule.Retired)) {
        $done = $Schedule.Parked[$Schedule.Retired]
        $Schedule.Parked.Remove($Schedule.Retired)
        $Schedule.Retired++
        $Context.Sink.Add($done.Row)
        Write-PSMutationOutput -Quiet:$Context.Quiet -Lines (Get-PSMutationProgressLine -Index $Schedule.Retired `
                -Total $Context.Total -Result $done.Row -DisplayFile (Split-Path $done.Row.File -Leaf))
        # Not passed -Quiet: a non-interactive host renders no progress at all, so there is
        # nothing for -Quiet to silence, and a local run keeps the one signal that tells a hung
        # run from a slow one even when the log is off.
        Write-PSMutationProgress -Index $Schedule.Retired -Total $Context.Total -Activity 'Evaluating mutants'
        # Checked AFTER the row is in the sink. A run stopped here has already recorded
        # everything it finished, so the partial report written on the way out says how far it
        # got -- which is the difference between a diagnosable stop and the zero-byte report an
        # overnight hang leaves.
        $fault = Get-PSMutationLoopFault -MutantSeconds $done.Seconds -TimeoutSeconds $done.TimeoutSeconds `
            -ElapsedSeconds $Context.RunClock.Elapsed.TotalSeconds -DeadlineSeconds $Context.DeadlineSeconds `
            -Index $Schedule.Retired -Total $Context.Total
        if ($fault) { throw $fault }
    }
}

function Invoke-PSMutationLoop {
    <#
    .SYNOPSIS
        Evaluate every candidate across one or more workers; return the result rows.
    .DESCRIPTION
        A serial run is a pool of ONE worker through this same scheduler, not a separate simpler
        route. Two paths would be two places where a verdict is decided, and they would disagree
        in whichever case nobody tests -- so `workers` changes how many mutants are in flight and
        nothing else. The report is identical either way, which tests/EndToEnd.Tests.ps1 asserts
        by running the same fixture both ways and comparing.

        Each worker owns its own sandbox copy and its own Pester-loaded runspace, so nothing is
        shared but the read-only candidate list. That is what the isolation rests on: two workers
        writing the same file would splice one mutant over another and score both against the
        wrong source.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # Empty is a legitimate input, not an error: a mutate file may contribute no
        # covered candidates, and a recheck run whose previous survivors are all dead
        # has nothing left to evaluate. Both should report zero, not throw.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [string[]]$AllTests,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        # Each mutate file's own deadline (#253), from its covering suite's time in the unmutated
        # check. A file not in it gets TimeoutSeconds.
        [hashtable]$TimeoutByFile = @{},
        # The caller's accumulator, so an INTERRUPTED run still has its rows.
        #
        # A run is long -- long enough that losing one to Ctrl-C or a cancelled CI job is an
        # ordinary event rather than an exceptional one -- and every row lived in a local list
        # that died with the loop. Handing the list in means the caller still holds whatever was
        # evaluated after the loop stops, however it stopped.
        #
        # MANDATORY rather than optional-with-a-fallback. An internal list used when none was
        # supplied would be a branch whose two arms produce identical output, which no test could
        # tell from its own absence -- the same reason -UnitTable is mandatory in the sibling.
        # AllowEmptyCollection because it is ALWAYS empty here: a mandatory parameter refuses an
        # empty collection, so without this the loop threw on every single call.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Sink,
        [string]$SandboxRoot,
        # The caller's holder for the copies this loop makes, from New-PSMutationSpareSandbox. The
        # caller removes them, because an interrupted loop still has mutants running in them.
        [Parameter(Mandatory)] $Spare,
        # The EXTRA sandboxes, one per additional worker; worker 0 mutates the primary sandbox.
        # The worker count is derived from this rather than given beside it, so there is no way
        # to ask for four workers and hand over two sandboxes.
        [AllowEmptyCollection()] [string[]]$WorkerSandbox = @(),
        [switch]$Quiet,
        [switch]$RecordAllKillers,
        # Wall-clock budget for the whole loop. Zero disables it. Checked as a mutant is RETIRED,
        # never inside one, so the mutant it stops after has already had its file restored. Other
        # workers may still be mid-flight with a file spliced -- their sandboxes are removed by
        # the run's own finally, which is the same guarantee that covers a Ctrl-C.
        [int]$DeadlineSeconds = 0
    )
    $roots = [string[]]@(@($SandboxRoot) + @($WorkerSandbox))
    # Made HERE, after the unmutated check: a test file may need what another one left in the sandbox,
    # and in this state every covering suite has just passed. An earlier copy was never tried.
    $Spare.Root = Copy-PSMutationSpareSandbox -Spare $Spare -From $SandboxRoot
    $Spare.State = Get-PSMutationFolderState -Root $Spare.Root
    $context = [pscustomobject]@{
        Candidates = $Candidates; Total = $Candidates.Count; Roots = $roots; SandboxRoot = $SandboxRoot
        TestsByFile = $TestsByFile; AllTests = $AllTests; TimeoutSeconds = $TimeoutSeconds; TimeoutByFile = $TimeoutByFile
        RecordAllKillers = [bool]$RecordAllKillers; Quiet = [bool]$Quiet
        DeadlineSeconds = $DeadlineSeconds; Originals = @{}; Sink = $Sink
        RunClock = [System.Diagnostics.Stopwatch]::StartNew()
        MarkTests = Test-PSMutationDefinesType -Path @($Candidates | ForEach-Object { $_.File } | Select-Object -Unique)
        # More than one worker runs each in a pwsh process of its own (#256); one runs in this process,
        # where it is as fast and starts without paying for a process, until it has to be replaced.
        Process = $roots.Count -gt 1
        Env = [System.Environment]::GetEnvironmentVariables()
        Spare = $Spare
        # The workers whose last mutant was killed without a failed test, until they are replaced.
        Worn = [System.Collections.Generic.HashSet[int]]::new()
    }
    # Mutable, and a pscustomobject rather than a hashtable so the fields are named at every
    # use. The counters have to live here rather than in locals: dispatch, sweep and retirement
    # each move them, and PowerShell would give each function its own copy of a local.
    $schedule = [pscustomobject]@{
        InFlight = [object[]]::new($roots.Count); Parked = @{}; Next = 0; Retired = 0
        # The mutants that wait for another run, as { Index; WorkerId; Alone }, until that run is done.
        Again = [System.Collections.Generic.List[object]]::new()
    }
    while ($schedule.Retired -lt $context.Total) {
        Start-PSMutationDispatch -Schedule $schedule -Context $context
        Wait-PSMutationWorker -Schedule $schedule -Context $context
        Complete-PSMutationSweep -Schedule $schedule -Context $context
        Complete-PSMutationRetirement -Schedule $schedule -Context $context
    }
    return , $Sink.ToArray()
}
