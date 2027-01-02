# What a run does before its first mutant, on sandbox paths: the baseline, which runs the suite once,
# unmutated, and measures the lines it covers; the check that every covering suite is green in every
# worker too; and the refusal of code that PowerShell cannot load again.
#
# Everything here refuses a run. A suite that is red for a reason of its own scores every mutant
# Killed, and nothing in the report would show it.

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
    # The Pester configuration of one unmutated run that measures coverage. A new object for each run,
    # so that no run starts from what Pester left in the configuration of the run before it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory configuration object.')]
    [OutputType('PesterConfiguration')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$TestPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [switch]$Coverage
    )
    $cfg = New-PesterConfiguration
    # Escaped: Pester reads a path as a wildcard, and [ ] in a file or folder name would match nothing.
    $cfg.Run.Path = [string[]]@(foreach ($t in $TestPath) { [WildcardPattern]::Escape($t) })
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

        Never in the user's own process: a test that ends its process would end the user's session, and
        PowerShell remembers a class of an earlier run there, whose lines are then missing from this one.
        The runs go one test file at a time in a worker process. With worker sandboxes there are several
        of those side by side, each over its own copy of the sandbox: two test files running at once in
        one tree can meet in a file they both write, and a red run for that reason is not one the
        consumer's own CI ever shows.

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
        # Can be empty: a config can name tests and a pattern that a later run narrows to nothing.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        # Where Pester's coverage XML goes. Mandatory rather than defaulted to temp: the sandbox is
        # the one directory this run owns and disposes of, and a default would put the file back in
        # shared temp for any caller who forgot.
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The copies of the sandbox, one for each worker past the first, as New-PSMutationWorkerSandbox
        # makes them. Empty runs the test files one after another, over the sandbox itself.
        [AllowEmptyCollection()] [string[]]$WorkerRoot = @(),
        # Instrument for coverage. OFF by default, because the green gate is what every run needs
        # and the covered lines are what only some do -- see Test-PSMutationCoverageNeeded. A
        # baseline without it returns an empty CoveredLines, which is the true answer: nothing was
        # measured. It must not then be handed to a filter, and one decision drives both.
        [switch]$Coverage
    )
    $paths = [string[]]@(Get-PSMutationBaselineTestFile -Path $TestPath)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $runs = Invoke-PSMutationBaselineSet -TestPath $paths -MutateFiles $MutateFiles `
        -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot -Coverage:$Coverage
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
    $found = (Get-PSMutationTestFileMap -Path $Path)[$Path]
    foreach ($f in $found) { if ([System.IO.File]::GetAttributes($f).HasFlag([System.IO.FileAttributes]::Hidden)) { return $Path } }
    return $found
}

function Get-PSMutationTestFileMap {
    # Each of these test paths -> the test files it stands for, hidden ones too: itself, or the ones in it when
    # it is a folder. What reads, hashes or measures a test file needs this, because a folder has no content: its key
    # never changes, its length is nothing and it parses as an empty script.
    [OutputType([System.Collections.Generic.Dictionary[string, string[]]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path)
    # Keyed exactly, on every system: names that differ only in capitals are two files on Linux, and elsewhere
    # both spellings lead to the same files.
    $map = [System.Collections.Generic.Dictionary[string, string[]]]::new()
    foreach ($p in $Path) {
        $map[$p] = [string[]]@(
            if (Test-Path -LiteralPath $p -PathType Container) {
                (Get-ChildItem -LiteralPath $p -Recurse -File -Force -Filter '*.Tests.ps1').FullName | Sort-Object -CaseSensitive
            }
            else { $p })
    }
    return $map
}

function Invoke-PSMutationBaselineFile {
    <#
    .SYNOPSIS
        One Pester run of one test file, for the baseline: its result, the lines it covered by full
        path, its failures with their reasons, and how long it took.
    .DESCRIPTION
        Plain data, because a worker process sends it back over a pipe, where Pester's own result
        object does not arrive whole.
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
    # In a runspace of its own, never in this one: called from here, the suite would run inside this
    # module's stack and see its variables, which the consumer's CI never shows it.
    $result = Invoke-PSMutationIsolatedPester -Configuration $cfg
    # Reached through Get-PSMutationCoveredLine, which reads the MISSED commands as well as the
    # executed ones: a line is covered by the innermost command spanning it, and only the two lists
    # together say which command that is and whether it ran. With the tracer off both are null,
    # and the answer is an empty map.
    $executed = $result.CodeCoverage.CommandsExecuted
    $missed = $result.CodeCoverage.CommandsMissed
    $covered = Get-PSMutationCoveredLine -Executed $executed -Missed $missed
    # The lines that would be covered if every command had run.
    $coverable = Get-PSMutationCoveredLine -Executed (@($executed) + @($missed) | Where-Object { $_ })
    # A foreach STATEMENT, because Failed is null on a green run and a pipeline over it would run
    # once with $null and report a phantom failure.
    $failed = @(foreach ($t in $result.Failed) {
            [pscustomobject]@{ Name = [string]$t.ExpandedPath; Why = (Get-PSMutationFailedTestReason -Test $t) }
        })
    # What failed outside the tests: a file that does not load has no failed test to name it.
    $errors = @(Get-PSMutationOutsideTestError -Errors @(Get-PSMutationBaselineError -Result $result))
    return [pscustomobject]@{ Result = [string]$result.Result; Covered = $covered; Coverable = $coverable; Failed = $failed; Errors = $errors; Seconds = $sw.Elapsed.TotalSeconds }
}

function Get-PSMutationBaselineError {
    # The errors Pester kept on a block or on a test file rather than on a test, each with where it
    # was: a file that does not load, a BeforeAll or an AfterAll that failed. Pure.
    #
    # Invoke-PSMutationChild reads the same two lists for a mutant's run. It cannot call this
    # function, because only its own text reaches a worker.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    foreach ($b in $Result.FailedBlocks) {
        foreach ($e in $b.ErrorRecord) { [pscustomobject]@{ Where = [string]$b.ExpandedPath; Message = [string]$e.Exception.Message } }
    }
    foreach ($k in $Result.Containers) {
        foreach ($e in $k.ErrorRecord) { [pscustomobject]@{ Where = [string]$k.Item.Name; Message = [string]$e.Exception.Message } }
    }
}

function Join-PSMutationLineMap {
    # Maps of file -> line numbers as one, each file with the lines of all of them. Pure. A set for every
    # file, also for one a worker sent back: what arrives from another process is a list, and the candidate
    # filter asks the set whether it contains a line.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Map)
    $all = @{}
    foreach ($m in $Map) {
        foreach ($f in $m.Keys) {
            if (-not $all.ContainsKey($f)) { $all[$f] = [System.Collections.Generic.HashSet[int]]::new() }
            $all[$f].UnionWith([int[]]@($m[$f]))
        }
    }
    return $all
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
        # How many worker processes ran the test files.
        [Parameter(Mandatory)] [int]$Processes
    )
    $passed = $true
    $seconds = 0.0
    # The reason each failure gave, decided ONCE. The names the guard prints and the count it reads
    # to decide whether to add a hint are two views of this list; computed apart they could disagree
    # about what "no reason" means, and the hint would fire beside a name that carried one.
    $failures = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $Run) {
        if ($r.Result -ne 'Passed') { $passed = $false }
        $seconds += $r.Seconds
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
        CoveredLines    = Join-PSMutationLineMap -Map @($Run.Covered)
        CoverableLines  = Join-PSMutationLineMap -Map @($Run.Coverable)
        # Carried so the guard can NAME what broke, and say why. A red baseline is reported by
        # a gate that runs -Quiet, where the whole run prints one line -- so "not green", or
        # even a bare test name, sends the reader to reproduce a failure that by definition is
        # not happening on the machine they are standing on.
        #
        # NO dangling separator when there is nothing to say: "Some.Test -- ." reads as a reason
        # that was lost rather than one that never existed. What counts as a reason is decided in
        # Get-PSMutationFailedTestReason.
        FailedTest      = @(foreach ($f in $failures) { $f.Why ? "$($f.Name) -- $($f.Why)" : $f.Name })
        # What failed outside the tests, as one line each: "d.Tests.ps1: <why it did not load>".
        Errors          = @($Run.Errors | Where-Object { $_ })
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

# The files a worker process loads to measure coverage: the run itself, what reads its covered lines and
# its failures, and the Pester it runs under. The worker has Pester and nothing of this module, so a
# function missing from these files fails every baseline.
$script:PSMutationBaselineSource = @(
    (Join-Path $PSScriptRoot 'PSMutation.Preparation.ps1')
    (Join-Path $PSScriptRoot 'PSMutation.Coverage.ps1')
    (Join-Path $PSScriptRoot 'PSMutation.Verdict.ps1')
    (Join-Path $PSScriptRoot 'PSMutation.Pester.ps1')
)

function Invoke-PSMutationBaselineSet {
    <#
    .SYNOPSIS
        Run each test file once, in worker processes side by side, one at a time in each, and
        return the runs in the order of the test files.
    .DESCRIPTION
        Processes, not runspaces of one. The cache of compiled scripts is the process's, so side by side
        in one process the runs would fill it together, and one that is compiled after a clear would lose
        its breakpoints. Each worker process has a cache of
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
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$WorkerRoot,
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
            # Each worker's process for the mutants, once every test file has started: until then it would
            # take time from the baseline.
            if ($schedule.Next -ge $TestPath.Count) {
                for ($w = 0; $w -lt $roots.Count; $w++) { Start-PSMutationNextProcess -WorkerId $w }
            }
            Wait-PSMutationBaselineJob -Schedule $schedule
            Complete-PSMutationBaselineSweep -Schedule $schedule
        }
    }
    finally {
        for ($w = 0; $w -lt $roots.Count; $w++) { Close-PSMutationWarmRunspace -WorkerId $w }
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
        # Stopped at a breakpoint, a worker waits for a debugger nobody attached.
        Resume-PSMutationWorkerBreakpoint -WorkerId $job.WorkerId
        $done = $job.Async.IsCompleted
        if (-not $done -and -not (Test-PSMutationWorkerExited -WorkerId $job.WorkerId)) { continue }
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

        What the worker runs is Invoke-PSMutationBaselineFile.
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
    $arguments = @{
        TestPath    = Get-PSMutationWorkerPath -Path $TestPath -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot
        MutateFiles = [string[]]@(foreach ($m in $MutateFiles) { Get-PSMutationWorkerPath -Path $m -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot })
        SandboxRoot = $WorkerRoot
        Coverage    = [bool]$Coverage
    }
    $job = Start-PSMutationWorkerCall -WorkerId $WorkerId -Function 'Invoke-PSMutationBaselineFile' -Arguments $arguments
    $job | Add-Member -NotePropertyMembers @{ Index = $Index; Root = $WorkerRoot; TestPath = $TestPath }
    return $job
}

function Start-PSMutationWorkerCall {
    # Start one function of this module in a worker process, and do not wait for it. Its answer comes back
    # over a pipe, so it has to be plain data.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an unmutated test run in a worker process this module owns; nothing is written.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [string]$Function,
        [Parameter(Mandatory)] [hashtable]$Arguments
    )
    $ps = Get-PSMutationWarmShell -WorkerId $WorkerId
    $ps.Commands.Clear()
    [void]$ps.AddScript(${function:Invoke-PSMutationWorkerFunction}.ToString()).AddParameters(@{
            Source = $script:PSMutationBaselineSource; Function = $Function; Arguments = $Arguments
            # This session's, not the one of the user's home where a worker process starts: a suite reading
            # a relative path would read it from there.
            Location = (Get-Location -PSProvider FileSystem).ProviderPath
            Culture = [cultureinfo]::CurrentCulture.Name; UICulture = [cultureinfo]::CurrentUICulture.Name
        })
    return [pscustomobject]@{ WorkerId = $WorkerId; Shell = $ps; Async = $ps.BeginInvoke() }
}

function Invoke-PSMutationWorkerFunction {
    # The body a worker process runs for Start-PSMutationWorkerCall. Its TEXT is what runs there, where this
    # module is not loaded: so it loads the files the function needs, takes over the location and the
    # culture of the user's session, and calls the function.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Source,
        [Parameter(Mandatory)] [string]$Location,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Culture,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$UICulture,
        [Parameter(Mandatory)] [string]$Function,
        [Parameter(Mandatory)] [hashtable]$Arguments
    )
    Set-Location -LiteralPath $Location
    [cultureinfo]::CurrentCulture = $Culture
    [cultureinfo]::CurrentUICulture = $UICulture
    foreach ($s in $Source) { . $s }
    & $Function @Arguments
}

function Receive-PSMutationWorkerCall {
    # What the function in a worker process gave back. Thrown, never read as a red run, when its process
    # ended, when it threw, or when it gave nothing: each would send the reader to tests that did not fail.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Job,
        # Complete, or Crashed when the worker's process ended before the run finished.
        [Parameter(Mandatory)] [ValidateSet('Complete', 'Crashed')] [string]$State,
        # The run as the message names it, such as "The baseline run of a.Tests.ps1".
        [Parameter(Mandatory)] [string]$What
    )
    # Over a named pipe, a process that ends fails the invocation with a transport error, and its
    # handle completes: that is the crash the exited check would report a moment later.
    if ($State -eq 'Crashed' -or $Job.Shell.InvocationStateInfo.Reason -is [System.Management.Automation.Remoting.PSRemotingTransportException]) {
        Close-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        throw "$What ended the worker process running it. Something in it calls [Environment]::Exit or overflows the stack, so no mutant it covers could be judged."
    }
    # A run that threw in the worker -- Pester gave no result, say -- is named here: the worker's own
    # message does not.
    try { $answer = $Job.Shell.EndInvoke($Job.Async) | Select-Object -Last 1 }
    catch {
        # The same shell gives nothing for its next call, although that one runs.
        Close-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        throw "$What failed in its worker: $($_.Exception.GetBaseException().Message)"
    }
    if ($null -eq $answer) { throw "$What gave no result: $(Get-PSMutationRunspaceError -Runspace $Job.Shell)" }
    return $answer
}

function Receive-PSMutationBaselineJob {
    <#
    .SYNOPSIS
        The run of one test file that a worker finished, with its covered files named as the
        primary sandbox names them.
    .DESCRIPTION
        The worker ran the copy of the source in its own sandbox. The candidates are files of the
        primary sandbox, and a covered line keyed by the copy would leave every one uncovered.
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
    $run = Receive-PSMutationWorkerCall -Job $Job -State $State -What "The baseline run of $shown"
    $lines = @{ Covered = @{}; Coverable = @{} }
    foreach ($kind in 'Covered', 'Coverable') {
        foreach ($f in $run.$kind.Keys) {
            $lines[$kind][(Get-PSMutationWorkerPath -Path $f -SandboxRoot $Job.Root -WorkerRoot $SandboxRoot)] = $run.$kind[$f]
        }
    }
    return [pscustomobject]@{ Result = [string]$run.Result; Seconds = [double]$run.Seconds; Covered = $lines.Covered; Coverable = $lines.Coverable; Failed = @($run.Failed); Errors = @($run.Errors) }
}

function Get-PSMutationExecutedFile {
    # Which of these source files the test files run, all in one unmutated Pester run in a worker process.
    # The caller closes that worker, 0, so that several suites can share it. Throws when that run did not
    # pass: it may have run less than the suite does.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$TestPath,
        [Parameter(Mandatory)] [string[]]$Source,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $job = Start-PSMutationWorkerCall -WorkerId 0 -Function 'Invoke-PSMutationExecutedFileRun' `
        -Arguments @{ TestPath = $TestPath; Source = $Source; SandboxRoot = $SandboxRoot }
    while (-not $job.Async.IsCompleted -and -not (Test-PSMutationWorkerExited -WorkerId 0)) {
        Wait-PSMutationBaselineJob -Schedule @{ InFlight = @($job) }
        Resume-PSMutationWorkerBreakpoint -WorkerId 0
    }
    $run = Receive-PSMutationWorkerCall -Job $job -State ($job.Async.IsCompleted ? 'Complete' : 'Crashed') -What 'the run'
    if ($run.Result -ne 'Passed') { throw "the suite's run ended '$($run.Result)'" }
    return $run.File
}

