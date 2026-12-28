<#
.SYNOPSIS
    Execution engine for the PowerShell mutation runner - baseline, candidate
    selection, and per-mutant Pester runs. Operates entirely on SANDBOX paths
    (see PSMutation.Sandbox.ps1); tracked source is never touched.

.DESCRIPTION
    Depends on PSMutation.Operators.ps1 for candidates and PSMutation.Pester.ps1 for the
    child runspace's import contract. Each function is small and single-purpose so
    every unit stays under the complexity ceiling. Each mutant's covering tests run in a
    cancellable runspace under a wall-clock timeout: the loop-condition guard is a speed
    optimisation that avoids obviously-doomed condition mutants, but the timeout is the real
    safety net -- a mutated loop *body* can still make a guarded loop never terminate, and
    Stop() interrupts it so the run never hangs.

    Mutants are dispatched across a pool of WORKERS, each with its own sandbox copy and its own
    Pester-loaded runspace. A serial run is a pool of one through the same scheduler rather than
    a separate path, and finished mutants are retired in candidate order, so the report does not
    depend on which worker happened to finish first.
#>

function Set-PSMutationCoverageBreakpoint {
    # Ask for breakpoint coverage where the Pester has the choice (#270). Feature-detected rather than
    # version-compared, as SkipRemainingOnFailure is: Pester 5.2.2 has no UseBreakpoints setting
    # (measured) because it only ever had breakpoints, and assigning a property that is not there
    # would fail the run. Its own function so both arms are tested against stand-ins -- every Pester
    # CI installs for the suite has the setting.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets a field on an in-memory configuration object.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $CodeCoverage)
    if ($CodeCoverage.PSObject.Properties['UseBreakpoints']) { $CodeCoverage.UseBreakpoints = $true }
}

function Set-PSMutationCiFormatOff {
    # Every Pester run this module starts is its own instrument, and what it finds is reported by
    # this module. Left on Auto, Pester reads GITHUB_ACTIONS or TF_BUILD and prints a run that fails
    # as a whole -- "No test files were found" -- as a CI error command, which the pull request then
    # shows as an error of the consumer's, against a file that is not theirs. Verbosity 'None' does
    # not stop it: that path is the catch around the whole run, not the screen output.
    #
    # Feature-detected, as UseBreakpoints is: CIFormat arrived in Pester 5.3.0 (measured, 5.2.2 does
    # not have it), and assigning a property that is not there would fail the run.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets a field on an in-memory configuration object.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Output)
    if ($Output.PSObject.Properties['CIFormat']) { $Output.CIFormat = 'None' }
}

function New-PSMutationBaselineConfiguration {
    # The Pester configuration of one baseline run, over one test path. A new object for each run,
    # so that no run starts from what Pester left in the configuration of the run before it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory configuration object.')]
    [OutputType('PesterConfiguration')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$TestPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [switch]$Coverage
    )
    $cfg = New-PesterConfiguration
    # Escaped: Pester reads a path as a wildcard, and [ ] in a file or folder name would match nothing.
    $cfg.Run.Path = @([WildcardPattern]::Escape($TestPath))
    $cfg.Run.PassThru = $true
    $cfg.Output.Verbosity = 'None'
    Set-PSMutationCiFormatOff -Output $cfg.Output
    $cfg.CodeCoverage.Enabled = [bool]$Coverage
    # Escaped for the same reason. Pester's breakpoints need more: see Use-PSMutationLiteralBreakpoint.
    $cfg.CodeCoverage.Path = [string[]]@(foreach ($f in $MutateFiles) { [WildcardPattern]::Escape($f) })
    # Coverage is read from the RESULT OBJECT; this file is never opened. The path exists only
    # because Pester writes one somewhere, and its default is a coverage.xml in the working tree --
    # which is the thing to avoid. Each run of the baseline writes it again.
    #
    # It goes in the SANDBOX, not temp. In temp it was "psmut-coverage-$PID.xml", which nothing
    # ever deleted: the startup sweep matches directories named psmut-sandbox-*, so it could not
    # match this file by construction, and they accumulated for the life of the machine -- 67 of
    # them on the box this was found on. The sandbox is already removed in the run's finally, so
    # putting it there makes the cleanup the one that already exists rather than a second one to
    # keep in step.
    #
    # It also stops a predictable write into world-writable temp, which is the same shape as the
    # sandbox path that was fixed in #95 -- lesser, because the content is coverage data rather
    # than source, but there is no reason to keep one after removing the other.
    $cfg.CodeCoverage.OutputPath = Join-Path $SandboxRoot 'coverage.xml'
    # BREAKPOINTS, not Pester 6's default Profiler tracer (#270). The tracer fails any test that
    # touches a PowerShell class -- "Index was out of range", measured with a class in a module and
    # in a dot-sourced script alike -- so a baseline over class-based code was refused as "not
    # green" with the tests blamed. Measured on this repo's own baseline, breakpoints also saw ONE
    # MORE executed command than the tracer (2534 against 2533), for 6% more time (69s against
    # 65s): the tracer is not only fragile but short.
    Set-PSMutationCoverageBreakpoint -CodeCoverage $cfg.CodeCoverage
    return $cfg
}

function Invoke-PSMutationBaseline {
    <#
    .SYNOPSIS
        Run the suite (green-gate) and capture per-file covered line numbers,
        so we only mutate lines a test actually exercises (Stryker's perTest idea).
    .DESCRIPTION
        ONE PESTER RUN FOR EACH TEST PATH, each in a runspace of its own. PowerShell keeps one cache
        of compiled script files for the whole process, and clears it when it holds about 1024 of
        them. A line breakpoint binds to the compile of its function that runs first. A test file
        that dot-sources the source again after the clear runs a new compile, which has no
        breakpoint, so its lines read as not run. In one run over a large suite, that dropped 314
        mutants of a consumer as uncovered, although their own test file ran them. A run of its own
        sets the breakpoints again, and they bind to the compile that this test file runs.

        With worker sandboxes, the runs go side by side, one test file at a time in each of as many
        worker processes, and each worker runs its test files over its own copy of the sandbox: two
        test files running at once in one tree can meet in a file they both write, and a red run
        for that reason is not one the consumer's own CI ever shows. Without them, the runs go one
        after another in this process.

        A folder is split into its test files first. Kept whole it would be the one long run again.

        The covered lines are the union of all runs, and the suite is green when every run is. So a test
        file must pass on its own; Assert-PSMutationBaselineGreen says so when one does not.
    .OUTPUTS
        @{ Passed = <bool>; DurationSeconds = <double>; WallSeconds = <double>; Processes = <int>;
           CoveredLines = @{ file = HashSet[int] }; FailedTest = <string[]>; Unexplained = <int>;
           TestFiles = <int> }
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$TestPath,
        # AllowEmptyCollection: a -ChangedFile run over a docs-only pull request has nothing to
        # mutate and still needs its green gate. A mandatory [string[]] refuses an empty array
        # outright, which turned that ordinary case into a binding failure.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        # Where Pester's coverage XML goes. Mandatory rather than defaulted to temp: the sandbox is
        # the one directory this run owns and disposes of, and a default would put the file back in
        # shared temp for any caller who forgot.
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The copies of the sandbox, one for each worker past the first, as New-PSMutationWorkerSandbox
        # makes them. Empty runs every test file here, one after another.
        [AllowEmptyCollection()] [string[]]$WorkerRoot = @(),
        # Instrument for coverage. OFF by default, because the green gate is what every run needs
        # and the covered lines are what only some do -- see Test-PSMutationCoverageNeeded. A
        # baseline without it returns an empty CoveredLines, which is the true answer: nothing was
        # measured. It must not then be handed to a filter, and one decision drives both.
        [switch]$Coverage
    )
    $paths = [string[]]@(Get-PSMutationBaselineTestFile -Path $TestPath)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($WorkerRoot.Count -gt 0) {
        $runs = Invoke-PSMutationParallelBaseline -TestPath $paths -MutateFiles $MutateFiles `
            -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot -Coverage:$Coverage
    }
    else {
        $runs = @(foreach ($path in $paths) {
                Invoke-PSMutationBaselineFile -TestPath $path -MutateFiles $MutateFiles -SandboxRoot $SandboxRoot -Coverage:$Coverage
            })
    }
    return Join-PSMutationBaselineRun -Run $runs -WallSeconds $sw.Elapsed.TotalSeconds -Processes ($WorkerRoot.Count + 1)
}

function Get-PSMutationBaselineTestFile {
    # The test files the baseline runs, each once, in the config's order: a folder gives the files
    # Pester would find in it, and a file named twice, or also found in a folder, counts once. A
    # folder without a test file is left out, as Pester does when there are others to run. With
    # nothing to run at all, the paths are kept as they are, so that Pester says what is wrong.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path)
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $files = @(foreach ($p in $Path) {
            foreach ($f in Get-PSMutationFolderTestFile -Path $p) { if ($seen.Add([System.IO.Path]::GetFullPath($f))) { $f } }
        })
    if ($files.Count -eq 0) { return $Path }
    return $files
}

function Get-PSMutationFolderTestFile {
    # The test files of one folder, or the path itself when it is not a folder. A folder that holds a
    # HIDDEN test file stays whole: Pester runs such a file as part of its folder, and refuses to open
    # it by its own path.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $Path }
    $found = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -Filter '*.Tests.ps1')
    foreach ($f in $found) { if ($f.Attributes.HasFlag([System.IO.FileAttributes]::Hidden)) { return $Path } }
    foreach ($f in $found) { $f.FullName }
}

function Invoke-PSMutationBaselineFile {
    <#
    .SYNOPSIS
        One Pester run of one test file, for the baseline: its result, the lines it covered by full
        path, its failures with their reasons, and how long it took.
    .DESCRIPTION
        Plain data, because a worker process sends it back over a pipe, where Pester's own result
        object does not arrive whole. The same function runs here for a serial baseline and in a
        worker process for a parallel one, so both read a run the same way.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$TestPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [switch]$Coverage
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $cfg = New-PSMutationBaselineConfiguration -TestPath $TestPath -MutateFiles $MutateFiles `
        -SandboxRoot $SandboxRoot -Coverage:$Coverage
    # In a runspace of its own, never in this one (#322): called from here, the suite ran inside
    # this module's stack and saw its scope and its variables, which the consumer's CI never shows
    # it. In a worker process too, where the stack holds this function and its parameters.
    $result = Invoke-PSMutationIsolatedPester -Configuration $cfg
    # Reached through Get-PSMutationCoveredLine, which reads the MISSED commands as well as the
    # executed ones: a line is covered by the innermost command spanning it, and only the two lists
    # together say which command that is and whether it ran. With the tracer off both are null,
    # and the answer is an empty map.
    $covered = Get-PSMutationCoveredLine -Executed $result.CodeCoverage.CommandsExecuted -Missed $result.CodeCoverage.CommandsMissed
    # A foreach STATEMENT, because Failed is null on a green run and a pipeline over it would run
    # once with $null and report a phantom failure.
    $failed = @(foreach ($t in $result.Failed) {
            [pscustomobject]@{ Name = [string]$t.ExpandedPath; Why = (Get-PSMutationFailedTestReason -Test $t) }
        })
    return [pscustomobject]@{ Result = [string]$result.Result; Covered = $covered; Failed = $failed; Seconds = $sw.Elapsed.TotalSeconds }
}

function Join-PSMutationBaselineRun {
    <#
    .SYNOPSIS
        The baseline that a set of runs of single test files makes together. Pure.
    .DESCRIPTION
        A line is covered when any run covered it, and the suite is green when every run is. The
        failures keep the order of the runs, which is the order of the test files.

        DurationSeconds is what the report gives and the run's deadline starts from, and it is the
        TIME OF THE TEST FILES: the larger of the wall clock and the sum of the runs. One after
        another, that is the wall clock. Side by side, the wall clock is shorter, and WallSeconds
        carries it: the per-mutant timeout is sized on that.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Run,
        [Parameter(Mandatory)] [double]$WallSeconds,
        # How many processes ran the test files: 1 for this one, or the worker processes.
        [Parameter(Mandatory)] [int]$Processes
    )
    $passed = $true
    $seconds = 0.0
    $covered = @{}
    # The reason each failure gave, decided ONCE. The names the guard prints and the count it reads
    # to decide whether to add a hint are two views of this list; computed apart they could disagree
    # about what "no reason" means, and the hint would fire beside a name that carried one.
    $failures = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $Run) {
        if ($r.Result -ne 'Passed') { $passed = $false }
        $seconds += $r.Seconds
        # A set for every file, also for one a worker sent back: what arrives from another process
        # is a list, and the candidate filter asks the set whether it contains a line.
        foreach ($f in $r.Covered.Keys) {
            if (-not $covered.ContainsKey($f)) { $covered[$f] = [System.Collections.Generic.HashSet[int]]::new() }
            $covered[$f].UnionWith([int[]]@($r.Covered[$f]))
        }
        foreach ($t in $r.Failed) { $failures.Add($t) }
    }
    return @{
        Passed          = $passed
        # Read by the guard only when EVERY failure is unexplained: then the names alone point at
        # nothing, and the reader needs to know where else to look.
        Unexplained     = @($failures | Where-Object { -not $_.Why }).Count
        DurationSeconds = [math]::Max($WallSeconds, $seconds)
        WallSeconds     = $WallSeconds
        Processes       = $Processes
        # Read by the guard: with more than one, a red baseline can come from a file that needs another.
        TestFiles       = $Run.Count
        CoveredLines    = $covered
        # Carried so the guard can NAME what broke, and say why. A red baseline is reported by
        # a gate that runs -Quiet, where the whole run prints one line -- so "not green", or
        # even a bare test name, sends the reader to reproduce a failure that by definition is
        # not happening on the machine they are standing on.
        #
        # NO dangling separator when there is nothing to say: "Some.Test -- ." reads as a reason
        # that was lost rather than one that never existed. What counts as a reason is decided in
        # Get-PSMutationFailedTestReason.
        FailedTest      = @(foreach ($f in $failures) { $f.Why ? "$($f.Name) -- $($f.Why)" : $f.Name })
    }
}

