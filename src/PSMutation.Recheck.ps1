<#
.SYNOPSIS
    Re-evaluating only the mutants that survived a previous run.

.DESCRIPTION
    The write-tests-kill-survivors loop is the slow part of using this tool: every
    iteration re-runs the whole mutant set, and the mutants you already killed cost
    exactly as much as the ones you are working on. A recheck runs ONLY the mutants
    a previous report recorded as survivors.

    This is a development-loop convenience, and it is deliberately not a
    measurement:

      * It cannot produce a mutation score. Killing 6 of 10 previous survivors is
        not "60%" of anything -- the denominator is a filtered set.
      * It is sound only for test changes that are purely ADDITIVE. Editing or
        deleting an existing test can bring a previously-killed mutant back to
        life, and a recheck never looks at those, so it would report success while
        the real score fell. Run the full set before trusting a number or moving a
        threshold.

    Both facts are enforced rather than documented-and-hoped: the recheck writes to
    its own report path so it can never overwrite the full baseline, its console
    summary reports counts instead of a score, and thresholds are not applied.

    MATCHING. A mutant is identified by (File, Id). Id comes from the order the AST
    walk emits candidates, so it is stable for a given file content and operator
    set -- and meaningless if either changed. Rather than silently matching the
    wrong mutants, a recheck refuses to run when the recorded source hash or
    operator set no longer matches. That is why the report carries both.

    Compatibility, selection and the run itself, in one file.
#>

# The first version that numbers mutants as this one does. A report names a mutant by its number, and a change
# in which code gets mutants moves the numbers with no change in the source or the operators. Move this
# with every such change.
$script:PSMutationNumberedSince = [version]'0.12.1'

function Get-PSMutationSourceHash {
    # SHA256 of a file's bytes, lowercase hex. Used to prove the source a report
    # was produced from is byte-identical to the source in front of us now.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    # A stream, because an array cannot hold a data file of 2 GB or more.
    $stream = [System.IO.File]::OpenRead($Path)
    try { return [System.BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Get-PSMutationTestFileLength {
    <#
    .SYNOPSIS
        Each mapped test file's size, keyed by the path the config names it by.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Path,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    # HERE rather than in Report.ps1, where it started. That file is a documented SINK: it
    # serialises what it is handed and reaches into no other layer, and this needs the sandbox
    # path converter -- so putting it there created a Report -> Sandbox edge the layering gate
    # refused. It sits beside Get-PSMutationSourceHashMap instead, which does the same job for
    # source files and keys its map the same way.
    #
    # Keyed by the path RELATIVE TO THE SANDBOX, exactly as Get-PSMutationSourceHashMap keys its
    # hashes, and for the same reason: the absolute path contains the run's pid and its random
    # sandbox token, so it can never match a later run's. Keyed that way the map was written and
    # then compared against keys that differed every time -- the merge gate saw a baseline whose
    # every test file was "gone".
    #
    # A file that cannot be read is simply absent, and the merge gate reads that as "was in the
    # baseline and is gone", which is the honest answer: a test that is not there cannot be
    # holding up any mutant's status.
    $out = @{}
    foreach ($p in $Path) {
        # Hidden ones too: Pester runs such a file as part of its folder.
        $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($item) { $out[(ConvertFrom-PSMutationSandboxPath -Path $p -SandboxRoot $SandboxRoot)] = [int]$item.Length }
    }
    return $out
}

function Get-PSMutationSourceHashMap {
    # displayPath -> hash, for every file in the mutate set.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $map = @{}
    foreach ($f in $MutateFiles) {
        $map[(ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot)] = Get-PSMutationSourceHash -Path $f
    }
    return $map
}

function Get-PSMutationOwnFile {
    # The files that are PSMutant's own, as full paths, whether they are there or not: the config, and what a
    # run writes. Not compared, because the report is another one after every run, and a declared equivalent or
    # an accepted survivor changes no verdict.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg, [Parameter(Mandatory)] [string]$ConfigFile, [Parameter(Mandatory)] [string]$SourceRoot)
    $report = Get-PSMutationReportPath -Cfg $Cfg -SourceRoot $SourceRoot
    $all = @(
        (Resolve-Path -LiteralPath $ConfigFile).ProviderPath
        Get-PSMutationSurvivorBaselinePath -Cfg $Cfg -SourceRoot $SourceRoot
        $report
        Get-PSMutationRecheckReportPath -ReportPath $report
        Get-PSMutationScopedReportPath -ReportPath $report
        foreach ($key in 'sarifPath', 'mutationTestingReportPath') {
            Get-PSMutationOptionalOutputPath -Cfg $Cfg -Key $key -SourceRoot $SourceRoot
            Get-PSMutationOptionalOutputPath -Cfg $Cfg -Key $key -SourceRoot $SourceRoot -Scoped $true
        })
    return $all | Where-Object { $_ }
}

function Get-PSMutationOtherFileHash {
    # Every other file a test can run or read: each one in the sandbox that is neither mutated nor a mapped
    # test file, which both have a check of their own. A test HELPER is one, and a JSON fixture. Hidden ones
    # too: a change to one of those would leave an old verdict standing. Repo-relative, sorted.
    #
    # Of every kind: which files a test reads is not known, and a list of kinds misses one without a word. Only
    # what is in a .git folder is left out. git writes there at every command.
    #
    # Called before the first test runs: a file that a test makes under a random name would be new in every run.
    #
    # Rows and not a table, because names that differ only in capitals are two files on Linux, and a JSON
    # object with both can't be read back.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The mutated files, the mapped test files and what PSMutant itself writes.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Exclude,
        # Whether names that differ only in capitals are two files. Elsewhere the config may spell one otherwise.
        [bool]$CaseSensitive = $IsLinux
    )
    $known = [System.Collections.Generic.HashSet[string]]::new($CaseSensitive ? [System.StringComparer]::Ordinal : [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $Exclude) { [void]$known.Add([System.IO.Path]::GetFullPath($e)) }
    $found = foreach ($f in Get-ChildItem -LiteralPath $SandboxRoot -Recurse -File -Force) {
        if ($known.Contains($f.FullName)) { continue }
        $rel = ConvertFrom-PSMutationSandboxPath -Path $f.FullName -SandboxRoot $SandboxRoot
        if ("/$rel" -like '*/.git/*') { continue }
        [pscustomobject]@{
            file = $rel
            hash = Get-PSMutationSourceHash -Path $f.FullName
        }
    }
    return , @($found | Sort-Object -Property file -CaseSensitive)
}

function Get-PSMutationOtherFileFault {
    # Why the verdicts of this report may no longer hold, as far as the project's other files go, as text.
    # Nothing when they do. Pure.
    #
    # New ones too: a test can load every file of a folder without naming it. Which test uses which file is
    # not recorded, so each change counts for every verdict.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # What that report recorded, as read back from JSON.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] $Prior,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Current,
        [Parameter(Mandatory)] [hashtable]$CurrentTests
    )
    $faults = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Prior) {
        $faults.Add('that report records nothing about the other files that the tests use -- run the full set once to regenerate it')
        return , $faults.ToArray()
    }
    $was = [System.Collections.Generic.Dictionary[string, string]]::new()
    foreach ($p in $Prior) { $was[$p.file] = $p.hash }
    $new = [System.Collections.Generic.List[string]]::new()
    $changed = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $Current) {
        if (-not $was.ContainsKey($c.file)) { $new.Add($c.file) }
        elseif ($was[$c.file] -ne $c.hash) { $changed.Add($c.file) }
        [void]$was.Remove($c.file)
    }
    # One that is a mapped test file now is not gone.
    $gone = [string[]]@(foreach ($name in $was.Keys) { if (-not $CurrentTests.ContainsKey($name)) { $name } })
    foreach ($kind in @{ What = 'changed'; Name = $changed }, @{ What = 'new'; Name = $new }, @{ What = 'gone'; Name = $gone }) {
        if ($kind.Name.Count -eq 0) { continue }
        $faults.Add("since that report was written, these files that a test can run or read are $($kind.What): $(Join-PSMutationCappedList -Item $kind.Name)")
    }
    return , $faults.ToArray()
}