function Invoke-PSMutationExecutedFileRun {
    # The half of Get-PSMutationExecutedFile that runs in the worker. A file counts once any command in it ran.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$TestPath,
        [Parameter(Mandatory)] [string[]]$Source,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $cfg = New-PSMutationBaselineConfiguration -TestPath $TestPath -MutateFiles $Source -SandboxRoot $SandboxRoot -Coverage
    $result = Invoke-PSMutationIsolatedPester -Configuration $cfg
    $ran = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($c in $result.CodeCoverage.CommandsExecuted) { [void]$ran.Add($c.File) }
    # The RESULT decides, not what Pester wrote: each Should-Throw of a passing test writes an error.
    return [pscustomobject]@{ Result = [string]$result.Result; File = [string[]]@($ran) }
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

        A test can carry no record at all: when a BeforeAll fails, Pester marks every test in the
        block Failed and keeps the error on the block or the file. '' is the honest answer for the
        test; Get-PSMutationBaselineError reports the other one where it is.

        Walked with foreach rather than indexed: the empty case is precisely the one this has to
        answer, and indexing an empty collection is an error wherever StrictMode is on.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Test)
    foreach ($record in @($Test.ErrorRecord)) { return Get-PSMutationFirstLine -Message $record.Exception.Message }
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
    $named = @($Baseline.FailedTest | Where-Object { $_ })
    $detail = ''
    if ($named.Count -gt 0) { $detail = " Failed: $((Join-PSMutationCappedList -Item $named).TrimEnd('.'))." }
    # Beside the failed tests, not instead of them: a file that did not load names no test at all, and
    # left out it is only heard of after the tests are fixed.
    $reported = @(Select-PSMutationReportedError -Errors $Baseline.Errors)
    if ($reported.Count -gt 0) { $detail += " Outside the tests, Pester reported: $((Join-PSMutationCappedList -Item $reported).TrimEnd('.'))." }
    # Every failure without a reason is a different situation from a failing assertion, and the
    # names alone send the reader to the tests. Two causes produce it, and neither is in the tests'
    # own lines: a BeforeAll that died, whose error Pester attaches to the FILE, and a damaged
    # Pester install, which fails even a test with no assertion in it. Both have been seen.
    #
    # Only when Pester reported nothing outside the tests either: with a cause named, "run the file
    # alone" is advice to look for what is already on the screen.
    if ($named.Count -gt 0 -and $Baseline.Unexplained -eq $named.Count -and $reported.Count -eq 0) {
        $detail += ' None of them carried an error. A BeforeAll that failed attaches its error to the test file rather than to the tests, so run that file alone to see it. If even a test with no assertions fails this way, the Pester installation itself may be damaged: reinstall it with Install-Module Pester -RequiredVersion <the version in use> -Force.'
    }
    # Green in the consumer's own CI and red here is what a file that needs another one looks like,
    # and neither the names nor the reasons say so.
    if ($Baseline.TestFiles -gt 1) {
        $detail += ' Each test file runs on its own here, so one that passes only after another file has run fails. Run the file alone to check.'
    }
    throw "Baseline suite is not green - fix the tests before mutating.$detail"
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
        # The test files to run, out of the plan's.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$TestPath,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The most test files to run side by side, each past the first over a copy of the sandbox. No more
        # copies are made than there are test files to run in them.
        [Parameter(Mandatory)] [int]$Workers,
        # What the console says before the tests start.
        [string]$Text = 'Running baseline suite...',
        # What a copy holds: the subtrees the primary sandbox was made of.
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [switch]$Measure,
        [switch]$Coverage,
        [switch]$Quiet
    )
    if (-not $Measure) { return [pscustomobject]@{ DurationSeconds = 0.0; WallSeconds = 0.0; CoveredLines = @{}; CoverableLines = @{} } }
    Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Banner' -Text $Text)
    $copies = Get-PSMutationWorkerSandboxCount -Workers $Workers -CandidateCount @(Get-PSMutationBaselineTestFile -Path $TestPath).Count
    $copyRoots = @()
    try {
        $copyRoots = New-PSMutationWorkerSandbox -SandboxRoot $SandboxRoot -Subtrees $Subtrees -Count $copies
        $baseline = Invoke-PSMutationBaseline -TestPath $TestPath -MutateFiles $Plan.Mutate `
            -SandboxRoot $SandboxRoot -WorkerRoot $copyRoots -Coverage:$Coverage
    }
    finally {
        foreach ($c in $copyRoots) { Remove-PSMutationSandbox -SandboxRoot $c }
    }
    Assert-PSMutationBaselineGreen -Baseline $baseline
    return $baseline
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
            "$(ConvertFrom-PSMutationSandboxPath -Path $Candidate.File -SandboxRoot $SandboxRoot):$($Candidate.Line) has a mutant inside an Add-Type call ($($Candidate.Description)), and a compiled type cannot be compiled again in the process. Leave $($Candidate.Operator) out of 'operators' for this file's run."
        }
    }
}

function Get-PSMutationMeasuredSelection {
    <#
    .SYNOPSIS
        The baseline of a run and the mutants it selects, from no more test files than they need.
    .DESCRIPTION
        First the test files that cover the files of this run. The others run only when they can change the
        answer: with `coveredLinesOnly` on, a mutant on a line that these tests do not reach is left out,
        and another test file may reach it. Left out without asking, the run would show fewer mutants
        than the config asks for, and a better score. A whole run covers all files, so nothing is left over.

        With nothing to mutate, as in a pull request that changes only documentation, no test runs.
    .OUTPUTS
        @{ Baseline; Selection; Measured }, where Measured says that tests ran.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$Plan,
        # The files of the plan whose mutants this run evaluates.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Scope,
        # What selects the mutants, for Select-PSMutationCandidate.
        [Parameter(Mandatory)] [hashtable]$Select,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [Parameter(Mandatory)] [int]$Workers,
        [switch]$Measure,
        [switch]$Coverage,
        [switch]$Quiet
    )
    $first = Get-PSMutationScopedTest -File $Scope -TestsByFile $Plan.TestsByFile -AllTests $Plan.AllTests
    $measured = $Measure -and $first.Count -gt 0
    $run = @{ Plan = $Plan; SandboxRoot = $SandboxRoot; Subtrees = $Subtrees; Workers = $Workers; Coverage = $Coverage; Quiet = $Quiet }
    $baseline = Get-PSMutationRunBaseline @run -TestPath $first -Measure:$measured `
        -Text "`nPSMutant - PowerShell mutation testing (sandboxed)`n  Running baseline suite..."
    $selection = Select-PSMutationCandidate @Select -CoveredLinesOnly $Coverage -CoveredLines $baseline.CoveredLines
    $rest = Get-PSMutationOtherTestFile -Path $Plan.AllTests -Ran $first
    if ($Coverage -and $rest.Count -gt 0 -and (Test-PSMutationWithinReach -Uncovered $selection.Uncovered -Coverable $baseline.CoverableLines)) {
        $more = Get-PSMutationRunBaseline @run -TestPath $rest -Measure `
            -Text "  Some mutants are on lines that these tests do not reach. Running the other $($rest.Count) test file(s), which may reach them..."
        $baseline = Join-PSMutationBaseline -First $baseline -Second $more
        $measured = $true
        $selection = Select-PSMutationCandidate @Select -CoveredLinesOnly $Coverage -CoveredLines $baseline.CoveredLines
    }
    return @{ Baseline = $baseline; Selection = $selection; Measured = $measured }
}

function Get-PSMutationOtherTestFile {
    # The test files of these paths that are not among those that ran, each once. Pure apart from listing
    # folders. Compared as files, because a folder can hold a file that another entry names.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path, [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Ran)
    $done = [System.Collections.Generic.HashSet[string]]::new([string[]]@(foreach ($f in Get-PSMutationBaselineTestFile -Path $Ran) { [System.IO.Path]::GetFullPath($f) }))
    return , [string[]]@(foreach ($f in Get-PSMutationBaselineTestFile -Path $Path) { if (-not $done.Contains([System.IO.Path]::GetFullPath($f))) { $f } })
}

function Join-PSMutationBaseline {
    # Two green baselines, run one after the other, as one. Pure. Only what a green baseline is read for.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $First, [Parameter(Mandatory)] $Second)
    return @{
        DurationSeconds = $First.DurationSeconds + $Second.DurationSeconds
        WallSeconds     = $First.WallSeconds + $Second.WallSeconds
        Processes       = [math]::Max([int]$First.Processes, [int]$Second.Processes)
        CoveredLines    = Join-PSMutationLineMap -Map $First.CoveredLines, $Second.CoveredLines
    }
}

function Get-PSMutationReloadFault {
    <#
    .SYNOPSIS
        What a run cannot evaluate because PowerShell keeps it for the life of the PROCESS, as one
        refusal -- or $null (#249).
    .DESCRIPTION
        Many mutants run in each process: a worker is a pwsh process serving mutant after mutant. A module imported from the sandbox is unloaded before each
        mutant (see Get-PSMutationWarmPesterScript), which covers Import-Module with or without
        -Force and a module defining a class. Two things survive even that, measured rather than
        assumed:

        * `using module <path>` -- a test still saw the old module after Remove-Module, in a FRESH
          runspace, and after its own file was touched. Each worker caches the version it loads first,
          which is the original of its green check. Only a path is refused; a bare name loads an installed module,
          which no mutant changes.
        * a mutant inside an `Add-Type` call -- a compiled type cannot be compiled again in the
          process, so the mutant's Add-Type fails with "already exists" and the old type stays.
          StringLiteral reaches the source text of such a call, and other operators its other arguments.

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
    foreach ($file in [System.Collections.Generic.HashSet[string]][string[]]($MutateFiles + $TestFiles)) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        foreach ($f in (Get-PSMutationUsingModuleFault -Ast $ast -File $file -SandboxRoot $SandboxRoot)) { $found.Add($f) }
        $addType[$file] = @($ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and (Get-PSMutationCallName -Call $n) -eq 'Add-Type' }, $true))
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
        neither the sandbox nor the time limit is the cause on its own, and saying so would send the
        reader to the wrong place.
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
    $left = $Again ? (' It passed there before, so a test file may leave something behind that causes this, such as a ' +
        'process, a lock or a file -- this suite itself or another one.') : ''
    if ($Run.Result -eq 'TimedOut') {
        return "The unmutated covering suite did not finish within the per-mutant timeout of $TimeoutSeconds s: $where. Every mutant it covers would time out, and a timeout scores with the kills. When it is only slow here, raise timeoutFloorSeconds or timeoutFactor.$left"
    }
    if ($Run.Result -eq 'Crashed') {
        return "The unmutated covering suite ended the worker process running it: $where. Something in it calls [Environment]::Exit or overflows the stack, and every mutant it covers would be scored Killed by that rather than by a test.$left"
    }
    $failed = Get-PSMutationRunFailure -Run $Run
    if ($Again) {
        return ("The covering suite passed in a worker but fails when it runs again after the other covering suites, as it does between mutants: $where.$failed " +
            'Either a test file leaves something behind, such as a file, a lock or a static property of a .NET class -- this suite itself or another one -- ' +
            'or two suites need the same port or file at the same moment. ' +
            'Every mutant it covers would be scored Killed by that failure rather than by a test.')
    }
    return ("The covering suite passed the baseline but fails in a worker, which is where every mutant runs: $where.$failed " +
        'Both are clean runspaces, so it depends on something that differs between them -- most often the sandbox: ' +
        'a worker runs its own copy, so an absolute path into another copy, or a port or file another worker holds, ' +
        'fails there -- and every mutant it covers would be scored Killed by that failure rather than by a test.')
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
        # In a process for this run only, as the mutants of a class or enum will run.
        [switch]$OwnProcess
    )
    # Re-rooted into THIS worker's copy, as a mutant's tests are: the primary sandbox's files
    # would prove the primary copy green and say nothing about this one.
    $tests = [string[]]@($Suite | ForEach-Object {
            Get-PSMutationWorkerPath -Path $_ -SandboxRoot $SandboxRoot -WorkerRoot $WorkerRoot
        })
    # Every failing test is wanted here, not the first: this is a refusal the reader has to act
    # on, and it is paid once per run rather than once per mutant.
    $ps = Get-PSMutationSuiteShell -WorkerId $WorkerId -Tests $tests -SandboxRoot $WorkerRoot -RecordAllKillers -OwnProcess:$OwnProcess
    return [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = $ps; Async = $null; Clock = [System.Diagnostics.Stopwatch]::new(); Run = $null }
}

function Wait-PSMutationGreenJob {
    # Wait for all jobs of one round at once, each on its own clock, and fill in the Run of each: what it
    # said, or 'TimedOut', or 'Crashed' when its worker process died under it. One after another, the
    # time limits of hanging workers would add up. For a second at most each time, because a dead
    # process completes no handle.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]]$Job, [Parameter(Mandatory)] [int]$TimeoutSeconds)
    while ($open = @($Job | Where-Object { $null -eq $_.Run })) {
        [void][System.Threading.WaitHandle]::WaitAny([System.Threading.WaitHandle[]]@($open.Async.AsyncWaitHandle), [timespan]::FromSeconds(1))
        foreach ($o in $open) {
            Resume-PSMutationWorkerBreakpoint -WorkerId $o.WorkerId
            $state = Get-PSMutationJobState -Completed $o.Async.IsCompleted -Exited (Test-PSMutationWorkerExited -WorkerId $o.WorkerId) `
                -ElapsedSeconds $o.Clock.Elapsed.TotalSeconds -TimeoutSeconds $TimeoutSeconds
            if ($state -eq 'Running') { continue }
            $o.Run = $state -eq 'Complete' ? (Receive-PSMutationJob -Job $o) : (Stop-PSMutationJob -Job $o -Outcome ($state -eq 'Crashed' ? 'Crashed' : 'TimedOut'))
        }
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
        [switch]$OwnProcess,
        [switch]$Again
    )
    $w = 0
    $jobs = @(foreach ($s in $Suite) {
            New-PSMutationGreenJob -Suite $s -WorkerId $w -WorkerRoot $Root[$w] -SandboxRoot $SandboxRoot -OwnProcess:$OwnProcess
            $w++
        })
    foreach ($job in $jobs) {
        $job.Clock.Start()
        $job.Async = $job.Shell.BeginInvoke()
    }
    Wait-PSMutationGreenJob -Job $jobs -TimeoutSeconds $TimeoutSeconds
    $faults = foreach ($job in $jobs) {
        # Named as the report names files, relative to the source root: the sandbox is a temp
        # directory the reader has never seen, and which copy a worker ran the worker number says.
        $shown = [string[]]@(foreach ($path in $job.Suite) { ConvertFrom-PSMutationSandboxPath -Path $path -SandboxRoot $SandboxRoot })
        Get-PSMutationWorkerGreenFault -Run $job.Run -Suite $shown -WorkerId $job.WorkerId -TimeoutSeconds $TimeoutSeconds -Again:$Again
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
        The baseline runs each test file once, on its own: in a fresh runspace, and in only one process.
        A mutant runs its whole covering suite in the runspace of a worker that has served others, over that worker's own copy. A suite green in the first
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
        # The mutate files that define a class or enum, from Get-PSMutationTypeFile.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]]$TypeFile,
        # The extra sandboxes, as Invoke-PSMutationLoop takes them: worker 0 is the primary.
        [AllowEmptyCollection()] [string[]]$WorkerSandbox = @()
    )
    $roots = [string[]]@(@($SandboxRoot) + @($WorkerSandbox))
    $round = @{ Root = $roots; SandboxRoot = $SandboxRoot; TimeoutSeconds = $TimeoutSeconds }
    $suites = Get-PSMutationSuiteGroup -Candidates $Candidates -TestsByFile $TestsByFile -AllTests $AllTests
    # The suites that mutants of a class or enum run. Timed in a new process, as those run, where
    # nothing is compiled yet: a limit from a process that already ran them can be too short, and a
    # mutant that runs out of time counts as killed.
    $ofType = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($file in $TypeFile) {
        [void]$ofType.Add((Get-PSMutationCoveringSuite -File $file -TestsByFile $TestsByFile -AllTests $AllTests) -join "`n")
    }
    $bySuite = @{}
    foreach ($suite in $suites) {
        # Timed across ALL workers, so it is the slowest copy's time: the clock stops after the last
        # job. Measured under the same parallel load the mutants will run under, which is what makes
        # it the right basis for their deadlines.
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $fault = Invoke-PSMutationGreenRound @round -OwnProcess:$ofType.Contains($suite -join "`n") -Suite @(foreach ($r in $roots) { , $suite })
        if ($fault) { throw $fault }
        $bySuite[$suite -join "`n"] = $clock.Elapsed.TotalSeconds
    }
    $again = Get-PSMutationSlowestFirst -Suite $suites -SuiteSeconds $bySuite
    for ($i = 0; $i -lt $again.Count; $i += $roots.Count) {
        $fault = Invoke-PSMutationGreenRound @round -Again -Suite @($again | Select-Object -Skip $i -First $roots.Count)
        if ($fault) { throw $fault }
    }
    return Get-PSMutationFileSecond -Candidates $Candidates -TestsByFile $TestsByFile -AllTests $AllTests -SuiteSeconds $bySuite
}

function Get-PSMutationSlowestFirst {
    # The suites with the slowest first, so those of about the same length share a round and few workers wait. Pure.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'SuiteSeconds is used inside the sort key, which the analyzer does not track.')]
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # Each suite is a list of test files.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Suite,
        # The files of a suite, joined with a line break -> its seconds.
        [Parameter(Mandatory)] [hashtable]$SuiteSeconds
    )
    return , @($Suite | Sort-Object -Property { $SuiteSeconds[$_ -join "`n"] } -Descending)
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