function Get-PSMutationBaselineText {
    # The line that says the baseline is green, how long it took and the per-mutant timeout. A
    # parallel baseline also says how many test files ran at a time and how long they took
    # together. The timeout is sized on the wall clock, not on that sum. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Baseline, [Parameter(Mandatory)] [int]$TimeoutSeconds)
    # The invariant culture: these are figures for a log, and a log read on another machine should
    # not change its decimal mark.
    $culture = [cultureinfo]::InvariantCulture
    if ($Baseline.Processes -gt 1) {
        return [string]::Format($culture, '  Baseline green in {0:N1}s, {1} test files at a time ({2:N1}s of test time; per-mutant timeout {3}s)',
            $Baseline.WallSeconds, $Baseline.Processes, $Baseline.DurationSeconds, $TimeoutSeconds)
    }
    return [string]::Format($culture, '  Baseline green in {0:N1}s (per-mutant timeout {1}s)', $Baseline.DurationSeconds, $TimeoutSeconds)
}

# The files a worker process loads to run one test file of the baseline: the run itself, and the
# Pester it runs under. The worker has Pester and nothing of this module.
$script:PSMutationBaselineSource = @(
    (Join-Path $PSScriptRoot 'PSMutation.Runner.ps1')
    (Join-Path $PSScriptRoot 'PSMutation.Pester.ps1')
)

function Invoke-PSMutationParallelBaseline {
    <#
    .SYNOPSIS
        Run each test file once, side by side in worker processes, one at a time in each, and
        return the runs in the order of the test files.
    .DESCRIPTION
        PROCESSES, not runspaces of this one. The cache of compiled scripts is the process's, so in
        one process the runs side by side would fill it as fast as the serial runs do, and a run
        compiled after a clear would lose its breakpoints again. Each worker process has a cache of
        its own, filled by its own test files only. Runspaces in one process also stop scaling: they
        share one GC heap.

        Worker 0 runs over the primary sandbox; every other worker over its own copy. No more
        workers start than there are test files.

        Every worker this started is ended before it returns or throws: one still running a test
        file is stopped at once, and an idle one is closed. The baseline's processes are not handed
        to the mutants: a mutant starts in a process that no baseline run has been in.
    .OUTPUTS
        [object[]] one run of Invoke-PSMutationBaselineFile for each test file, in their order.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$TestPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string[]]$WorkerRoot,
        [switch]$Coverage
    )
    $roots = [string[]]@(@($SandboxRoot) + @($WorkerRoot) | Select-Object -First $TestPath.Count)
    # Mutable, and a pscustomobject so the fields are named at every use: dispatch and the sweep
    # each move them, and PowerShell would give each function its own copy of a local.
    $schedule = [pscustomobject]@{
        TestPath = $TestPath; MutateFiles = $MutateFiles; SandboxRoot = $SandboxRoot; Roots = $roots; Coverage = [bool]$Coverage
        InFlight = [object[]]::new($roots.Count); Runs = [object[]]::new($TestPath.Count); Next = 0; Received = 0
    }
    try {
        while ($schedule.Received -lt $TestPath.Count) {
            Start-PSMutationBaselineDispatch -Schedule $schedule
            Wait-PSMutationBaselineJob -Schedule $schedule
            Complete-PSMutationBaselineSweep -Schedule $schedule
        }
    }
    finally {
        # Stopped, not closed, while a test file still runs: closing would wait for it.
        for ($w = 0; $w -lt $roots.Count; $w++) {
            if ($null -ne $schedule.InFlight[$w]) { Stop-PSMutationWarmRunspace -WorkerId $w }
            else { Close-PSMutationWarmRunspace -WorkerId $w }
        }
    }
    return , $schedule.Runs
}

function Start-PSMutationBaselineDispatch {
    # Give the next test files to the idle workers, the lowest-numbered first, until every worker
    # is busy or every test file has started.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts unmutated test runs in worker processes this module owns; nothing is written.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    while ($Schedule.Next -lt $Schedule.TestPath.Count) {
        $w = Get-PSMutationFreeWorker -InFlight $Schedule.InFlight
        if ($w -lt 0) { return }
        $Schedule.InFlight[$w] = Start-PSMutationBaselineJob -WorkerId $w -WorkerRoot $Schedule.Roots[$w] `
            -SandboxRoot $Schedule.SandboxRoot -TestPath $Schedule.TestPath[$Schedule.Next] `
            -MutateFiles $Schedule.MutateFiles -Index $Schedule.Next -Coverage:$Schedule.Coverage
        $Schedule.Next++
    }
}

function Wait-PSMutationBaselineJob {
    # Block until a test file in flight finishes, for a second at most: a worker process that ends
    # completes no handle, so the sweep must look again. Something is always in flight here: a test
    # file not yet received is either running or waiting for a worker, and dispatch leaves no
    # worker idle while one waits.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    $handles = [System.Threading.WaitHandle[]]@(foreach ($job in $Schedule.InFlight) { if ($null -ne $job) { $job.Async.AsyncWaitHandle } })
    [void][System.Threading.WaitHandle]::WaitAny($handles, [timespan]::FromSeconds(1))
}