function Get-PSMutationMergeFault {
    <#
    .SYNOPSIS
        Why this recheck may not be folded back into its baseline, as text. Nothing when it may.
    #>
    # object[], not string[]: both returns use the unary comma so an empty result survives the
    # pipeline as an empty array rather than $null, and that wrapper is an object[].
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # What the baseline recorded about each mapped test file: name -> @{ length }.
        $BaselineTests,
        [Parameter(Mandatory)] [hashtable]$CurrentTests,
        # The same for the other files, and what Get-PSMutationOtherFileHash gives for them now.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] $BaselineFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$CurrentFiles
    )
    # A merge carries over the status of every mutant the recheck did NOT evaluate, and those
    # statuses are only as good as the tests that produced them. Adding a test cannot revive a
    # mutant the baseline killed; EDITING or DELETING one can, and a recheck never looks at it --
    # so a merged report would confidently show a mutant dead that is alive again.
    #
    # The existing compatibility guard cannot help: it watches the SOURCE, and this is a question
    # about the tests.
    $faults = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $BaselineTests) {
        $faults.Add('the baseline records nothing about its test files, so there is no way to tell whether a carried-over status still holds -- run the full set once to regenerate it')
        return , $faults.ToArray()
    }
    foreach ($name in ($BaselineTests.PSObject.Properties.Name | Sort-Object)) {
        if (-not $CurrentTests.ContainsKey($name)) {
            $faults.Add("$name was in the baseline and is gone -- every mutant it killed is carried over unverified, and a deleted test is exactly what revives one")
            continue
        }
        # LENGTH, not hash, and the difference is the whole usable range of this feature. Hash
        # equality answers "unchanged", which is far too strict: the recheck loop IS write a test,
        # re-run, and writing a test changes the file it lives in. Refusing a merge whenever a
        # test file changed would refuse the loop this exists to serve.
        #
        # Length is a NECESSARY-not-sufficient signal in the safe direction. A file that shrank
        # lost something, and losing an assertion is what revives a mutant. A file that grew may
        # still have had an assertion weakened in the same edit -- which is why growth permits the
        # merge rather than certifying it, and why the merged report always says how many mutants
        # were carried over without being re-evaluated.
        # The recorded value IS the length. Reading `.length` off it looked natural and is a trap:
        # PowerShell gives a scalar a .Length of 1, so the comparison became "is 150 less than 1"
        # and never fired. The unit probe missed it because its fixture nested the number in an
        # object -- a shape the report never writes -- which is the fixture-does-not-match-reality
        # failure, caught only by running the thing end to end.
        $was = [int]$BaselineTests.$name
        if ([int]$CurrentTests[$name] -lt $was) {
            $faults.Add("$name is shorter than when the baseline was written ($([int]$CurrentTests[$name]) bytes against $was) -- something was removed, and a merge would carry over every mutant it used to kill")
        }
    }
    $other = Get-PSMutationOtherFileFault -Prior $BaselineFiles -Current $CurrentFiles -CurrentTests $CurrentTests
    $faults.AddRange([string[]]$other)
    return , $faults.ToArray()
}

function Get-PSMutationShortcutFault {
    <#
    .SYNOPSIS
        Why no run may take over the verdicts of a report whose kills an older version can have got
        wrong, or an empty string. Pure.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report
    )
    # killersFirst could count a surviving mutant as killed, and a carried-over kill is never run again.
    if ($Report.killersFirst -eq $false) { return Get-PSMutationSingleRunFault -Report $Report }
    # Only the report's own word counts. killersComplete looks like proof that every mutant ran its
    # whole files, but a merge by an older version left it true on a report it had added such kills to.
    $why = $null -eq $Report.killersFirst ? 'does not record whether killersFirst was on' : 'was made with killersFirst on'
    return "that report $why. That setting could count a surviving mutant as killed, and those kills would be carried over"
}

