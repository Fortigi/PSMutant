<#
.SYNOPSIS
    Everything this module knows about Pester: which one is loaded, where it lives, and
    the contract a child runspace imports it under.

.DESCRIPTION
    This is the module's boundary with the one dependency it cannot abstract, and it is
    one file so that the answer to "which Pester" is given ONCE.

    Two callers need that answer and need the same one: the version guard, and the path
    handed to every child runspace. If they ever disagree the process validates one Pester
    and mutates under another -- and that failure is silent, not loud. A child runspace
    that dies on an assembly collision returns no verdict, and anything-but-Passed reads
    as a kill, so every mutant "dies" and the run reports a perfect, entirely fake 100%.
#>

$script:PSMutationPesterRequired = 'Pester 5.2.0 or later is required. Install-Module Pester -MinimumVersion 5.2.0 -Force -Scope CurrentUser'

function Get-PSMutationLoadedPester {
    <#
    .SYNOPSIS
        The Pester this process has already loaded, or $null if none is.
    .DESCRIPTION
        The single answer to "which Pester", because both callers below must reach the
        same one -- see this file's header for what divergence costs.
    .OUTPUTS
        [psmoduleinfo] the loaded module, or $null.
    #>
    [OutputType([psmoduleinfo])]
    [CmdletBinding()]
    param()
    # Highest wins: two Pester 5.x releases CAN coexist in one process (the dll guard
    # only rejects a LOWER loaded version), and the newer of them is the one whose
    # assembly is actually serving calls.
    return Get-Module Pester | Sort-Object Version -Descending | Select-Object -First 1
}

function Assert-PSMutationPester {
    <#
    .SYNOPSIS
        Make sure a usable Pester is available, WITHOUT pulling in a second one.
    .DESCRIPTION
        `Import-Module Pester -MinimumVersion 5.2.0` is not the no-op it looks like when
        a satisfying Pester is already loaded: PowerShell re-resolves the name against
        PSModulePath, picks the NEWEST version installed, and on a machine that has two
        it collides with the Pester.dll already in the process -- which is fatal, and
        happens before a single mutant runs.

        So an already-loaded Pester is checked and accepted as it is, and the import
        only happens when nothing is loaded at all. That is also what lets the module
        honour the >= 5.2.0 in its manifest: it runs under the caller's Pester rather
        than choosing one for them.

        THE FLOOR IS 5.2.0, AND THERE ARE TWO REASONS. The first is the one #161 found and it
        is the weaker of them, so read the second before trying to lower this.

        1. `New-PesterConfiguration` arrives in 5.2.0 -- measured, 5.0.0 and 5.1.0 do not export
           it. Under those, the command is not found, PowerShell autoloads `Pester` by NAME to
           the newest installed, and that collides with the Pester.dll already in the process.

           THIS ONE IS SOLVABLE and was tried: 5.0.0 has the `-Configuration` parameter and the
           `[PesterConfiguration]` TYPE, so only the cmdlet that builds one is missing.
           `[PesterConfiguration]::Default` works on every version in range and returns a fresh
           instance rather than a shared singleton. Swapping it in gets 5.0.0 past this point.

        2. `CodeCoverage.CommandsExecuted` comes back UNUSABLE on 5.0.0 and 5.1.0. Measured over
           the same fixture:

               5.0.0  CommandsExecuted=1, no properties at all, File=[] Line=[]
               5.1.0  CommandsExecuted=1, no properties at all, File=[] Line=[]
               5.2.0  CommandsExecuted=2, File=/.../calc.ps1 Line=1

           `coveredLinesOnly` reads File and Line from those objects, and no guard can conjure
           data that is not there. Degrading to "mutate everything" instead would silently
           change the mutant set and the score on those two versions -- the quiet difference
           this tool exists to find in other people's code.

        So the floor is 5.2.0 for reason 2, not reason 1, and a guard around the constructor
        buys nothing on its own.
    #>
    [CmdletBinding()]
    param()
    $loaded = Get-PSMutationLoadedPester
    if ($loaded) {
        if ($loaded.Version -lt [version]'5.2.0') { throw $script:PSMutationPesterRequired }
        return
    }
    if (-not (Get-Module Pester -ListAvailable | Where-Object Version -ge '5.2.0')) {
        throw $script:PSMutationPesterRequired
    }
    Import-Module Pester -MinimumVersion 5.2.0
}

function Get-PSMutationPesterPath {
    <#
    .SYNOPSIS
        File path of the Pester ALREADY LOADED in this process, so a child runspace can
        import that one by path instead of resolving the name for itself.
    .DESCRIPTION
        A fresh runspace resolves `Pester` by NAME against PSModulePath and gets the
        NEWEST version installed -- which is not necessarily the version this process
        already loaded. Assemblies are per-process, so when the two differ the child
        dies on "An incompatible version of the Pester.dll assembly is already loaded".
        A child that dies produces no verdict, and anything-but-Passed reads as a kill --
        so on any machine with two Pesters installed every mutant dies and the run reports
        a silent, entirely fake 100%. Receive-PSMutationJob throws rather than returning
        nothing for that reason.

        Importing by PATH is what makes the module version-agnostic in the way the
        manifest promises: whatever Pester >= 5 the consuming repo runs, the mutant
        runs under that same one.
    .OUTPUTS
        [string] path to the loaded Pester module file.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param()
    $loaded = Get-PSMutationLoadedPester
    if (-not $loaded) {
        throw 'Pester is not loaded in this session, so a mutant cannot be run against it.'
    }
    # The MANIFEST, not the .psm1 that Path names (#322). Imported by its .psm1, Pester loads as
    # version 0.0, and a test file that opens with `#Requires -Modules @{ ModuleName = 'Pester';
    # ModuleVersion = '5.0.0' }` -- 82 of one consumer's 85 -- then cannot run: the container fails,
    # and a mutant whose tests never ran was scored Killed. Measured: a mutant its tests do not
    # notice reported as killed, with no test named.
    $manifest = Join-Path $loaded.ModuleBase 'Pester.psd1'
    if (Test-Path -LiteralPath $manifest) { return $manifest }
    return $loaded.Path
}

function Get-PSMutationRunspaceError {
    # Whatever the child wrote to its error stream, as one line. Reported rather than
    # swallowed: without it a failed child is indistinguishable from a killed mutant.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Runspace)
    $messages = @($Runspace.Streams.Error | ForEach-Object { $_.Exception.Message })
    if (-not $messages) { return 'the child runspace reported no error' }
    return ($messages -join '; ')
}

function Test-PSMutationEscapedPath {
    # Whether any of these paths, escaped for Pester, names a file with a wildcard character in it.
    [OutputType([bool])]
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Path)
    foreach ($p in $Path) { if ([WildcardPattern]::Unescape($p) -ne $p) { return $true } }
    return $false
}