function Complete-PSMutationBaselineSweep {
    # Read every run that finished, and every run whose worker process ended under it.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    # Over the jobs, snapshotted, rather than over the slots: the sweep empties the slots it reads.
    foreach ($job in @($Schedule.InFlight | Where-Object { $null -ne $_ })) {
        # A worker PROCESS stopped at a breakpoint waits for its client, where a runspace in this
        # process runs on.
        Resume-PSMutationWorkerBreakpoint -WorkerId $job.WorkerId
        $done = $job.Async.IsCompleted
        if (-not $done -and -not (Test-PSMutationWorkerExited -WorkerId $job.WorkerId)) { continue }
        # Idle BEFORE the run is read. A run that throws then leaves its worker to be closed, where
        # a busy one is stopped.
        $Schedule.InFlight[$job.WorkerId] = $null
        $Schedule.Runs[$job.Index] = Receive-PSMutationBaselineJob -Job $job -SandboxRoot $Schedule.SandboxRoot `
            -State ($done ? 'Complete' : 'Crashed')
        $Schedule.Received++
    }
}

function Start-PSMutationBaselineJob {
    <#
    .SYNOPSIS
        Start one test file of the baseline in one worker process, over that worker's sandbox, and
        do not wait for it.
    .DESCRIPTION
        The test file and the mutate files are named in the PRIMARY sandbox and re-rooted into the
        worker's own: the primary's files would run the primary copy, and two workers would share
        it. The coverage XML goes in the worker's sandbox, for the same reason.

        What the worker runs is the TEXT of Invoke-PSMutationBaselineWorker, which loads the files
        of this module that the run needs and runs Invoke-PSMutationBaselineFile.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an unmutated test run in a worker process this module owns; nothing is written.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [string]$WorkerRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string]$TestPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        # The test file's place in the baseline's list, where its run is put back.
        [Parameter(Mandatory)] [int]$Index,
        [switch]$Coverage
    )
    $ps = Get-PSMutationWarmShell -WorkerId $WorkerId -Process
    $ps.Commands.Clear()
    $arguments = @{
        TestPath    = Get-PSMutationWorkerPath -Path $TestPath -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot
        MutateFiles = [string[]]@(foreach ($m in $MutateFiles) { Get-PSMutationWorkerPath -Path $m -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot })
        SandboxRoot = $WorkerRoot
        Coverage    = [bool]$Coverage
    }
    # At this process's location, as a serial baseline runs: a worker process starts in the user's
    # home, and a suite reading a relative path would read it from there.
    [void]$ps.AddScript(${function:Invoke-PSMutationBaselineWorker}.ToString()).AddParameter('Source', $script:PSMutationBaselineSource).
        AddParameter('Location', (Get-Location -PSProvider FileSystem).ProviderPath).AddParameter('Arguments', $arguments)
    return [pscustomobject]@{
        WorkerId = $WorkerId; Index = $Index; Root = $WorkerRoot; TestPath = $TestPath; Shell = $ps; Async = $ps.BeginInvoke()
    }
}

function Invoke-PSMutationBaselineWorker {
    # The body a worker process runs for one test file of the baseline. Its TEXT is what runs there,
    # where this module is not loaded: so it loads the files the run needs, goes to the location the
    # run starts in, and runs Invoke-PSMutationBaselineFile with the arguments.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Source,
        [Parameter(Mandatory)] [string]$Location,
        [Parameter(Mandatory)] [hashtable]$Arguments
    )
    Set-Location -LiteralPath $Location
    foreach ($s in $Source) { . $s }
    Invoke-PSMutationBaselineFile @Arguments
}

function Receive-PSMutationBaselineJob {
    <#
    .SYNOPSIS
        The run of one test file that a worker finished, with its covered files named as the
        primary sandbox names them.
    .DESCRIPTION
        The worker ran the copy of the source in its own sandbox. The candidates are files of the
        primary sandbox, and a covered line keyed by the copy would leave every one uncovered.

        A worker process that ended under its test file, and a worker that gave no result, are
        thrown rather than read as a red run: either would send the reader to tests that did not
        fail.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Job,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # Complete, or Crashed when the worker's process ended before the run finished.
        [Parameter(Mandatory)] [ValidateSet('Complete', 'Crashed')] [string]$State
    )
    $shown = ConvertFrom-PSMutationSandboxPath -Path $Job.TestPath -SandboxRoot $SandboxRoot
    # Over a named pipe, a process that ends fails the invocation with a transport error, and its
    # handle completes: that is the crash the exited check would report a moment later.
    if ($State -eq 'Crashed' -or $Job.Shell.InvocationStateInfo.Reason -is [System.Management.Automation.Remoting.PSRemotingTransportException]) {
        # Ended at once, without waiting on its runspace: a runspace whose process is gone can wait
        # for it forever.
        Stop-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        throw "The baseline run of $shown ended the worker process running it. Something in it calls [Environment]::Exit or overflows the stack, so no mutant it covers could be judged."
    }
    # A run that threw in the worker -- Pester gave no result, say -- names its test file here: the
    # worker's own message does not.
    try { $run = $Job.Shell.EndInvoke($Job.Async) | Select-Object -Last 1 }
    catch { throw "The baseline run of $shown failed in its worker: $($_.Exception.GetBaseException().Message)" }
    if ($null -eq $run) { throw "The baseline run of $shown gave no result: $(Get-PSMutationRunspaceError -Runspace $Job.Shell)" }
    $covered = @{}
    foreach ($f in $run.Covered.Keys) {
        $covered[(Get-PSMutationWorkerPath -Path $f -SandboxRoot $Job.Root -WorkerRoot $SandboxRoot)] = $run.Covered[$f]
    }
    return [pscustomobject]@{ Result = [string]$run.Result; Seconds = [double]$run.Seconds; Covered = $covered; Failed = @($run.Failed) }
}

function Get-PSMutationFailedTestReason {
    <#
    .SYNOPSIS
        The one line a failed Pester test gives as its reason, or '' when it gives none.
    .DESCRIPTION
        ErrorRecord is a COLLECTION, not one record -- a test can fail for more than one reason, and
        Pester hands back a List. Reading `.Exception.Message` off the list itself works only by
        member enumeration, which yields the inner value for a ONE-element list and NOTHING for a
        longer one, so the reason came back '' exactly when a test had several errors. The FIRST
        record is the reason: later ones are usually cascade from it.

        Of that record, the first NON-EMPTY line. A Pester message is an expectation, then the
        actual, then a stack; the second line would report "at <ScriptBlock>", which is a fact
        about nothing, and a leading blank line would report ''. Split on \r?\n rather than on a bare
        newline: a CRLF message otherwise keeps a trailing carriage return, which prints as a stray
        line break in the middle of the gate's one line of output.

        A test can carry no record at all: when a BeforeAll dies under ErrorActionPreference = Stop,
        Pester marks every test in the block Failed and attaches the error to the CONTAINER. The
        container's record is deliberately NOT reached for -- it holds Pester's own break/continue
        guard text, which says nothing about the consumer's failure. '' is the honest answer.

        Walked with foreach rather than indexed: the empty case is precisely the one this has to
        answer, and indexing an empty collection is an error wherever StrictMode is on.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Test)
    foreach ($record in @($Test.ErrorRecord)) { return Get-PSMutationFirstLine -Message $record.Exception.Message }
    return ''
}

function Get-PSMutationFirstLine {
    # The first line of a message that is not blank, trimmed, or '' when it has none. Pure. Why the
    # first such line is the reason, and why on \r?\n, is in Get-PSMutationFailedTestReason.
    [OutputType([string])]
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyString()] [string]$Message)
    foreach ($line in ($Message -split "\r?\n")) {
        if (-not [string]::IsNullOrWhiteSpace($line)) { return $line.Trim() }
    }
    return ''
}

function Assert-PSMutationBaselineGreen {
    # Refuse to mutate against a failing suite. Every mutant would "die" for the
    # reason the suite was already red, producing a perfect score that means nothing
    # -- the single most misleading result this tool could hand back.
    #
    # Lives beside Invoke-PSMutationBaseline, whose output it is the only reader of.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Baseline)
    if ($Baseline.Passed) { return }
    # Named, and capped at ten. A wholly broken suite would otherwise paste hundreds of names
    # into one exception and bury the first, which is the one most likely to explain the rest.
    $named = @($Baseline.FailedTest)
    $detail = ''
    if ($named.Count -gt 0) {
        $shown = @($named | Select-Object -First 10)
        $more = ''
        if ($named.Count -gt $shown.Count) { $more = " (and $($named.Count - $shown.Count) more)" }
        $detail = " Failed: $($shown -join '; ')$more."
    }
    # Every failure without a reason is a different situation from a failing assertion, and the
    # names alone send the reader to the tests. Two causes produce it, and neither is in the tests'
    # own lines: a BeforeAll that died, whose error Pester attaches to the FILE, and a damaged
    # Pester install, which fails even a test with no assertion in it. Both have been seen.
    if ($named.Count -gt 0 -and $Baseline.Unexplained -eq $named.Count) {
        $detail += ' None of them carried an error. A BeforeAll that failed attaches its error to the test file rather than to the tests, so run that file alone to see it. If even a test with no assertions fails this way, the Pester installation itself may be damaged: reinstall it with Install-Module Pester -RequiredVersion <the version in use> -Force.'
    }
    # Green in the consumer's own CI and red here is what a file that needs another one looks like,
    # and neither the names nor the reasons say so.
    if ($Baseline.TestFiles -gt 1) {
        $detail += ' Each test file runs on its own here, so one that passes only after another file has run fails. Run the file alone to check.'
    }
    throw "Baseline suite is not green - fix the tests before mutating.$detail"
}

function Get-PSMutationCoveredLine {
    <#
    .SYNOPSIS
        Per-file covered line numbers, from the commands Pester saw run and the ones it saw not run. Pure.
    .DESCRIPTION
        A command is attributed to the line it STARTS on. Taken alone that leaves every later line
        of a statement written over several lines uncovered although the statement ran -- the
        continuation of a long condition, an argument list, a message built from several strings --
        so `coveredLinesOnly` dropped every mutant on those lines from the score in silence, while
        the coverage gate, which counts commands, reported 100% over the same code.

        So a line no command starts on is covered when the INNERMOST command spanning it ran. Not
        "any command spanning it": a pipeline whose script block never executed still spans that
        block's lines, and reading those as covered would hand mutants nothing ran to the loop,
        to come back as survivors no test could have killed. The innermost spanning command is the
        one whose verdict belongs to the line, which is why the MISSED commands are read too: they
        are what stops a hit outer command speaking for an inner one that did not run.

        A line a command starts on keeps its old answer -- covered when any command starting there
        ran. A line no command spans at all, such as a `param()` default, stays uncovered: nothing
        Pester instruments can say whether it executed.
    .PARAMETER Executed
        Pester's CommandsExecuted. Null when the tracer was off, and then nothing is covered.
    .PARAMETER Missed
        Pester's CommandsMissed.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [AllowNull()] [AllowEmptyCollection()] [object[]]$Executed,
        [AllowNull()] [AllowEmptyCollection()] [object[]]$Missed
    )
    # foreach STATEMENTS throughout: a null list iterates zero times, where a pipeline would run
    # once with $null and hand GetFullPath an empty string.
    $byFile = @{}
    foreach ($pass in @(@{ Hit = $true; Commands = $Executed }, @{ Hit = $false; Commands = $Missed })) {
        foreach ($c in $pass.Commands) {
            $f = [System.IO.Path]::GetFullPath($c.File)
            if (-not $byFile.ContainsKey($f)) { $byFile[$f] = [System.Collections.Generic.List[object]]::new() }
            $byFile[$f].Add([pscustomobject]@{
                    StartLine = [int]$c.StartLine; StartColumn = [int]$c.StartColumn
                    EndLine = [int]$c.EndLine; Hit = $pass.Hit
                })
        }
    }
    $covered = @{}
    foreach ($f in $byFile.Keys) { $covered[$f] = Get-PSMutationFileCoveredLine -Command $byFile[$f].ToArray() }
    return $covered
}

function Get-PSMutationFileCoveredLine {
    <#
    .SYNOPSIS
        The covered lines of ONE file, from its commands. Pure.
    .DESCRIPTION
        One pass over the lines with a stack of the commands still open. Extents from one parse
        are nested or disjoint, so after the commands that ended above a line are popped, the top
        of the stack is the innermost command spanning it -- no per-line search over every
        command, which on a large file is the difference between linear and quadratic.

        A command that ended earlier on the same line as a later sibling can sit beneath it on the
        stack. It never decides a line: it ended on the line it was pushed on, so it is popped
        before any later line is judged.
    #>
    # Both types, as for every comma-wrapped return here: `, $set` is statically an Object[]
    # wrapper that PowerShell unrolls on the way out, and the caller receives the set.
    [OutputType([System.Collections.Generic.HashSet[int]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]]$Command)
    $covered = [System.Collections.Generic.HashSet[int]]::new()
    # Sorted, because Pester hands executed and missed back as two lists and neither order is a
    # promise. The stack only works over commands in document order.
    $sorted = @($Command | Sort-Object StartLine, StartColumn)
    $last = ($sorted | Measure-Object -Property EndLine -Maximum).Maximum
    $open = [System.Collections.Generic.Stack[object]]::new()
    $next = 0
    for ($line = $sorted[0].StartLine; $line -le $last; $line++) {
        while ($open.Count -gt 0 -and $open.Peek().EndLine -lt $line) { [void]$open.Pop() }
        # Every command starting here: a start line is covered when ANY of them ran, which is the
        # rule this function inherits unchanged.
        while ($next -lt $sorted.Count -and $sorted[$next].StartLine -eq $line) {
            if ($sorted[$next].Hit) { [void]$covered.Add($line) }
            $open.Push($sorted[$next])
            $next++
        }
        # Every other line: the innermost command spanning it decides. On a start line this is
        # the command just pushed, which the loop above has already answered for.
        if ($open.Count -gt 0 -and $open.Peek().Hit) { [void]$covered.Add($line) }
    }
    return , $covered
}

function Test-PSMutantCovered {
    # True if a candidate's line was executed by the baseline run, or, for a candidate inside the
    # argument of a [Parameter()] or [CmdletBinding()] attribute, if a line of that function's body
    # was. Pure.
    #
    # The second half exists because no command spans an attribute argument, so on its own line
    # it reads as unreached on every run: `Mandatory = $true` was an uncovered mutant no test
    # could ever close. A body line that ran means a call got through parameter binding, which is
    # where the attribute took effect. See Get-PSMutationParamAttributeRange.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Candidate,
        [Parameter(Mandatory)] [hashtable]$CoveredLines,
        # From Get-PSMutationParamAttributeRange for the candidate's file; empty reads lines only.
        [AllowEmptyCollection()] [object[]]$AttributeRanges = @()
    )
    $f = [System.IO.Path]::GetFullPath($Candidate.File)
    if (-not $CoveredLines.ContainsKey($f)) { return $false }
    $lines = $CoveredLines[$f]
    if ($lines.Contains([int]$Candidate.Line)) { return $true }
    foreach ($r in $AttributeRanges) {
        # Contained, start AND end, like a loop-condition zone: the candidate is the argument or
        # lies inside it.
        if ($Candidate.StartOffset -ge $r.Start -and $Candidate.EndOffset -le $r.End) {
            return Test-PSMutationAnyLineCovered -Covered $lines -Line $r.BodyLine
        }
    }
    return $false
}

function Test-PSMutationAnyLineCovered {
    # True if any of the lines is in the covered set. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        # Empty for a file the tests loaded and ran nothing of.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[int]]$Covered,
        [AllowNull()] [AllowEmptyCollection()] [int[]]$Line
    )
    foreach ($l in $Line) { if ($Covered.Contains($l)) { return $true } }
    return $false
}

function Test-PSMutationOnChangedLine {
    # True if a -ChangedLine run keeps a candidate: its file has no entry, or a changed line lies
    # between its first and its last line. Pure.
    #
    # The RANGE, not the first line. A condition that spans three lines and was changed on the
    # third is changed code, and a test of only its first line would drop the mutant that
    # checks it.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Candidate, [hashtable]$ChangedLines)
    if ($null -eq $ChangedLines -or -not $ChangedLines.ContainsKey($Candidate.File)) { return $true }
    foreach ($line in $ChangedLines[$Candidate.File]) {
        if ($line -ge $Candidate.Line -and $line -le $Candidate.EndLine) { return $true }
    }
    return $false
}

function Get-PSMutationRunBaseline {
    <#
    .SYNOPSIS
        The baseline this run will size its budget from -- measured, or the stand-in a preview uses.
    .DESCRIPTION
        A run must measure: it needs a green suite to mutate against and a duration to derive the
        per-mutant timeout from. A preview with no coverage filter to satisfy needs neither, and a
        suite run would buy it nothing.

        The stand-in is a FUNCTION rather than two lines inside an else, because its zeros are
        otherwise unobservable: nothing in a preview reads a duration, so every mutant of them
        survives a test that can only assert the preview did not throw. Returned from a named
        function, the contract -- no time taken, no coverage measured -- is something a test can
        state.

        It carries no Passed flag. A green verdict is the one thing this did not establish, and
        fabricating one here is exactly the "a number nobody measured, reported as one" failure
        the module exists to catch.

        The worker copies a measured baseline runs in are its own, made here and removed here, also
        when the baseline is red or throws. The mutants get copies of their own, made after it.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # How many copies of the sandbox the test files run in beside the primary one, from
        # Get-PSMutationWorkerSandboxCount. 0 runs them here, one after another.
        [Parameter(Mandatory)] [int]$Copies,
        # What a copy holds: the subtrees the primary sandbox was made of.
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [switch]$Measure,
        [switch]$Coverage,
        [switch]$Quiet
    )
    if (-not $Measure) { return [pscustomobject]@{ DurationSeconds = 0.0; WallSeconds = 0.0; CoveredLines = @{} } }
    Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Banner' `
            -Text "`nPSMutant - PowerShell mutation testing (sandboxed)`n  Running baseline suite...")
    $copyRoots = @()
    try {
        $copyRoots = New-PSMutationWorkerSandbox -SandboxRoot $SandboxRoot -Subtrees $Subtrees -Count $Copies
        $baseline = Invoke-PSMutationBaseline -TestPath $Plan.AllTests -MutateFiles $Plan.Mutate `
            -SandboxRoot $SandboxRoot -WorkerRoot $copyRoots -Coverage:$Coverage
    }
    finally {
        foreach ($c in $copyRoots) { Remove-PSMutationSandbox -SandboxRoot $c }
    }
    Assert-PSMutationBaselineGreen -Baseline $baseline
    return $baseline
}

function ConvertTo-PSMutationDisplayPerFile {
    <#
    .SYNOPSIS
        The per-file tally with its paths made repo-relative, for anything a human reads.
    .DESCRIPTION
        Select-PSMutationCandidate works in the SANDBOX, so every File it reports is an absolute
        path under a temp directory whose name changes on every run. That is the right value to
        mutate and the wrong one to print or to persist: it cannot be matched against a checkout,
        it differs between two runs of the same commit, and it names a directory that is deleted
        before the reader sees it. It reached the report's `filesWithNoMutants` and the summary's
        uncovered caveat that way.

        Converted ONCE, here, rather than at each of the places that display it -- the candidates
        themselves keep their sandbox paths, because that is where the loop reads them from.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    return , @($PerFile | ForEach-Object {
            [pscustomobject]@{
                File       = (ConvertFrom-PSMutationSandboxPath -Path $_.File -SandboxRoot $SandboxRoot)
                Produced   = $_.Produced
                Kept       = $_.Kept
                Ignored    = $_.Ignored
                Unchanged  = $_.Unchanged
                ByOperator = $_.ByOperator
            }
        })
}

function Get-PSMutationCandidateByOperator {
    # One file's candidate counts, split by the operator that produced them.
    #
    # BOTH numbers per operator, because they answer different questions and only the pair
    # locates the fault. `Produced` says which operators matched the file at all -- zero across
    # the board means the file has nothing this module knows how to mutate, and no amount of
    # test-writing changes that. `Kept` says how many survived the coverage filter -- produced
    # but not kept means the mapped suite does not reach those lines, which IS a test problem.
    # Reported as one number, a file scoring a vacuous 100% looks the same either way.
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Produced,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Kept
    )
    $byOp = [ordered]@{}
    foreach ($c in $Produced) {
        if (-not $byOp.Contains($c.Operator)) { $byOp[$c.Operator] = @{ Produced = 0; Kept = 0 } }
        $byOp[$c.Operator].Produced++
    }
    # No guard on the key: Kept is a subset of Produced by construction, so a missing key here
    # would mean the caller passed two unrelated sets, which is a fault to surface rather than
    # to absorb into a zero.
    foreach ($c in $Kept) { $byOp[$c.Operator].Kept++ }
    return $byOp
}

function Select-PSMutationCandidate {
    # Enumerate candidates across the mutate files, keeping only covered ones (opt), and
    # report what that removed.
    #
    # Returns BOTH, rather than only the survivors, because the coverage filter can empty a
    # whole mutate file and the score then answers for a smaller set than the config asked
    # for -- upward, and silently. It fires the moment a file joins `mutate` before its tests
    # exist, or a refactor stops a suite exercising a module. The per-file tally is the only
    # place the pre-filter count still exists; recomputing it later would mean parsing every
    # file a second time.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # AllowEmptyCollection, like the baseline's: a -ChangedFile run over a docs-only pull
        # request has no file to enumerate, and that is an ordinary outcome rather than a
        # binding failure. It yields no candidates, which is the true answer.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string[]]$Operators,
        # Commands whose arguments are not mutated (#263); empty to mutate inside every call.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$IgnoreCall,
        [bool]$CoveredLinesOnly,
        $CoveredLines,
        # The changed lines of a -ChangedLine run: sandbox path -> set of line numbers. A file
        # with no entry, or a $null map, is mutated whole.
        [hashtable]$ChangedLines = $null
    )
    $out = [System.Collections.Generic.List[object]]::new()
    # The candidates the coverage filter took out, CARRIED rather than only counted: a count says
    # how much of the code no test runs, and only the rows say where it is.
    $uncovered = [System.Collections.Generic.List[object]]::new()
    $unchanged = [System.Collections.Generic.List[object]]::new()
    $perFile = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $MutateFiles) {
        # Ignored calls are taken out AFTER numbering, like the coverage filter and for the same
        # reason: an id must not move when the list changes. Produced counts what is left, so the
        # coverage arithmetic and both vacuous-100% checks read exactly as before; Ignored is the
        # number taken out, reported beside them.
        $all = @(Get-PSMutationCandidate -Path $file -Operators $Operators)
        $ignored = Get-PSMutationIgnoredCallRange -Path $file -Command $IgnoreCall
        $called = @($all | Where-Object { -not (Test-PSMutationInIgnoredCall -Candidate $_ -Ranges $ignored) })
        # The unchanged lines the same way, and counted beside Ignored as Unchanged.
        $produced = @($called | Where-Object { Test-PSMutationOnChangedLine -Candidate $_ -ChangedLines $ChangedLines })
        # Carried, not only counted: a declared equivalent among them was not examined, and the
        # stale check must not read it as a declaration that matches no mutant.
        foreach ($c in @($called | Where-Object { -not (Test-PSMutationOnChangedLine -Candidate $_ -ChangedLines $ChangedLines) })) { $unchanged.Add($c) }
        $split = Split-PSMutationCandidateByCoverage -Candidates $produced -CoveredLinesOnly $CoveredLinesOnly `
            -CoveredLines $CoveredLines -AttributeRanges (Get-PSMutationParamAttributeRange -Path $file)
        $kept = $split.Kept
        foreach ($c in $split.Uncovered) { $uncovered.Add($c) }
        foreach ($c in $kept) { $out.Add($c) }
        $perFile.Add([pscustomobject]@{ File = $file; Produced = $produced.Count; Kept = $kept.Count; Ignored = $all.Count - $called.Count
                Unchanged = $called.Count - $produced.Count
                ByOperator = (Get-PSMutationCandidateByOperator -Produced $produced -Kept $kept)
            })
    }
    return [pscustomobject]@{ Candidates = $out.ToArray(); PerFile = $perFile.ToArray(); Uncovered = $uncovered.ToArray(); Unchanged = $unchanged.ToArray() }
}

