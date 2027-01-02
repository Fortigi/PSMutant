# Public entry point for PSMutant: wiring, and nothing else -- the prelude every mode
# shares, then the entry point that chooses between them.

function Get-PSMutationRunContext {
    <#
    .SYNOPSIS
        Everything a run resolves before the modes diverge, packaged once.

    .DESCRIPTION
        Every mode -- full, recheck, -ListOnly -- needs the same prelude in full before it can
        differ: plan the sandbox paths, check the config's paths actually arrived, measure the
        baseline, size the timeout, enumerate the candidates, hash the sources. Threaded out as
        separate values, each new mode re-lists the parts it wants and every new value the
        prelude produces has to be added to every one of those lists.

        This does NOT create the sandbox, and the omission is the point: the caller creates it
        outside its own try/finally so the tree is removed even when the prelude throws, which is
        exactly what a red baseline or a missing config path does.

        The two clusters -- Exec and Doc -- are what a run EXECUTES with and what a report
        DOCUMENTS itself with, each shared by two callees. A value is spelled once here, so
        adding one is an edit at its source rather than at every call site forwarding it.

    .PARAMETER ChangedFile
        Scope the run to these files: `mutate` intersected with what a pull request changed.
        Everything else follows -- only those files are enumerated, hashed, and answered for.

        It answers the question a reviewer actually has: are the lines this PR introduced tested
        well enough? A whole-repo score cannot answer that, and a whole-repo score is what makes
        people turn the gate off.

        THE CALLER COMPUTES THE DIFF, and there is deliberately no -ChangedSince <ref>. A diff is
        not a fact this module can work out: it needs a base, and every way that goes wrong goes
        wrong in the CALLER's environment -- a shallow clone where the ref was never fetched, a
        detached HEAD, a merge base that is not the one the reviewer sees. Resolving it here would
        turn those into a mutation tool refusing to run, several layers from the shell where they
        can be fixed. The sibling module refused the same parameter for the same reason.

            $changed = git diff --name-only origin/main...HEAD
            Invoke-PSMutation -ConfigFile ./c.json -ChangedFile $changed

        AN EMPTY LIST IS REFUSED. `git diff` against a ref that was never fetched prints nothing
        and exits 0, and taken at face value that is a confident pass over zero mutants. A list
        that holds files, none of which are in `mutate`, is a different situation entirely -- an
        ordinary documentation change -- and passes, saying so.

        With -SourceRoot in a subfolder of a repository, a name may be relative to either: git
        prints it from the repository root, and `git diff --relative` from the current directory. A
        file reached through a link is found by its real name as well.

        A name that is no file on disk is listed in the output and does not fail the run: it is
        ordinary for a deleted file, and the only sign of a name that was damaged on its way here.
        -Quiet does not hide that line.

        The score is real but it is not the project's: it covers the files named and nothing else.
        So the report goes to <report>.changed.json, never the project's file, `mode` is 'Changed',
        and `changedFiles` sits beside the score in both the document and the result. It cannot be
        combined with -RecheckFrom, -UpdateBaseline or -MergeIntoBaseline; folding a scoped run's
        survivors into a whole-project baseline would record "no survivors" for every file the run
        never looked at.

    .PARAMETER ChangedLine
        Narrow the files of -ChangedFile further, to the lines the caller names: file -> line
        numbers. A file of -ChangedFile with no key is mutated whole. The caller computes the
        lines for the reason it computes the diff; Invoke-PSMutation's help gives the rules.

    .PARAMETER ListOnly
        Preview the mutant set. Decides only whether the baseline is worth measuring; the
        rendering and the early return belong to the caller.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Cfg,
        # The file $Cfg was read from.
        [Parameter(Mandatory)] [string]$ConfigFile,
        [Parameter(Mandatory)] [string]$SourceRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Subtrees,
        [switch]$ListOnly,
        # The report this run rechecks, or '' for none. Decides only which tests the baseline runs and
        # whether it is instrumented; which mutants a recheck evaluates is not this function's business.
        [string]$RecheckFrom,
        # Scope the run to these files. $null is a whole-tree run; an EMPTY list never reaches
        # here -- the caller refuses it, because a diff that produced nothing is more often a
        # broken pipeline than a pull request that changed nothing.
        [string[]]$ChangedFile,
        # The changed lines per file, already checked against -ChangedFile; $null for none.
        [hashtable]$ChangedLine,
        [switch]$Quiet
    )
    $t = Get-PSMutationSandboxPlan -Cfg $Cfg -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot

    # The plan's Mutate is NARROWED, and everything downstream follows from it: what the baseline
    # instruments, what is enumerated, what is hashed, what the report answers for. One definition
    # of "what this run mutates" rather than a scope flag each of them has to remember separately.
    #
    # AllTests is left whole: a file without a tests entry runs all of them, and so does a run in which
    # another test file may reach a line that the covering ones do not.
    $inScope = $null
    if ($null -ne $ChangedFile) {
        $t.Mutate = Select-PSMutationScopedMutateFile -Mutate $t.Mutate -ChangedFile $ChangedFile `
            -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot
        # Named the way the resolved config names them, which is the way the mutant rows do, because
        # that is how equivalence declarations and baseline entries are keyed. Stays $null on a
        # whole-tree run: absent and empty are different answers, and only absent means "every
        # declaration was judged".
        # A foreach STATEMENT, not a pipeline: over an empty scope a pipeline iterates once with
        # $_ = $null and indexes the map with it. The same shape as the coverage collector in
        # Invoke-PSMutationBaseline, and reached the same way -- by a case that produces nothing.
        $inScope = [System.Collections.Generic.List[string]]::new()
        foreach ($m in $t.Mutate) { $inScope.Add($t.ConfigByPath[$m]) }
        $inScope = [string[]]@($inScope)
    }
    $missingLines = foreach ($text in Get-PSMutationMissingNameText -ChangedFile $ChangedFile -SourceRoot $SourceRoot) {
        New-PSMutationLine -Role 'Muted' -Text $text
    }
    # NOT passed -Quiet: this line is the only sign of a damaged name or a submodule, whose files pass
    # unchecked, and a run in CI is often quiet.
    Write-PSMutationOutput -Quiet:$false -Lines @($missingLines)
    # Resolved against the NARROWED set, so only a file this run mutates carries a line filter, and
    # recorded under the mutant rows' file names for the report. Both stay $null without -ChangedLine:
    # absent says every file of the scope was mutated whole.
    $changedLines = $null
    $lineRecord = $null
    if ($null -ne $ChangedLine) {
        $changedLines = ConvertTo-PSMutationScopedChangedLine -Mutate $t.Mutate -ChangedLine $ChangedLine `
            -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot
        $lineRecord = ConvertTo-PSMutationChangedLineRecord -ChangedLines $changedLines -Mutate $t.Mutate -ConfigByPath $t.ConfigByPath
    }

    # THE RESOLUTIONS, on the verbose stream. These are narration while a run works and the
    # first four questions when it does not: which sandbox, which files were actually
    # resolved into the mutate set, which suite each one maps to, and which Pester answered.
    # None of them was recoverable before -- the module had no verbose stream at all, so
    # re-running with -Verbose, the usual first move, produced nothing.
    Write-PSMutationOutput -Quiet:$Quiet -Lines @(
        (New-PSMutationLine -Role 'Trace' -Text "sandbox: $SandboxRoot")
        (New-PSMutationLine -Role 'Trace' -Text ("subtrees copied: {0}" -f ($Subtrees -join ', ')))
        (New-PSMutationLine -Role 'Trace' -Text ("mutate set resolved to {0} file(s): {1}" -f `
                    @($t.Mutate).Count, ((@($t.Mutate) | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')))
        (New-PSMutationLine -Role 'Trace' -Text ("pester: {0}" -f (Get-PSMutationPesterPath)))
    )
    foreach ($f in @($t.Mutate)) {
        $covering = Get-PSMutationCoveringSuite -File $f -TestsByFile $t.TestsByFile -AllTests $t.AllTests
        Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Trace' `
                -Text ("  {0} -> {1}" -f (Split-Path $f -Leaf),
                    ((@($covering) | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')))
    }

    # Before the baseline, because after it the answer is a false statement about the
    # tests rather than a true one about the config. Checked on a preview too: a config
    # naming a path the sandbox never received is wrong whether or not anything runs.
    $missing = Get-PSMutationMissingSandboxPath -Paths (@($t.Mutate) + @($t.AllTests)) -Subtrees $Subtrees
    if ($missing) { throw $missing }
    # Both here, because the baseline below runs the tests, and those can write in the sandbox.
    $t.FilesByTest = Get-PSMutationTestFileMap -Path $t.AllTests
    $t.TestFiles = [string[]]@(foreach ($files in $t.FilesByTest.Values) { $files })
    $own = foreach ($f in Get-PSMutationOwnFile -Cfg $Cfg -ConfigFile $ConfigFile -SourceRoot $SourceRoot) {
        Join-Path $SandboxRoot ([System.IO.Path]::GetRelativePath($SourceRoot, $f))
    }
    $otherFiles = Get-PSMutationOtherFileHash -SandboxRoot $SandboxRoot -Exclude (@($t.Mutate) + $t.TestFiles + @($own))

    $coveredOnly = Get-PSMutationCoveredLinesOnly -Cfg $Cfg
    $baselineNeeded = Test-PSMutationBaselineNeeded -ListOnly $ListOnly.IsPresent -CoveredLinesOnly $coveredOnly
    # ONE answer, read twice: it enables the tracer below and applies the filter further down.
    # Split into two decisions they could disagree, and one of the two disagreements evaluates
    # nothing at all -- a filter with no coverage behind it keeps no candidate.
    $coverageNeeded = Test-PSMutationCoverageNeeded -CoveredLinesOnly $coveredOnly -Recheck ([bool]$RecheckFrom)
    Assert-PSMutationVisibleFile -Tests $t.AllTests -Mutate $t.Mutate -Coverage $coverageNeeded -SandboxRoot $SandboxRoot
    # Read from the config rather than from the selection, so the budget below is sized on the
    # concurrency the machine may see rather than on how many mutants this particular run found.
    $workers = Get-PSMutationWorkerCount -Cfg $Cfg
    $ops = Get-PSMutationOperatorList -Cfg $Cfg
    $ignoreCalls = Get-PSMutationIgnoreCall -Cfg $Cfg
    $scope = Get-PSMutationRecheckFile -Mutate $t.Mutate -RecheckFrom $RecheckFrom -SandboxRoot $SandboxRoot -Equivalents $Cfg.equivalents
    $measured = Get-PSMutationMeasuredSelection -Plan $t -Scope $scope -SandboxRoot $SandboxRoot -Subtrees $Subtrees -Workers $workers `
        -Select @{ MutateFiles = $t.Mutate; Operators = $ops; IgnoreCall = $ignoreCalls; ChangedLines = $changedLines } `
        -Measure:$baselineNeeded -Coverage:$coverageNeeded -Quiet:$Quiet
    $baseline = $measured.Baseline
    $selection = $measured.Selection
    # Derived on BOTH paths from the one duration, rather than a literal in the preview arm. A
    # timeout nothing in a preview reads is unobservable, and every mutant of a hardcoded one
    # survives a test that can only assert the preview did not throw.
    # The WALL CLOCK, times the workers. Test files that ran side by side slowed each other down, and
    # the sum of their times holds that load already: multiplied by the workers it would count twice.
    # The wall clock times the workers is never less than that sum, however uneven the files are.
    $timeout = Get-PSMutationTimeout -Cfg $Cfg -BaselineSeconds $baseline.WallSeconds -Workers $workers
    if ($measured.Measured) {
        Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Good' `
                -Text (Get-PSMutationBaselineText -Baseline $baseline -TimeoutSeconds $timeout))
    }

    # Locals first, because two of these appear both as their own field and inside Doc. Spelled
    # twice they would be COMPUTED twice -- a second hash of every mutate file -- and the copies
    # could drift; there would then be two answers to "which report does this run write".
    # ASSIGNED, never wrapped: the projection returns `, @(...)` so an empty selection stays an
    # empty array, and @( ) around that gives a one-element array holding the array.
    # After selection, because the Add-Type half asks about the candidates themselves (#249).
    $reload = Get-PSMutationReloadFault -MutateFiles $t.Mutate -TestFiles $t.TestFiles `
        -Candidates $selection.Candidates -SandboxRoot $SandboxRoot
    if ($reload) { throw $reload }
    $perFile = ConvertTo-PSMutationDisplayPerFile -PerFile $selection.PerFile -SandboxRoot $SandboxRoot
    $hashes = Get-PSMutationSourceHashMap -MutateFiles $t.Mutate -SandboxRoot $SandboxRoot
    $reportPath = Get-PSMutationReportPath -Cfg $Cfg -SourceRoot $SourceRoot
    # Never the project's file. This run measured part of the tree, and the convention
    # -RecheckFrom established is that a partial answer gets a path of its own.
    if ($null -ne $ChangedFile) { $reportPath = Get-PSMutationScopedReportPath -ReportPath $reportPath }
    $changedNames = Get-PSMutationChangedName -ChangedFile $ChangedFile -SourceRoot $SourceRoot
    return @{
        Plan             = $t
        Baseline         = $baseline
        BaselineMeasured = $baselineNeeded
        # What the CONFIG asks for, which is what the preview must report against -- not
        # $coverageNeeded, which a recheck turns off. A preview is never a recheck, so the two
        # agree there; carrying the config's answer keeps that a fact rather than a coincidence.
        CoveredLinesOnly = $coveredOnly
        TimeoutSeconds   = $timeout
        # What the config asked for, not how many sandboxes get made. The loop derives its pool
        # size from the sandboxes it is given; this is the number the two budgets were sized on.
        Workers          = $workers
        Operators        = $ops
        Selection        = $selection
        # The tally everything HUMAN-facing reads: same numbers, repo-relative paths.
        PerFile          = $perFile
        # Derived here in the wiring and carried, because the pre-filter counts exist only
        # inside the selection; recomputing them later means parsing every file again.
        Exclusion        = Get-PSMutationCoverageExclusion -PerFile $perFile -IgnoreCall $ignoreCalls `
            -Uncovered (ConvertTo-PSMutationUncoveredRow -Candidates @($selection.Uncovered) -SandboxRoot $SandboxRoot) `
            -IgnoredRow (ConvertTo-PSMutationUnexaminedRow -Candidates @($selection.IgnoredCall) -SandboxRoot $SandboxRoot)
        SourceHashes     = $hashes
        ReportPath       = $reportPath
        # $null when the config asks for no SARIF. Scoped beside the report, for the reason
        # Get-PSMutationSarifPath gives: a partial log uploaded as the project's closes alerts.
        SarifPath        = Get-PSMutationOptionalOutputPath -Cfg $Cfg -Key 'sarifPath' -SourceRoot $SourceRoot -Scoped ($null -ne $ChangedFile)
        # Scoped too: a report of a few files published as the project's reads as the project.
        MutationTestingReportPath = Get-PSMutationOptionalOutputPath -Cfg $Cfg -Key 'mutationTestingReportPath' -SourceRoot $SourceRoot -Scoped ($null -ne $ChangedFile)
        # $null on a whole-tree run, which is what the report writer keys its `mode` marker off
        # and what tells a reader the score covered everything in `mutate`.
        ChangedFiles     = $changedNames
        # The line filter the selection applied, sandbox path -> lines, and the same as the report
        # records it; both $null without -ChangedLine.
        ChangedLines     = $changedLines
        ChangedLineRecord = $lineRecord
        InScopeFile      = $inScope
        # The mutants -ChangedLine took out, for the stale check: a declaration about one of them
        # was not examined, which is not the same as matching no mutant.
        Unexamined       = ConvertTo-PSMutationUnexaminedRow -Candidates $selection.Unchanged -SandboxRoot $SandboxRoot
        # NOT in Exec, which is splatted into the recheck run as well. A recheck evaluates its
        # mutants through the same loop and still records a first killer per row; what it does
        # not do is pay for the complete list, because its report carries no killersComplete
        # disclosure to make one readable.
        RecordAllKillers = Get-PSMutationRecordEveryKiller -Cfg $Cfg
        # The provenance values that are known NOW. The scriptblock stays with the caller --
        # see the comment at its call site -- because a scriptblock built here and invoked
        # after this function returns would read $null for every one of these.
        ProvenanceArgs   = @{
            ModuleVersion           = (Get-Module PSMutant).Version
            BaselineSeconds         = $baseline.DurationSeconds
            PerMutantTimeoutSeconds = $timeout
        }
        Exec             = @{ Candidates = $selection.Candidates; TimeoutSeconds = $timeout; SandboxRoot = $SandboxRoot; Quiet = $Quiet }
        Doc              = @{ SourceHashes = $hashes; OtherFiles = $otherFiles; Operators = $ops; Equivalents = $Cfg.equivalents; ReportPath = $reportPath }
    }
}

function Invoke-PSMutationRun {
    # ONE run, from a set of already-bound arguments. Invoke-PSMutation is the public surface --
    # binding, pipeline streaming, help -- and this is what a single config actually does.
    #
    # Extracted because the COMPLEXITY GATE said so, not for tidiness. Wrapping the body in a
    # `process` block adds a nesting level to every branch inside it, and cognitive complexity
    # charges for depth: the same code went from 15 to 16 against this repo's own ceiling of 15.
    # A second parameter list is the cost, and it is the thing #63 argued against -- but that was
    # about threading values THROUGH a chain, and this is one hop across a real boundary.
    #
    # -ChangedFileBound is passed rather than asked: $PSBoundParameters here would answer about
    # THIS function, and an omitted -ChangedFile must stay distinguishable from an empty one.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ConfigFile,
        [Parameter(Mandatory)] [string]$SourceRoot,
        # A PARTIAL report to continue. Empty means an ordinary run; see Get-PSMutationResumeState
        # for why it is a path rather than a path plus a switch.
        [AllowEmptyString()] [string]$ResumeFrom = '',
        [string]$RecheckFrom,
        [AllowEmptyString()] [string[]]$ChangedFile,
        [bool]$ChangedFileBound,
        [hashtable]$ChangedLine,
        [switch]$ListOnly,
        [switch]$Quiet,
        [switch]$UpdateBaseline,
        [switch]$MergeIntoBaseline,
        [switch]$Incremental
    )

    # Started before anything else so `totalSeconds` covers what a user actually waits for,
    # sandbox setup and baseline included, rather than only the mutation loop.
    $runClock = [System.Diagnostics.Stopwatch]::StartNew()
    # BEFORE Resolve-Path, which throws its own less useful error on a path that is not
    # there, and succeeds on a file -- leaving the mistake to be reported several steps later
    # by the sandbox check, in a message naming a temp directory the reader has never seen.
    # EVERY argument refusal, in one ordered decision. Before anything is built: none of them
    # needs a sandbox or a Pester, and copying a tree first is a slower way to say no. The order
    # between them is a decision, and it lives with the decision rather than in whichever
    # sequence the guards happened to be written -- see Get-PSMutationInputFault.
    $inputFault = Get-PSMutationInputFault -SourceRoot $SourceRoot -ListOnly $ListOnly.IsPresent `
        -Recheck ([bool]$RecheckFrom) -UpdateBaseline $UpdateBaseline.IsPresent `
        -MergeIntoBaseline $MergeIntoBaseline.IsPresent -Changed $ChangedFileBound `
        -Resume ([bool]$ResumeFrom) -Incremental $Incremental.IsPresent -ChangedFile $ChangedFile `
        -ChangedLine $ChangedLine `
        -Path ([ordered]@{ '-ConfigFile' = $ConfigFile; '-RecheckFrom' = $RecheckFrom; '-ResumeFrom' = $ResumeFrom })
    if ($inputFault) { throw $inputFault }
    # The path the file system knows: .Path keeps a PowerShell drive's own name, which nothing in .NET
    # can open, and the folders above the root are then those of the drive.
    $root = (Resolve-Path -LiteralPath $SourceRoot).ProviderPath
    $cfg = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json
    Assert-PSMutationConfig -Cfg $cfg
    # Patterns and pairing by name (#265), expanded here and once into the plain lists everything
    # below reads, and said out loud: the run still names exactly the files it covers.
    $resolved = Resolve-PSMutationConfigPattern -Cfg $cfg -Root $root
    $cfg = $resolved.Cfg
    $patternLines = foreach ($text in $resolved.Lines) { New-PSMutationLine -Role 'Muted' -Text $text }
    Write-PSMutationOutput -Quiet:$Quiet -Lines @($patternLines)
    # The declarations the mutated files make in their code (#262) join the config's, here and
    # once, so every later reader -- the score, the stale check, a recheck -- sees one set.
    $cfg | Add-Member -NotePropertyName equivalents -NotePropertyValue (Get-PSMutationAllEquivalent -Cfg $cfg -SourceRoot $root) -Force
    Assert-PSMutationPester
    Assert-PSMutationExecutionPolicy -Policy (Get-PSMutationExecutionPolicy)
    Assert-PSMutationTempFolder -Path ([System.IO.Path]::GetTempPath())
    Clear-PSMutationStaleSandbox

    $subtrees = Get-PSMutationSubtree -Cfg $cfg -SourceRoot $root
    # Created OUTSIDE the try that removes it, with the prelude INSIDE. The prelude throws on a
    # red baseline and on a config path the sandbox never received; created inside, a full tree
    # copy would be left behind on exactly those two failures.
    $sandbox = New-PSMutationSandbox -RepoRoot $root -Subtrees $subtrees
    # Declared out here so the finally can remove them however the try exits, including before
    # the line that fills it. A variable a `finally` reads and a `try` may never have assigned
    # is fine in an ordinary session and throws under StrictMode, which is a consumer's choice
    # rather than this module's.
    $workerSandbox = @()
    $spare = New-PSMutationSpareSandbox
    try {
        $ctx = Get-PSMutationRunContext -Cfg $cfg -ConfigFile $ConfigFile -SourceRoot $root -SandboxRoot $sandbox `
            -Subtrees $subtrees -ListOnly:$ListOnly -RecheckFrom $RecheckFrom `
            -ChangedFile $ChangedFile -ChangedLine $ChangedLine -Quiet:$Quiet
        if ($ListOnly) {
            Write-PSMutationOutput -Quiet:$Quiet -Lines (Get-PSMutationMutantListLine `
                    -PerFile $ctx.PerFile -CoveredLinesOnly $ctx.CoveredLinesOnly `
                    -BaselineMeasured $ctx.BaselineMeasured)
            return ConvertTo-PSMutationListResult -PerFile $ctx.PerFile -BaselineMeasured $ctx.BaselineMeasured
        }

        $t = $ctx.Plan
        $cands = $ctx.Selection.Candidates
        $exec = $ctx.Exec
        $doc = $ctx.Doc
        # BEFORE the pool is sized and before the deadline is derived, because both read the
        # candidate count and a resume has fewer. Branch-free: an ordinary run gets its candidates
        # back unchanged, no prior rows and no notice.
        $resume = Get-PSMutationResumeState -ResumeFrom $ResumeFrom -Candidates $cands -Plan $t `
            -SandboxRoot $sandbox -SourceHashes $ctx.SourceHashes -OtherFiles $doc.OtherFiles -Operators $ctx.Operators
        # Then the incremental narrowing (#255), branch-free the same way: an ordinary run gets its
        # candidates back. The two never both narrow -- they are refused together.
        $all = $cands
        $inc = Get-PSMutationIncrementalState -Incremental $Incremental.IsPresent -Candidates $resume.Candidates -Plan $t `
            -SandboxRoot $sandbox -OtherFiles $doc.OtherFiles -ReportPath $ctx.ReportPath -Basis (New-PSMutationIncrementalBasis `
                -ModuleVersion "$($ctx.ProvenanceArgs.ModuleVersion)" -PesterVersion "$((Get-PSMutationLoadedPester).Version)" `
                -PowerShellVersion "$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)" `
                -TimeoutRule (Get-PSMutationTimeoutRule -Cfg $cfg) -RecordAllKillers $ctx.RecordAllKillers)
        $cands = $inc.Candidates
        # NOT passed -Quiet, as the annotations are not: a score some of whose verdicts this run
        # did not check must say so in every log, a CI one most of all.
        Write-PSMutationOutput -Quiet:$false -Lines $inc.Lines
        # The splat carries the candidate list into the loop, so the narrowed set has to replace
        # what the context built. Assigning through $exec rather than passing -Candidates beside
        # the splat, which PowerShell refuses as a parameter given twice.
        $exec.Candidates = $cands
        $exec.Spare = $spare
        Write-PSMutationOutput -Quiet:$Quiet -Lines $resume.Lines
        # One extra sandbox per worker past the first, created HERE rather than beside the
        # primary one. The prelude above throws on a red baseline and on a config path the
        # sandbox never received, and a pool of full tree copies left behind on those two
        # failures is exactly the waste the primary sandbox is placed outside this try to avoid.
        #
        # Sized on the whole candidate set, which over-provisions a -RecheckFrom run: that path
        # narrows to the previous survivors after this point, so some of its workers may sit
        # idle. A spare sandbox is one tree copy; threading the narrowed count back out to here
        # would put the pool's size in two places.
        $workerSandbox = New-PSMutationWorkerSandbox -SandboxRoot $sandbox -Subtrees $subtrees `
            -Count (Get-PSMutationWorkerSandboxCount -Workers $ctx.Workers -CandidateCount $cands.Count)
        # Built HERE, and that is a scoping fact rather than a preference. A PowerShell
        # scriptblock resolves an unbound variable in the scope that INVOKES it, walking the
        # call stack -- not the scope that created it. Measured: a scriptblock built inside a
        # function and invoked after that function has returned reads $null for every local it
        # names, with no error. Defined here it works for the same reason it always did, because
        # every callee that invokes it is called from this frame.
        #
        # The early values are bound in the context, where they are known. The clock is read on
        # invocation, which has to be AFTER the loop or totalSeconds records how long the run
        # took to start rather than to finish.
        $provArgs = $ctx.ProvenanceArgs
        $provenance = { New-PSMutationProvenance @provArgs -TotalSeconds $runClock.Elapsed.TotalSeconds }
        if ($RecheckFrom) {
            return Invoke-PSMutationRecheckRun @exec @doc -Exclusion $ctx.Exclusion -RecheckFrom $RecheckFrom -Plan $t -Provenance $provenance -Cfg $cfg -ProvenanceArgs $provArgs -MergeIntoBaseline:$MergeIntoBaseline -WorkerSandbox $workerSandbox
        }

        # Said before the loop, because that is when it can still be acted on -- the cost it
        # names is paid on every mutant that follows.
        # Wrapped: a PowerShell function returning an empty collection unrolls it to NOTHING,
        # so this binds $null on the ordinary path however carefully the callee types its
        # output. That $null is what reached the report as `[null]` in #158.
        $unmapped = @(Get-PSMutationUnmappedMutateFile -MutateFiles $t.Mutate -TestsByFile $t.TestsByFile)
        if ($unmapped.Count -gt 0) {
            Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Muted' `
                    -Text ("  {0} mutate file(s) have no tests entry, so every one of their mutants runs the WHOLE suite: {1}" -f `
                            $unmapped.Count, (($unmapped | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')))
        }
        # Said before the loop, on every scoped run, because a passing gate is otherwise silent
        # about the fact that it measured part of the tree -- and a number over part of a tree
        # that nobody knows is partial is the one this module exists to stop being quoted.
        if ($null -ne $ctx.ChangedFiles) {
            Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Muted' `
                    -Text (Get-PSMutationScopedRunText -ChangedCount @($ctx.ChangedFiles).Count -InScopeCount @($t.Mutate).Count `
                            -ChangedLines $ctx.ChangedLines -ReportLeaf (Split-Path $ctx.ReportPath -Leaf)))
        }
        Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Detail' `
                -Text "  Mutants to evaluate: $($cands.Count) (the killed ones are listed in batches, after a check)`n")

        # FINALLY, not catch, and the difference is the whole feature. Ctrl-C and a cancelled CI
        # job raise a pipeline STOP, which a catch block never sees -- measured: a catch beside
        # this one does not run, a finally does. Written with a catch, the partial report would
        # appear for a crash and be missing for the interruption people actually hit.
        #
        # $done is the flag rather than testing $results, because the loop returning normally
        # with zero rows is a legitimate outcome (a config whose files contribute no covered
        # candidates) and must write the ordinary empty report, not a partial one.
        # Before the try that writes a partial report, because a refusal is not an interruption:
        # nothing was evaluated, and "Interrupted after 0 of N" would say otherwise (#248).
        # The same check measures each covering suite where its mutants will run, and each mutate
        # file's deadline is sized from that (#253). The report records the largest, which is
        # what its perMutantTimeoutSeconds means; $provArgs is read when the provenance is built.
        $typeFile = Get-PSMutationTypeFile -Candidates $cands
        $fileSeconds = Assert-PSMutationWorkerGreen -Candidates $cands -TypeFile $typeFile -TestsByFile $t.TestsByFile -AllTests $t.AllTests `
            -TimeoutSeconds $ctx.TimeoutSeconds -SandboxRoot $sandbox -WorkerSandbox $workerSandbox
        $timeoutByFile = Get-PSMutationTimeoutByFile -Cfg $cfg -FileSeconds $fileSeconds
        $provArgs.PerMutantTimeoutSeconds = Get-PSMutationLargestTimeout -TimeoutByFile $timeoutByFile -Fallback $ctx.TimeoutSeconds
        # From the longest limit any mutant has: a suite can be slower in a worker than in the baseline.
        $deadline = Get-PSMutationRunDeadlineBudget -Cfg $cfg -CandidateCount $cands.Count -BaselineSeconds $ctx.Baseline.DurationSeconds `
            -TimeoutSeconds ([math]::Max($ctx.TimeoutSeconds, $provArgs.PerMutantTimeoutSeconds)) -Workers $ctx.Workers
        $partial = [System.Collections.Generic.List[object]]::new()
        $done = $false
        try {
            $results = Invoke-PSMutationLoop @exec -TypeFile $typeFile -TimeoutByFile $timeoutByFile -TestsByFile $t.TestsByFile -AllTests $t.AllTests -Sink $partial -RecordAllKillers:$($ctx.RecordAllKillers) -WorkerSandbox $workerSandbox -DeadlineSeconds $deadline -DeadlineGrows:($null -eq $cfg.runTimeoutSeconds)
            $done = $true
        }
        finally {
            if (-not $done) {
                # The test-file sizes are read HERE, inside the loop's finally, and that is the
                # only place they can be: the outer finally removes the sandbox, and reading them
                # after the run would measure a directory that is gone. They are what lets
                # -ResumeFrom tell an edited test from an added one.
                $written = Write-PSMutationPartialReport -Results @($partial) -Planned $cands.Count `
                    -ReportPath $ctx.ReportPath -Operators $ctx.Operators -SourceHashes $ctx.SourceHashes -OtherFiles $doc.OtherFiles `
                    -TestFileLength (Get-PSMutationTestFileLength -Path $t.TestFiles -SandboxRoot $sandbox) `
                    -KillersComplete $ctx.RecordAllKillers -Provenance (& $provenance)
                # Printed rather than returned: the run is being torn down, so there is no caller
                # left to hand a value to, and a file written where nobody was told about it is
                # only marginally better than no file.
                Write-PSMutationOutput -Quiet:$false -Lines (Get-PSMutationInterruptedLine -Done $partial.Count -Planned $cands.Count -Path $written)
            }
        }
        # Invoked here, not above: the elapsed time has to be read AFTER the loop, or
        # totalSeconds records how long the run took to start rather than to finish.
        # PREPENDED, not appended: the prior rows are a prefix of the candidate list, because
        # finished mutants are retired in candidate order, so this restores the order a single
        # uninterrupted run would have produced. Empty on an ordinary run.
        $results = Join-PSMutationIncrementalRow -Candidates $all -Reused $inc.Reused -Results (@($resume.PriorRows) + @($results)) -SandboxRoot $sandbox
        $summary = Write-PSMutationReport @doc -Incremental $inc.Record -Resumed:$resume.IsResume -CarriedOverUnverified @($resume.PriorRows).Count -Results $results -Thresholds $cfg.thresholds -Provenance (& $provenance) -Exclusion $ctx.Exclusion -UnmappedFiles $unmapped -MutateFiles $t.Mutate -KillersComplete ($ctx.RecordAllKillers -and $resume.KillersComplete) `
            -TestsWithoutKills (Get-PSMutationTestWithoutKill -Results $results -TestsByFile $t.TestsByFile -AllTests $t.AllTests -SandboxRoot $sandbox) `
            -TestFileLength (Get-PSMutationTestFileLength -Path $t.TestFiles -SandboxRoot $sandbox) `
            -ChangedFiles $ctx.ChangedFiles -ChangedLines $ctx.ChangedLineRecord -InScopeFile $ctx.InScopeFile -Unexamined $ctx.Unexamined
        # Right after the report and from the same rows, so the two files describe one run. Only
        # here, on the path that scored: a recheck returned above and an interrupted run never
        # reaches this line, and neither may write a log that would close alerts it did not
        # re-examine.
        Write-PSMutationOutput -Quiet:$Quiet -Lines @(Export-PSMutationSarif -Path $ctx.SarifPath -Results $results `
                -Operators $ctx.Operators -Equivalents $cfg.equivalents -Summary $summary `
                -ModuleVersion "$($ctx.ProvenanceArgs.ModuleVersion)")
        $band = Get-PSMutationScoreBand -Cfg $cfg
        Write-PSMutationOutput -Quiet:$Quiet -Lines @(Export-PSMutationMutationTestingReport -Path $ctx.MutationTestingReportPath `
                -Results $results -Candidates $all -SandboxRoot $sandbox -Equivalents $cfg.equivalents -High $band.High -Low $band.Low `
                -ModuleVersion "$($ctx.ProvenanceArgs.ModuleVersion)")
        $summaryLines = Get-PSMutationSummaryLine -Summary $summary -Results $results `
            -High $band.High -Low $band.Low -ReportPath $ctx.ReportPath -Equivalents $cfg.equivalents -Exclusion $ctx.Exclusion -PerFile (Get-PSMutationPerFileScore -Results $results -Equivalents $cfg.equivalents)
        Write-PSMutationOutput -Quiet:$Quiet -Lines $summaryLines
        # Annotations are NOT passed -Quiet, and that is the point rather than an oversight.
        # -Quiet exists so a CI log is not filled with several hundred progress lines, and CI is
        # exactly where a survivor most needs to be visible: suppressing both leaves a failed
        # gate printing a score and nothing else, which is a backstop that cannot say what
        # failed. The switch silences the LOG; a finding is not log.
        $annotationHost = Get-PSMutationAnnotationHost
        if ($annotationHost) {
            # @() because a run with NOTHING to annotate yields no lines at all, and -Lines
            # accepts an empty collection but not $null. Without it a clean run under Actions
            # throws on binding -- so the green path would be the one that crashed.
            # -Quiet:$false rather than omitting the switch. Not decoration: an omitted switch
            # is UNBOUND on the call, and a Should-Invoke filter that mentions $Quiet then has
            # to resolve it -- $false, or the caller's own $Quiet further up the scope chain --
            # and the two answers are not the same on every PowerShell. Binding it explicitly
            # makes every renderer call carry the parameter, so no filter anywhere can be
            # ambiguous about which calls it selected.
            #
            # It also says the thing out loud at the call site: annotations are deliberately
            # NOT suppressed, because -Quiet silences the log and a finding is not log.
            Write-PSMutationOutput -Quiet:$false -Lines @(Get-PSMutationAnnotationLine -Lines $summaryLines -Format $annotationHost)
        }

        # The reason first, and the exit code derived from it, so the two cannot disagree about
        # the same run.
        # The accepted-survivor baseline, when the config names one. Applied AFTER the report is
        # written, so a run that fails here still leaves the evidence a reader needs to act on.
        # The work is in Report.ps1: this file keeps the one line that decides whether to do it.
        $baselinePath = Get-PSMutationSurvivorBaselinePath -Cfg $cfg -SourceRoot $root
        $baselineFault = $baselinePath ?
            @(Invoke-PSMutationSurvivorBaseline -BaselinePath $baselinePath -Results $results `
                -MutateFiles @($cfg.mutate) -Equivalents $cfg.equivalents -InScopeFile $ctx.InScopeFile -Unexamined $ctx.Unexamined `
                -Exclusion $ctx.Exclusion -Update:$UpdateBaseline -Quiet:$Quiet) : @()

        # The reason first, and the exit code derived from it, so the two cannot disagree about
        # the same run.
        # A scoped run that matched no mutable file. Computed once and read by both, so the
        # reason and the code cannot disagree about the same run.
        $emptyScope = ($null -ne $ctx.ChangedFiles) -and (@($t.Mutate).Count -eq 0)
        $noChangedMutant = Test-PSMutationNoChangedMutant -PerFile $ctx.PerFile
        $verdict = @{ Summary = $summary; Thresholds = $cfg.thresholds; BaselineFault = $baselineFault; EmptyScope = $emptyScope; NoChangedMutant = $noChangedMutant }
        $reason = Get-PSMutationFailureReason @verdict
        $exit = Get-PSMutationExitCode @verdict
        Write-PSMutationOutput -Quiet:$Quiet -Lines @(Get-PSMutationNothingToMutateLine -FailureReason $reason `
                -EmptyScope $emptyScope -NoChangedMutant $noChangedMutant -ChangedCount @($ctx.ChangedFiles).Count)
        return ConvertTo-PSMutationRunResult -Summary $summary -ExitCode $exit -FailureReason $reason `
            -ChangedFiles $ctx.ChangedFiles
    }
    finally {
        # The worker processes outlive individual mutants by design; they must not outlive the run, or a
        # long-lived host keeps one per worker per completed run.
        Close-PSMutationWarmRunspacePool
        foreach ($dir in (@($sandbox) + @($workerSandbox) + @($spare.Made))) { Remove-PSMutationSandbox -SandboxRoot $dir }
        Remove-PSMutationDoneSandbox
    }
}


function Invoke-PSMutation {
    <#
    .SYNOPSIS
        Run mutation testing over a set of PowerShell files and score how many
        injected faults ("mutants") the Pester suite catches ("kills").

    .DESCRIPTION
        All work happens in a throwaway temp sandbox: the source subtrees are copied
        out, mutants are spliced into the COPY, and the tests run from the copy - so
        tracked source is never modified, even if the run is killed mid-way. Returns
        a summary object; report-only unless the config sets thresholds.break.

    .PARAMETER ConfigFile
        Binds from the pipeline by value and by property name, so a list of configs can be piped
        in and each is an independent run -- see the monorepo example.

        Path to a JSON config: mutate, tests, operators, coveredLinesOnly, thresholds,
        reportPath, sandboxSubtrees.

        The format is DEFINED by schemas/v1/config.schema.json, which ships beside this module
        and is what the module itself validates against -- so it cannot describe a config this
        module would reject. Point a config's $schema at it for editor completion. The README
        carries the same table with prose around it.

    .PARAMETER SourceRoot
        Root of the code under test; config paths are relative to it. Defaults to the
        current directory. Must be a DIRECTORY -- a file is refused, because every path in the
        config would then resolve against a file and nothing the config names would be found.

        Binds from the pipeline by property name, with `FullName` aliased, so
        `Get-ChildItem -Directory | Invoke-PSMutation -ConfigFile ./c.json` means "mutate each of
        these". `PSPath` is deliberately NOT aliased: it is provider-qualified
        (`Microsoft.PowerShell.Core\FileSystem::/x`), and every config path is resolved against
        this one.

        Piping FILES binds -ConfigFile by value AND -SourceRoot from the same object's FullName,
        which points the root at the config file. That is refused by name rather than left to
        surface later as a puzzling sandbox error.

    .PARAMETER Incremental
        Reuse the previous report's verdict for every mutate file nothing has touched (#255): the
        file, its covering tests, and every other source file its covering suite executed, all
        byte-identical. The previous report is the one at `reportPath`; only a full run's report
        that recorded incremental data is read, so the first -Incremental run evaluates everything
        and records it. The run says how many verdicts it reused before it starts, and the report
        marks each reused row. A file a suite reads as data, or an installed module, is not part of
        the key: after changing one, run without -Incremental.

    .PARAMETER ResumeFrom
        Path to a PARTIAL report -- the one an interrupted run leaves behind. Continues that run
        instead of starting over: the mutants it already recorded are carried over, and only the
        ones it never reached are evaluated.

        The result is a COMPLETE run and carries a real score, which is what separates this from
        -RecheckFrom. What it cannot claim is that one run stood behind all of it, so the report
        says `resumed` and `carriedOverUnverified`.

        It refuses rather than resuming when the carried-over verdicts may be stale, on the same
        terms -MergeIntoBaseline uses: the report must be numbered against the same source and
        the same operator set, and no mapped test file may have SHRUNK or disappeared. Adding a
        test cannot revive a mutant the earlier run killed; editing or deleting one can, and a
        resume never looks at it again. No other file in the sandboxed folders may have changed,
        appeared or disappeared either, such as a helper or a data file that the tests use.
        A report made with killersFirst on is refused too: that
        setting, which 0.11.0 removed, could count a surviving mutant as killed. Reports written
        before 0.10.1 do not record it, so they are refused as well. So is a report from before 0.11.0
        with a mutant that ran out of time: it ran only once, and a busy machine can cause that.

        Up to one worker-count's worth of mutants may be re-evaluated, because a mutant can finish
        without being recorded -- the run is retired in candidate order, so anything past the last
        recorded one is simply run again.

    .PARAMETER RecheckFrom
        Path to a report from a previous run -- full or from an earlier recheck.
        Evaluates ONLY the mutants that report recorded as survivors, minus any declared
        equivalent, which is the fast inner loop while you are writing assertions.

        Chaining is the point: recheck a recheck and each round evaluates only what the
        previous one left alive, so the loop shortens as you close in rather than
        restarting from the full set every time. Rounds overwrite one
        <report>.recheck.json; the full report is never written by a recheck.

        This is not a measurement and does not produce a score: the set is filtered,
        so no percentage over it means anything, thresholds are not applied, and the
        result is written to a separate <report>.recheck.json so the full baseline
        cannot be overwritten by a partial run.

        It is also only sound for test changes that purely ADD assertions. Editing or
        deleting an existing test can revive a mutant that was killed before, and a
        recheck never evaluates those -- so finish with a full run before trusting a
        number or moving a threshold.

    .PARAMETER ChangedLine
        Narrow a -ChangedFile run further, to the lines a pull request changed. A hashtable: each
        key a file named the way -ChangedFile names it, each value the line numbers that changed
        in it, counted from 1 as a diff counts them.

            Invoke-PSMutation -ConfigFile ./c.json -ChangedFile 'src/a.ps1', 'src/b.ps1' `
                -ChangedLine @{ 'src/a.ps1' = 12, 13, 40 }

        THE CALLER COMPUTES THE LINES, for the reason it computes the diff: they need a base, and
        every way that goes wrong -- a ref never fetched, a merge base that is not the reviewer's --
        goes wrong in the caller's environment, where it can be fixed. A pull request's own
        changed lines are what a reviewer reads, and the caller already has them.

        It REFINES -ChangedFile and never replaces it. Without -ChangedFile it is refused, and so
        is a key that names no file of -ChangedFile, or a line number that is not a whole number
        from 1 up. A file of -ChangedFile with NO key is mutated whole -- the shape for a file the
        caller wants measured in full, such as one just added to `mutate`. An EMPTY list is
        allowed: the file changed and no line of it is left, as after a pure deletion, so it
        yields no mutant.

        When no mutant is on a named line -- a changed comment, a pure deletion -- there is nothing
        to score, and the run passes whatever thresholds.break says. A mutant that IS on one and
        that no test covers still counts against it.

        A mutant is kept when ANY changed line lies between its first line and its last,
        inclusive: the lines of the code it replaces, not of the whole statement. For a condition
        spanning three lines and changed on the third, ConditionForcing keeps its mutants, because
        it replaces the condition; a mutant of one operator in it needs that operator's own line.

        The removed mutants are numbered before they are removed, so every other mutant keeps the
        id a full run gives it. They are counted as `Unchanged` per file, and the scoped report
        records the lines as `changedLines` and the count as `skippedAsUnchanged`. A declared
        equivalent whose mutant was removed this way is not called stale, and an accepted survivor
        in the survivor baseline is not called fixed, because nothing looked at it; a declaration that matches no mutant at all still is. Everything
        -ChangedFile refuses -- -RecheckFrom, -ResumeFrom, -UpdateBaseline, -MergeIntoBaseline,
        -Incremental -- is refused here too, and -ListOnly previews the narrowed set.

    .PARAMETER ListOnly
        Print what this config WOULD mutate -- per file, per operator, and how many candidates
        survive the coveredLinesOnly filter -- then stop. No mutant is evaluated, no report is
        written and no score is produced.

        It answers the question you have when you are least sure: adding a file to `mutate`,
        changing operators, or wondering why a file scores 100%. A file that produces no
        candidate at all scores a VACUOUS 100% and contributes nothing, and in a blended score
        that is invisible -- two files in a real repository were in exactly that state. This
        names them, in seconds, along with the files whose candidates the coverage filter
        removed entirely. Different faults with different fixes, so they are listed apart.

        Cost: the baseline suite runs ONCE, because `coveredLinesOnly` is part of what would
        actually be mutated and a preview that skipped it would answer a different question than
        the run does. That filter defaults to ON, so this is the ordinary case; set it to false
        and the preview is a parse. Either way it never pays the mutants x suite a run pays --
        which is minutes against seconds on any repository worth previewing.

    .PARAMETER Quiet
        Suppress the console output: the banner, the per-mutant progress lines and the
        closing summary. The JSON report is still written and the result object is still
        returned, so nothing is lost -- only the narration. A line about something that was not
        checked, such as a -ChangedFile name that is no file on disk, is still shown.

        Worth using in CI, where a build log gains nothing from a line per mutant. Worth
        leaving OFF interactively, where those lines are the only sign of progress during
        a run that can take minutes, and survivors appear in yellow as they are found
        rather than all at the end.

    .OUTPUTS
        [pscustomobject]. Two shapes, sharing Mode, ExitCode and FailureReason so a caller that
        did not choose the mode can still branch on the result:

            full     @{ Mode='Full'; Score; Killed; Survived; Total; ExitCode; FailureReason;
                        StaleEquivalents; DeclaredEquivalent }
            recheck  @{ Mode='Recheck'; PriorSurvivors; Rechecked; NowKilled; StillSurviving;
                        ExitCode; FailureReason }
            list     @{ Mode='List'; Files; Produced; Total; Ignored; Unchanged; FilesWithNoCandidate;
                        FilesEmptiedByCoverage; BaselineMeasured; ExitCode; FailureReason }

        ONE object per config. Configs piped in are processed as they arrive rather than
        collected first, so a monorepo gating twenty packages sees the first verdict in the time
        the first run takes -- and a caller wanting an overall verdict folds the results:

            $worst = $configs | Invoke-PSMutation -Quiet | Sort-Object ExitCode -Descending |
                Select-Object -First 1

        A -ChangedFile run returns the FULL shape with Mode='Changed' and ChangedFiles naming the
        scope. ChangedFiles is $null on an unscoped run -- absent and empty are different answers,
        and only absent may be read as a measurement of everything in `mutate`.

        FailureReason is 'None', 'StaleEquivalents' or 'BelowThreshold'. It exists because
        ExitCode 1 means either of the last two, and the difference decides what to go and fix:
        a stale declaration is a false statement in the config inflating the score, not a
        shortfall to write tests against.

        A -ListOnly ExitCode is always 0 for the same reason a recheck's is: it evaluates
        nothing, so it has no verdict and must not manufacture one. What it hands back instead is
        the two vacuous-100% sets by name, so a caller can fail its own build on them.

        A recheck ExitCode is always 0. It applies no thresholds by design -- it answers "is this
        one dead yet" over a set you chose, and a verdict over a chosen subset is the filtered
        number this module exists to stop people quoting. Read StillSurviving.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./psmutant.config.json

        A full run. Prints a coloured score, lists the survivors to go and kill, and
        writes the JSON report named by the config's reportPath.

    .EXAMPLE
        $r = Invoke-PSMutation -ConfigFile ./psmutant.config.json -Quiet
        if ($r.ExitCode -ne 0) { throw "Mutation run failed: $($r.FailureReason)" }

        A CI gate. -Quiet drops the per-mutant progress lines, which are worth watching
        interactively and are noise in a build log.

        Read FailureReason rather than assuming the score. ExitCode 1 also means a stale
        equivalence declaration, which fires at any score and in report-only mode -- so a
        message hardcoded to "below the threshold" is a false statement about that run, and on
        a destroyed CI runner it is the only thing left.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./c.json -RecheckFrom ./reports/ps-mutation.json

        Re-run ONLY the mutants the previous report recorded as survivors -- the fast
        inner loop while you are writing assertions to kill them. Declared equivalents
        are skipped, since the config already argues no test can kill those.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./c.json -RecheckFrom ./reports/ps-mutation.json
        Invoke-PSMutation -ConfigFile ./c.json -RecheckFrom ./reports/ps-mutation.recheck.json

        A recheck report seeds the next recheck, so the loop NARROWS: five survivors,
        kill two, and the second round evaluates three rather than five again. Each round
        overwrites the same *.recheck.json; the full report is never touched.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./c.json -ListOnly

        What would this config mutate? Prints a per-file, per-operator breakdown and stops --
        no mutant evaluated, no report written. The line to look for is a file with 0
        candidates: it scores a vacuous 100% that a blended number cannot show you.

    .EXAMPLE
        $p = Invoke-PSMutation -ConfigFile ./c.json -ListOnly -Quiet
        if ($p.FilesWithNoCandidate.Count -gt 0) { throw "no mutants: $($p.FilesWithNoCandidate -join ', ')" }

        The same preview as a gate of your own. The module will not fail the run for you --
        a file with nothing to mutate is not always a mistake -- but it names the files so
        a repository that considers it one can say so.

    .EXAMPLE
        $changed = git diff --name-only origin/main...HEAD
        $r = Invoke-PSMutation -ConfigFile ./c.json -ChangedFile $changed
        exit $r.ExitCode

        A per-PR gate. Only the changed files in `mutate` are evaluated, so the run costs a
        fraction of a full one, and the score is about the code under review rather than the
        repository. A pull request touching no mutable file passes and says so.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./c.json -ChangedFile $changed -ListOnly

        What would this pull request mutate? The one combination -ListOnly permits, and the
        cheapest use either has.

    .EXAMPLE
        $lines = @{ 'src/a.ps1' = 12, 13, 40; 'src/gone.ps1' = @() }
        $r = Invoke-PSMutation -ConfigFile ./c.json -ChangedFile 'src/a.ps1', 'src/b.ps1', 'src/gone.ps1' `
            -ChangedLine $lines
        exit $r.ExitCode

        A per-PR gate on the changed LINES. src/a.ps1 is mutated only where a mutant touches line
        12, 13 or 40; src/b.ps1 has no key and is mutated whole; src/gone.ps1 lost lines and kept
        none, so it yields no mutant.

    .EXAMPLE
        Get-ChildItem ./packages -Directory |
            Invoke-PSMutation -ConfigFile ./psmutant.config.json -Quiet |
            Where-Object ExitCode -ne 0

        A monorepo gating per package. One run per directory, each with its own sandbox, baseline
        and report, and the failures filtered out of the result stream. Before this the spelling
        was a foreach with the exit codes collected by hand.

    .EXAMPLE
        Invoke-PSMutation -ConfigFile ./c.json -SourceRoot ../other-repo

        Mutate a different repository. Every path in the config is relative to
        -SourceRoot, which defaults to the current directory.

    .LINK
        https://github.com/Fortigi/PSMutant
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # By VALUE and by PROPERTY NAME. By value is the monorepo case -- a list of config paths
        # piped in, one independent run each. By property name is for an object a caller built,
        # selected or filtered, which is the ordinary shape once anything upstream is doing work.
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)] [string]$ConfigFile,
        # FullName aliased, so `Get-ChildItem -Directory | Invoke-PSMutation -ConfigFile x` means
        # "mutate each of these". PSPath is deliberately NOT aliased: it is provider-qualified
        # (Microsoft.PowerShell.Core\FileSystem::/x), and every path in the config is resolved
        # against this one -- the sibling module refused the same alias for the same reason.
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('FullName')]
        [string]$SourceRoot = (Get-Location).Path,
        [string]$RecheckFrom,
        # Continue an interrupted run from the PARTIAL report it left. AllowEmptyString so an
        # explicit '' behaves as absent rather than as a path that cannot be read -- the same
        # shape Invoke-PSMutationRun takes it in, so there is one meaning of "not a resume".
        [AllowEmptyString()] [string]$ResumeFrom,
        # Reuse the previous report's verdicts for the files nothing touched (#255).
        [switch]$Incremental,
        # Preview the mutant set and stop. Evaluates nothing, so it refuses to combine with
        # any switch that acts on verdicts -- see Get-PSMutationModeFault.
        [switch]$ListOnly,
        # Scope the run to the files a pull request changed. The CALLER computes the diff -- see
        # the .PARAMETER block for why there is no -ChangedSince. AllowEmptyString so a list of
        # blanks reaches Get-PSMutationChangedFileFault, whose message names the likely cause.
        [AllowEmptyString()] [string[]]$ChangedFile,
        # Narrow the -ChangedFile files to the lines a pull request changed: file -> line numbers.
        [hashtable]$ChangedLine,
        [switch]$Quiet,
        # Record this run's survivors as the accepted baseline. Writes even on a failing run --
        # see the call site.
        [switch]$UpdateBaseline,
        # With -RecheckFrom: fold this recheck's verdicts back into the report it was seeded
        # from, instead of leaving the baseline stale until the next full run.
        [switch]$MergeIntoBaseline
    )

    # PROCESS, not end. Each config is an independent run with its own sandbox, baseline and
    # report, so one starts as soon as its config arrives rather than after the last one -- and a
    # monorepo gating twenty packages sees the first verdict in the time the first run takes.
    # That differs from the sibling module's gate, where the verdict is about the whole selection
    # and everything must be collected before any of it means anything.
    #
    # One result object per config. A caller wanting an overall verdict folds them, which the
    # .OUTPUTS block says rather than leaving to be discovered.
    process {
        Invoke-PSMutationRun -ConfigFile $ConfigFile -SourceRoot $SourceRoot -RecheckFrom $RecheckFrom `
            -ResumeFrom $ResumeFrom `
            -ChangedFile $ChangedFile -ChangedFileBound $PSBoundParameters.ContainsKey('ChangedFile') `
            -ChangedLine $ChangedLine -ListOnly:$ListOnly -Quiet:$Quiet -UpdateBaseline:$UpdateBaseline `
            -MergeIntoBaseline:$MergeIntoBaseline -Incremental:$Incremental
    }
}
