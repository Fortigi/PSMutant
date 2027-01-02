# The schedule of the mutant loop: which run each worker does next, and when a verdict counts. Pure:
# the runner starts the runs, and hands each outcome here.
#
# A test that fails on a mutant skips its own clean-up, and the mutated code can leave something too.
# The runner puts back files and variables, but not a global function, a static value or a file in the
# temp folder. What stays can fail the tests of every later mutant, which then counts as killed. So a
# kill counts only when the UNMUTATED tests pass in the same worker: right before the mutant, or after
# it. That check runs once for a batch of mutants, because it costs a whole run of the covering tests.
#
# When the check fails, no kill since the last one that passed is recorded. The worker is replaced and
# those mutants run again one by one, each right after a check that passed. When the check fails in a
# new worker too, with nothing beside it, something was left outside the worker, and the run stops.

# How many mutants wait for one check at most. More make a run a little faster, and make an interrupted
# run lose more, and a failed check repeat more.
$script:PSMutationUnconfirmedLimit = 25

# The same for the first check of a worker. Each check that passes doubles it, up to the limit above. Rows are
# recorded in order, so until the first mutants are checked an interrupted run has none at all.
$script:PSMutationFirstUnconfirmedLimit = 5

function New-PSMutationSchedule {
    # The state of one loop. Mutable, and handed along, because dispatch, sweep and retirement each
    # move it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns an object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Workers,
        # The covering tests of each candidate, as one text, in candidate order. Candidates with the
        # same text run the same tests.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Suite,
        # For each candidate, whether its run gets a process that nothing else runs in.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [bool[]]$OwnProcess
    )
    # Two kinds of run never share a check: one in a new process says nothing about what the mutants
    # before it left behind in theirs. So the same tests count as other tests there.
    $Suite = [string[]]@(for ($i = 0; $i -lt $Suite.Count; $i++) { "$($OwnProcess[$i]) $($Suite[$i])" })
    $pending = [System.Collections.Generic.List[int]]::new()
    foreach ($s in $Suite) { $pending.Add($pending.Count) }
    return [pscustomobject]@{
        InFlight = [object[]]::new($Workers); Parked = @{}; Retired = 0; Suite = $Suite; OwnProcess = $OwnProcess
        # The mutants no worker has taken, in candidate order. A worker always takes the first. Letting it
        # stay with its tests saves checks in a project with a few mutants per file, but not many, and it
        # runs different test files side by side all the time: the ones that share a file in the temp
        # folder then fail each other's mutants far more often.
        Pending = $pending
        # The mutants that wait for a run of their own, as { Index; WorkerId; Alone; Unnamed }, until
        # that run is done. Each starts only right after a check that passed.
        Again = [System.Collections.Generic.List[object]]::new()
        Worker = [object[]]@(for ($id = 0; $id -lt $Workers; $id++) {
                [pscustomobject]@{
                    Id = $id
                    # The finished mutants whose verdict waits for a check: { Index; Done }. The first
                    # is always a kill.
                    Open = [System.Collections.Generic.List[object]]::new()
                    # How many of them wait for one check here.
                    Limit = $script:PSMutationFirstUnconfirmedLimit
                    # The mutant that ran here last, or -1 when a check passed after it or the worker is new.
                    Last = -1
                    # The suite whose check passed here with no mutant after it, or $null.
                    Green = $null
                    # The shell of its last run, which tells one process from the next.
                    Shell = $null
                    # Replaced, and no mutant ran in it since.
                    New = $false
                    # The mutant whose tests failed here unmutated while it was new, or -1. They run once
                    # more, with nothing beside them.
                    Suspect = -1
                }
            })
    }
}