function Split-PSMutationCandidateByCoverage {
    <#
    .SYNOPSIS
        One file's candidates, sent to Kept or to Uncovered by the covered-lines filter. Pure.
    .DESCRIPTION
        ONE decision per candidate, sending it to one list or the other. Two passes over the
        predicate would be two answers, and a candidate both kept and listed as uncovered is a
        contradiction the report would publish. With the filter off, every candidate is kept.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [bool]$CoveredLinesOnly,
        $CoveredLines,
        # From Get-PSMutationParamAttributeRange for the file the candidates come from.
        [AllowEmptyCollection()] [object[]]$AttributeRanges = @()
    )
    $kept = [System.Collections.Generic.List[object]]::new()
    $uncovered = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Candidates) {
        if (-not $CoveredLinesOnly -or (Test-PSMutantCovered -Candidate $c -CoveredLines $CoveredLines -AttributeRanges $AttributeRanges)) { $kept.Add($c) }
        else { $uncovered.Add($c) }
    }
    return [pscustomobject]@{ Kept = $kept.ToArray(); Uncovered = $uncovered.ToArray() }
}

function ConvertTo-PSMutationUncoveredRow {
    <#
    .SYNOPSIS
        The candidates the coverage filter removed, in the shape of a report row without a verdict. Pure.
    .DESCRIPTION
        The fields of a mutant row up to its Status, and spelled the same, so a consumer that reads
        `mutants` reads these with the same code. No Status and no KilledBy: nothing ran, so there
        is nothing to report about either.

        The file is converted to the path the report names, for the reason
        ConvertTo-PSMutationDisplayPerFile gives: the sandbox path is deleted before anyone reads it.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    return , @(foreach ($c in $Candidates) {
            [pscustomobject]@{
                Id = $c.Id; Function = $c.Function; File = (ConvertFrom-PSMutationSandboxPath -Path $c.File -SandboxRoot $SandboxRoot)
                Line = $c.Line; Operator = $c.Operator; Description = $c.Description
            }
        })
}