function Get-PSMutationSingleRunFault {
    # Why the kills of this report that name no failed test may not be carried over, or an empty
    # string. Pure.
    #
    # Before 0.11.0 one run was enough for such a kill, also when the machine was only busy or an
    # earlier mutant had left something behind. A report without any is as good as a new one, so it is
    # refused for its rows and not for its version.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Report)
    $count = @(foreach ($m in $Report.mutants) { if (Test-PSMutationUnnamedKill -Row $m) { $m } }).Count
    if ($count -eq 0 -or $Report.unnamedKillsRepeated) { return '' }
    return ("that report counts $count mutant(s) as killed after one run that names no failed test, such as a timeout. " +
        'A busy machine or an earlier mutant can cause that too, and those kills would be carried over')
}

function Get-PSMutationMergeTargetFault {
    <#
    .SYNOPSIS
        Why a recheck can never be merged into this report, or an empty string.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report
    )
    # A merge writes a score. A partial report holds the mutants that ran first and a recheck report
    # holds an earlier run's survivors, so a score over either is a percentage of a subset nobody
    # chose -- and the report schema refuses one there.
    if ($Report.mode -notin 'Partial', 'Recheck') {
        $shortcut = Get-PSMutationShortcutFault -Report $Report
        return $shortcut ? "$shortcut. Run the full set once, then merge into its report." : ''
    }
    # Only a partial report can be resumed, so a recheck report must not be sent there.
    $next = $Report.mode -eq 'Partial' ? 'Continue that run with -ResumeFrom, or run the full set.' : 'Merge into the full report instead.'
    return "that report is '$($Report.mode)', and a merge writes a score, which only a report of a finished run can carry. $next"
}

function Get-PSMutationMergedMutant {
    <#
    .SYNOPSIS
        The baseline's mutants with the rechecked ones' statuses applied.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Baseline,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rechecked
    )
    # Keyed on (File, Id), the key the recheck chose its candidates by. Not on the key equivalence
    # declarations use: two mutants of one function can share a description, and the verdict on one
    # would then be written over the other, which this recheck may never have run. An Id names the
    # same mutant only for identical source and operators, and the compatibility gate has already
    # refused a report for which that does not hold.
    $byKey = @{}
    foreach ($r in $Rechecked) { $byKey["$($r.File)|$($r.Id)"] = $r }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($b in $Baseline) {
        $key = "$($b.File)|$($b.Id)"
        if ($byKey.ContainsKey($key)) {
            # The recheck looked at this one, so its verdict is current. Everything else about the
            # row -- file, line, operator, description -- comes from the baseline, because that is
            # where it was measured and the recheck row is a projection of the same mutant.
            $fresh = $byKey[$key]
            $row = [pscustomobject]@{
                Id = $b.Id; Function = $b.Function; File = $b.File; Line = $b.Line
                Operator = $b.Operator; Description = $b.Description
                Status = $fresh.Status; KilledBy = @($fresh.KilledBy)
            }
            # Each only where the recheck row has it: a kill no test file could be named for has no
            # KilledByFile, and only a kill that no test made (#329) has KilledByError.
            foreach ($p in $fresh.PSObject.Properties.Where({ $_.Name -in 'KilledByFile', 'KilledByError' })) {
                $row | Add-Member -NotePropertyName $p.Name -NotePropertyValue @($p.Value)
            }
            $out.Add($row)
        }
        else { $out.Add($b) }
    }
    return , $out.ToArray()
}

function Get-PSMutationMergedBaseline {
    <#
    .SYNOPSIS
        The baseline document with this recheck's verdicts applied, and the caveat recorded in it.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Baseline,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rechecked,
        # What each mapped test file measures NOW, which is what the rechecked verdicts were
        # decided against.
        [Parameter(Mandatory)] [hashtable]$TestFileLength,
        # When the merge happened. generatedAt stays the time of the run that measured the rest.
        [Parameter(Mandatory)] [string]$MergedAt,
        $Equivalents,
        # The mutants inside ignored calls, as result rows. From this run: the report only counts them.
        [AllowEmptyCollection()] [object[]]$IgnoredRow = @()
    )
    $merged = Get-PSMutationMergedMutant -Baseline @($Baseline.mutants) -Rechecked $Rechecked
    $doc = $Baseline
    $doc.mutants = $merged
    $doc.survivors = @($merged | Where-Object Status -eq 'Survived')
    # A test file that was added since ran against the rechecked mutants only, so nobody knows whether it
    # kills anything, and the list would leave it out without a word. Read before testFiles is replaced.
    if (@($TestFileLength.Keys | Where-Object { $_ -notin $Baseline.testFiles.PSObject.Properties.Name }).Count -gt 0) {
        $doc.PSObject.Properties.Remove('testsWithoutKills')
    }
    # RE-SCORED from the merged rows. Writing the rows without re-folding the totals leaves the
    # document self-contradictory -- new verdicts under the old number -- which is worse than not
    # merging at all, because the number is what everything downstream reads.
    $score = Get-PSMutationScore -Results $merged -Equivalents $Equivalents
    # The declarations are the config's as it is now, and the score above already excuses by them,
    # so the list of wrong ones has to be about the same declarations.
    $stale = @($score.StaleEquivalents) + @(Get-PSMutationDeclarationCoverageFault -Results $merged -Equivalents $Equivalents `
            -Exclusion ([pscustomobject]@{ Uncovered = $Baseline.uncoveredMutants; IgnoredRow = $IgnoredRow }))
    # Add-Member -Force rather than assignment: setting a property a document does not already
    # carry THROWS on a PSCustomObject, so a report missing any one of these -- an older one, or a
    # hand-edited one -- would crash the merge instead of being merged. Every field is set the
    # same way so no one of them is a special case.
    foreach ($f in @{ mutationScore = $score.Score; total = $score.Total; killed = $score.Killed
            # A recheck measures no coverage, so what the baseline skipped is still what was skipped.
            totalMutationScore = Get-PSMutationTotalScore -Summary $score -Skipped ([int]$Baseline.skippedAsUncovered)
            survived = $score.Survived; timedOut = $score.TimedOut
            compileErrors = $score.CompileErrors; runtimeErrors = $score.RuntimeErrors
            declaredEquivalent = $score.DeclaredEquivalent
            staleEquivalents = ConvertTo-PSMutationList -Value $stale
            perFile = Get-PSMutationPerFileScore -Results $merged -Equivalents $Equivalents
            # The next merge refuses when a test file is shorter than this. Left at the old length, a
            # test added for this merge could be deleted again and its kills still carried over.
            testFiles = [pscustomobject]$TestFileLength }.GetEnumerator()) {
        $doc | Add-Member -NotePropertyName $f.Key -NotePropertyValue $f.Value -Force
    }
    # The baseline's timeouts were checked before the merge, and the recheck's ran twice.
    $doc | Add-Member -NotePropertyName unnamedKillsRepeated -NotePropertyValue $true -Force
    Update-PSMutationMergedRunRecord -Document $doc -Rechecked $Rechecked
    # THE CAVEAT LIVES IN THE ARTIFACT, not only in the console. Everything downstream reads this
    # file as a measurement, and most of it was measured by an earlier run: a merged report says
    # how many of its mutants were carried over without being re-evaluated, so a reader can see
    # what fraction of the score this run actually stood behind.
    $doc | Add-Member -NotePropertyName mergedFrom -NotePropertyValue @($Rechecked).Count -Force
    $doc | Add-Member -NotePropertyName mergedAt -NotePropertyValue $MergedAt -Force
    $doc | Add-Member -NotePropertyName carriedOverUnverified `
        -NotePropertyValue (@($merged).Count - @($Rechecked).Count) -Force
    return $doc
}

