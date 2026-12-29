# What a test run says about a mutant, and the row the report publishes for it. Pure: the runner
# owns the jobs and hands each outcome here.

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

function Get-PSMutationRunFailure {
    <#
    .SYNOPSIS
        Why a run of unmutated tests failed, as a sentence that starts with a space. Pure.
    .DESCRIPTION
        Each failed test with the first line of its error, capped at ten: a suite that fails usually
        fails every test it has, and the first name is the one most likely to explain them.

        A run that failed with no failed test (#329) failed in an AfterAll or in Pester's own teardown,
        such as a TestDrive it could not remove -- not in a BeforeAll, which fails its tests. Pester
        keeps that error on the block or on the file, and it is the one clue: the file run alone in a
        new session passes when what failed differs between the two.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    $named = @(foreach ($k in $Run.KillerReason) { $k })
    $outside = @(foreach ($e in $Run.Errors) { $e })
    # An error that ends its own sentence keeps one full stop, not two.
    if ($named.Count -gt 0) { return " Failed: $((Join-PSMutationCappedList -Item $named).TrimEnd('.')).$(Get-PSMutationSetupReason -Run $Run)" }
    if ($outside.Count -gt 0) { return " No test failed, but Pester reported: $((Join-PSMutationCappedList -Item $outside).TrimEnd('.'))." }
    return ' No test failed, and Pester reported no error of a block or a test file: run the file alone in a new session to see it.'
}

function Get-PSMutationSetupReason {
    <#
    .SYNOPSIS
        What Pester reported on the block or the file, when no failed test carries an error. Pure.
    .DESCRIPTION
        A BeforeAll that fails also fails its tests, but Pester keeps the error on the block or the
        file and leaves the tests without one. Named alone, the tests say nothing about the cause.

        Only when NO failed test has a reason: beside one that has, the error of a block may be a
        teardown that failed because of it.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    if ($Run.Unexplained -ne @($Run.KillerReason).Count) { return }
    $reported = @(Select-PSMutationReportedError -Errors $Run.Errors)
    if ($reported.Count -eq 0) { return }
    return " None of them carried an error, but Pester reported: $((Join-PSMutationCappedList -Item $reported).TrimEnd('.'))."
}

function Select-PSMutationReportedError {
    # The errors that say something, without the text of Pester's guard for break and continue. Pester
    # 6.1.0 puts that text in place of the real error of a failed BeforeAll, and it would send the
    # reader to look for a loop label. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyCollection()] [string[]]$Errors)
    foreach ($e in $Errors) { if ($e -notlike "*A 'break' or 'continue' statement*") { $e } }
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

# The outcomes this module understands from a covering-test run. Pester's run-level result
# supplies 'Passed' and 'Failed'; 'TimedOut' and 'Crashed' are minted by Stop-PSMutationJob.
# Anything outside this set is refused rather than scored -- see Get-PSMutationVerdict.
$script:PSMutationKnownOutcomes = @('Passed', 'Failed', 'TimedOut', 'Crashed')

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
    # WorkerClosed: the run cost the worker its Pester, so it was closed, and nothing can be checked in it.
    $closed = [bool]$Run.PesterReplaced
    if ($outcome -eq 'Passed' -and $Run.Ran -eq 0) { return [pscustomobject]@{ Status = 'RuntimeError'; Killers = @(); WorkerClosed = $closed } }
    if ($outcome -eq 'Passed') { return [pscustomobject]@{ Status = 'Survived'; Killers = @(); WorkerClosed = $closed } }
    # A failure under another Pester than the run began with is not a kill. A mutant that removes every
    # loaded module takes Pester too, and the newest one installed is then loaded in its place, beside the
    # assembly of the first: the next `Should` fails whatever it checks. Running it again gives the
    # same. A pass there stays a survivor, because leaving that out would flatter the score.
    if ($outcome -eq 'Failed' -and $closed) { return [pscustomobject]@{ Status = 'RuntimeError'; Killers = @(); WorkerClosed = $true } }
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
    # KillerFile by a foreach, not @( ): a crashed worker's run has no FailedFile, and @($null) is one
    # empty name, which the report's schema refuses.
    return [pscustomobject]@{
        Status = 'Killed'; Killers = $killers
        KillerFile = @(foreach ($f in $Run.FailedFile) { $f }); Errors = $errors
    }
}

function Test-PSMutationUnnamedKill {
    # Whether this row counts as a kill although no failed test is named for it: a timeout, a worker
    # process that died, or a test file that failed outside its tests. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Row)
    return $Row.Status -eq 'TimedOut' -or ($Row.Status -eq 'Killed' -and @($Row.KilledBy).Count -eq 0)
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