function ConvertTo-PSMutationUnexaminedRow {
    # The candidates a run took out without evaluating them, in the shape of a result row that the
    # equivalence keys read: the file as the report names it, the function, the line and the
    # description. No Status, because nothing was observed. Pure.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    return , @($Candidates | ForEach-Object {
            [pscustomobject]@{
                File        = (ConvertFrom-PSMutationSandboxPath -Path $_.File -SandboxRoot $SandboxRoot)
                Function    = $_.Function
                Line        = $_.Line
                Description = $_.Description
            }
        })
}

# The outcomes this module understands from a covering-test run. Pester's run-level result
# supplies 'Passed' and 'Failed'; 'TimedOut' and 'Crashed' are minted here by Stop-PSMutationJob.
# Anything outside this set is refused rather than scored -- see Get-PSMutationVerdict.
$script:PSMutationKnownOutcomes = @('Passed', 'Failed', 'TimedOut', 'Crashed')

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
        # Run only the tests by these names (#254); empty runs the whole files.
        [AllowEmptyCollection()] [string[]]$Filter = @(),
        # In the worker's own process rather than this one (#256).
        [switch]$Process
    )
    $ps = Get-PSMutationWarmShell -WorkerId $WorkerId -Process:$Process
    $ps.Commands.Clear()
    [void]$ps.AddScript((Get-PSMutationWarmPesterScript).ToString()).AddParameter('tests', $Tests).
        AddParameter('recordAllKillers', [bool]$RecordAllKillers).AddParameter('sandboxRoot', $SandboxRoot).
        AddParameter('filter', $Filter)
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
        # Run only the tests by these names -- a mutant's first pass (#254). Empty runs them all.
        [AllowEmptyCollection()] [string[]]$Filter = @(),
        # In the worker's own process (#256).
        [switch]$Process
    )
    $ps = Get-PSMutationSuiteShell -WorkerId $WorkerId -Tests $CoveringTests -SandboxRoot $SandboxRoot -RecordAllKillers:$RecordAllKillers -Filter $Filter -Process:$Process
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
    return [pscustomobject]@{
        Result = $outcome; Ran = [int]$result.Ran; Killers = @($result.Killers)
        FailedPath = @($result.FailedPath); PassedPath = @($result.PassedPath)
        FailedFile = @($result.FailedFile)
        Errors = @(Get-PSMutationOutsideTestError -Errors $result.Errors)
        KillerReason = @(Get-PSMutationKillerReason -KillerError $result.KillerError)
        # How many failed tests gave no reason. All of them, when a BeforeAll failed.
        Unexplained = @(foreach ($k in $result.KillerError) { if (-not (Get-PSMutationFirstLine -Message $k.Message)) { $k } }).Count
    }
}

function Get-PSMutationKillerReason {
    <#
    .SYNOPSIS
        Each failed test of a run, with the first line of its error, as the baseline guard names them. Pure.
    .DESCRIPTION
        'Name -- reason', or the name alone when the error gives no line, so no reason reads as one
        that was lost. The child hands back the whole message of the first error of each failed test.

        Walked with a foreach statement, which iterates zero times over $null: a stub returns no
        KillerError at all.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param($KillerError)
    foreach ($k in $KillerError) {
        $why = Get-PSMutationFirstLine -Message $k.Message
        $why ? "$($k.Name) -- $why" : [string]$k.Name
    }
}

function Get-PSMutationOutsideTestError {
    <#
    .SYNOPSIS
        One line for each error that Pester reported outside the tests of a run (#329). Pure.
    .DESCRIPTION
        The child hands back the whole message of each error of a failed block or test file, with the
        path of the block or the name of the file. The line shown is the first that is neither blank nor
        Pester's header 'Framework failed:'. Pester puts a failure of its own teardown, such as a
        TestDrive it could not remove, under that header and the error on the next line; the stack
        follows, and says nothing about the cause. An error with no such line is left out.

        Walked with foreach statements, which iterate zero times over $null: a child of an older
        PSMutant, or a stub, returns no Errors at all.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param($Errors)
    foreach ($e in $Errors) {
        foreach ($line in ([string]$e.Message -split "\r?\n")) {
            $text = $line.Trim()
            if (-not $text -or $text -eq 'Framework failed:') { continue }
            if ($e.Where) { "$($e.Where): $text" } else { $text }
            break
        }
    }
}

function Get-PSMutationVerdict {
    <#
    .SYNOPSIS
        What one covering-test outcome says about the mutant. Pure.
    .OUTPUTS
        'Killed' | 'Survived' | 'TimedOut' -- Survived only if the suite still fully
        passes. A timeout scores WITH the kills, because a mutant that hangs the suite is a
        fault, but it is reported apart from them: "the suite proved this fault is caught"
        and "the suite hung and we assumed so" are different claims and only the first is
        evidence. Folded together, a suite that is merely too slow inflates the score.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    $outcome = $Run.Result
    # The verdict and the killers travel together from here, so a caller cannot record one
    # without the other. Survived and TimedOut carry an empty list rather than none, because
    # "nothing killed it" and "we did not look" must not be the same value.
    # A pass over NO test is not a pass (#251): the mutant ended the tests' discovery -- an `exit`
    # reached while a test file loads -- and nothing was asked about it. Survived would claim the
    # tests looked and missed it; RuntimeError says the run ended without a verdict, and leaves it
    # out of the score. The unmutated suite ran tests in this same shell, or the run was refused.
    if ($outcome -eq 'Passed' -and $Run.Ran -eq 0) { return [pscustomobject]@{ Status = 'RuntimeError'; Killers = @() } }
    if ($outcome -eq 'Passed') { return [pscustomobject]@{ Status = 'Survived'; Killers = @() } }
    if ($outcome -eq 'TimedOut') { return [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
    # 'Crashed' -- the mutant ended the worker PROCESS running its tests (#256): [Environment]::Exit,
    # or a recursion deep enough to overflow the stack -- falls through to Killed, with no killer
    # named. The tests did not pass, and the same mutant run in this process would have ended the
    # whole run, which is the louder form of the same failure.
    # A CLOSED vocabulary. Everything above is a value this module understands; anything
    # else is an outcome nobody modelled, and the fall-through below scores it Killed --
    # toward the flattering answer, silently, with no test failing.
    #
    # The collapse is correct for every shipping Pester, whose run-level result is
    # two-valued. The risk is a WIDENED vocabulary rather than a renamed one: a rename
    # fails loudly at the baseline, which compares against the literal 'Passed', but a
    # third state that coexists with it leaves the baseline green and scores every mutant
    # returning it as killed. That is a perfect score over tests that proved nothing --
    # the same shape as the Pester-collision bug, reached through a door its fix left open.
    if ($outcome -notin $script:PSMutationKnownOutcomes) {
        throw ("The covering tests returned an outcome this version of PSMutant does not " +
            "model: '$outcome'. Known outcomes are $($script:PSMutationKnownOutcomes -join ', '). " +
            "Scoring it would guess, and the guess flatters the score.")
    }
    # A kill that no test made (#329) carries what Pester reported outside the tests -- a failed
    # AfterAll, or a TestDrive it could not remove -- so the report can tell it from a kill by a
    # test, and a teardown that failed for a reason of its own from a mutant. Only then: Pester
    # 6.1.0 replaces the error of a failed BeforeAll, which fails its tests, with the text of its
    # own guard for break and continue.
    $killers = @($Run.Killers)
    $errors = @(if ($killers.Count -eq 0) { foreach ($e in $Run.Errors) { $e } })
    # And the killers by the name a filter matches, which the runner tries first on the mutants
    # after it (#254). Not published: the row carries Killers, KillerFile and Errors, not KillerPath.
    # KillerFile by a foreach, not @( ): a crashed worker's run has no FailedFile, and @($null) is one
    # empty name, which the report's schema refuses.
    return [pscustomobject]@{
        Status = 'Killed'; Killers = $killers; KillerPath = @($Run.FailedPath)
        KillerFile = @(foreach ($f in $Run.FailedFile) { $f }); Errors = $errors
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
        Invoke-PSMutationSandboxWrite -Path $Job.Candidate.File -Content $Job.OriginalContent
        # The covering tests too, when they were marked for this mutant (#270). A foreach STATEMENT,
        # so a job with none -- the ordinary case -- iterates zero times rather than once on $null.
        foreach ($o in $Job.TestOriginals) { Invoke-PSMutationSandboxWrite -Path $o.Path -Content $o.Bytes }
    }
}

# How many times a write of a sandbox file is tried while another process holds the file, and how
# long apart: thirty seconds in all. A worker that ends, a child process of its tests, or a virus
# scanner can hold a file of the sandbox for a moment after its mutant.
$script:PSMutationSandboxWriteAttempts = 300
$script:PSMutationSandboxWriteWaitMs = 100

function Write-PSMutationFile {
    # One write of a whole file: the bytes as they are, or the text as UTF-8 without a BOM.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] $Content)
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

function Get-PSMutationCoveringSuite {
    <#
    .SYNOPSIS
        The test files that cover one mutate file: its own mapping, or the whole suite.
    #>
    # BOTH types, and the second is the price of the comma-wrap: `, $x` is statically an
    # Object[] wrapper that PowerShell unrolls on return, so PSUseOutputTypeCorrectly
    # contradicts a bare [string[]]. Declaring only [object[]] would satisfy the analyzer
    # and stop documenting what a caller actually receives.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests
    )
    # ONE place, because the loop and the verbose trace both need the answer and a second copy of
    # a fallback is a second thing to get wrong -- the trace's copy survived its own mutant, since
    # nothing asserted what it printed.
    # Comma-wrapped for the reason the report's two sibling collectors are: an empty result
    # would unroll to $null, and this feeds a -TestPath that would then bind nothing.
    $suite = [string[]]@($TestsByFile.ContainsKey($File) ? $TestsByFile[$File] : $AllTests)
    return , $suite
}

function New-PSMutationResultRow {
    <#
    .SYNOPSIS
        One mutant's result as the report publishes it. Pure.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure projection: returns an object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Candidate,
        [Parameter(Mandatory)] $Verdict,
        [Parameter(Mandatory)] [string]$DisplayFile
    )
    $row = [pscustomobject]@{
        # Function is carried so an equivalence declaration can address this mutant by
        # the function it lives in rather than by a line number, which moves whenever
        # anything above the mutant is edited and takes the declaration stale with it.
        #
        # This row is the report's published shape. Adding a field widens what every
        # consumer may depend on, so a test asserts the exact list: widening should
        # cost a deliberate edit, not happen as a side effect of an internal rename.
        #
        # Which WORKER ran the mutant is deliberately absent. It is scheduling, it differs
        # between two runs that must be identical, and a field that changes with the machine
        # is one a consumer would eventually diff.
        Id = $Candidate.Id; Function = $Candidate.Function; File = $DisplayFile; Line = $Candidate.Line
        Operator = $Candidate.Operator; Description = $Candidate.Description; Status = $Verdict.Status
        # The tests that noticed. TRUNCATED under the default configuration and complete under
        # -RecordAllKillers, which is stated at run level rather than inferred from the length
        # of this list.
        #
        # Truncated is not the same as "exactly one", measured: over 118 killed mutants the
        # default still reported more than one killer for 20 of them, because several tests can
        # be marked failed before Pester's early stop takes hold. So the length here says
        # nothing about how many tests really kill a mutant -- the same run with every killer
        # recorded found 85. Read killersComplete, never the count.
        KilledBy = @($Verdict.Killers)
    }
    # The files those tests are in, because a test's name does not say. Only on a row that has any:
    # a timeout and a worker process that died are kills no file can be named for, and absent says so.
    $files = @(foreach ($f in $Verdict.KillerFile) { $f })
    if ($files.Count -gt 0) { $row | Add-Member -NotePropertyName KilledByFile -NotePropertyValue $files }
    # What Pester reported on a kill that no test made (#329). Only on such a row, as Reused is only
    # on a reused one: on every row it would widen the published shape for the few that need it.
    $errors = @(foreach ($e in $Verdict.Errors) { $e })
    if ($errors.Count -gt 0) { $row | Add-Member -NotePropertyName KilledByError -NotePropertyValue $errors }
    return $row
}

function Get-PSMutationKillerOwner {
    # Each killing file of these rows -> the mapped entries it belongs to: its own, and a mapped
    # directory it is in. Pure. A file under no mapped entry has none.
    #
    # The slash on both sides is what makes one test answer both, and keeps 'tests/a' from owning
    # 'tests/ab'. Ignoring case, because Windows may hand back another casing than the config's; where
    # case does tell two files apart, this can only leave a file off the list.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mapped
    )
    $owner = @{}
    foreach ($f in @(foreach ($r in $Results) { foreach ($n in $r.KilledByFile) { $n } }) | Select-Object -Unique) {
        $owner[$f] = @($Mapped | Where-Object { "$f/".StartsWith("$($_.TrimEnd('/'))/", [System.StringComparison]::OrdinalIgnoreCase) })
    }
    return $owner
}

function Get-PSMutationTestWithoutKill {
    <#
    .SYNOPSIS
        The mapped test files that killed no mutant, by their repo-relative paths. Pure.
    .DESCRIPTION
        What a reader does with this list is delete tests, so a file is on it only when every kill
        it could have made is known to be another file's. A kill that names no mapped file -- a
        timeout, a worker process that died, a row an earlier version wrote -- may be the work of any
        file that covers the mutant, and keeps all of those off the list.

        Derived from the MAPPED files rather than from the kills, so a file that ran and killed
        nothing is named, and one that was never mapped is not: that is a config question.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'SandboxRoot is used inside the $display scriptblock, which the analyzer does not track.')]
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        # Both as the plan holds them: sandbox paths.
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    # Everything in the spelling the rows use. A sandbox path never equals a row's path, and a list
    # built by comparing the two names every file there is.
    $display = { param($Path) ConvertFrom-PSMutationSandboxPath -Path $Path -SandboxRoot $SandboxRoot }
    $mapped = [string[]]@(@(foreach ($t in $AllTests) { & $display $t }) | Select-Object -Unique)
    $covering = @{}
    foreach ($f in $TestsByFile.Keys) { $covering[(& $display $f)] = @(foreach ($t in $TestsByFile[$f]) { & $display $t }) }
    $owner = Get-PSMutationKillerOwner -Results $Results -Mapped $mapped
    $busy = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($r in $Results) {
        if ($r.Status -notin 'Killed', 'TimedOut') { continue }
        $files = @(foreach ($f in $r.KilledByFile) { $owner[$f] })
        if ($files.Count -eq 0) { $files = Get-PSMutationCoveringSuite -File $r.File -TestsByFile $covering -AllTests $mapped }
        $busy.UnionWith([string[]]$files)
    }
    return , [string[]]@($mapped | Where-Object { -not $busy.Contains($_) })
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
        the loop rather than a hope. Every candidate is in exactly one of four states -- not
        yet dispatched, in flight, parked, retired -- and the loop only reaches here with at
        least one not retired. The next one to retire is not parked, because retirement drains
        every parked mutant whose turn has come; so it is either in flight, or not yet
        dispatched -- and in the second case dispatch stopped because every worker was busy.
        Both leave something in flight.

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