function Update-PSMutationMergedRunRecord {
    <#
    .SYNOPSIS
        Correct what the baseline's own run recorded about HOW its rows were decided, for the rows a
        recheck replaced. Changes the document in place.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Changes an object in memory that the caller owns; writes nothing.')]
    [OutputType([void])]
    [CmdletBinding()]
    param(
        # The merged document, its mutants already replaced.
        [Parameter(Mandatory)] $Document,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rechecked
    )
    # A recheck stops at the first failing test, so a mutant it killed names its killers
    # incompletely and the report may no longer promise otherwise. A timeout names none in a full
    # run either, so it breaks no promise.
    if ($Rechecked.Status -contains 'Killed') {
        $Document | Add-Member -NotePropertyName killersComplete -NotePropertyValue $false -Force
    }
    # The test behind a new kill may be on this list, and a reader deletes what is on it. A timeout
    # scores as a kill, and which test ran into it is not known. With neither, the list still holds.
    if ($Rechecked.Status -contains 'Killed' -or $Rechecked.Status -contains 'TimedOut') {
        $Document.PSObject.Properties.Remove('testsWithoutKills')
    }
    # Only on a report that has the count: it marks an incremental run, and this one may not be.
    if ($Document.PSObject.Properties['reused']) {
        $Document.reused = @($Document.mutants | Where-Object { $_.PSObject.Properties['Reused'] }).Count
    }
    # An incremental key says which tests decided a file's verdicts, and a rechecked file's were
    # decided by the tests as they are now. Left in place, the old key matches again as soon as the
    # new test is deleted, and the next -Incremental run reuses kills that no test makes any more.
    # A file with no key is evaluated.
    foreach ($keys in @($Document.incremental.files | Where-Object { $_ })) {
        foreach ($r in $Rechecked) { $keys.PSObject.Properties.Remove($r.File) }
    }
}

function Get-PSMutationNumberingFault {
    # Why the numbers of the mutants in this report do not mean what they mean now, or nothing. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Report)
    # Read as text and then as a version: a report without one, or from before it was recorded, has none.
    $version = "$($Report.producedBy.version)" -as [version]
    if ($version -ge $script:PSMutationNumberedSince) { return }
    return "the report was made by PSMutant $($version ?? 'of an unknown version'), which numbers mutants in another way than versions from $($script:PSMutationNumberedSince) on"
}

function Test-PSMutationRecheckCompatible {
    # Pure. Compare a prior report against the current source hashes + operator set
    # and return the reasons a recheck would be unsound (empty = compatible).
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [hashtable]$SourceHashes,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Operators
    )
    $reasons = [System.Collections.Generic.List[string]]::new()

    if (-not $Report.PSObject.Properties.Name.Contains('sourceHashes') -or $null -eq $Report.sourceHashes) {
        # Name the schema when the report has one. Without a version the message can only
        # guess from which keys are present, and it guesses wrong for a whole class of
        # report -- telling someone chaining a recheck that theirs "predates source-hash
        # recording" when the real reason is that it is not that kind of report at all.
        # No Contains() guard, unlike the sourceHashes check above. There, absent and
        # present-but-null are different cases and a test pins each; here they mean the same
        # thing -- no usable version -- and a missing property already reads as $null, so the
        # extra half is a condition nothing can ever distinguish. The mutation gate said so.
        $schema = if ($Report.schemaVersion) {
            "schema version $($Report.schemaVersion)"
        } else { 'no schema version, so it predates provenance recording' }
        $reasons.Add("the report carries no source hashes ($schema), so the mutants it lists cannot be matched to the current source -- run the full set once to regenerate it")
        return , $reasons.ToArray()
    }

    $reasons.AddRange([string[]]@(Get-PSMutationNumberingFault -Report $Report))

    $priorOps = @($Report.operators)
    if (($priorOps -join ',') -ne (($Operators | Sort-Object) -join ',')) {
        $reasons.Add("the operator set changed ('$($priorOps -join ', ')' -> '$(($Operators | Sort-Object) -join ', ')'), which renumbers every mutant")
    }

    foreach ($name in ($SourceHashes.Keys | Sort-Object)) {
        $prior = $Report.sourceHashes.$name
        if (-not $prior) { $reasons.Add("$name is not in the report (it was added to the mutate set since)") }
        elseif ($prior -ne $SourceHashes[$name]) { $reasons.Add("$name changed since the report was written") }
    }
    # THE OTHER DIRECTION, and it was missing. The loop above walks the CURRENT mutate set, so it
    # sees a file added and a file changed -- but a file the REPORT covers and this run does not is
    # invisible, because nothing asks about it. A narrower config therefore accepted a wider
    # report: measured, a config mutating a.ps1 accepted a report over a.ps1 and b.ps1 with zero
    # reasons.
    #
    # That is not a cosmetic mismatch. -RecheckFrom takes the report's whole survivor list, so the
    # run would evaluate b.ps1's survivors with no tests mapped for b.ps1 and no b.ps1 in the
    # sandbox, then report "N of M previous survivors now killed" over a set it never had. A
    # confident answer about the wrong thing is the failure this module is organised around.
    #
    # It is reachable without any concurrency at all -- a scoped local run and a full run sharing
    # the default reportPath is enough -- which is why it is checked here rather than left to the
    # advice that concurrent runs should choose distinct paths.
    foreach ($name in ($Report.sourceHashes.PSObject.Properties.Name | Sort-Object)) {
        if (-not $SourceHashes.ContainsKey($name)) {
            $reasons.Add("$name is in the report but not in this run's mutate set -- the report describes a different run, and its survivors for that file cannot be re-evaluated here")
        }
    }
    return , $reasons.ToArray()
}