function Get-PSMutationFreeWorker {
    # The lowest-numbered worker with nothing in flight, or -1 when every worker is busy. Pure.
    #
    # LOWEST rather than any, so the choice is a fact about the schedule rather than about whichever
    # enumeration order a hashtable felt like today.
    [OutputType([int])]
    [CmdletBinding()]
    # [AllowNull()] beside the mandatory, and it is not decoration. An IDLE POOL is an array whose
    # every element is $null, and PowerShell's mandatory check unwraps a single-element collection
    # before testing it: a one-worker pool with nothing in flight is `@($null)`, which binds as
    # null and is refused.
    param([Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$InFlight)
    for ($i = 0; $i -lt $InFlight.Count; $i++) {
        if ($null -eq $InFlight[$i]) { return $i }
    }
    return -1
}

function Get-PSMutationAloneWorker {
    # The lowest-numbered worker whose next run needs the machine for itself, or -1. Its check after a
    # failure in a new worker, or the second run of a mutant that ran out of time. Pure.
    [OutputType([int])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    for ($id = 0; $id -lt $Schedule.Worker.Count; $id++) {
        if ($Schedule.Worker[$id].Suspect -ge 0) { return $id }
        foreach ($a in $Schedule.Again) { if ($a.Alone -and $a.WorkerId -eq $id) { return $id } }
    }
    return -1
}

function New-PSMutationStep {
    # What a worker does now: 'Mutant' or 'Check' with the candidate whose tests it runs, or 'None'.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns an object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Kind, [int]$Index = -1)
    return [pscustomobject]@{ Kind = $Kind; Index = $Index }
}

function Get-PSMutationNextStep {
    <#
    .SYNOPSIS
        What an idle worker does next. Pure.
    .DESCRIPTION
        In this order: nothing while another worker needs the machine for itself, then a mutant that
        waits for a run of its own, then the next mutant or the check of those that wait.

        One exception to the first: while a worker is SUSPECT, the others still check what they ran
        last. A file that a failed test left in the temp folder is often removed by that test when it
        passes, and then it is no reason to stop.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId)
    $me = $Schedule.Worker[$WorkerId]
    $alone = Get-PSMutationAloneWorker -Schedule $Schedule
    if ($alone -ge 0 -and $alone -ne $WorkerId) {
        $check = $Schedule.Worker[$alone].Suspect -ge 0 -and $me.Last -ge 0
        return New-PSMutationStep -Kind ($check ? 'Check' : 'None') -Index $me.Last
    }
    if ($me.Suspect -ge 0) {
        $ready = Test-PSMutationIdle -Schedule $Schedule -Checked
        return New-PSMutationStep -Kind ($ready ? 'Check' : 'None') -Index $me.Suspect
    }
    foreach ($a in $Schedule.Again) { if ($a.WorkerId -eq $WorkerId) { return Get-PSMutationAgainStep -Schedule $Schedule -Waiting $a } }
    return Get-PSMutationPendingStep -Schedule $Schedule -WorkerId $WorkerId
}

function Get-PSMutationAgainStep {
    # What a mutant that waits for a run of its own gets first: a check, or its run. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Waiting)
    $kind = 'Mutant'
    if ($Waiting.Alone -and -not (Test-PSMutationIdle -Schedule $Schedule)) { $kind = 'None' }
    # Beside the others also before a run alone: a check that runs out of time is only done again.
    if ($Schedule.Worker[$Waiting.WorkerId].Green -cne $Schedule.Suite[$Waiting.Index]) { $kind = 'Check' }
    return New-PSMutationStep -Kind $kind -Index $Waiting.Index
}

function Get-PSMutationPendingStep {
    # The next mutant no worker has taken, or first the check of the ones that wait here: when enough
    # wait, before other tests, and when no mutant is left. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId)
    $me = $Schedule.Worker[$WorkerId]
    $next = -1
    foreach ($i in $Schedule.Pending) { $next = $i; break }
    # Past the last candidate there is no suite, so no mutant left counts as other tests.
    $suite = $next -ge 0 ? $Schedule.Suite[$next] : $null
    if ($me.Open.Count -ge $me.Limit -or ($me.Open.Count -gt 0 -and $suite -cne $Schedule.Suite[$me.Last])) {
        return New-PSMutationStep -Kind 'Check' -Index $me.Last
    }
    return New-PSMutationStep -Kind ($next -lt 0 ? 'None' : 'Mutant') -Index $next
}

function Test-PSMutationIdle {
    # Whether nothing is in flight, and with -Checked also no worker ran a mutant after its last check. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [switch]$Checked)
    foreach ($job in $Schedule.InFlight) { if ($null -ne $job) { return $false } }
    if ($Checked) { foreach ($w in $Schedule.Worker) { if ($w.Last -ge 0) { return $false } } }
    return $true
}

function Register-PSMutationStart {
    # Note that this worker takes a mutant: no other one can, and no check has passed here since. Returns
    # whether its verdict needs no check after it, because one passed right before it.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId, [Parameter(Mandatory)] [int]$Index,
        # Its verdict is known without a run, so it leaves nothing behind.
        [switch]$Decided)
    $suite = $Schedule.Suite[$Index]
    $me = $Schedule.Worker[$WorkerId]
    # One that runs again is not in the list, and then this changes nothing.
    [void]$Schedule.Pending.Remove($Index)
    if ($Decided) { return $true }
    $proven = $me.Green -ceq $suite
    $me.Last = $Index
    $me.Green = $null
    $me.New = $false
    return $proven
}