function Set-PSMutationTestMarker {
    <#
    .SYNOPSIS
        Append a line naming this mutant to each covering test file, and hand back the bytes to
        restore (#270).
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
    $kept = foreach ($t in $Tests) {
        $bytes = [System.IO.File]::ReadAllBytes($t)
        [System.IO.File]::WriteAllBytes($t, [byte[]]($bytes + $marker))
        [pscustomobject]@{ Path = $t; Bytes = $bytes }
    }
    return , @($kept)
}

function Start-PSMutationWorkerJob {
    # Dispatch the next candidate to one idle worker, addressed inside THAT worker's sandbox copy.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Schedule,
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [int]$WorkerId
    )
    $c = $Context.Candidates[$Schedule.Next]
    # One read per FILE, not per mutant. A file contributes many candidates -- 125 for the largest
    # in this repo's sibling -- and every one of them re-read the same unchanged bytes to splice
    # against. Keyed on the PRIMARY path, so every worker shares one read: the copies are byte
    # identical by construction, and reading each worker's own copy would be the same bytes off
    # disk once per worker to produce strings that are equal.
    if (-not $Context.Originals.ContainsKey($c.File)) {
        $Context.Originals[$c.File] = [System.IO.File]::ReadAllText($c.File)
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
        New-PSMutationDecidedJob -Candidate $exec -Source $c -Index $Schedule.Next -WorkerId $WorkerId `
            -OriginalContent $content -Status 'CompileError'
    }
    else {
        # Marked before the run and restored when it is collected (#270), only in a run whose
        # mutate files define a class or enum.
        $marked = $Context.MarkTests ? (Set-PSMutationTestMarker -Tests $tests -Id "$($c.Id)") : @()
        # The tests that killed this mutant's neighbours, proven to pass alone (#254), run first and
        # on their own. Nothing is learned with the feature off, so this is then empty and the whole
        # files run at once, as before.
        # Wrapped: an empty answer unrolls to $null, and the child would be handed one name.
        $first = @(Get-PSMutationFirstTest -Memory $Context.Killers -File $c.File -Function ([string]$c.Function))
        Start-PSMutantEvaluation -Candidate $exec -Source $c -Index $Schedule.Next `
            -MutatedContent $mutated -OriginalContent $content -Filter $first `
            -CoveringTests $tests -WorkerId $WorkerId -SandboxRoot $root -RecordAllKillers:$Context.RecordAllKillers -Process:$Context.Process
    }
    # A first pass gets its own, shorter deadline, from what those tests took alone in their proof:
    # one that hangs on this mutant is cut off in seconds and the whole files run after it, rather
    # than the hang costing the mutant its whole budget. What the whole run needs to start is kept.
    if ($first.Count -gt 0) {
        $job | Add-Member -NotePropertyName Phase -NotePropertyValue 'First'
        $job | Add-Member -NotePropertyName WholeTimeout -NotePropertyValue $timeout
        $job | Add-Member -NotePropertyName Tests -NotePropertyValue $tests
        $job | Add-Member -NotePropertyName Root -NotePropertyValue $root
        $timeout = Get-PSMutationFirstPassTimeout -Memory $Context.Killers -Name $first -Rule $Context.TimeoutRule -Cap $timeout
    }
    $job | Add-Member -NotePropertyName TimeoutSeconds -NotePropertyValue $timeout -Force
    $job | Add-Member -NotePropertyName TestOriginals -NotePropertyValue @($marked) -Force
    return $job
}

function Start-PSMutationDispatch {
    # Hand the next candidate to every idle worker, until one of the two runs out.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside the throwaway sandbox; tracked source is never touched.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Context)
    while ($Schedule.Next -lt $Context.Total) {
        $w = Get-PSMutationFreeWorker -InFlight $Schedule.InFlight
        if ($w -lt 0) { break }
        # A proof before the next mutant, so a learned name is trusted as early as it can be. Only
        # while mutants remain: with none left to try a name on, proving it buys nothing.
        if ($Context.Killers.Pending.Count -gt 0) {
            $Schedule.InFlight[$w] = Start-PSMutationProofJob -Context $Context -WorkerId $w
            continue
        }
        $Schedule.InFlight[$w] = Start-PSMutationWorkerJob -Schedule $Schedule -Context $Context -WorkerId $w
        $Schedule.Next++
    }
}

function Start-PSMutationProofJob {
    # Prove the next batch of learned test names on one idle worker (#254): only those tests, every
    # failure recorded, against the worker's sandbox as it is between mutants -- unmutated, because
    # every mutant's file is put back when it is collected.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an in-process pipeline on unmutated source; nothing is written.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)] [int]$WorkerId)
    $batch = Get-PSMutationProofBatch -Memory $Context.Killers
    $root = $Context.Roots[$WorkerId]
    $tests = [string[]]@(foreach ($t in $batch.Suite) {
            Get-PSMutationWorkerPath -Path $t -SandboxRoot $Context.SandboxRoot -WorkerRoot $root
        })
    $ps = Get-PSMutationSuiteShell -WorkerId $WorkerId -Tests $tests -SandboxRoot $root -RecordAllKillers -Filter $batch.Name -Process:$Context.Process
    # Proof marks the job, and carries the names: the sweep collects it apart from the mutants,
    # and nothing about it reaches the report.
    return [pscustomobject]@{
        Proof = $batch.Name; WorkerId = $WorkerId; Shell = $ps; Async = $ps.BeginInvoke()
        Clock = [System.Diagnostics.Stopwatch]::StartNew(); TimeoutSeconds = $Context.TimeoutSeconds
    }
}

function Complete-PSMutationProofJob {
    # Collect one proof. One that ran out of time, or whose worker died, proves nothing, and its
    # names stay untried.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string]$State, [Parameter(Mandatory)] $Context)
    if ($State -ne 'Complete') {
        [void](Stop-PSMutationJob -Job $Job)
        return
    }
    $run = Receive-PSMutationJob -Job $Job
    # The proof's time is kept per name: it sizes the first-pass deadline of every mutant that tries
    # these names. The whole batch's time, which can only overstate one name's.
    Complete-PSMutationProof -Memory $Context.Killers -Name $Job.Proof -PassedPath $run.PassedPath -FailedPath $run.FailedPath `
        -Seconds $Job.Clock.Elapsed.TotalSeconds
}

function Step-PSMutationFirstPass {
    <#
    .SYNOPSIS
        Collect a mutant's first pass (#254): either the job carries the verdict, or it has become
        the whole-files run -- Phase 'Whole' -- and is in flight again.
    .DESCRIPTION
        A failing first test kills the mutant, and the verdict rides on the job the way a decided
        job's does, so the ordinary collection restores the file and records it. The whole files
        could still have let that mutant survive, when an earlier test leaves state that hides it,
        which is why the pass runs only where the config asks for it. Anything else --
        the names passed, matched nothing, or ran out of their short deadline -- says nothing about
        the mutant, and the whole files run against it as they would have without a first pass. A
        timed-out pass is not a TimedOut verdict: a test that hangs alone may be reached after an
        earlier one fails in the whole run, which is what the verdict must agree with.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string]$State, [Parameter(Mandatory)] $Context)
    if ($State -eq 'Complete') {
        $run = Receive-PSMutationJob -Job $Job
        if ($run.Result -eq 'Failed') {
            $Job | Add-Member -NotePropertyName Verdict -NotePropertyValue (Get-PSMutationVerdict -Run $run)
            return
        }
    }
    else { [void](Stop-PSMutationJob -Job $Job) }
    # The mutant is still in the file: nothing is restored until the job is collected for good.
    $Job.Shell = Get-PSMutationSuiteShell -WorkerId $Job.WorkerId -Tests $Job.Tests -SandboxRoot $Job.Root -RecordAllKillers:$Context.RecordAllKillers -Process:$Context.Process
    $Job.Async = $Job.Shell.BeginInvoke()
    $Job.Clock.Restart()
    $Job.TimeoutSeconds = $Job.WholeTimeout
    $Job.Phase = 'Whole'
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
        # bound failed to fire.
        TimeoutSeconds = $Job.TimeoutSeconds
        # What the runner learns from it (#254): the killers by the name a filter matches.
        # Filtered, not cast: only a kill carries any, and @($null) would be one empty name.
        KillerPath = [string[]]@($verdict.KillerPath | Where-Object { $_ })
    }
}