function Get-PSMutationRecheckFile {
    # The mutate files that hold a mutant this recheck will run, or all of them for a run that is no recheck.
    # Their tests are the only ones the run needs. A file the report names and the config no longer does is refused
    # later, with the rest of the report.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$RecheckFrom,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        $Equivalents
    )
    if (-not $RecheckFrom) { return , $Mutate }
    $names = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($s in Get-PSMutationRecheckSurvivor -Report (Get-Content -LiteralPath $RecheckFrom -Raw | ConvertFrom-Json) -Equivalents $Equivalents) {
        [void]$names.Add($s.File)
    }
    return , [string[]]@(foreach ($m in $Mutate) { if ($names.Contains((ConvertFrom-PSMutationSandboxPath -Path $m -SandboxRoot $SandboxRoot))) { $m } })
}

function Get-PSMutationRecheckSurvivor {
    # The survivors of a report that are worth another run. Pure. Declared equivalents are skipped: they
    # survived, and the config states in writing that no test can kill them. The more a project
    # declares, the more of its survivors these are.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Report, $Equivalents)
    $declared = Get-PSMutationDeclaredEquivalent -Equivalents $Equivalents
    foreach ($s in $Report.survivors) {
        if (-not (Get-PSMutationDeclaredKey -Result $s -Declared $declared)) { $s }
    }
}

function Select-PSMutationRecheckCandidate {
    # Pure. Keep only the candidates a prior report recorded as Survived, matched on
    # (File, Id). Candidates are sandbox-absolute; report files are display paths.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        $Equivalents
    )
    # A set, not a hashtable-with-dummy-values: the value stored against each key was
    # never read (ContainsKey ignores it), so it was noise that looked like data.
    $wanted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($s in Get-PSMutationRecheckSurvivor -Report $Report -Equivalents $Equivalents) { [void]$wanted.Add("$($s.File)|$($s.Id)") }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Candidates) {
        $key = "$(ConvertFrom-PSMutationSandboxPath -Path $c.File -SandboxRoot $SandboxRoot)|$($c.Id)"
        if ($wanted.Contains($key)) { $out.Add($c) }
    }
    return , $out.ToArray()
}

function Get-PSMutationRecheckReportPath {
    # Sibling of the full report, never the same file -- a partial run must not be
    # able to overwrite the baseline it was derived from.
    #
    # Idempotent, because a recheck can seed another recheck: without this the third round
    # writes `report.recheck.recheck.json` and the fourth adds another suffix. Each round
    # overwrites the previous recheck instead. The protection that
    # matters is that the FULL report is never touched, and that is unaffected -- the
    # rounds are a scratch pad, and the report worth keeping is the one CI reads.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ReportPath)
    $dir  = Split-Path $ReportPath -Parent
    $name = [System.IO.Path]::GetFileNameWithoutExtension($ReportPath)
    $ext  = [System.IO.Path]::GetExtension($ReportPath)
    if ($name.EndsWith('.recheck')) { return (Join-Path $dir "$name$ext") }
    return (Join-Path $dir "$name.recheck$ext")
}