function Use-PSMutationLiteralBreakpoint {
    <#
    .SYNOPSIS
        Make one loaded Pester set its coverage breakpoints on the file it names.
    .DESCRIPTION
        Escaping CodeCoverage.Path is only half of it. Pester finds the file, then hands its plain
        path to Set-PSBreakpoint, whose -Script is a wildcard too: for a[1].ps1 the breakpoint lands
        in a1.ps1 or nowhere, with no error, and every line of the file reads as not run. Pester
        offers no setting for it, so the command it calls is replaced in its own table.

        THROWS when that table is not there, because the run would otherwise go on and drop every
        mutant of the file as uncovered. A Pester that has the table and does not use it is found
        afterwards, by the files in -Seen: see Assert-PSMutationLiteralBreakpoint.

        Its TEXT runs in the runspace the Pester was loaded into, so it may call nothing of this
        module, and that Pester is discarded with the runspace.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.PSModuleInfo]$Pester,
        # Gets the path of each file a breakpoint was set in.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]]$Seen
    )
    & $Pester {
        param($seen)
        if (-not $SafeCommands -or -not $SafeCommands['Set-PSBreakpoint']) {
            throw 'PSMutant cannot measure coverage of a file with a wildcard character in its name under this Pester. Rename the file, or set coveredLinesOnly to false.'
        }
        $script:PSMutationSeen = $seen
        $SafeCommands['Set-PSBreakpoint'] = {
            param([string]$Script)
            [void]$script:PSMutationSeen.Add($Script)
            Microsoft.PowerShell.Utility\Set-PSBreakpoint -Script ([WildcardPattern]::Escape($Script)) @args
        }
    } $Seen
}

function Assert-PSMutationLiteralBreakpoint {
    # Refuse a coverage result with a file that needed the command of Use-PSMutationLiteralBreakpoint and did
    # not get it. A Pester that sets its breakpoints another way leaves every line of such a file unread, and
    # its mutants would be dropped as uncovered.
    [OutputType([void])]
    [CmdletBinding()]
    param(
        # Pester's CodeCoverage result, $null for a run without coverage.
        [Parameter(Mandatory)] [AllowNull()] $Coverage,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]]$Seen
    )
    # From the commands Pester found, so a file without any is no fault.
    foreach ($c in @($Coverage.CommandsExecuted) + @($Coverage.CommandsMissed)) {
        if (-not $c -or $Seen.Contains($c.File) -or [WildcardPattern]::Escape($c.File) -eq $c.File) { continue }
        throw ("PSMutant cannot measure coverage of '$($c.File)' under this Pester, because its name holds a wildcard " +
            'character. Rename the file, set coveredLinesOnly to false, or use an older Pester.')
    }
}