function Register-PSMutationReplaced {
    # Note that this worker got a new process and sandbox. A check that passed in it still counts: only
    # unmutated tests ran since, and a suite that itself needs a new sandbox each time would never pass one.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId)
    $me = $Schedule.Worker[$WorkerId]
    $me.Last = -1
    $me.New = $true
}

function Undo-PSMutationUnconfirmed {
    <#
    .SYNOPSIS
        Take back the verdicts that wait for a check in a worker that is gone, so those mutants run again.
    .DESCRIPTION
        They can no longer be checked: what was left behind went with the worker. -LastEndedIt is for a
        worker that the last of them ended, or whose sandbox it damaged. That one runs right after a
        check, where it needs none after it. Among the others it would end the next worker the same way,
        and the run would never finish.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Changes only the schedule object it is given.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId, [switch]$LastEndedIt)
    $open = $Schedule.Worker[$WorkerId].Open
    if ($LastEndedIt -and $open.Count -gt 0) {
        $Schedule.Again.Add((New-PSMutationAgain -Index $open[-1].Index -WorkerId $WorkerId))
        $open.RemoveAt($open.Count - 1)
    }
    foreach ($o in $open) { $Schedule.Pending.Add($o.Index) }
    $Schedule.Pending.Sort()
    $open.Clear()
}

function Register-PSMutationShell {
    # Note the shell in which this worker starts a run. When it is another one than the waiting mutants ran
    # in, the process ended at the last moment and a new one took its place. A check there passes
    # whatever they left behind, so they start over. Not the ones that had a process of their own, which
    # is gone with everything in it: for those the check looks only at what is left outside a process.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [int]$WorkerId,
        # $null for a mutant that is decided without a run.
        [AllowNull()] $Shell)
    if ($null -eq $Shell) { return }
    $me = $Schedule.Worker[$WorkerId]
    $shared = @(foreach ($o in $me.Open) { if (-not $Schedule.OwnProcess[$o.Index]) { $o } })
    if ($shared.Count -gt 0 -and -not [object]::ReferenceEquals($me.Shell, $Shell)) {
        Undo-PSMutationUnconfirmed -Schedule $Schedule -WorkerId $WorkerId -LastEndedIt
        Register-PSMutationReplaced -Schedule $Schedule -WorkerId $WorkerId
    }
    $me.Shell = $Shell
}