function Complete-PSMutationSweep {
    # Collect every worker whose mutant has finished or run out of budget, and free its slot.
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
        if ($job.Proof) {
            Complete-PSMutationProofJob -Job $job -State $state -Context $Context
            continue
        }
        # A first pass that decided nothing turns the job into the whole-files run, back in flight;
        # judged in a later sweep by its own state, like any other job.
        if ($job.Phase -eq 'First') {
            Step-PSMutationFirstPass -Job $job -State $state -Context $Context
            if ($job.Phase -eq 'Whole') {
                $Schedule.InFlight[$job.WorkerId] = $job
                continue
            }
        }
        $finished = Get-PSMutationFinishedMutant -Job $job -State $state -SandboxRoot $Context.SandboxRoot
        $Schedule.Parked[$job.Index] = $finished
        if ($Context.KillersFirst) {
            Add-PSMutationKiller -Memory $Context.Killers -File $job.Source.File -Function ([string]$job.Source.Function) `
                -Name $finished.KillerPath -Suite (Get-PSMutationCoveringSuite -File $job.Source.File -TestsByFile $Context.TestsByFile -AllTests $Context.AllTests)
        }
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

function Get-PSMutationUsingModuleFault {
    # Each `using module <path>` in one file that names code inside the sandbox, as a fault line.
    # A bare name loads an installed module, which no mutant changes, and a path that resolves
    # outside the sandbox is not code under test either.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Ast,
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $own = $SandboxRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    foreach ($u in $Ast.UsingStatements) {
        $name = [string]$u.Name.Value
        if ($u.UsingStatementKind -ne 'Module' -or $name -notmatch '[\\/]|\.ps[dm]1$') { continue }
        $target = [System.IO.Path]::GetFullPath($name, (Split-Path -Parent $File))
        if ($target.StartsWith($own, [System.StringComparison]::OrdinalIgnoreCase)) {
            "$(ConvertFrom-PSMutationSandboxPath -Path $File -SandboxRoot $SandboxRoot):$($u.Extent.StartLineNumber) loads the code under test with ``$($u.Extent.Text)``, which the process keeps whatever later changes on disk. Import it with Import-Module, or dot-source it, in a BeforeAll."
        }
    }
}

function Get-PSMutationAddTypeFault {
    # A fault line when one candidate lies inside one of its file's Add-Type calls -- inclusive at
    # both edges, because a mutant spanning the whole call still changes what it compiles.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Candidate,
        [AllowEmptyCollection()] [object[]]$AddType = @(),
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    foreach ($cmd in $AddType) {
        if ($Candidate.StartOffset -ge $cmd.Extent.StartOffset -and $Candidate.EndOffset -le $cmd.Extent.EndOffset) {
            "$(ConvertFrom-PSMutationSandboxPath -Path $Candidate.File -SandboxRoot $SandboxRoot):$($Candidate.Line) has a mutant inside an Add-Type call ($($Candidate.Description)), and a compiled type cannot be compiled again in the process. Leave StringLiteral out of 'operators' for this file's run."
        }
    }
}

function Get-PSMutationReloadFault {
    <#
    .SYNOPSIS
        What a run cannot evaluate because PowerShell keeps it for the life of the PROCESS, as one
        refusal -- or $null (#249).
    .DESCRIPTION
        Many mutants run in each process: a single worker is a runspace in this one, where the
        baseline also runs, and several workers are each a pwsh process serving mutant after mutant
        (#256). A module imported from the sandbox is unloaded before each
        mutant (see Get-PSMutationWarmPesterScript), which covers Import-Module with or without
        -Force and a module defining a class. Two things survive even that, measured rather than
        assumed:

        * `using module <path>` -- a test still saw the old module after Remove-Module, in a FRESH
          runspace, and after its own file was touched. Each worker caches whichever version it
          loads first: the original for worker 0, which the baseline loaded, and some earlier
          MUTANT for the others. Only a path is refused; a bare name loads an installed module,
          which no mutant changes.
        * a mutant inside an `Add-Type` call -- a compiled type cannot be compiled again in the
          process, so the mutant's Add-Type fails with "already exists" and the old type stays.
          Only the opt-in StringLiteral operator reaches the source text of such a call.

        A refusal rather than a quiet guess, because both produce verdicts about code that did not
        run. Named by file and line, relative to the source root.
    .OUTPUTS
        [string] the refusal, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$TestFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $found = [System.Collections.Generic.List[string]]::new()
    $addType = @{}
    foreach ($file in @(@($MutateFiles) + @($TestFiles) | Select-Object -Unique)) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        foreach ($f in (Get-PSMutationUsingModuleFault -Ast $ast -File $file -SandboxRoot $SandboxRoot)) { $found.Add($f) }
        $addType[$file] = @($ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Type' }, $true))
    }
    foreach ($c in $Candidates) {
        foreach ($f in (Get-PSMutationAddTypeFault -Candidate $c -AddType $addType[$c.File] -SandboxRoot $SandboxRoot)) { $found.Add($f) }
    }
    if ($found.Count -eq 0) { return $null }
    return ("PSMutant evaluates many mutants in each PowerShell process, and PowerShell keeps these for a process's whole life, so their mutants would be judged against code that did not run:`n  " +
        ($found -join "`n  "))
}

function Get-PSMutationSuiteGroup {
    <#
    .SYNOPSIS
        The distinct covering suites a candidate set will run, each once, in first-use order. Pure.
    .DESCRIPTION
        Several mutate files can share one suite, and every candidate of a file shares its file's,
        so the green check would otherwise run the same tests once per candidate. Keyed on the
        joined paths rather than on the file, because two files mapped to the same tests are one
        suite to prove and not two.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests
    )
    # A set, not a hashtable of flags: Add answers whether the key was new, so there is no stored
    # value nothing reads -- which the mutation gate found as a `$true -> $false` that survived.
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $groups = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Candidates) {
        $suite = Get-PSMutationCoveringSuite -File $c.File -TestsByFile $TestsByFile -AllTests $AllTests
        if ($seen.Add($suite -join "`n")) { $groups.Add($suite) }
    }
    return , $groups.ToArray()
}

function Get-PSMutationWorkerGreenFault {
    <#
    .SYNOPSIS
        What one unmutated run of a covering suite, in a worker's runspace, says about the run. Pure.
    .DESCRIPTION
        $null when the suite passed there. Otherwise the refusal, naming the suite and the worker,
        because "the suite is not green" is false in the session the user is looking at -- the
        baseline just said it was -- and the reader needs to know where else it was run.

        -Again is for the run after every other suite. The suite has passed in a worker by then, so
        the sandbox is not the cause, and saying so would send the reader to the wrong place.
    .OUTPUTS
        [string] the refusal, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] [string[]]$Suite,
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [switch]$Again
    )
    $where = "$($Suite -join ', ') in worker $WorkerId"
    # Before the pass, so a suite that runs nothing is refused rather than waved through: every
    # mutant it covers would be a RuntimeError, for a reason no mutant caused.
    if ($Run.Result -eq 'Passed' -and $Run.Ran -eq 0) {
        return "The unmutated covering suite ran no test in a clean runspace: $where. Every test in it was skipped or never discovered, so it cannot pass a verdict on any mutant it covers."
    }
    if ($Run.Result -eq 'Passed') { return $null }
    if ($Run.Result -eq 'TimedOut') {
        return "The unmutated covering suite did not finish within the per-mutant timeout of $TimeoutSeconds s: $where. Every mutant it covers would time out, and a timeout scores with the kills."
    }
    if ($Run.Result -eq 'Crashed') {
        return "The unmutated covering suite ended the worker process running it: $where. Something in it calls [Environment]::Exit or overflows the stack, and every mutant it covers would be scored Killed by that rather than by a test."
    }
    # Named, and capped at ten, as the baseline guard does: a suite that fails in a worker usually
    # fails every test it has, and the first name is the one most likely to explain them.
    #
    # A run that failed with no failed test (#329) failed in an AfterAll or in Pester's own teardown,
    # such as a TestDrive it could not remove -- not in a BeforeAll, which fails its tests. Pester
    # keeps that error on the block or on the file, and it is the one clue: the file run alone in a
    # new session passes when what failed differs between the two.
    #
    # Each failed test with the first line of its error: the file run alone passes when the failure
    # is the worker's own, so the error is the one clue there too.
    $named = @(foreach ($k in $Run.KillerReason) { $k })
    $outside = @(foreach ($e in $Run.Errors) { $e })
    $failed = ' No test failed, and Pester reported no error of a block or a test file: run the file alone in a new session to see it.'
    # An error that ends its own sentence keeps one full stop, not two.
    if ($outside.Count -gt 0) { $failed = " No test failed, but Pester reported: $((Join-PSMutationCappedList -Item $outside).TrimEnd('.'))." }
    if ($named.Count -gt 0) { $failed = " Failed: $((Join-PSMutationCappedList -Item $named).TrimEnd('.')).$(Get-PSMutationSetupReason -Run $Run)" }
    if ($Again) {
        return ("The covering suite passed in a worker but fails when it runs again after the other covering suites, as it does between mutants: $where.$failed " +
            'Either a test file leaves something behind, such as an environment variable, a global variable or a file -- this suite itself or another one -- ' +
            'or two suites need the same port or file at the same moment. ' +
            'Every mutant it covers would be scored Killed by that failure rather than by a test.')
    }
    return ("The covering suite passed the baseline but fails in a worker, which is where every mutant runs: $where.$failed " +
        'Both are clean runspaces, so it depends on something that differs between them -- most often the sandbox: ' +
        'a worker runs its own copy, so an absolute path into another copy, or a port or file another worker holds, ' +
        'fails there -- and every mutant it covers would be scored Killed by that failure rather than by a test.')
}

function Get-PSMutationSetupReason {
    <#
    .SYNOPSIS
        What Pester reported on the block or the file, when no failed test carries an error. Pure.
    .DESCRIPTION
        A BeforeAll that fails also fails its tests, but Pester keeps the error on the block or the
        file and leaves the tests without one. Named alone, the tests say nothing about the cause.

        Only when NO failed test has a reason: beside one that has, the error of a block may be a
        teardown that failed because of it. And without the text of Pester's guard for break and
        continue, which Pester 6.1.0 puts in place of the real error of a failed BeforeAll: it would
        send the reader to look for a loop label.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    if ($Run.Unexplained -ne @($Run.KillerReason).Count) { return }
    $reported = @(foreach ($e in $Run.Errors) { if ($e -notlike "*A 'break' or 'continue' statement*") { $e } })
    if ($reported.Count -eq 0) { return }
    return " None of them carried an error, but Pester reported: $((Join-PSMutationCappedList -Item $reported).TrimEnd('.'))."
}