function Write-PSMutationRecheckReport {
    # Write the recheck JSON. Deliberately carries NO mutationScore field: the set
    # is filtered, so any percentage computed over it would be read as a file score.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [string]$ReportPath,
        [Parameter(Mandatory)] [int]$PriorSurvivorCount,
        [string]$SourceReportPath,
        # Copied from the report this chained off, so the next round can validate against
        # them exactly as it would against a full report.
        [hashtable]$SourceHashes,
        [AllowEmptyCollection()] [string[]]$Operators = @(),
        [hashtable]$Provenance = @{}
    )
    # Same rule as a full report: a timeout scores with the kills.
    $killed = @($Results | Where-Object { $_.Status -eq 'Killed' -or $_.Status -eq 'TimedOut' }).Count
    $document = [pscustomobject]@{
        generatedFrom      = 'PSMutant'
        # Same block as a full report, so a consumer can read provenance the same way from
        # either shape rather than learning two conventions.
        schemaVersion      = $Provenance.schemaVersion
        producedBy         = $Provenance.producedBy
        generatedAt        = $Provenance.generatedAt
        durations          = $Provenance.durations
        mode               = 'Recheck'
        note               = 'Partial run over a previous report''s survivors. Not a mutation score; a full run is required before trusting a number, because edited or deleted tests can revive mutants this run never evaluated.'
        recheckedFrom      = $SourceReportPath
        priorSurvivors     = $PriorSurvivorCount
        rechecked          = $Results.Count
        nowKilled          = $killed
        # `survivors`, not `stillSurviving`. This is the name Select-PSMutationRecheckCandidate
        # reads, and a recheck report that names the list anything else cannot seed another
        # round: the compatibility gate ACCEPTS it, selection then finds nothing, and the run
        # reports "0 of 0 previous survivor(s) now killed" -- a confident, wrong "you are done".
        survivors          = @($Results | Where-Object Status -eq 'Survived')
        # The two things Test-PSMutationRecheckCompatible needs. Copied from the report this
        # round chained off, not recomputed: they describe the source these mutant ids were
        # numbered against, which is exactly the claim the next round has to check.
        sourceHashes       = $SourceHashes
        operators          = @($Operators | Sort-Object)
        mutants            = $Results
    }
    Save-SharedDocument -Document $document -Path $ReportPath
    # ExitCode and FailureReason are here so the two shapes share a field a caller can branch on
    # without first knowing which mode it asked for. With no field in common,
    # `if ($result.ExitCode -ne 0) { throw }` -- the idiom this module's own README teaches --
    # compares $null against 0 and throws on a perfectly successful recheck, while `exit
    # $result.ExitCode` becomes `exit $null`, which is 0, and passes even with every prior survivor
    # still alive. One shape fails loudly and the other passes silently, from the same absence.
    #
    # Always 0, because a recheck applies no thresholds by design: it answers "is this one dead
    # yet", over a set somebody chose, and a verdict over a chosen subset is the filtered number
    # this module exists to stop people quoting. StillSurviving is the answer to read.
    return [pscustomobject]@{
        Mode = 'Recheck'; PriorSurvivors = $PriorSurvivorCount
        Rechecked = $Results.Count; NowKilled = $killed
        StillSurviving = $Results.Count - $killed
        ExitCode = 0; FailureReason = 'None'
    }
}

function Get-PSMutationRecheckSummaryLine {
    # Counts, not a score, and the caveat every time -- a recheck that reads like a
    # measurement is exactly how a filtered number ends up quoted as a real one. Pure;
    # Write-PSMutationOutput emits.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Summary,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [string]$ReportPath
    )
    $lines = [System.Collections.Generic.List[object]]::new()
    $role = $Summary.StillSurviving -eq 0 ? 'Good' : 'Warn'
    $lines.Add((New-PSMutationLine -Role 'Rule' -Text "`n----------------------------------------------"))
    $lines.Add((New-PSMutationLine -Role $role `
                -Text ("  Recheck: {0} of {1} previous survivor(s) now killed" -f $Summary.NowKilled, $Summary.Rechecked)))
    if ($Summary.StillSurviving -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Warn' -Text '  Still surviving:'))
        $Results | Where-Object Status -eq 'Survived' | ForEach-Object {
            $lines.Add((New-PSMutationLine -Role 'Warn' -Data $_ `
                        -Text ("    {0}:{1}  {2}" -f $_.File, $_.Line, $_.Description)))
        }
    }
    # Muted, not Rule. Both print DarkGray, but these are the caveats that stop a partial
    # number being quoted as a real one -- a renderer that drops separators must keep them.
    $lines.Add((New-PSMutationLine -Role 'Muted' -Text '  Not a mutation score - this run skipped every mutant that was already killed.'))
    $lines.Add((New-PSMutationLine -Role 'Muted' -Text '  Run the full set before trusting a number: edited tests can revive mutants this run never saw.'))
    $lines.Add((New-PSMutationLine -Role 'Detail' -Text "  Report: $ReportPath"))
    return [object[]]$lines.ToArray()
}

function Select-PSMutationResumeCandidate {
    <#
    .SYNOPSIS
        The candidates a prior partial report did NOT record. Pure.
    .DESCRIPTION
        The INVERSE of Select-PSMutationRecheckCandidate, and deliberately a separate function
        rather than a switch on that one: the two keep different rows for opposite reasons -- a
        recheck wants the survivors it recorded, a resume wants everything it never reached -- and
        a parameter choosing between them would put two features behind one name.

        Matched on (File, Id), the same key a recheck uses, rather than on a COUNT. A partial
        report is a genuine prefix -- finished mutants are retired in candidate order, which is
        one of the three things that ordering buys -- so "the first N" would be correct today.
        It would also be a second definition of the same thing, and the one that breaks silently
        if the ordering ever changes. The key does not.

        Declared equivalents are NOT skipped here, unlike in a recheck. A recheck re-runs
        survivors and a declared equivalent is guaranteed-wasted work; a resume is completing a
        measurement, and a mutant nobody has evaluated has to be evaluated whatever the config
        says about it -- the declaration is checked against the RESULT, and a result it never
        produced cannot be checked at all.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $done = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($m in @($Report.mutants)) { [void]$done.Add("$($m.File)|$($m.Id)") }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Candidates) {
        $key = "$(ConvertFrom-PSMutationSandboxPath -Path $c.File -SandboxRoot $SandboxRoot)|$($c.Id)"
        if (-not $done.Contains($key)) { $out.Add($c) }
    }
    return , $out.ToArray()
}