function New-PSMutationAgain {
    # A mutant that waits for a run of its own, on this worker.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns an object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Index,
        [Parameter(Mandatory)] [int]$WorkerId,
        # It ran out of time, so nothing may run beside it.
        [switch]$Alone,
        # An earlier run killed it without naming a failed test.
        [switch]$Unnamed
    )
    return [pscustomobject]@{ Index = $Index; WorkerId = $WorkerId; Alone = [bool]$Alone; Unnamed = [bool]$Unnamed }
}

function Add-PSMutationSecondRun {
    <#
    .SYNOPSIS
        Give a mutant whose run proved nothing yet another run. True when it gets one.
    .DESCRIPTION
        Two rules, and a mutant can meet both:

        * A TIMEOUT counts only after a run ALONE. Beside other mutants a run can be slow for reasons
          the limit did not foresee, and then a mutant that would survive counts as killed.
        * Any other kill without a failed test counts only when a second run says it too. Something an
          earlier mutant left behind can end the worker, or fail a test file outside its tests.

        On the worker it ran on, which gets a new process and a new sandbox copy first: the first run is
        cut off without cleaning up, and in the old copy the second run would fail on what it left there.
        First in line, because it can need the machine for itself and the others then wait for it.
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
    # A run that ran out of time is only enough when it was alone already; any other is enough when an
    # earlier one ended without a failed test as well.
    foreach ($a in $earlier) { if ($a.Alone -or ($a.Unnamed -and -not $alone)) { return $false } }
    $Schedule.Again.Insert(0, (New-PSMutationAgain -Index $Job.Index -WorkerId $Job.WorkerId -Alone:$alone -Unnamed))
    return $true
}

function Add-PSMutationFinished {
    # Take one finished mutant whose verdict stands as far as its own runs go. It is recorded when a
    # check passed right before it, or when it survived and no kill waits here: whatever was left
    # behind, it failed no test. Otherwise it waits for the check of this worker.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Job, [Parameter(Mandatory)] $Finished)
    $open = $Schedule.Worker[$Job.WorkerId].Open
    if ($Job.Proven -or ($Finished.Row.Status -eq 'Survived' -and $open.Count -eq 0)) {
        $Schedule.Parked[$Job.Index] = $Finished
        return
    }
    $open.Add([pscustomobject]@{ Index = $Job.Index; Done = $Finished })
}

function Get-PSMutationFinishedCount {
    # How many mutants have run, recorded or not. It goes down when a failed check makes some run again. Pure.
    [OutputType([int])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    $count = $Schedule.Retired + $Schedule.Parked.Count
    foreach ($w in $Schedule.Worker) { $count += $w.Open.Count }
    return $count
}

function Add-PSMutationCheckResult {
    <#
    .SYNOPSIS
        Take the outcome of one check, and say what follows from it.
    .OUTPUTS
        'Passed'  the mutants that waited are recorded.
        'Failed'  a mutant left something behind; those that waited run again one by one, in a new worker.
        'Suspect' it failed in a new worker: once more, in another new one, with nothing beside it.
        'Stop'    it failed there too, so the cause is outside the worker.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [bool]$Passed)
    $me = $Schedule.Worker[$Job.WorkerId]
    if ($Passed) {
        foreach ($o in $me.Open) { $Schedule.Parked[$o.Index] = $o.Done }
        $me.Open.Clear()
        $me.Limit = [math]::Min($me.Limit * 2, $script:PSMutationUnconfirmedLimit)
        $me.Green = $Schedule.Suite[$Job.Index]
        $me.Last = -1
        $me.Suspect = -1
        return 'Passed'
    }
    $me.Green = $null
    # What the last mutant left goes with the worker, which is replaced now.
    $me.Last = -1
    if ($me.Suspect -ge 0) { return 'Stop' }
    if ($me.New) {
        $me.Suspect = $Job.Index
        return 'Suspect'
    }
    foreach ($o in $me.Open) { $Schedule.Again.Add((New-PSMutationAgain -Index $o.Index -WorkerId $Job.WorkerId)) }
    $me.Open.Clear()
    return 'Failed'
}