function Invoke-PSMutationIsolatedPester {
    <#
    .SYNOPSIS
        Invoke-Pester in a runspace of its own, with nothing of this module on the call stack (#322).
    .DESCRIPTION
        Called in place, a suite runs inside PSMutant's stack, and two things reach it that the
        consumer's own CI never shows it. A mock made without -ModuleName belongs to whoever called
        Invoke-Pester -- this module -- so `Mock Write-Host -ModuleName $null` captured nothing. And a
        variable a test does not define is looked up through every caller: a parameter filter reading
        `$ConfigFile` for a parameter its call never bound found Invoke-PSMutation's own -ConfigFile.
        Measured on a real suite: green under Pester, refused here, with the tests blamed.

        A fresh runspace is where a mutant already runs, so the baseline and the mutants see the
        suite under the same conditions. It starts at the caller's location, imports the Pester this
        process loaded by path (see Get-PSMutationPesterPath), and is disposed afterwards. In this
        process rather than another, so the result -- coverage included -- comes back as the object.
    .OUTPUTS
        Pester's result object.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Configuration)
    $rs = [runspacefactory]::CreateRunspace()
    $shell = [PowerShell]::Create()
    try {
        $rs.Open()
        $shell.Runspace = $rs
        [void]$shell.AddScript('param($pester, $cwd, $configuration, $literal, $seen) Set-Location -LiteralPath $cwd; $module = Import-Module $pester -Force -PassThru -ErrorAction Stop; if ($literal) { & ([scriptblock]::Create($literal)) -Pester $module -Seen $seen }; Invoke-Pester -Configuration $configuration').
            AddParameter('pester', (Get-PSMutationPesterPath)).AddParameter('cwd', (Get-Location -PSProvider FileSystem).ProviderPath).
            AddParameter('configuration', $Configuration)
        # Only for a path that needs it: this reaches inside Pester, and no other run should depend on that.
        $literal = Test-PSMutationEscapedPath -Path $Configuration.CodeCoverage.Path.Value
        $seen = [System.Collections.Generic.HashSet[string]]::new()
        if ($literal) {
            [void]$shell.AddParameter('literal', ${function:Use-PSMutationLiteralBreakpoint}.ToString()).AddParameter('seen', $seen)
        }
        $result = $shell.Invoke() | Select-Object -Last 1
        # Thrown rather than handed on: a missing result read as a red suite would send the reader to
        # tests that never ran.
        if ($null -eq $result) { throw "Pester returned no result: $(Get-PSMutationRunspaceError -Runspace $shell)" }
        if ($literal) { Assert-PSMutationLiteralBreakpoint -Coverage $result.CodeCoverage -Seen $seen }
        return $result
    }
    finally { $shell.Dispose(); $rs.Dispose() }
}

# --- WARM RUNSPACE POOL ---------------------------------------------------------------------
# One runspace PER WORKER, Pester imported into each once, reused across mutants.
#
# Measured on PSComplexity as the target: a fresh runspace plus Import-Module Pester costs about
# 396 ms, paid on EVERY mutant -- 219s of an 801s run, 27%, spent re-importing a module that does
# not change. Reused, the same call costs about 28 ms.
#
# Correctness rests on the child re-reading the mutated file each time, which it already does: the
# covering suite dot-sources the source under test, so nothing about the mutant is cached in the
# runspace. What COULD leak is state a suite leaves behind, which is why a runspace is recycled
# on a fixed interval and unconditionally after a timeout -- Stop() leaves a runspace unusable.
#
# KEYED BY WORKER, and that is what parallel evaluation needed from this file. A singleton would
# hand the same [PowerShell] instance to two workers at once, and a second BeginInvoke on a busy
# instance throws -- so the failure would not be a subtle wrong answer, but it would be a run that
# dies at random depending on scheduling. Each worker owns a runspace and nothing else touches it,
# which is also what makes the per-worker recycle and the post-timeout discard mean the same thing
# they meant when there was one.
$script:PSMutationWarmRunspace = @{}
$script:PSMutationWarmShell = @{}
$script:PSMutationWarmUses = @{}

# --- WORKER PROCESSES (#256) ----------------------------------------------------------------
# With more than one worker, each worker's runspace lives in a pwsh process of its own. Runspaces
# in one process share its GC heap and stop scaling: measured on PSComplexity's own suites, runspace
# workers were no faster at 16 than at 4, and process workers were 2.3x faster than runspaces at
# 16, with equal times at one worker. A process also gives each worker its own environment block
# and its own $PID, which removes both documented parallel-safety hazards.
#
# worker id -> what Start-PSMutationWorkerProcess returned; absent for an in-process
# runspace. A runspace in another process cannot be trusted to notice that its process died -- measured on Windows and Linux for the stdio transport before #309: killed, or ended by
# [Environment]::Exit, the pipeline stayed Running and disposing the runspace hung -- so the runner
# watches the process itself, and a dead or killed worker is released through this entry alone,
# by Close-PSMutationWorkerProcess, which ends the process and returns at once.
$script:PSMutationWarmProcess = @{}

# Runspaces taken out of the pool after a timeout, whose stop has been REQUESTED and may not have
# finished (#250). PowerShell's Stop() is synchronous and waits for a blocking .NET call to
# return -- measured: 7.4s for an 8s Thread.Sleep -- and the scheduler is single-threaded, so
# every worker stalled for it. BeginStop returns at once; the runspace waits here until its stop
# completes, and is disposed then. The runspace of a worker process that was ended waits here too,
# with no stop, until it knows that its process is gone.
$script:PSMutationRetiredRunspace = [System.Collections.Generic.List[object]]::new()

# How many mutants one runspace serves before it is rebuilt. Bounds any state a covering suite
# leaves behind: the saving is already 93% of the floor at this interval, so a larger number buys
# almost nothing and widens the window in which a leak could go unnoticed.
$script:PSMutationWarmRunspaceLifetime = 50

# The same bound for a worker PROCESS (#256), set by the same rule and so a different number. A new
# process compiles Pester and the code under test afresh, which a runspace in this process does not:
# measured against PSComplexity's whole config on four cores, renewing every fifty mutants cost about
# 12 worker-seconds a renewal -- 65% more CPU and 3% slower than runspace workers, where without
# renewal the same run was 28% faster with the same CPU. At 500 the renewal is about 4% of what a
# mutant costs there, back inside the 93% this interval was chosen for.
$script:PSMutationWarmProcessLifetime = 500

function Remove-PSMutationShell {
    # Release a shell and its runspace: at once in this process, and parked for a worker PROCESS.
    #
    # Disposing the runspace of a process asks that process to close it, and waits without a limit for the
    # answer. On 7.0 and 7.1 the answer can stay away while the process runs, and the whole run hangs. So
    # the caller ends the process, and Clear-PSMutationRetiredRunspace disposes the runspace once it has
    # noticed. Never disposed, each one keeps threads and handles in this process for as long as it lives.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Releases a runspace this module opened; there is no system state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [powershell]$Shell, [Parameter(Mandatory)] [runspace]$Runspace, [switch]$Process)
    if ($Process) {
        $script:PSMutationRetiredRunspace.Add([pscustomobject]@{ Shell = $Shell; Runspace = $Runspace; Stop = $null })
        return
    }
    $Shell.Dispose()
    $Runspace.Dispose()
}

function Close-PSMutationWarmRunspace {
    # Release ONE worker's warm runspace, if it has one. Safe to call when it does not.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Disposes an in-process runspace; there is no system state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    # ONE guard for both, because the two are always set together and always cleared together --
    # Get-PSMutationWarmShell assigns them in the same breath and nothing else touches either.
    # Written as two guards they imply a state where one exists without the other, which cannot
    # happen, and the mutation gate proved the cost of pretending otherwise: forcing either guard
    # false left the OTHER object disposed, so a test asking whether the shell still works threw
    # anyway and both mutants survived. One guard is both simpler and observable.
    if ($script:PSMutationWarmShell.ContainsKey($WorkerId)) {
        Remove-PSMutationShell -Shell $script:PSMutationWarmShell[$WorkerId] -Runspace $script:PSMutationWarmRunspace[$WorkerId] `
            -Process:($script:PSMutationWarmProcess.ContainsKey($WorkerId))
    }
    # Removed rather than set to $null. A key whose value is $null still answers ContainsKey, so
    # the guard above would fire on the next close and dispose $null -- and Get-PSMutationWarmShell
    # would hand back nothing while believing it had a shell.
    $script:PSMutationWarmShell.Remove($WorkerId)
    $script:PSMutationWarmRunspace.Remove($WorkerId)
    $script:PSMutationWarmUses.Remove($WorkerId)
    Close-PSMutationWorkerProcess -WorkerId $WorkerId
}

function Close-PSMutationWorkerProcess {
    # End ONE worker's process, if it has one, at once: a clean close, a timeout and a crash alike.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Ends a worker process this module started; there is no user state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    if (-not $script:PSMutationWarmProcess.ContainsKey($WorkerId)) { return }
    $worker = $script:PSMutationWarmProcess[$WorkerId]
    $script:PSMutationWarmProcess.Remove($WorkerId)
    # Ended, not asked to end: a worker stuck in a blocking call does not answer a request.
    #
    # Handed over as the array the parameter takes. From a single process PowerShell first makes a text,
    # and on 7.0 and 7.1 that throws for a process that has ended, so a mutant that ends its worker would
    # stop the whole run.
    Stop-Process -InputObject ([System.Diagnostics.Process[]]$worker.Process) -Force -ErrorAction Ignore
    # Closed first, because Windows does not remove a folder with an open file in it.
    $worker.ErrorFile.Dispose()
    # As a sandbox is removed, because the tests' temp folder is in it: a link that a test left there may
    # lead to the user's own files. Not waited for: on Windows a process that is ending can still have files
    # open there, so what stays is tried again at the end of the run.
    Remove-PSMutationSandbox -SandboxRoot $worker.Directory
}

function Resume-PSMutationWorkerBreakpoint {
    # Continue a worker PROCESS stopped at a breakpoint, as a runspace in this process does on its
    # own: with no debugger attached, a breakpoint there runs on. Nothing for any other worker.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Resumes a worker process this module owns; there is no user state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    # No guard on the kind of worker: an in-process runspace never stops at a breakpoint, a worker
    # that is not there has no debugger, and a dead process answers at once -- the self-mutation
    # gate showed a guard here changed nothing. Asked, because resuming a debugger that is not
    # stopped THROWS (measured).
    $debugger = $script:PSMutationWarmRunspace[$WorkerId].Debugger
    if ($debugger.InBreakpoint) { $debugger.SetDebuggerAction([System.Management.Automation.DebuggerResumeAction]::Continue) }
}

function Test-PSMutationWorkerExited {
    # True when this worker runs in a process and that process has ended -- crashed, or killed.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    return $script:PSMutationWarmProcess.ContainsKey($WorkerId) -and $script:PSMutationWarmProcess[$WorkerId].Process.HasExited
}

function Stop-PSMutationWarmRunspace {
    # Retire ONE worker's runspace without waiting for it to stop (#250). The worker's next shell is
    # a fresh one, exactly as after a synchronous stop; only the waiting is gone.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Stops an in-process runspace; there is no system state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    if (-not $script:PSMutationWarmShell.ContainsKey($WorkerId)) { return }
    # A worker PROCESS is ended outright: killing it stops even a blocking .NET call, which a stop
    # request cannot, and closing it does not wait either.
    if ($script:PSMutationWarmProcess.ContainsKey($WorkerId)) {
        Close-PSMutationWarmRunspace -WorkerId $WorkerId
        return
    }
    $shell = $script:PSMutationWarmShell[$WorkerId]
    $script:PSMutationRetiredRunspace.Add([pscustomobject]@{
            Shell = $shell; Runspace = $script:PSMutationWarmRunspace[$WorkerId]
            Stop = $shell.BeginStop($null, $null)
        })
    # Removed, not closed: closing disposes, and disposing a running shell waits for it -- the
    # very wait this exists to avoid.
    $script:PSMutationWarmShell.Remove($WorkerId)
    $script:PSMutationWarmRunspace.Remove($WorkerId)
    $script:PSMutationWarmUses.Remove($WorkerId)
}

function Clear-PSMutationRetiredRunspace {
    # Dispose every retired runspace whose stop has finished, or whose process it knows to be gone;
    # leave the rest. A runspace that has not noticed the end of its process yet would wait for it
    # forever. One still stuck in a blocking call is left for the process to reclaim when the call
    # returns, rather than making anyone wait for it -- which is the whole point of retiring it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Disposes in-process runspaces; there is no system state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param()
    foreach ($r in @($script:PSMutationRetiredRunspace)) {
        $ready = $r.Stop ? $r.Stop.IsCompleted : "$($r.Runspace.RunspaceStateInfo.State)" -eq 'Broken'
        if (-not $ready) { continue }
        $r.Shell.Dispose()
        $r.Runspace.Dispose()
        [void]$script:PSMutationRetiredRunspace.Remove($r)
    }
}

function Close-PSMutationWarmRunspacePool {
    # Dispose every worker's warm runspace. The run's exit path, so a long-lived host does not
    # keep a Pester-loaded runspace per completed run -- once per WORKER now, which is the whole
    # reason this is not just the singleton's close under a new name.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Disposes in-process runspaces; there is no system state to confirm.')]
    [OutputType([void])]
    [CmdletBinding()]
    param()
    # Snapshotted with @(), because Close-PSMutationWarmRunspace removes the key it is given and
    # a hashtable being enumerated cannot be modified -- iterating .Keys directly throws on the
    # second worker, which is a failure that only appears once somebody runs in parallel.
    foreach ($id in @($script:PSMutationWarmShell.Keys)) { Close-PSMutationWarmRunspace -WorkerId $id }
    Clear-PSMutationRetiredRunspace
}

function Test-PSMutationWarmShellUsable {
    # Whether a worker's shell can serve another run: only where it lives where it was asked for -- a
    # run cannot be handed the other kind -- never once its process has died, because its runspace
    # would wait on it forever, and never after a run that was to have the process for itself.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId, [switch]$Process, [switch]$Keep)
    if (-not $script:PSMutationWarmShell.ContainsKey($WorkerId)) { return $false }
    $lifetime = $Process ? $script:PSMutationWarmProcessLifetime : $script:PSMutationWarmRunspaceLifetime
    $uses = $script:PSMutationWarmUses[$WorkerId]
    return $uses -ge 0 -and ($Keep -or $uses -lt $lifetime) -and
        $script:PSMutationWarmProcess.ContainsKey($WorkerId) -eq [bool]$Process -and
        -not (Test-PSMutationWorkerExited -WorkerId $WorkerId)
}

function Get-PSMutationWarmShell {
    # A PowerShell instance on a runspace that already has Pester loaded, belonging to one worker.
    [OutputType([powershell])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$WorkerId,
        # In a pwsh process of its own rather than in this one (#256).
        [switch]$Process,
        # Not renewed for its number of uses. For a worker in which mutants wait for a check: what they
        # left behind would go with it, and the check would pass without having looked at it.
        [switch]$Keep,
        # In a process that ran nothing before and is not used again, for a mutant in a class or enum.
        #
        # PowerShell keeps the types a script text was bound to for the life of the process, and also
        # the type each name was found as under a set of `using namespace` lines. In a process that has
        # seen the original class, the tests and the scripts they call can go on using that one. The
        # mutant then survives tests that catch it. Or an object of the new class is refused where the
        # old one is asked for, and it counts as killed though nobody checks it. Changing the text of
        # those scripts for each mutant reaches the first cause only.
        [switch]$OwnProcess
    )
    $Process = $Process -or $OwnProcess
    # Opportunistic: a retired runspace whose stop has since finished is disposed here, so a long
    # run with many timeouts does not hold them all until the end.
    Clear-PSMutationRetiredRunspace
    if (-not $OwnProcess -and (Test-PSMutationWarmShellUsable -WorkerId $WorkerId -Process:$Process -Keep:$Keep)) {
        $script:PSMutationWarmUses[$WorkerId]++
        return $script:PSMutationWarmShell[$WorkerId]
    }
    Close-PSMutationWarmRunspace -WorkerId $WorkerId
    # A worker PROCESS can fail its start by accident: its runspace can fail to open, whether the
    # process ended or lives on without answering, it can open without a debugger, or the process
    # can end before its shell is ready. That is never the mutant's doing -- the mutant is written
    # only after this returns -- so another process is started, a few times. A start that fails
    # while its process lives for any other reason, such as an import of Pester that fails, fails
    # the same way in a new process, and is thrown at once.
    for ($attempt = 1; ; $attempt++) {
        try { $shell = New-PSMutationWarmShell -WorkerId $WorkerId -Process:$Process; break }
        catch {
            $ended = Test-PSMutationWorkerEnded -WorkerId $WorkerId
            $accident = $ended -or $_.FullyQualifiedErrorId -match '^PSMutationWorker(NotOpened|NoDebugger)'
            # Read before the close, which removes the worker's files.
            $fault = "$($_.Exception.Message) $(Get-PSMutationWorkerEndText -WorkerId $WorkerId -Ended $ended)"
            Close-PSMutationWorkerProcess -WorkerId $WorkerId
            if (-not $accident) { throw }
            if ($attempt -ge $script:PSMutationWorkerStartAttempts) {
                throw "Worker $WorkerId could not start $attempt times in a row: $fault"
            }
            # Said, not swallowed: a machine that keeps losing workers makes a run slow long before
            # it stops one. The warning stream, so -Quiet does not hide it.
            Write-Warning "Worker $WorkerId did not start, so another process is started: $fault"
        }
    }
    $script:PSMutationWarmRunspace[$WorkerId] = $shell.Runspace
    $script:PSMutationWarmShell[$WorkerId] = $shell
    # Below zero is never used again, whatever -Keep asks.
    $script:PSMutationWarmUses[$WorkerId] = $OwnProcess ? -1 : 1
    return $shell
}

# How many processes one worker starts in a row, each of whose starts fails by accident, before the
# run stops. One such start is an accident of the machine; three in a row are a fault.
$script:PSMutationWorkerStartAttempts = 3

# How long a worker process whose start failed is given to end, before the failure is called the
# start's own. A process that is ending closes its pipe before it counts as exited, and the
# runspace sees the closed pipe first.
$script:PSMutationWorkerEndWaitMs = 2000

function Get-PSMutationWorkerEndText {
    # What became of the process of a worker that did not start: still running, or its exit code
    # and what it wrote to its error stream. The runspace's own error is the same text for every
    # cause, so without this a worker that dies at each start leaves nothing to diagnose it by.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId, [Parameter(Mandatory)] [bool]$Ended)
    if (-not $Ended) { return 'Its process was still running.' }
    $worker = $script:PSMutationWarmProcess[$WorkerId]
    # Its last words are often the only cause given, and they may still be on their way to the file. Not
    # without a limit: a process that a test started can hold the stream open.
    $complete = $worker.ErrorCopy.Wait($script:PSMutationWorkerEndWaitMs)
    $worker.ErrorFile.Flush()
    $wrote = Get-Content -LiteralPath (Join-Path $worker.Directory 'stderr') -Raw -ErrorAction Ignore
    return "Its process had ended with exit code $($worker.Process.ExitCode) and wrote$($complete ? '' : ' so far'): $($wrote ? $wrote.Trim() : 'nothing')"
}

function Test-PSMutationWorkerEnded {
    # True when this worker runs in a process that has ended, or that ends within a moment.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    return $script:PSMutationWarmProcess.ContainsKey($WorkerId) -and
        $script:PSMutationWarmProcess[$WorkerId].Process.WaitForExit($script:PSMutationWorkerEndWaitMs)
}

function New-PSMutationWarmShell {
    # One attempt at a worker's shell, with Pester imported. On a throw, the caller ends the
    # worker's process.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Opens a runspace for a worker this module owns; there is no user state to confirm.')]
    [OutputType([powershell])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId, [switch]$Process)
    $rs = New-PSMutationWorkerRunspace -WorkerId $WorkerId -Process:$Process
    # Named, so the caller can tell it from an import that fails. A worker that does not answer in
    # time throws here exactly as one that ended does -- the same message -- while its process lives.
    try { $rs.Open() }
    catch {
        # Released here, because the caller never sees it: it would keep its threads for as long as this process.
        Remove-PSMutationShell -Shell ([powershell]::Create()) -Runspace $rs -Process:$Process
        throw [System.Management.Automation.ErrorRecord]::new($_.Exception, 'PSMutationWorkerNotOpened',
            [System.Management.Automation.ErrorCategory]::OpenError, $WorkerId)
    }
    # A worker process refuses Set-PSBreakpoint until its client says it can debug it -- measured:
    # "remote debugging is not supported by the current host" -- so Pester's breakpoint coverage,
    # and any suite that traces with a breakpoint action, failed in a worker and passed in this
    # process. RemoteScript allows them. A breakpoint that STOPS then waits for the client, where
    # in-process it runs on; Resume-PSMutationWorkerBreakpoint resumes it.
    if ($Process) {
        # The client makes the debugger of a remote runspace once, when the runspace opens, from the
        # application private data that the worker sent. That data can arrive after the message
        # that opens the runspace -- PowerShell 7.6 reads it there without waiting -- and a worker
        # that ends early sends none; either way the runspace never gets a debugger, also while its
        # process lives. Measured on a CI run with four workers: the process lived on.
        $debugger = $rs.Debugger
        if ($null -eq $debugger) {
            Remove-PSMutationShell -Shell ([powershell]::Create()) -Runspace $rs -Process
            throw [System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new('The worker process opened its runspace without a debugger.'),
                'PSMutationWorkerNoDebugger', [System.Management.Automation.ErrorCategory]::ResourceUnavailable, $WorkerId)
        }
        $debugger.SetDebugMode([System.Management.Automation.DebugModes]::RemoteScript)
    }
    $shell = [PowerShell]::Create()
    $shell.Runspace = $rs
    # Started where an in-process runspace starts: the process's current directory. A worker
    # process starts in the user's home instead, measured, and a suite reading a relative path
    # would read it from there.
    [void]$shell.AddScript('param($pester, $cwd) Set-Location -LiteralPath $cwd; Import-Module $pester -Force -ErrorAction Stop').
        AddParameter('pester', (Get-PSMutationPesterPath)).AddParameter('cwd', [System.Environment]::CurrentDirectory)
    # Caught and re-thrown with context, not swallowed. The child's -ErrorAction Stop makes a
    # failed import TERMINATING, so this arrives as an exception from Invoke() rather than on the
    # error stream -- which is why there is no HadErrors check beside it: with the import
    # terminating, that branch could never fire, and a branch that cannot fire looks exactly like
    # one that keeps passing.
    #
    # The runspace is released before rethrowing so a failed warm-up cannot be handed to the next
    # caller. A shell without Pester would run every covering suite into a command-not-found and
    # report no verdict, which the verdict reader treats as a KILL -- the same shape as the version
    # collision this file exists to prevent.
    try { $null = $shell.Invoke() }
    catch {
        Remove-PSMutationShell -Shell $shell -Runspace $rs -Process:$Process
        throw "Could not import Pester into the mutant runspace: $($_.Exception.Message)"
    }
    $shell.Commands.Clear()
    return $shell
}

function New-PSMutationWorkerRunspace {
    # An unopened runspace for one worker: in this process, or in a pwsh process of its own (#256),
    # which is recorded so the runner can watch it and end it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts a worker process this module owns and ends; there is no user state to confirm.')]
    [OutputType([runspace])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId, [switch]$Process)
    if (-not $Process) { return [runspacefactory]::CreateRunspace() }
    # Reached over a NAMED PIPE, not over the process's standard streams (#309). A
    # PowerShellProcessInstance makes the worker's standard input and output the remoting channel,
    # and its standard error an error of the runspace; a child process the code under test starts
    # without redirecting a stream inherits it, and then reads the channel (the mutant hangs) or
    # writes into it (the runspace breaks and the run stops). Measured on 0.9.0: Git for Windows
    # reads its input on a missing object. Over a pipe the streams carry nothing that
    # anybody waits for, so a child inherits an empty input and outputs that go nowhere, as a child
    # of a service does. Public PowerShell API only: -CustomPipeName and NamedPipeConnectionInfo are
    # what Enter-PSHostProcess uses, on every supported version from 7.0.
    $worker = Start-PSMutationWorkerProcess -WorkerId $WorkerId
    $script:PSMutationWarmProcess[$WorkerId] = $worker
    $info = [System.Management.Automation.Runspaces.NamedPipeConnectionInfo]::new($worker.PipeName)
    # The pipe exists once the process has started, which takes about a second; Open waits for it
    # this long before it gives up.
    $info.OpenTimeout = $script:PSMutationWorkerOpenTimeoutMs
    return [runspacefactory]::CreateRunspace($info, $null,
        [System.Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles())
}

# How long a worker process may take to open its pipe. A cold pwsh starts in one to two seconds;
# a loaded CI machine starting several at once can take several times that.
$script:PSMutationWorkerOpenTimeoutMs = 60000


function Get-PSMutationWorkerEnvironment {
    # The environment variables a worker process starts with, beside those of this process: name -> value.
    #
    # Its temp folder is its own. Shared, a file at a fixed name there that a test in one worker has for a
    # moment fails a test in another, and that mutant counts as killed. Given at the start and not set later:
    # on Unix .NET reads the folder of named pipes once, so a process that got it later could not reach the
    # pipe of one it starts, and PowerShell makes its Temp: drive when a runspace opens.
    #
    # Without PowerShell's startup profile, a file in the user's cache that every pwsh reads
    # and rewrites in place. On Linux a damaged one aborts each new process while it starts --
    # measured: an assembly name cut short in it gives exit code 134 -- so starting another worker
    # cannot help. .NET leaves the profile alone on a machine with fewer processors than this
    # setting, a hexadecimal number. Both spellings: .NET Core 3.1 and 5 (PowerShell 7.0 and 7.1)
    # know only COMPlus_, and a DOTNET_ value of the user's own wins over it from .NET 6.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Temp,
        # Elsewhere TMPDIR names the temp folder, set or not. A parameter, so a test can ask for both.
        [bool]$OnWindows = $IsWindows
    )
    $variables = @{ COMPlus_MultiCoreJitMinNumCpus = 'FFFF'; DOTNET_MultiCoreJitMinNumCpus = 'FFFF' }
    if (-not $OnWindows) { $variables['TMPDIR'] = $Temp }
    # A name that is not set stays that way, or a test that asks for it finds another machine.
    foreach ($name in 'TMPDIR', 'TMP', 'TEMP') {
        if ([System.Environment]::GetEnvironmentVariable($name)) { $variables[$name] = $Temp }
    }
    return $variables
}

function Get-PSMutationPipeAddress {
    # What this process asks for to reach the pipe -Name of a process whose temp folder is -Temp. On Unix a
    # whole path: a pipe is a file in the temp folder there, and .NET looks in that of the process that asks.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name, [Parameter(Mandatory)] [string]$Temp, [bool]$OnWindows = $IsWindows)
    if ($OnWindows) { return $Name }
    return Join-Path $Temp "CoreFxPipe_$Name"
}

function Start-PSMutationStreamCopy {
    # Copy a stream to another until it ends, on a thread of its own. Returns the task.
    #
    # Not CopyToAsync: on Windows that holds a thread of the pool for as long as a worker lives, and the pool
    # grows by about one thread a second. With a few workers everything else that needs one then waits.
    # The call is compiled from an expression, because a script block cannot run on a thread without a runspace.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Reads the output of a process this module started; there is no user state to confirm.')]
    [OutputType([System.Threading.Tasks.Task])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.IO.Stream]$From, [Parameter(Mandatory)] [System.IO.Stream]$To)
    $copyTo = [System.IO.Stream].GetMethod('CopyTo', [type[]]@([System.IO.Stream]))
    $call = [System.Linq.Expressions.Expression]::Call([System.Linq.Expressions.Expression]::Constant($From), $copyTo,
        [System.Linq.Expressions.Expression[]]@([System.Linq.Expressions.Expression]::Constant($To)))
    return [System.Threading.Tasks.Task]::Factory.StartNew(
        [System.Linq.Expressions.Expression]::Lambda([System.Action], $call).Compile(),
        [System.Threading.CancellationToken]::None, [System.Threading.Tasks.TaskCreationOptions]::LongRunning,
        [System.Threading.Tasks.TaskScheduler]::Default)
}

function Start-PSMutationWorkerProcess {
    <#
    .SYNOPSIS
        Start one worker's pwsh process, serving a runspace on a named pipe of its own (#309).
    .DESCRIPTION
        Its standard input is empty, its output is thrown away and its errors go to a file, in a directory
        of its own that Close-PSMutationWorkerProcess removes. The temp folder of its tests is in there too.
        The process ends by itself once the process that started it is gone, so a run that is killed does
        not leave its workers behind.

        The pipe name is unique to this start. It is short, and so is the name of the temp folder, because
        on Unix the pipe is a socket file in that folder and its path has a length limit (104 bytes on
        macOS, where the user's temp folder takes about half).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts a worker process this module owns and ends; there is no user state to confirm.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$WorkerId)
    # Random, so a renewed worker never meets the pipe of the one it replaces.
    $pipe = '{0:x8}' -f (Get-Random)
    $name = "psmut-worker-$PID-$WorkerId-$pipe"
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) $name
    $temp = Join-Path $dir 't'
    $null = New-Item -ItemType Directory -Path $dir, $temp -ErrorAction Stop
    # The pwsh running this one, so the same PowerShell version -- and not this process's own path,
    # which is dotnet when PowerShell runs as a dotnet tool. Looked up, because only PowerShell adds the
    # .exe on Windows, and one name for every platform leaves no branch that only one CI leg could judge.
    $pwsh = $ExecutionContext.InvokeCommand.GetCommand((Join-Path $PSHOME 'pwsh'), 'Application').Source
    $start = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
    # HasExited, because 7.0 and 7.1 on Windows also return a process that has ended, for as long as anything
    # holds a handle to it. The worker of a killed run holds one itself, and would never end.
    $watch = "while (Get-Process -Id $PID -ErrorAction Ignore | Where-Object { -not `$_.HasExited }) { Start-Sleep -Seconds 1 }"
    foreach ($argument in '-NoLogo', '-NoProfile', '-NonInteractive', '-CustomPipeName', $pipe, '-Command', $watch) {
        $start.ArgumentList.Add($argument)
    }
    $start.WorkingDirectory = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
    # Given to the new process only. Set in this process and put back, a run beside this one in the same
    # process takes the worker's folder for the user's, and leaves TEMP naming a folder that is gone.
    # Start-Process can give them so only from PowerShell 7.4.
    $variables = Get-PSMutationWorkerEnvironment -Temp $temp
    foreach ($setting in $variables.Keys) { $start.Environment[$setting] = $variables[$setting] }
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($start)
    $proc.StandardInput.Close()
    # Readable while it is open, for the message about a worker that ended.
    $errorFile = [System.IO.File]::Open((Join-Path $dir 'stderr'), [System.IO.FileMode]::CreateNew,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    # Both are read all the time, or a worker that writes much stops until somebody does.
    $null = Start-PSMutationStreamCopy -From $proc.StandardOutput.BaseStream -To ([System.IO.Stream]::Null)
    $errorCopy = Start-PSMutationStreamCopy -From $proc.StandardError.BaseStream -To $errorFile
    return [pscustomobject]@{
        Process = $proc; PipeName = (Get-PSMutationPipeAddress -Name $pipe -Temp $temp); Directory = $dir; Temp = $temp
        ErrorFile = $errorFile; ErrorCopy = $errorCopy
    }
}

function Get-PSMutationWarmPesterScript {
    <#
    .SYNOPSIS
        The child body a mutant runs, WITHOUT the import -- the warm runspace already has Pester.
    .DESCRIPTION
        Two things in it are load-bearing.

        SkipRemainingOnFailure stops the suite at the first failing test. A mutant only ever asks
        one question -- does ANY test notice -- and once one has, every test after it is work whose
        outcome cannot change the verdict. Measured against a killed mutant in this repo's sibling:
        a 2.03s covering suite finishes in 0.34s, 83% less, with the run result identical. A
        SURVIVOR is unaffected by construction: nothing fails, so nothing is skipped, and the whole
        suite runs exactly as before.

        It is set only when the loaded Pester HAS it. `SkipRemainingOnFailure` arrived in **Pester
        5.3.0** (2021-08-17) -- measured, not looked up: 5.2.0 does not carry the property and 5.3.0
        does. So the guard exists for **Pester 5.2.x** and nothing else; from 5.3.0 onward
        every consumer takes the fast path whatever their version.

        That window is narrow and old, and the guard is kept anyway because this module promises to
        run under whatever Pester >= 5.2.0 the consumer already has. Assigning a property that does
        not exist would fail the whole run for a speed optimisation, which is a bad trade in the
        direction that matters: the point of the promise is that PSMutant bends to the consumer's
        Pester rather than the other way round.

        Detected rather than version-compared, because the question is whether this Pester supports
        the property, not what it is called.
    .OUTPUTS
        [string] the script text.
    #>
    [OutputType([scriptblock])]
    [CmdletBinding()]
    param()
    # A SCRIPTBLOCK, not a here-string, and the difference is that this is real code rather than
    # text that happens to look like it. Every mutant verdict in every run passes through these
    # lines, and as a string nothing ever examined them: PSScriptAnalyzer sees a string literal,
    # the parser sees nothing until AddScript at runtime, and a test can only string-match. A typo
    # here failed no lint, no parse and no test, and surfaced on a consumer's machine mid-run as
    # "the covering tests produced no result" -- a message pointing at the mutant rather than at
    # this. The version-resolution bug that produced #16 lived in this script's predecessor.
    #
    # Written this way the parser checks it when this file is dot-sourced, the analyzer lints it,
    # and tests/Pester.Tests.ps1 asserts that it parses.
    #
    # The early-stop decision moved INSIDE the block for the same reason. It was briefly a line
    # the caller concatenated in or left out, which made the thing handed to the runspace
    # assembled text again -- one conditional away from the problem this fixes. It is now a
    # parameter the child reads, so there is exactly one script and it is always the same one.
    $sb = ${function:Invoke-PSMutationChild}
    # Returned as a SCRIPTBLOCK; the runner stringifies at the boundary where the runspace needs
    # text. Handing back .ToString() here looked equivalent and is not: a caller can only get the
    # code back by re-creating it, and a re-created block has no file association, so nothing it
    # executes is attributed to these lines. Coverage sat at 98.95% with the body untested
    # precisely because the only way to run it was through a copy.
    return $sb
}

function Invoke-PSMutationChild {
    # The body a mutant runs in a worker runspace. Its TEXT is what runs there:
    # Get-PSMutationWarmPesterScript hands this function's own scriptblock to the runner, which
    # stringifies it at the boundary. A function rather than a block inside one, so it is measured,
    # linted and tested as the unit it is.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        $tests, $recordAllKillers, [string]$sandboxRoot
    )
    # Where the Pester comes from that this run gets. Asked again at the end: a mutant can remove the
    # worker's Pester, and a command that is gone is loaded again from the newest Pester installed. Defined
    # in here, because only this function's text reaches a worker.
    function Get-PesterBase { (Get-Command Invoke-Pester -ErrorAction Ignore).Module.ModuleBase }
    $pesterBase = Get-PesterBase
    # Every module loaded from THIS worker's sandbox is removed first (#249). The runspace is
    # reused across mutants, and `Import-Module` without -Force hands back a module already
    # loaded -- measured: after the file changed, the second import returned the old code. So
    # a suite importing the code under test would run mutant 2 against mutant 1. Removed, the
    # next import reads the file as it is now; a module that defines a class reloads too.
    # Only the sandbox's: an installed dependency does not change between mutants, and
    # removing it would only make every run reload it.
    $own = $sandboxRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    Get-Module | Where-Object { $_.Path -and $_.Path.StartsWith($own, [System.StringComparison]::OrdinalIgnoreCase) } |
        Remove-Module -Force
    $c = New-PesterConfiguration
    # Escaped, as the baseline's paths are: Pester reads a path as a wildcard, and a test file with [ ]
    # in its name would not run here. Beside another test file nothing says so, and its mutants survive.
    # Defined in here, because only this function's text reaches a worker.
    function Get-EscapedPattern($Text) { foreach ($t in $Text) { [WildcardPattern]::Escape($t) } }
    $c.Run.Path = [string[]]@(Get-EscapedPattern $tests)
    $c.Run.PassThru = $true
    $c.Output.Verbosity = 'None'
    # Runs in the worker, where this module's functions are not loaded, so Set-PSMutationCiFormatOff
    # is spelled out: no CI error command from a run the module reports itself. A loop over the
    # property rather than an `if` on it: it runs once where the Pester has CIFormat and never on
    # 5.2.2, and an `if` here could only be tested on a Pester the suite does not load.
    foreach ($ciFormat in $c.Output.PSObject.Properties['CIFormat']) { $ciFormat.Value = 'None' }
    # SkipRemainingOnFailure stops the suite at the first failing test. A mutant only ever asks one
    # question -- does ANY test notice -- and once one has, every test after it is work whose
    # outcome cannot change the verdict. Measured against a killed mutant in this repo's sibling: a
    # 2.03s covering suite finishes in 0.34s, 83% less, with the result identical. A SURVIVOR is
    # unaffected by construction: nothing fails, so nothing is skipped.
    #
    # Set only when the loaded Pester HAS the property. It arrived in Pester 5.3.0 -- measured, not
    # looked up: 5.2.0 does not carry it and 5.3.0 does -- so the guard exists for Pester 5.2.x and
    # nothing else. Assigning a property that does not exist would fail the whole run for a speed
    # optimisation, on a version this module still promises to support.
    if (-not $recordAllKillers -and $c.Run.PSObject.Properties['SkipRemainingOnFailure']) {
        $c.Run.SkipRemainingOnFailure = 'Run'
    }
    # A test that fails skips its own last lines, so a variable it would have reset there would still be set
    # for the next mutant. Both functions are defined in here, because only this function's text reaches a
    # worker.
    function Get-WorkerState {
        $globals = @{}
        foreach ($v in Get-Variable -Scope Global) { $globals[$v.Name] = $v.Value }
        [pscustomobject]@{
            Env = [System.Environment]::GetEnvironmentVariables(); Globals = $globals; Modules = @((Get-Module).Path)
            Folder = [System.Environment]::CurrentDirectory
        }
    }
    function Restore-WorkerState($Was, $Own) {
        # The one .NET uses, which is not $PWD: a test that fails can leave it on a folder that is gone.
        [System.Environment]::CurrentDirectory = $Was.Folder
        $now = Get-WorkerState
        # A module that this run loaded stays loaded, and what it set while loading belongs to it. Taken
        # away, it is not set again, and the tests that need it fail for every later mutant. A module of
        # the sandbox, or one whose file a test made and removed, is loaded again by every run. PowerShell's
        # own are loaded by the first use of a command, and set nothing.
        $shipped = [WildcardPattern]::Escape($PSHOME + [System.IO.Path]::DirectorySeparatorChar) + '*'
        foreach ($m in $now.Modules) {
            if ($m -notlike $Own -and $m -notlike $shipped -and $m -notin $Was.Modules -and [System.IO.File]::Exists($m)) { return }
        }
        foreach ($n in @($now.Env.Keys) + @($Was.Env.Keys)) {
            # Only what differs: before .NET 9, setting an empty value removes the variable.
            if ("$($now.Env[$n])" -cne "$($Was.Env[$n])") {
                [System.Environment]::SetEnvironmentVariable($n, ($Was.Env.ContainsKey($n) ? $Was.Env[$n] : [NullString]::Value))
            }
        }
        foreach ($n in $now.Globals.Keys) {
            if (-not $Was.Globals.ContainsKey($n)) { Remove-Variable -Name ([WildcardPattern]::Escape($n)) -Scope Global -Force -ErrorAction Ignore }
        }
        # A constant refuses this, and cannot have changed. Escaped, because $? is a variable too, and as a
        # pattern its name is every variable of one letter.
        foreach ($n in $Was.Globals.Keys) { Set-Variable -Name ([WildcardPattern]::Escape($n)) -Value $Was.Globals[$n] -Scope Global -Force -ErrorAction Ignore }
    }
    $state = Get-WorkerState
    # In a finally, because a run that is cut off in this process leaves its environment variables here.
    try { $r = Invoke-Pester -Configuration $c } finally { Restore-WorkerState $state ([WildcardPattern]::Escape($own) + '*') }
    # The message of the first error of each failed test, beside its path (#329): a suite that fails
    # only in a worker passes when its file runs alone, so the refusal has nothing else to say why.
    # Whole, as Errors are, because the runner picks the line. A test that carries no error gives an
    # empty message. Defined in here, because only this function's text reaches a worker, and a
    # function of its own, for the complexity ceiling.
    function Get-KillerError($Failed) {
        foreach ($t in $Failed) {
            [pscustomobject]@{ Name = $t.ExpandedPath; Message = [string]@($t.ErrorRecord | Select-Object -First 1).Exception.Message }
        }
    }
    # The test files that failed, asked of the FILE and not of its tests: a file that does not
    # load, or whose AfterAll fails, kills the mutant with no failed test to name it. Relative to
    # this worker's sandbox and with forward slashes, as the report spells a path, because each
    # worker has a sandbox of its own. The module's converter is not loaded here.
    function Get-FailedFile($Containers, $Root) {
        foreach ($k in $Containers) {
            if ($k.Result -eq 'Failed') {
                [System.IO.Path]::GetRelativePath($Root, $k.Item.FullName).Replace([System.IO.Path]::DirectorySeparatorChar, '/')
            }
        }
    }
    # ExpandedName, not Name: a -ForEach case is one name and many tests, and a killer nobody
    # can tell apart from its siblings is not an answer to "which test killed this".
    #
    # Ran is how many tests reached a verdict (#251). A file whose discovery a mutant ended --
    # `exit`, `break` or `return` reached at the top of it, or in a Describe body -- loses its
    # tests silently, and Pester calls a run of none 'Passed'.
    #
    # foreach STATEMENTS, which iterate zero times over a list that is not there. Measured on 6.1.0, a
    # green run's Failed is an empty collection rather than $null -- but a pipeline over $null would
    # run once, and nothing here should rest on which a given Pester returns.
    [pscustomobject]@{
        Result = [string]$r.Result; Ran = $r.PassedCount + $r.FailedCount
        PesterReplaced = (Get-PesterBase) -ne $pesterBase
        Killers = @(foreach ($t in $r.Failed) { $t.ExpandedName })
        KillerError = @(Get-KillerError -Failed $r.Failed)
        FailedFile = @(Get-FailedFile -Containers $r.Containers -Root $sandboxRoot)
        # What failed outside the tests (#329). An AfterAll, or Pester's own removal of TestDrive at
        # the end of a file, fails no test, so the run is 'Failed' with no killer. Pester keeps that
        # error on the block or on the file, and a block whose BeforeAll and AfterAll both failed
        # holds two. Each one whole: the runner picks the line to show, because only this function's
        # text reaches a worker.
        Errors = @(
            foreach ($b in $r.FailedBlocks) {
                foreach ($e in $b.ErrorRecord) { [pscustomobject]@{ Where = $b.ExpandedPath; Message = [string]$e.Exception.Message } }
            }
            foreach ($k in $r.Containers) {
                foreach ($e in $k.ErrorRecord) { [pscustomobject]@{ Where = [string]$k.Item.Name; Message = [string]$e.Exception.Message } }
            }
        )
    }
}