function Join-PSMutationCappedList {
    # The first ten items joined, and how many more there are. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string[]]$Item)
    $more = ''
    if ($Item.Count -gt 10) { $more = " (and $($Item.Count - 10) more)" }
    return "$(@($Item | Select-Object -First 10) -join '; ')$more"
}

function New-PSMutationGreenJob {
    # One worker's unmutated run of one suite, ready to start: its process is up and Pester is
    # loaded. Not started here, so that Invoke-PSMutationGreenRound can start all workers together.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Prepares a pipeline on an unmutated suite; nothing is written.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Suite,
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [string]$WorkerRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # In the worker's own process, as its mutants will run (#256).
        [switch]$Process
    )
    # Re-rooted into THIS worker's copy, as a mutant's tests are: the primary sandbox's files
    # would prove the primary copy green and say nothing about this one.
    $tests = [string[]]@($Suite | ForEach-Object {
            Get-PSMutationWorkerPath -Path $_ -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot
        })
    # Every failing test is wanted here, not the first: this is a refusal the reader has to act
    # on, and it is paid once per run rather than once per mutant.
    $ps = Get-PSMutationSuiteShell -WorkerId $WorkerId -Tests $tests -SandboxRoot $WorkerRoot -RecordAllKillers -Process:$Process
    return [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = $ps; Async = $null }
}

function Wait-PSMutationGreenJob {
    # Wait for one green-check job: what it said, or 'TimedOut', or 'Crashed' when its worker process
    # died under it (#256). In one-second slices, because a dead process completes no handle.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [int]$TimeoutSeconds)
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        Resume-PSMutationWorkerBreakpoint -WorkerId $Job.WorkerId
        $state = Get-PSMutationJobState -Completed $Job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(1)) `
            -Exited (Test-PSMutationWorkerExited -WorkerId $Job.WorkerId) `
            -ElapsedSeconds $clock.Elapsed.TotalSeconds -TimeoutSeconds $TimeoutSeconds
        if ($state -eq 'Complete') { return Receive-PSMutationJob -Job $Job }
        if ($state -ne 'Running') { return Stop-PSMutationJob -Job $Job -Outcome ($state -eq 'Crashed' ? 'Crashed' : 'TimedOut') }
    }
}

function Invoke-PSMutationGreenRound {
    <#
    .SYNOPSIS
        Run one unmutated suite in each worker, all at the same moment: the first fault, or $null.
    .DESCRIPTION
        Every worker is made ready before the first one starts. A worker process takes about a
        second to come up, so workers started one by one run a short suite one after another, and
        two copies that need the same port never meet.

        Every job is collected before the fault is handed back, so no runspace is left mid-run when
        the refusal unwinds the run.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # One suite per worker: the first is for worker 0. It may name fewer suites than workers.
        [Parameter(Mandatory)] [object[]]$Suite,
        [Parameter(Mandatory)] [string[]]$Root,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [switch]$Again
    )
    $w = 0
    $jobs = @(foreach ($s in $Suite) {
            New-PSMutationGreenJob -Suite $s -WorkerId $w -WorkerRoot $Root[$w] -SandboxRoot $SandboxRoot -Process:($Root.Count -gt 1)
            $w++
        })
    foreach ($job in $jobs) { $job.Async = $job.Shell.BeginInvoke() }
    $faults = foreach ($job in $jobs) {
        $run = Wait-PSMutationGreenJob -Job $job -TimeoutSeconds $TimeoutSeconds
        # Named as the report names files, relative to the source root: the sandbox is a temp
        # directory the reader has never seen, and which copy a worker ran the worker number says.
        $shown = [string[]]@(foreach ($path in $job.Suite) { ConvertFrom-PSMutationSandboxPath -Path $path -SandboxRoot $SandboxRoot })
        Get-PSMutationWorkerGreenFault -Run $run -Suite $shown -WorkerId $job.WorkerId -TimeoutSeconds $TimeoutSeconds -Again:$Again
    }
    # A passing job yields $null, which a foreach statement still collects -- so the first
    # FAULT is asked for, not the first element.
    return @($faults | Where-Object { $_ })[0]
}

function Assert-PSMutationWorkerGreen {
    <#
    .SYNOPSIS
        Run every covering suite the candidates will use, unmutated, in every worker, and refuse the
        run if any is not green there (#248).
    .DESCRIPTION
        The baseline runs each test file once, on its own: in a fresh runspace, and with several
        workers in only one of them. A mutant runs its whole covering suite in a worker's warm
        runspace -- or a worker process -- over that worker's own copy. A suite green in the first
        and red in the second for a reason that has nothing to do with any mutant scores every mutant Killed -- a perfect score that nothing flags. Stryker's
        initial test run exists for the same reason.

        Through the SAME shell, script and sandbox a mutant uses, so passing here means what a
        mutant's Passed would mean. Every worker, not one: each has its own sandbox copy, and a
        suite red in one copy would kill that worker's mutants only. The workers run in parallel,
        so the cost is about one pass over the covering suites -- not one per worker.

        Then every suite runs ONCE MORE, in one worker each, side by side. In the first pass a
        suite only meets what the suites before it left behind, so one that breaks an EARLIER
        suite, or its own next run, passes there -- and every mutant after it is tested in a spoiled
        worker. By the second pass each worker has run every suite, so one worker per suite is
        enough. Its times are not read: a deadline comes from a suite running in every worker.

        Called by the two callers of Invoke-PSMutationLoop, just before it, rather than from inside
        it. A throw inside the loop is an interruption to its callers, which write a partial report
        and say "Interrupted after 0 of N" -- the wrong account of a run that was refused.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The extra sandboxes, as Invoke-PSMutationLoop takes them: worker 0 is the primary.
        [AllowEmptyCollection()] [string[]]$WorkerSandbox = @()
    )
    $roots = [string[]]@(@($SandboxRoot) + @($WorkerSandbox))
    $round = @{ Root = $roots; SandboxRoot = $SandboxRoot; TimeoutSeconds = $TimeoutSeconds }
    $suites = Get-PSMutationSuiteGroup -Candidates $Candidates -TestsByFile $TestsByFile -AllTests $AllTests
    $bySuite = @{}
    foreach ($suite in $suites) {
        # Timed across ALL workers, so it is the slowest copy's time: the clock stops after the last
        # job. Measured under the same parallel load the mutants will run under, which is what makes
        # it the right basis for their deadlines.
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $fault = Invoke-PSMutationGreenRound @round -Suite @(foreach ($r in $roots) { , $suite })
        if ($fault) { throw $fault }
        $bySuite[$suite -join "`n"] = $clock.Elapsed.TotalSeconds
    }
    # Slowest first, so suites of about the same length share a round and few workers wait.
    $again = @($suites | Sort-Object -Property { $bySuite[$_ -join "`n"] } -Descending)
    for ($i = 0; $i -lt $again.Count; $i += $roots.Count) {
        $fault = Invoke-PSMutationGreenRound @round -Again -Suite @($again | Select-Object -Skip $i -First $roots.Count)
        if ($fault) { throw $fault }
    }
    return Get-PSMutationFileSecond -Candidates $Candidates -TestsByFile $TestsByFile -AllTests $AllTests -SuiteSeconds $bySuite
}

function Get-PSMutationFileSecond {
    # Mutate file -> seconds its covering suite took in the unmutated check (#253). Pure. Keyed by
    # FILE because that is what a candidate carries; several files sharing one suite share its time.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests,
        [Parameter(Mandatory)] [hashtable]$SuiteSeconds
    )
    $out = @{}
    foreach ($c in $Candidates) {
        $out[$c.File] = $SuiteSeconds[(Get-PSMutationCoveringSuite -File $c.File -TestsByFile $TestsByFile -AllTests $AllTests) -join "`n"]
    }
    return $out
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
        # The EXTRA sandboxes, one per additional worker; worker 0 mutates the primary sandbox.
        # The worker count is derived from this rather than given beside it, so there is no way
        # to ask for four workers and hand over two sandboxes.
        [AllowEmptyCollection()] [string[]]$WorkerSandbox = @(),
        [switch]$Quiet,
        [switch]$RecordAllKillers,
        # Try the tests that killed a mutant's neighbours before its whole covering files (#254).
        # Off under -RecordAllKillers, which has to run every test anyway, and off unless the config
        # asks for it: a failure there can be one the whole files would not show.
        [bool]$KillersFirst,
        # How a first pass's deadline is sized from its tests' proof time: the run's timeoutFactor
        # and timeoutFloorSeconds, as every other deadline is. MANDATORY: a default here would be a
        # second copy of the config's defaults, which nothing could tell from the first.
        [Parameter(Mandatory)] $TimeoutRule,
        # Wall-clock budget for the whole loop. Zero disables it. Checked as a mutant is RETIRED,
        # never inside one, so the mutant it stops after has already had its file restored. Other
        # workers may still be mid-flight with a file spliced -- their sandboxes are removed by
        # the run's own finally, which is the same guarantee that covers a Ctrl-C.
        [int]$DeadlineSeconds = 0
    )
    $roots = [string[]]@(@($SandboxRoot) + @($WorkerSandbox))
    $context = [pscustomobject]@{
        Candidates = $Candidates; Total = $Candidates.Count; Roots = $roots; SandboxRoot = $SandboxRoot
        TestsByFile = $TestsByFile; AllTests = $AllTests; TimeoutSeconds = $TimeoutSeconds; TimeoutByFile = $TimeoutByFile
        RecordAllKillers = [bool]$RecordAllKillers; Quiet = [bool]$Quiet
        DeadlineSeconds = $DeadlineSeconds; Originals = @{}; Sink = $Sink
        RunClock = [System.Diagnostics.Stopwatch]::StartNew()
        MarkTests = Test-PSMutationDefinesType -Path @($Candidates | ForEach-Object { $_.File } | Select-Object -Unique)
        KillersFirst = $KillersFirst -and -not $RecordAllKillers; Killers = New-PSMutationKillerMemory; TimeoutRule = $TimeoutRule
        # More than one worker runs each in a pwsh process of its own (#256); one runs in this process,
        # where it is as fast and starts without paying for a process.
        Process = $roots.Count -gt 1
    }
    # Mutable, and a pscustomobject rather than a hashtable so the four fields are named at every
    # use. The counters have to live here rather than in locals: dispatch, sweep and retirement
    # each move them, and PowerShell would give each function its own copy of a local.
    $schedule = [pscustomobject]@{
        InFlight = [object[]]::new($roots.Count); Parked = @{}; Next = 0; Retired = 0
    }
    while ($schedule.Retired -lt $context.Total) {
        Start-PSMutationDispatch -Schedule $schedule -Context $context
        Wait-PSMutationWorker -Schedule $schedule -Context $context
        Complete-PSMutationSweep -Schedule $schedule -Context $context
        Complete-PSMutationRetirement -Schedule $schedule -Context $context
    }
    return , $Sink.ToArray()
}