function Get-PSMutationResumeFault {
    <#
    .SYNOPSIS
        Why a resume may not proceed, as text. Nothing when it may.
    .DESCRIPTION
        Four questions, sequenced, and the order is the message's quality.

        1. **Is it a partial report at all?** A full report has nothing left to resume and a
           recheck report describes a different kind of run. Asked first because every answer
           below assumes the document is the shape this reads.
        2. **Was it numbered against this source?** Mutant ids are AST-walk positions, so a
           changed file or a changed operator set makes the recorded ids point at other mutants.
           That is exactly the question `-RecheckFrom` asks, and it is asked with the same
           function -- a second implementation would be a second answer.
        3. **Could its kills be wrong from the start?** A run with the removed killersFirst could count a survivor
           as killed, and a resume never runs that mutant again. Asked before the tests, because no
           change to a test file can answer it.
        4. **Could the carried-over verdicts have gone stale?** THIS is the one the issue behind
           the feature did not name. A resume carries over every verdict in the report, and those
           are only as good as the tests that produced them: adding a test cannot revive a mutant
           the earlier run killed, but editing or deleting one can, and a resume never re-looks.
           Nor can it see a change in a helper that they run.
           `Get-PSMutationMergeFault` already decides this, on test-file length and the other scripts, for
           `-MergeIntoBaseline` -- a resume is a merge in disguise and asks it unchanged.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [hashtable]$SourceHashes,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Operators,
        [Parameter(Mandatory)] [hashtable]$CurrentTests,
        # From Get-PSMutationOtherFileHash.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$CurrentFiles
    )
    if ($Report.mode -ne 'Partial') {
        return ("that report is '$($Report.mode)', not 'Partial'. -ResumeFrom continues a run that " +
            'was INTERRUPTED; a completed report has nothing left to evaluate and a recheck report ' +
            'describes a different kind of run.')
    }
    $why = Test-PSMutationRecheckCompatible -Report $Report -SourceHashes $SourceHashes -Operators $Operators
    if ($why.Count -gt 0) { return ($why -join '; ') + '. Run the full set to start over.' }
    $shortcut = Get-PSMutationShortcutFault -Report $Report
    if ($shortcut) { return "$shortcut. Run the full set to start over." }
    $stale = Get-PSMutationMergeFault -BaselineTests $Report.testFiles -CurrentTests $CurrentTests `
        -BaselineFiles $Report.otherFiles -CurrentFiles $CurrentFiles
    if ($stale.Count -gt 0) {
        return ($stale -join '; ') + '. A resume carries those verdicts over without re-running them.'
    }
    return ''
}

function Get-PSMutationResumeState {
    <#
    .SYNOPSIS
        What a run continuing an interrupted one has to know: which candidates are left, which
        rows it inherits, and what to say about it.
    .DESCRIPTION
        Returns the same shape whether or not this IS a resume, so the caller needs no branch --
        an ordinary run gets its candidates back unchanged, no prior rows and no notice. That is
        not tidiness: `Invoke-PSMutationRun` was already at 13 of a ceiling of 15, and a feature
        that spends two of the remaining branches on asking whether it is switched on has nothing
        left for the feature.

        It THROWS rather than returning a fault, for the reason -RecheckFrom does: a resume that
        cannot be trusted is a fault in what the caller asked for, not a verdict about the code,
        and returning a false score would be the confident-number-over-a-subset failure this
        module exists to prevent.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # Empty means this is not a resume. A [string] rather than a switch plus a path, because
        # the two can never disagree that way.
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ResumeFrom,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$Plan,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [hashtable]$SourceHashes,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$OtherFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Operators
    )
    if (-not $ResumeFrom) {
        return [pscustomobject]@{ IsResume = $false; Candidates = $Candidates; PriorRows = @(); KillersComplete = $true; Lines = @() }
    }
    $prior = Get-Content -LiteralPath $ResumeFrom -Raw | ConvertFrom-Json
    $fault = Get-PSMutationResumeFault -Report $prior -SourceHashes $SourceHashes -Operators $Operators -CurrentFiles $OtherFiles `
        -CurrentTests (Get-PSMutationTestFileLength -Path $Plan.TestFiles -SandboxRoot $SandboxRoot)
    if ($fault) { throw "Cannot resume from '$ResumeFrom': $fault" }
    $remaining = Select-PSMutationResumeCandidate -Candidates $Candidates -Report $prior -SandboxRoot $SandboxRoot
    $carried = @($prior.mutants)
    return [pscustomobject]@{
        IsResume   = $true
        Candidates = $remaining
        PriorRows  = $carried
        # Whether the carried rows name every killing test. False for a report that does not say.
        KillersComplete = [bool]$prior.killersComplete
        # Said BEFORE the loop, because that is when it can still be acted on, and because a
        # resumed run is otherwise indistinguishable from a short one that measured everything.
        Lines      = @(New-PSMutationLine -Role 'Muted' -Text (
                "  RESUMED from {0}: {1} mutant(s) carried over from that run, {2} left to evaluate. Up to one worker-count's worth may be re-run, because a mutant can finish without being recorded." -f `
                (Split-Path $ResumeFrom -Leaf), $carried.Count, @($remaining).Count))
    }
}

function Invoke-PSMutationRecheckRun {
    # The whole -RecheckFrom path. Impure -- it reads the prior report and drives the
    # loop -- so tests mock Invoke-PSMutationLoop rather than evaluating real mutants,
    # which is what keeps this file's covering suite cheap enough to self-mutate.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$RecheckFrom,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$Plan,
        [Parameter(Mandatory)] [hashtable]$SourceHashes,
        # What the merge compares with the report; see Get-PSMutationOtherFileHash.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$OtherFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Operators,
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The holder of the copies the loop makes, passed straight through: the caller removes them.
        [Parameter(Mandatory)] $Spare,
        # The pool's extra sandboxes, passed straight through. A recheck evaluates its mutants
        # through the same loop as a full run, so it gets the same parallelism from the same
        # config key rather than a second answer about how many workers this run has.
        [AllowEmptyCollection()] [string[]]$WorkerSandbox = @(),
        [Parameter(Mandatory)] [string]$ReportPath,
        # Needed to skip declared equivalents when choosing what to re-run.
        $Equivalents,
        # What the selection took out, from Get-PSMutationCoverageExclusion. Read only by the merge.
        $Exclusion = $null,
        # A scriptblock, not a value: it is evaluated after the loop so the elapsed time it
        # records is the whole run rather than the moment the run started.
        [scriptblock]$Provenance = { @{} },
        # What sizes each mutant's deadline from its suite's measured time (#253), as a full run does.
        $Cfg,
        # The values $Provenance reads, so the deadline it records is the largest one actually
        # given. The caller's own table, updated in place.
        [hashtable]$ProvenanceArgs = @{},
        [switch]$Quiet,
        # Fold this recheck's verdicts back into the baseline it came from. Opt-in, and it
        # refuses rather than merging when the tests behind the carried-over statuses may have
        # changed -- see Get-PSMutationMergeFault.
        [switch]$MergeIntoBaseline
    )
    $prior = Get-Content -LiteralPath $RecheckFrom -Raw | ConvertFrom-Json
    # Refuse rather than guess. Mutant ids are AST-walk positions: if the source or
    # the operator set moved, the ids in the report point at different mutants now,
    # and a recheck would answer confidently about the wrong ones.
    $why = Test-PSMutationRecheckCompatible -Report $prior -SourceHashes $SourceHashes -Operators $Operators
    if ($why.Count -gt 0) {
        throw ("Cannot recheck against '$RecheckFrom': " + ($why -join '; ') + '. Run the full set to regenerate the report.')
    }
    # Before the loop: what the report is and how it was made is known now, and no verdict can change
    # the answer.
    $targetFault = $MergeIntoBaseline ? (Get-PSMutationMergeTargetFault -Report $prior) : ''
    if ($targetFault) {
        throw "Cannot merge into '$RecheckFrom': $targetFault"
    }
    $targets = Select-PSMutationRecheckCandidate -Candidates $Candidates -Report $prior -SandboxRoot $SandboxRoot -Equivalents $Equivalents
    Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Detail' `
            -Text "  Rechecking $($targets.Count) previous survivor(s)`n")

    # A recheck's own accumulator. It is not read on interruption -- a recheck already writes a
    # counts-only report and re-running it is cheap -- but the loop takes the list rather than
    # owning one, so there is nowhere else for the rows to go.
    $rows = [System.Collections.Generic.List[object]]::new()
    # Over the TARGETS, not the whole candidate set: only the suites the recheck will run need to
    # be proven green where the mutants run (#248).
    $typeFile = Get-PSMutationTypeFile -Candidates $targets
    $fileSeconds = Assert-PSMutationWorkerGreen -Candidates $targets -TypeFile $typeFile -TestsByFile $Plan.TestsByFile -AllTests $Plan.AllTests `
        -TimeoutSeconds $TimeoutSeconds -SandboxRoot $SandboxRoot -WorkerSandbox $WorkerSandbox
    $timeoutByFile = Get-PSMutationTimeoutByFile -Cfg $Cfg -FileSeconds $fileSeconds
    $ProvenanceArgs.PerMutantTimeoutSeconds = Get-PSMutationLargestTimeout -TimeoutByFile $timeoutByFile -Fallback $TimeoutSeconds
    $results = Invoke-PSMutationLoop -Candidates $targets -TypeFile $typeFile -Sink $rows -TestsByFile $Plan.TestsByFile -AllTests $Plan.AllTests `
        -TimeoutByFile $timeoutByFile -TimeoutSeconds $TimeoutSeconds -SandboxRoot $SandboxRoot -WorkerSandbox $WorkerSandbox -Spare $Spare -Quiet:$Quiet
    $recheckPath = Get-PSMutationRecheckReportPath -ReportPath $ReportPath
    # The prior report's own hashes and operator set travel with the new one, so the next
    # round can validate against them. Recomputing here would describe the CURRENT source
    # rather than the source these ids were numbered against, which is the opposite of what
    # the gate needs to check.
    $made = & $Provenance
    $summary = Write-PSMutationRecheckReport -Results $results -ReportPath $recheckPath `
        -PriorSurvivorCount @($prior.survivors).Count -SourceReportPath $RecheckFrom `
        -SourceHashes $SourceHashes -Operators $Operators -Provenance $made
    if ($MergeIntoBaseline) {
        # Refused, not warned about. A merged report is a FULL report -- it carries a score, and
        # everything downstream reads it as a measurement. Emitting one whose carried-over
        # statuses may be stale would undo the honesty the recheck design was built around, which
        # is why -RecheckFrom writes to a separate file in the first place.
        # ASSIGNED, not wrapped in @( ). The callee returns `, $array` so an empty result stays an
        # empty array rather than $null -- and @( ) around that yields a ONE-element array holding
        # the array, so .Count is 1 for no faults at all and the merge is refused with a blank
        # reason. Same trap as the per-file scores, in a third place.
        $testLength = Get-PSMutationTestFileLength -Path $Plan.TestFiles -SandboxRoot $SandboxRoot
        $mergeFaults = Get-PSMutationMergeFault -BaselineTests $prior.testFiles -CurrentTests $testLength `
            -BaselineFiles $prior.otherFiles -CurrentFiles $OtherFiles
        if ($mergeFaults.Count -gt 0) {
            throw ("Refusing to merge this recheck into $RecheckFrom." + [Environment]::NewLine +
                (($mergeFaults | ForEach-Object { "  - $_" }) -join [Environment]::NewLine) +
                [Environment]::NewLine + 'A merge carries over the status of every mutant this run did ' +
                'not evaluate. Run the full set to get a report that measured all of them.')
        }
        Save-SharedDocument -Path $RecheckFrom -Document (
            Get-PSMutationMergedBaseline -Baseline $prior -Rechecked $results -TestFileLength $testLength -MergedAt $made.generatedAt -Equivalents $Equivalents `
                -IgnoredRow $Exclusion.IgnoredRow)
        Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Muted' `
                -Text ("  Merged {0} rechecked verdict(s) into {1}; {2} mutant(s) carried over unverified." -f `
                        @($results).Count, $RecheckFrom, (@($prior.mutants).Count - @($results).Count)))
    }
    $recheckLines = Get-PSMutationRecheckSummaryLine -Summary $summary `
        -Results $results -ReportPath $recheckPath
    Write-PSMutationOutput -Quiet:$Quiet -Lines $recheckLines
    # Same reasoning as the full run: the switch silences the log, not the findings. A recheck
    # that still leaves survivors is the one result somebody has to act on.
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
        Write-PSMutationOutput -Quiet:$false -Lines @(Get-PSMutationAnnotationLine -Lines $recheckLines -Format $annotationHost)
    }
    return $summary
}
