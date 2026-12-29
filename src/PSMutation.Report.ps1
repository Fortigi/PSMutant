<#
.SYNOPSIS
    Scoring, JSON report, console summary, and the public run-result shape. Everything a
    consumer's CI reads is decided here, so widening any of those shapes is a change to a
    published contract -- tests pin the exact field list of each.
#>

# The report format's version. Bump it when a field changes MEANING or disappears -- not
# when one is added, which readers survive. It exists so a consumer can branch on a number
# instead of sniffing for keys -- this module already ships two report shapes, and anything
# reconciling them has otherwise to recognise each by which keys it happens to carry.
# 3: a mutant's Status widened -- TimedOut, CompileError, RuntimeError -- which a version 2 reader
#    rejects, and timedOut, compileErrors and runtimeErrors became required disclosures.
$script:PSMutationSchemaVersion = 3

function New-PSMutationProvenance {
    # How a report was produced: which schema, which build, when, and how long it took.
    #
    # Pure, and takes every varying value as a parameter, because the two things it needs --
    # the clock and the loaded module -- are exactly what makes a function untestable. The
    # orchestrator reads them once and passes them in; this decides only the shape.
    #
    # `durations` is not decoration. Any change to the runner justified by speed is
    # otherwise evaluated by timing two runs by hand on one machine, and a suite drifting
    # toward its timeout bound -- where expiry is scored as a kill -- shows up only once it
    # crosses. The timeout is recorded beside the baseline it was derived from, which is
    # what makes the comparison mean anything.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure factory: returns a hashtable, changes no system state.')]
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [string]$ModuleVersion,
        [datetime]$GeneratedAt = [datetime]::UtcNow,
        [double]$BaselineSeconds,
        [double]$TotalSeconds,
        [int]$PerMutantTimeoutSeconds
    )
    return @{
        schemaVersion = $script:PSMutationSchemaVersion
        producedBy    = @{ module = 'PSMutant'; version = "$ModuleVersion" }
        # Round-trippable and sortable as text, and UTC so reports from two machines can be
        # compared without knowing where either ran.
        generatedAt   = $GeneratedAt.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        durations     = @{
            baselineSeconds        = [math]::Round($BaselineSeconds, 1)
            totalSeconds           = [math]::Round($TotalSeconds, 1)
            perMutantTimeoutSeconds = $PerMutantTimeoutSeconds
        }
    }
}

function Get-PSMutationEquivalentKey {
    # Every string a config may use to declare THIS mutant equivalent, stablest first.
    #
    # Not the mutant id: ids are AST-walk positions and renumber whenever an earlier mutant
    # is added or removed. Not the line number alone either: editing anything ABOVE a
    # declared mutant -- a comment, an import, another function entirely -- moves the line,
    # and the declaration goes stale although the mutant is untouched.
    #
    # `File:Function:Description` is stable under every edit that does not move the mutant
    # out of its function. `File:Line:Description` is still accepted, second, so existing
    # configs keep working -- a fix for key churn that invalidated every key would be a
    # poor trade.
    #
    # Code at FILE SCOPE has no function to be addressed by, and the line form alone churns
    # there exactly as the paragraph above says it would (#179). A declaration re-keyed by hand
    # invites updating the number without re-reading the argument, which is how it stops being
    # a claim anyone has checked.
    #
    # So file scope gets a stable NAME instead: `<script-body>`, the same synthetic the
    # sibling uses for a unit with no enclosing function. It is not unique within a file --
    # two file-scope mutants sharing a description answer to one key -- and that is handled
    # rather than ignored: Get-PSMutationDeclarationFault already refuses a key matching more
    # than one mutant as ambiguous. Loud and wrong beats quiet and drifting.
    #
    # The synthetic lives HERE and not in the report's `function` field, which stays empty.
    # This is an addressing scheme; that field is a statement about the code, and there
    # genuinely is no function.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    # NO comma-wrap, unlike Get-PSMutationLoopRange. That one wraps because an empty @()
    # unrolls to $null and breaks a mandatory binding downstream; this never returns empty
    # and its caller iterates it, so wrapping would hand the foreach a single item that IS
    # the array.
    # Cast on the EXPRESSION, @() inside it: casting the variable leaves the analyzer
    # inferring the branch types (string here, object[] there) against the declared
    # [string[]], and dropping the @() turns a single key into a scalar the cast cannot
    # widen. Same shape as Get-PSMutationCandidate, same reason.
    $byLine = "$($Result.File):$($Result.Line):$($Result.Description)"
    $name = [string]::IsNullOrEmpty([string]$Result.Function) ? '<script-body>' : [string]$Result.Function
    return [string[]]@("$($Result.File):${name}:$($Result.Description)", $byLine)
}

function Get-PSMutationDeclaredKey {
    # The declaration covering this mutant, or $null when none does.
    #
    # Stablest form wins when a config declares both, so the count that decides ambiguity
    # is never inflated by one mutant answering to two of its own keys.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Result,
        [Parameter(Mandatory)] [hashtable]$Declared
    )
    foreach ($k in Get-PSMutationEquivalentKey -Result $Result) {
        if ($Declared.ContainsKey($k) -and (Test-PSMutationDeclaredKey -Key $k -Declared $Declared)) { return $k }
    }
    return $null
}

function Test-PSMutationDeclaredKey {
    # Whether a declaration names exactly this key, as ConvertTo-PSMutationMatchKey compares them. Pure.
    #
    # The map finds its keys without regard to case, which is right for a file name and wrong for the
    # text of a mutant: 'ABC' -> '' and 'abc' -> '' are two mutants.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Key,
        [Parameter(Mandatory)] [hashtable]$Declared
    )
    $spelled = [string[]]@(@($Declared.Keys) -eq $Key)
    return (ConvertTo-PSMutationMatchKey -Key $spelled) -ccontains (ConvertTo-PSMutationMatchKey -Key $Key)
}

function Get-PSMutationDeclaredEquivalent {
    # Pure: normalise the config's `equivalents` object into key -> reason. A
    # declaration with a blank reason is dropped, so "equivalent" always comes with
    # a stated argument someone can disagree with.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param($Equivalents)
    $map = @{}
    if ($null -eq $Equivalents) { return $map }
    foreach ($p in $Equivalents.PSObject.Properties) {
        if (-not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $map[$p.Name] = [string]$p.Value }
    }
    return $map
}

function Get-PSMutationDeclarationFault {
    # Why an equivalence declaration is invalid, or $null when it is exactly right.
    #
    # Zero, one and many are three genuinely different answers and only one is acceptable,
    # because a declaration is an argument about ONE mutant:
    #
    #   none     the code moved and nobody revisited the claim
    #   one      the claim is well formed; whether it is TRUE is decided elsewhere, by
    #            whether the suite killed the mutant
    #   several  it would exclude mutants nobody argued about, silently, and stale-detection
    #            cannot notice because the key still matches something
    #
    # A separate unit rather than two more branches inside Get-PSMutationScore: it is a
    # decision, so it is worth testing on its own terms -- and inlining it put that function
    # over the cognitive-complexity ceiling, which is the gate noticing the same thing.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Key,
        [Parameter(Mandatory)] [int]$Hits
    )
    if ($Hits -eq 0) { return "$Key -- declared equivalent but no such mutant exists" }
    if ($Hits -gt 1) {
        return "$Key -- matches $Hits mutants, so the declaration is ambiguous: it argues about one and would exclude all of them"
    }
    return $null
}

function Get-PSMutationUnscoredCount {
    # The rows that carry a verdict, and a count of each kind that does not. Its own function so
    # the score's fold stays under the cognitive ceiling this repo gates itself on.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results)
    return [pscustomobject]@{
        Scored        = @($Results | Where-Object { $_.Status -notin 'CompileError', 'RuntimeError' })
        CompileErrors = @($Results | Where-Object Status -eq 'CompileError').Count
        RuntimeErrors = @($Results | Where-Object Status -eq 'RuntimeError').Count
    }
}

function Get-PSMutationPercent {
    # Killed as a percentage of Total, to one decimal, and 100 only when every mutant died. Pure.
    #
    # Rounding alone takes 2460 of 2461 to 100, and the verdict is read from this number: a break
    # threshold of 100 would then pass a run with a survivor in it, under a printed score that
    # denies the survivor exists. So a run that missed any mutant stops at 99.9.
    [OutputType([double])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Killed,
        [Parameter(Mandatory)] [int]$Total
    )
    if ($Total -eq 0) { return 0.0 }
    $percent = [math]::Round(100.0 * $Killed / $Total, 1)
    return $Killed -lt $Total ? [math]::Min($percent, 99.9) : $percent
}

function Get-PSMutationScore {
    # Pure: turn result rows into a score summary. No I/O.
    #
    # A mutant declared equivalent leaves the DENOMINATOR only while it actually
    # survives. If one is killed, the declaration was wrong, and rather than
    # quietly banking the kill it is surfaced as stale: a config that claims a
    # mutant cannot be caught, next to a test that caught it, is a false statement
    # about the code and the whole point of demanding a reason is that it can be
    # checked. Same for a declaration matching no mutant at all -- the code moved
    # and nobody revisited the claim.
    #
    # And the same for a declaration matching MORE than one mutant. Two mutants on a
    # line can legitimately share `File:Line:Description` -- `$prev[$j] + 1` and
    # `$curr[$j - 1] + 1` both read `1 -> 2` -- and a declaration that hits both
    # excludes a mutant nobody argued about, silently, while stale-detection stays
    # quiet because the key still matches something. A declaration is a claim
    # about ONE mutant, so matching several is not a smaller claim, it is an
    # ambiguous one, and the run says so rather than banking the exclusion.
    #
    # PER SET, and only per set. Every number here -- Score, Killed, Survived, Total,
    # DeclaredEquivalent -- is a fold over the rows handed in, and the "declared equivalent
    # but the suite killed it" fault is too: it is observed on a row that is present.
    #
    # Whether a declaration matched NO mutant, or matched several, is a question about the
    # WHOLE run and lives in Get-PSMutationDeclarationCoverageFault. Asking it here made the
    # answer wrong for any subset: scoring one file's rows accused every declaration
    # belonging to another file of being stale. Nothing did that yet, and per-file scores
    # would have been the first thing to.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        $Equivalents
    )
    $declared = Get-PSMutationDeclaredEquivalent -Equivalents $Equivalents
    $stale = [System.Collections.Generic.List[string]]::new()

    # No verdict was observed for these, so they are neither a kill nor a survival and stay out of
    # the score entirely -- counted, so a reader can see what the number left out. Skipped BEFORE
    # the declaration check: a declaration claims a mutant SURVIVES, and one that could not run
    # neither confirms nor contradicts it.
    $unscored = Get-PSMutationUnscoredCount -Results $Results
    $killed = 0; $survived = 0; $excluded = 0; $timedOut = 0
    foreach ($r in $unscored.Scored) {
        $key = Get-PSMutationDeclaredKey -Result $r -Declared $declared
        $isDeclared = $null -ne $key
        # A timeout counts toward $killed so the headline score does not move, and is
        # ALSO counted on its own so a rising number is visible. Reporting only the sum
        # is what let a merely slow suite look like a thorough one.
        if ($r.Status -eq 'TimedOut') { $timedOut++ }
        if ($r.Status -eq 'Killed' -or $r.Status -eq 'TimedOut') {
            $killed++
            if ($isDeclared) { $stale.Add("$key -- declared equivalent but the suite killed it") }
        }
        elseif ($isDeclared) { $excluded++ }
        else { $survived++ }
    }
    $total = $unscored.Scored.Count - $excluded
    $score = Get-PSMutationPercent -Killed $killed -Total $total
    return [pscustomobject]@{
        Score = $score; Killed = $killed; Survived = $survived; Total = $total
        TimedOut = $timedOut; CompileErrors = $unscored.CompileErrors; RuntimeErrors = $unscored.RuntimeErrors
        DeclaredEquivalent = $excluded; StaleEquivalents = $stale.ToArray()
    }
}

function Invoke-PSMutationSurvivorBaseline {
    <#
    .SYNOPSIS
        Apply the accepted-survivor baseline, or write it. Returns the faults, if any.
    .DESCRIPTION
        Extracted from the orchestrator, which the module's own complexity gate then failed at
        cognitive 19 against a ceiling of 15 -- the read, the two-way branch and the fault loop
        nested inside a function that was already doing the whole run.

        Here rather than in Invoke-PSMutation.ps1 because this reads and writes a DOCUMENT, which
        is what this file owns; the orchestrator keeps the one line that decides whether to call it.
    #>
    # object[], not string[]: both returns use the unary comma so an empty result survives the
    # pipeline as an empty array rather than $null, and that wrapper is an object[] holding a
    # string[]. Declaring the inner type is what PSUseOutputTypeCorrectly objects to, correctly.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$BaselinePath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        $Equivalents,
        # The files this run mutated, as the mutant rows name them; $null for everything in `mutate`.
        [string[]]$InScopeFile = $null,
        # The mutants a -ChangedLine run took out without evaluating them, as result rows.
        [AllowEmptyCollection()] [object[]]$Unexamined = @(),
        # What the coverage filter and ignoreCalls took out, from Get-PSMutationCoverageExclusion.
        $Exclusion = $null,
        [switch]$Update,
        [switch]$Quiet
    )
    if ($Update) {
        # WRITES WHATEVER THE RUN MEASURED, including on a failing run. Accepting today's mess on
        # a codebase that is already red is the whole use case, and refusing would make the first
        # run impossible -- PHPStan's --generate-baseline takes the same stance. It cannot launder
        # a regression, because the next run compares against what was recorded.
        Save-PSMutationReportDocument -Document (Get-PSMutationUpdatedSurvivorBaseline -Results $Results) `
            -ReportPath $BaselinePath
        Write-PSMutationOutput -Quiet:$Quiet -Lines (New-PSMutationLine -Role 'Muted' `
                -Text ("  Recorded {0} accepted survivor(s) to {1}." -f `
                    @($Results | Where-Object Status -eq 'Survived').Count, $BaselinePath))
        # Unary comma: without it an empty collection unrolls to $null on the way out, and the
        # caller feeds this straight into a parameter that refuses one.
        return , [string[]]@()
    }
    $prior = Get-PSMutationAcceptedSurvivor -BaselinePath $BaselinePath
    $faults = @(Get-PSMutationSurvivorBaselineFault -Results $Results -Baseline $prior `
            -MutateFiles $MutateFiles -Equivalents $Equivalents -InScopeFile $InScopeFile -Unexamined $Unexamined -Exclusion $Exclusion)
    foreach ($f in $faults) {
        # NOT passed -Quiet: that switch silences the progress log, and a finding is not log. In
        # CI this is the only place the mutants a reader must act on ever appear.
        Write-PSMutationOutput -Quiet:$false -Lines (New-PSMutationLine -Role 'Bad' -Text "  $f")
    }
    return , [string[]]$faults
}

function Get-PSMutationAcceptedSurvivor {
    # The `survivors` map of the baseline file, never $null: that is the decision function's signal for
    # "no baseline configured at all", and it then accepts every survivor.
    [OutputType([hashtable], [System.Collections.IDictionary])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$BaselinePath)
    # A file that is not there yet is an EMPTY map: every survivor is new, which is what sends somebody
    # to run -UpdateBaseline.
    if (-not (Test-Path -LiteralPath $BaselinePath)) { return @{} }
    # -ErrorAction Stop, so a baseline that exists but cannot be READ fails the run rather than being
    # treated as absent. -AsHashtable, because an object cannot hold two names that differ only in case.
    $document = Get-Content -LiteralPath $BaselinePath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
    if ($document.survivors -is [System.Collections.IDictionary]) {
        if ($document.survivors.Contains('')) {
            throw "The survivor baseline '$BaselinePath' has an entry without a name, which accepts no mutant. Delete that entry."
        }
        return $document.survivors
    }
    throw ("The survivor baseline '$BaselinePath' has no object named 'survivors', in lower case, so it does not say " +
        'which mutants are accepted. Write the file again with -UpdateBaseline, or correct it by hand: ' +
        '{ "schemaVersion": 1, "survivors": {} } accepts none.')
}

function Get-PSMutationSurvivorBaselineFault {
    <#
    .SYNOPSIS
        Every way a run disagrees with a committed list of accepted survivors.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        # The baseline document's `survivors` map: key -> anything. Only the keys are read.
        [System.Collections.IDictionary]$Baseline,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        # The equivalence declarations, so an entry that is BOTH can be refused.
        $Equivalents,
        # The files this run mutated, as the mutant rows name them, or $null for a run over everything
        # in `mutate`. An EMPTY list is a scoped run that found no file to mutate.
        [string[]]$InScopeFile = $null,
        # Mutants that exist but were not evaluated, as result rows: the ones -ChangedLine took out.
        [AllowEmptyCollection()] [object[]]$Unexamined = @(),
        # What the coverage filter and ignoreCalls took out, from Get-PSMutationCoverageExclusion.
        $Exclusion = $null
    )
    # A SET, NOT A RATIO, and that is the whole design decision. A per-file SCORE cannot be
    # ratcheted honestly because its denominator moves with the source: measured against a file
    # baselined at 90%, deleting ten well-tested lines reads as a regression to 88.9% though
    # nothing got worse, and adding ten well-tested lines reads as an improvement that must be
    # re-recorded. Three of four ordinary edits failed, one of them usefully.
    #
    # Baselining the surviving MUTANTS instead behaves the way PHPStan's and Psalm's baselines do,
    # and for the same reason -- they list specific findings rather than a percentage. Deleting
    # code removes entries; adding under-tested code adds one. One true positive, no false ones.
    #
    # This is DEBT, not equivalence. `equivalents` means "this mutant cannot be killed" and
    # carries a written argument; an entry here means "this mutant is not killed YET". Conflating
    # them is what forces people to lie in `equivalents`, which corrupts the one list whose
    # entries are supposed to be checkable claims.
    $faults = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Baseline) { return $faults.ToArray() }

    # Through psbase: .Keys gives the value of an entry named Keys instead, when there is one.
    $accepted = [string[]]@($Baseline.psbase.Keys | Sort-Object -CaseSensitive)
    # Without case, as Test-PSMutationFileInScope compares: an entry the one check takes for a
    # dropped file and the other for a mutated one gets the wrong message.
    $known = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(ConvertTo-PSMutationMatchKey -Key @($accepted)))
    $mutating = [System.Collections.Generic.HashSet[string]]::new([string[]]@($MutateFiles),
        [System.StringComparer]::OrdinalIgnoreCase)

    # Keyed by the SAME builder equivalence declarations use, so an entry survives a line moving.
    # Get-PSMutationEquivalentKey returns the function-keyed form first and the line-keyed form
    # second; only the first is written here, because a baseline is committed once and reviewed
    # rarely, and a key that churns on every edit above it is a key nobody can trust.
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($r in $Results) {
        if ($r.Status -ne 'Survived') { continue }
        $key = @(Get-PSMutationEquivalentKey -Result $r)[0]
        $match = ConvertTo-PSMutationMatchKey -Key $key
        [void]$seen.Add($match)
        if (-not $known.Contains($match)) {
            $faults.Add("NEW survivor not in the baseline: $key. Kill it, or record it as accepted debt with -UpdateBaseline.")
        }
    }
    # A mutant on a line -ChangedLine did not name was not evaluated, so its entry is not evidence
    # that somebody killed it. Without this, a run over one changed line reports every accepted
    # survivor in the rest of the file as fixed.
    $unseen = @(Get-PSMutationEquivalentKeyList -Rows $Unexamined)
    $seen.UnionWith([string[]]@(ConvertTo-PSMutationMatchKey -Key $unseen))
    $leftOut = Get-PSMutationLeftOutReason -Exclusion $Exclusion -Results $Results
    $caught = @(Get-PSMutationCaughtKey -Results $Results)
    $declared = Get-PSMutationDeclaredEquivalent -Equivalents $Equivalents
    foreach ($key in $accepted) {
        # No split LIMIT: taking element [0] makes the limit inert, so a literal there is a
        # number no test can distinguish -- self-mutation reported it as a survivor.
        $file = ($key -split ':')[0]
        # BOTH AT ONCE PERMITS NOTHING. An equivalence already excuses the mutant outright, so a
        # baseline entry beside it records debt that is not owed -- and the two would then disagree
        # the day somebody deletes one. Adopted from the paired module, whose baseline refuses the
        # same overlap for the same reason.
        if (Test-PSMutationDeclaredKey -Key $key -Declared $declared) {
            $faults.Add("$key is both declared equivalent and accepted in the baseline. The declaration already excuses it, so the baseline entry permits nothing -- delete one.")
            continue
        }
        # SCOPE SHRINK. Without this, the cheapest way to green a failing gate is to drop the weak
        # file from `mutate`: its survivors stop being reported and nothing notices the code
        # stopped being measured at all.
        if (-not $mutating.Contains($file)) {
            $faults.Add("$key is accepted in the baseline but $file is no longer in mutate. Dropping a file hides its survivors rather than fixing them.")
            continue
        }
        # FIXED, and still recorded. Discrete and meaningful, unlike the same rule over a score:
        # this fires exactly when somebody kills a mutant, and leaving the entry would let that
        # mutant start surviving again later with nothing failing. PHPStan reports an unmatched
        # baseline entry for the same reason.
        #
        # Only for a file this run mutated: no mutant of another file was evaluated, so its entry
        # is missing from the survivors without anybody having killed it.
        $match = ConvertTo-PSMutationMatchKey -Key $key
        if (-not $seen.Contains($match) -and (Test-PSMutationFileInScope -File $file -InScopeFile $InScopeFile)) {
            $faults.Add((Get-PSMutationGoneSurvivorFault -Key $key -LeftOut $leftOut[$match] -Caught ($caught -ccontains $match)))
        }
    }
    return $faults.ToArray()
}

function Get-PSMutationCaughtKey {
    # The match keys of the mutants the tests caught in this run. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results)
    $caught = @($Results | Where-Object { $_.Status -in 'Killed', 'TimedOut' })
    ConvertTo-PSMutationMatchKey -Key @(Get-PSMutationEquivalentKeyList -Rows $caught)
}

function Get-PSMutationGoneSurvivorFault {
    # What to say about an accepted survivor that did not survive this run. Pure.
    #
    # A mutant the run left out was caught by nobody. Called fixed, it sends the reader to
    # -UpdateBaseline, which drops the entry while the code is tested less than before.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Key,
        # Why the run did not evaluate the mutant and what changes that, from
        # Get-PSMutationLeftOutReason, or $null when it was evaluated or is gone.
        [hashtable]$LeftOut,
        # Whether the tests caught a mutant with this key. Two mutants of one function can share one,
        # and "no test caught it" is then wrong about the other.
        [bool]$Caught
    )
    if ($LeftOut -and $Caught) {
        return "$Key is accepted in the baseline, but more than one mutant has that key: the tests caught one, and another was not evaluated: $($LeftOut.Why). $($LeftOut.Fix) to see whether it survives, or drop the entry with -UpdateBaseline."
    }
    if ($LeftOut) {
        return "$Key is accepted in the baseline but was not evaluated: $($LeftOut.Why). No test caught it. $($LeftOut.Fix), or drop the entry with -UpdateBaseline."
    }
    return "$Key is accepted in the baseline but no longer survives. Re-run with -UpdateBaseline so it cannot quietly come back."
}

function Get-PSMutationLeftOutReason {
    <#
    .SYNOPSIS
        Why this run has no verdict on a mutant that exists, and what gives it one: match key ->
        { Why; Fix }. Pure.
    .DESCRIPTION
        Under both keys of each mutant, because a declaration may use either. The keys are compared
        exactly: ConvertTo-PSMutationMatchKey has already taken the case out of the part without one.
    #>
    [OutputType([System.Collections.Generic.Dictionary[string, hashtable]])]
    [CmdletBinding()]
    param(
        # From Get-PSMutationCoverageExclusion, or $null when nothing was filtered.
        $Exclusion,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results
    )
    $sets = @(
        @{ Why = 'no covering test runs its line'; Fix = 'Make a covering test run that line'; Rows = $Exclusion.Uncovered }
        @{ Why = 'it is inside a call to a command that ignoreCalls names'; Fix = 'Take that command out of ignoreCalls in the config'; Rows = $Exclusion.IgnoredRow }
        @{ Why = 'its run ended without a verdict'; Fix = 'Run it again'; Rows = @($Results | Where-Object { $_.Status -in 'CompileError', 'RuntimeError' }) }
    )
    $reason = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
    foreach ($set in $sets) {
        foreach ($r in $set.Rows) {
            foreach ($k in ConvertTo-PSMutationMatchKey -Key (Get-PSMutationEquivalentKey -Result $r)) { $reason[$k] = $set }
        }
    }
    return $reason
}

function ConvertTo-PSMutationMatchKey {
    # Baseline and declaration keys as they are compared: the file and the function without case, as
    # PowerShell reads both, and the text of the mutant exactly. Pure.
    #
    # Without case for the WHOLE key, two string literals that differ only in case are one entry,
    # and accepting the survivor of the first accepts a new one of the second.
    #
    # The function ends at the second colon, or at the third when it is written with a scope, as in
    # `function global:Get-Thing`. A second `:` right behind that belongs to the text of the mutant,
    # as in `[Type]::Member`.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Key)
    foreach ($k in $Key) {
        $place = [regex]::Match($k, '(?i)^[^:]*(:((global|script|local|private):(?=[^:\s]+:(?!:)))?[^:]*:)?').Value
        $place.ToLowerInvariant() + $k.Substring($place.Length)
    }
}

function Test-PSMutationFileInScope {
    # True when this run mutated the file: any file of `mutate` when $InScopeFile is $null, and only
    # the listed ones otherwise, so an EMPTY list holds none. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [string[]]$InScopeFile = $null
    )
    return $null -eq $InScopeFile -or $InScopeFile -contains $File
}

function Get-PSMutationUpdatedSurvivorBaseline {
    <#
    .SYNOPSIS
        The baseline this run would record: exactly the mutants that survived it.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results)
    # GENERATED, with no per-entry prose, and that is the difference from `equivalents`. An
    # equivalence is an argument a person makes and the gate checks; debt is a fact a run
    # observed. Demanding a sentence per entry would make the file impossible to generate and
    # would turn every accepted survivor into a claim nobody actually wrote.
    # Compared exactly, which [ordered]@{} and a pscustomobject do not: 'ABC' -> '' and 'abc' -> '' are
    # two survivors, and with one of them recorded the next run calls the other new.
    $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($r in ($Results | Where-Object Status -eq 'Survived' |
                Sort-Object -Property @{ Expression = 'File' }, @{ Expression = 'Function' }, @{ Expression = 'Description' })) {
        $map[@(Get-PSMutationEquivalentKey -Result $r)[0]] = ''
    }
    return [pscustomobject]@{
        schemaVersion = 1
        survivors = $map
    }
}

function Get-PSMutationPerFileScore {
    <#
    .SYNOPSIS
        The same score, folded per source file instead of over the whole run.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        $Equivalents
    )
    # A blend hides the thing you most want to know. One strong file carries a weak one, and the
    # gate passes on an average nobody would accept per file -- observed on a consumer at ~89%
    # blended while individual files ranged from 39.6% to 100%.
    #
    # Grouping, not new arithmetic: Get-PSMutationScore is a fold over the rows it is handed and
    # says so, deliberately, because asking a whole-run question inside it would make the answer
    # wrong for any subset. Calling it per group is what that design was for.
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($group in ($Results | Group-Object -Property File)) {
        $s = Get-PSMutationScore -Results @($group.Group) -Equivalents $Equivalents
        $out.Add([pscustomobject]@{
                file = $group.Name
                score = $s.Score
                killed = $s.Killed
                survived = $s.Survived
                total = $s.Total
                timedOut = $s.TimedOut
                compileErrors = $s.CompileErrors
                runtimeErrors = $s.RuntimeErrors
                declaredEquivalent = $s.DeclaredEquivalent
            })
    }
    # WEAKEST FIRST, then by name. The point of the breakdown is the file that needs attention,
    # so it should not be somewhere in the middle of an alphabetical list; the name is the
    # tie-break so the order is deterministic and a diff of two reports is readable.
    return , @($out | Sort-Object -Property @{ Expression = 'score' }, @{ Expression = 'file' })
}

function Get-PSMutationFailureReason {
    # WHY a run failed, as a value rather than as prose: 'None', 'StaleEquivalents' or
    # 'BelowThreshold'. Pure.
    #
    # Report-only unless thresholds.break is set and the score is below it. A stale equivalence
    # declaration fails the run REGARDLESS of thresholds, and regardless of report-only mode: it
    # is not a quality shortfall to be graded on a curve, it is a false statement in the config
    # that is inflating the score.
    #
    # Stale is reported FIRST when both are true. It is the more specific answer and the more
    # actionable one -- a score computed with a false declaration in it is not a score anybody
    # should be reading, so "your score is low" would send the reader to write tests when the
    # config is what needs editing.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Summary, $Thresholds, [AllowEmptyCollection()] [string[]]$BaselineFault = @(),
        # True when a -ChangedFile run intersected `mutate` and found nothing in it.
        [bool]$EmptyScope = $false,
        # True when -ChangedLine left no mutant: see Test-PSMutationNoChangedMutant.
        [bool]$NoChangedMutant = $false)
    # Filter before counting: @($null).Count is 1, not 0, so a summary that carries
    # no stale list at all would otherwise fail every run.
    # FIRST, because every rule below it is about a measurement, and this run made none. A pull
    # request that touched only documentation or tests changed no file in `mutate`, and an empty
    # run scores 0 -- so without this it fails a break threshold for having nothing to say.
    #
    # It is NOT the same as a run whose scoped files produced no mutants. There the files were in
    # `mutate` and the run has a real finding: changed code with nothing behind it. Only the case
    # where no changed file was mutable at all is a pass, and the empty -ChangedFile list that
    # signals a broken diff is refused long before this.
    if ($EmptyScope) { return 'None' }
    if (@($Summary.StaleEquivalents | Where-Object { $_ }).Count -gt 0) { return 'StaleEquivalents' }
    # BEFORE the threshold, deliberately. A baseline fault says this run disagrees with a list the
    # project committed to; a threshold says the blended number is under a configured one. Both can
    # be true at once, and the first is the more specific fact -- reporting 'BelowThreshold' for a
    # run that grew a new survivor sends the reader to argue about the number instead of reading
    # the mutant it grew.
    if (@($BaselineFault | Where-Object { $_ }).Count -gt 0) { return 'SurvivorBaseline' }
    # LAST, and after the stale check rather than beside EmptyScope: 0 of 0 is not a score to hold
    # against a threshold, but the run did enumerate the file, so a declaration that matches no
    # mutant in it is still a real finding.
    if ($NoChangedMutant) { return 'None' }
    if ($null -ne $Thresholds.break -and $Summary.Score -lt $Thresholds.break) { return 'BelowThreshold' }
    return 'None'
}

function Get-PSMutationExitCode {
    # The verdict, derived from the reason. Pure.
    #
    # Derived rather than decided again. These two answers are the same judgement asked at
    # different resolutions, and written as two independent rule sets they would drift the first
    # time a third failure mode arrived -- one of them silently keeping the old vocabulary while
    # the other grew. The exit code is a projection of the reason, so it cannot disagree with it.
    [OutputType([int])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Summary, $Thresholds, [AllowEmptyCollection()] [string[]]$BaselineFault = @(),
        # True when a -ChangedFile run intersected `mutate` and found nothing in it.
        [bool]$EmptyScope = $false,
        # True when -ChangedLine left no mutant: see Test-PSMutationNoChangedMutant.
        [bool]$NoChangedMutant = $false)
    if ((Get-PSMutationFailureReason -Summary $Summary -Thresholds $Thresholds -BaselineFault $BaselineFault `
                -EmptyScope $EmptyScope -NoChangedMutant $NoChangedMutant) -eq 'None') { return 0 }
    return 1
}

function Test-PSMutationNoChangedMutant {
    <#
    .SYNOPSIS
        True when every file of the run has mutants and -ChangedLine named the line of none. Pure.
    .DESCRIPTION
        The changed lines hold a comment, or the change only deleted lines. The run then scores 0 of
        0, which fails any break threshold although the change has nothing a test could miss.

        EVERY file, not any: a file mutated whole that produced nothing keeps its finding. And
        Produced, not Kept: a mutant on a changed line that no test covers is changed code with
        nothing behind it, which must go on failing.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile)
    $emptied = @($PerFile | Where-Object { $_.Produced -eq 0 -and $_.Unchanged -gt 0 })
    return $emptied.Count -gt 0 -and $emptied.Count -eq $PerFile.Count
}

function Get-PSMutationNothingToMutateLine {
    <#
    .SYNOPSIS
        The notice a passing run that mutated nothing prints, or nothing for any other run.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$FailureReason,
        [Parameter(Mandatory)] [bool]$EmptyScope,
        [Parameter(Mandatory)] [bool]$NoChangedMutant,
        [Parameter(Mandatory)] [int]$ChangedCount
    )
    # It says "Passing", so it is said only when the run does: a stale declaration still fails a
    # run whose changed lines hold no mutant.
    if ($FailureReason -ne 'None') { return }
    if ($EmptyScope) {
        return New-PSMutationLine -Role 'Muted' -Text ("  None of the {0} changed file(s) is in mutate, so there was nothing to mutate. Passing." -f $ChangedCount)
    }
    if ($NoChangedMutant) {
        return New-PSMutationLine -Role 'Muted' -Text '  No mutant is on a line -ChangedLine named, so there was nothing to mutate. Passing.'
    }
}

function Get-PSMutationCoverageExclusion {
    <#
    .SYNOPSIS
        What is NOT behind the score: what coverage removed, and what never existed.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile,
        # The commands whose arguments the run did not mutate (#263), carried so the caveat and
        # the report can name them beside the count.
        [AllowEmptyCollection()] [string[]]$IgnoreCall = @(),
        # The rows the coverage filter removed, so the report can say WHERE as well as how many.
        [AllowEmptyCollection()] [object[]]$Uncovered = @(),
        # The rows inside ignored calls, so that an entry about one is not taken for a killed mutant.
        [AllowEmptyCollection()] [object[]]$IgnoredRow = @()
    )
    # `declaredEquivalent` is already reported for exactly this reason -- a reader who cannot
    # see how many mutants were excluded cannot tell a real 100% from an excluded one. The
    # coverage filter removes far more than declarations do and said nothing at all.
    $skipped = 0
    $ignored = 0
    $unchanged = 0
    foreach ($f in $PerFile) {
        $skipped += $f.Produced - $f.Kept
        $ignored += $f.Ignored
        $unchanged += $f.Unchanged
    }
    # FilesWithNoMutants is file-level and not just a count for the dangerous case: the file is
    # still listed in `mutate` and still hashed into the report, so nothing downstream can tell
    # it contributed nothing. A per-file score would read 0/0 and look fine.
    #
    # Shared with the -ListOnly preview rather than spelled again here. This predicate had three
    # copies at one point, which is two more than can be kept in step.
    return [pscustomobject]@{
        Skipped              = $skipped
        # Taken out inside ignored calls before the coverage filter, so never also in Skipped.
        Ignored              = $ignored
        # Taken out on the lines a -ChangedLine run left unchanged, before the coverage filter too.
        Unchanged            = $unchanged
        IgnoreCall           = [string[]]@($IgnoreCall)
        Uncovered            = $Uncovered
        IgnoredRow           = $IgnoredRow
        FilesWithNoMutants   = Get-PSMutationFileEmptiedByCoverage -PerFile $PerFile
        # The OTHER vacuous 100%. This field's sibling is named for what coverage removed; a file
        # no operator matched was removed by nothing, so it is not in that set.
        # Two sets, because the fixes differ: one is a test to write, the other is a
        # file that does not belong in `mutate` or holds nothing this module can mutate.
        FilesWithNoCandidate = Get-PSMutationFileWithNoCandidate -PerFile $PerFile
    }
}

function Get-PSMutationExclusionLine {
    <#
    .SYNOPSIS
        The caveat a score carries when the coverage filter removed anything, or nothing.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param($Exclusion)
    # Its own function so both arms are reachable from a test: written inline, the
    # nothing-excluded arm runs on every clean run and is asserted by none.
    # $null reaches here from the direct callers in tests, which do no filtering at all --
    # for them "nothing was skipped" is the true answer, not a guess.
    if ($null -eq $Exclusion) { return '' }
    # First, because it is the one exclusion a reader chose rather than one the run found.
    $ignoredNote = Get-PSMutationIgnoredCallNote -Exclusion $Exclusion
    $unchangedNote = Get-PSMutationUnchangedLineNote -Exclusion $Exclusion
    $rest = Get-PSMutationCoverageLine -Exclusion $Exclusion
    return (@($ignoredNote, $unchangedNote, $rest) | Where-Object { $_ }) -join "`n"
}

function Get-PSMutationUnchangedLineNote {
    <#
    .SYNOPSIS
        The caveat naming how many mutants a -ChangedLine run left out on unchanged lines, or nothing.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Exclusion)
    if ([int]$Exclusion.Unchanged -eq 0) { return '' }
    return ("  {0} mutant(s) skipped on lines -ChangedLine did not name" -f $Exclusion.Unchanged)
}

function Get-PSMutationIgnoredCallNote {
    <#
    .SYNOPSIS
        The caveat naming how many mutants ignored calls took out (#263), or nothing.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Exclusion)
    if ([int]$Exclusion.Ignored -eq 0) { return '' }
    return ("  {0} mutant(s) skipped inside calls to ignored commands ({1})" -f $Exclusion.Ignored, ($Exclusion.IgnoreCall -join ', '))
}

function Get-PSMutationCoverageLine {
    <#
    .SYNOPSIS
        The caveat about what coverage removed, and the files no operator matched, or nothing.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Exclusion)
    # Reported even when NOTHING was skipped, because it does not depend on the filter at all:
    # a file no operator matched contributes 0 of 0 whether or not coveredLinesOnly is set, and
    # a caveat that only prints alongside a coverage skip would stay silent on exactly the
    # config that filters nothing.
    if ($Exclusion.Skipped -eq 0) {
        return ($Exclusion.FilesWithNoCandidate.Count -gt 0) ? (Get-PSMutationNoCandidateNote -Exclusion $Exclusion) : ''
    }
    $line = "  $($Exclusion.Skipped) mutant(s) skipped as uncovered"
    if ($Exclusion.FilesWithNoMutants.Count -gt 0) {
        # Named, not counted. "2 files contributed none" sends the reader looking; the names
        # are what turn it into an action.
        $line += " ($($Exclusion.FilesWithNoMutants.Count) file(s) contributed none: $($Exclusion.FilesWithNoMutants -join ', '))"
    }
    if ($Exclusion.FilesWithNoCandidate.Count -gt 0) { $line += "`n" + (Get-PSMutationNoCandidateNote -Exclusion $Exclusion) }
    return $line
}

function Get-PSMutationNoCandidateNote {
    <#
    .SYNOPSIS
        The caveat naming the mutate files no operator matched, which score a vacuous 100%.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Exclusion)
    # Named, not counted, for the reason its sibling gives: a count sends the reader looking,
    # the names are what turn it into an action.
    return ("  {0} file(s) in mutate produced NO candidate, so each scores a vacuous 100%: {1}" -f `
            $Exclusion.FilesWithNoCandidate.Count, ($Exclusion.FilesWithNoCandidate -join ', '))
}

function Get-PSMutationFileWithNoCandidate {
    <#
    .SYNOPSIS
        The mutate files no operator matched at all, which score a vacuous 100%.
    .DESCRIPTION
        Deliberately NOT the same set as Get-PSMutationCoverageExclusion's FilesWithNoMutants,
        which is `produced but none kept` -- coverage removed them, and the fix is a test. This
        is `produced nothing`, and no test can change it: either the file holds nothing this
        module knows how to mutate, or it is the wrong file in `mutate`.

        Both look identical in a score -- the file is still listed, still hashed into the report,
        and contributes 0 of 0 -- which is why they are named apart rather than counted together.

        Not a file whose mutants are all on lines -ChangedLine did not name. An operator matched it,
        and calling it the wrong file for `mutate` would send the reader to edit a correct config.
    #>
    # BOTH types, and the second is the price of the comma-wrap: `, $x` is statically an
    # Object[] wrapper that PowerShell unrolls on return, so PSUseOutputTypeCorrectly
    # contradicts a bare [string[]]. Declaring only [object[]] would satisfy the analyzer
    # and stop documenting what a caller actually receives.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile)
    # COMMA-WRAPPED. A function returning an empty array unrolls it to $null, and both callers
    # publish this: the result object promises an array so a consumer can iterate it without
    # first telling "none" from "the module stopped reporting it". `.Count -eq 0` cannot catch
    # the difference -- $null.Count is 0 too -- which is why it shipped.
    $files = [string[]]@($PerFile | Where-Object { $_.Produced -eq 0 -and -not $_.Unchanged } | ForEach-Object { $_.File })
    return , $files
}

function Get-PSMutationFileEmptiedByCoverage {
    <#
    .SYNOPSIS
        The mutate files that produced candidates and kept none, because coverage removed them.
    .DESCRIPTION
        The sibling of Get-PSMutationFileWithNoCandidate and the other half of the vacuous 100%.
        Three callers -- the exclusion collector, the preview lines and the preview result -- and
        one answer between them. It WAS spelled out three times: copies drift, and a copy nothing
        asserts survives its own mutant.
    #>
    # BOTH types, and the second is the price of the comma-wrap: `, $x` is statically an
    # Object[] wrapper that PowerShell unrolls on return, so PSUseOutputTypeCorrectly
    # contradicts a bare [string[]]. Declaring only [object[]] would satisfy the analyzer
    # and stop documenting what a caller actually receives.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile)
    # COMMA-WRAPPED. A function returning an empty array unrolls it to $null, and both callers
    # publish this: the result object promises an array so a consumer can iterate it without
    # first telling "none" from "the module stopped reporting it". `.Count -eq 0` cannot catch
    # the difference -- $null.Count is 0 too -- which is why it shipped.
    $files = [string[]]@($PerFile | Where-Object { $_.Produced -gt 0 -and $_.Kept -eq 0 } | ForEach-Object { $_.File })
    return , $files
}

function Get-PSMutationMutantListRow {
    <#
    .SYNOPSIS
        One file's block in the preview: its own count, then a row per operator that matched it.
    .PARAMETER ShowCovered
        Whether to show the post-filter count. Decided ONCE by the caller: computed here it
        would be the same two-term condition evaluated on every row of every file, and the two
        terms mean different things -- "the config filters" and "we measured what it filters on".
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] [bool]$ShowCovered
    )
    $lines = [System.Collections.Generic.List[object]]::new()
    # The count leads, because the file name is the long part of the line and a reader scanning
    # for a zero should not have to read past it. A zero is a Warn so a renderer that has no
    # prose to read can still find it.
    $role = $Row.Kept -eq 0 ? 'Warn' : 'Detail'
    $tail = $ShowCovered ? (" -> {0} covered" -f $Row.Kept) : ''
    $lines.Add((New-PSMutationLine -Role $role -Text ("  {0,5} {1}{2}" -f $Row.Produced, $Row.File, $tail)))
    foreach ($op in $Row.ByOperator.Keys) {
        $opRow = $Row.ByOperator[$op]
        $opTail = $ShowCovered ? (" -> {0}" -f $opRow.Kept) : ''
        $lines.Add((New-PSMutationLine -Role 'Muted' -Text ("  {0,5}     {1}{2}" -f $opRow.Produced, $op, $opTail)))
    }
    return , $lines.ToArray()
}

function Get-PSMutationMutantListLine {
    <#
    .SYNOPSIS
        The -ListOnly rendering: what this config would mutate, per file and per operator.
    .DESCRIPTION
        A projection of the selection, exactly as the summary is a projection of the results --
        so a preview and a run cannot disagree about the set, because the set is the same object.

    .PARAMETER PerFile
        Select-PSMutationCandidate's per-file tally, with repo-relative paths: File, Produced,
        Kept, ByOperator.

    .PARAMETER CoveredLinesOnly
        Whether the config filters candidates to covered lines.

    .PARAMETER BaselineMeasured
        Whether coverage was actually measured for this preview. False means Kept is the
        unfiltered count and says so, rather than reading as a filtered one.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile,
        [Parameter(Mandatory)] [bool]$CoveredLinesOnly,
        [Parameter(Mandatory)] [bool]$BaselineMeasured
    )
    $showCovered = $CoveredLinesOnly -and $BaselineMeasured
    $lines = [System.Collections.Generic.List[object]]::new()
    $lines.Add((New-PSMutationLine -Role 'Banner' -Text "`nPSMutant - mutant set preview. No mutant is evaluated and no score is produced.`n"))
    foreach ($f in $PerFile) { $lines.AddRange((Get-PSMutationMutantListRow -Row $f -ShowCovered $showCovered)) }
    $lines.Add((New-PSMutationLine -Role 'Rule' -Text ''))
    $total = ($PerFile | Measure-Object -Property Kept -Sum).Sum
    $lines.Add((New-PSMutationLine -Role 'Detail' -Text ("  {0} mutant(s) over {1} file(s) would be evaluated." -f [int]$total, @($PerFile).Count)))
    $ignored = [int]($PerFile | Measure-Object -Property Ignored -Sum).Sum
    if ($ignored -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Muted' -Text ("  {0} more inside calls to ignored commands are not counted above." -f $ignored)))
    }
    $unchanged = [int]($PerFile | Measure-Object -Property Unchanged -Sum).Sum
    if ($unchanged -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Muted' -Text ("  {0} more on lines -ChangedLine did not name are not counted above." -f $unchanged)))
    }
    # Said only when it is true, and it is the reason the number above may be the wrong one to
    # act on: a preview that skipped coverage is an UPPER bound on what a run would evaluate.
    if ($CoveredLinesOnly -and -not $BaselineMeasured) {
        $lines.Add((New-PSMutationLine -Role 'Muted' -Text '  coveredLinesOnly is set but coverage was not measured, so these are pre-filter counts.'))
    }
    # The same two sets a full run now discloses, from the same two functions. A preview that
    # computed them its own way would be a second answer to the question the mode exists for.
    $barren = Get-PSMutationFileWithNoCandidate -PerFile $PerFile
    if ($barren.Count -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Warn' -Text ("  {0} file(s) produced NO candidate, so each scores a vacuous 100%: {1}" -f `
                        $barren.Count, ($barren -join ', '))))
    }
    $emptied = Get-PSMutationFileEmptiedByCoverage -PerFile $PerFile
    if ($emptied.Count -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Warn' -Text ("  {0} file(s) had every candidate removed by the coverage filter, so the mapped suite reaches none of their lines: {1}" -f `
                        $emptied.Count, ($emptied -join ', '))))
    }
    return , $lines.ToArray()
}

function ConvertTo-PSMutationListResult {
    <#
    .SYNOPSIS
        The public shape of a -ListOnly preview: the same Mode/ExitCode/FailureReason as a run.
    .DESCRIPTION
        ExitCode is ALWAYS 0 and FailureReason always 'None'. A preview evaluates nothing, so it
        has no verdict to give and must not manufacture one -- the same reason a recheck applies
        no thresholds. What it reports instead is the two vacuous-100% sets, named, so a caller
        scripting over this can fail its own build on them.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile,
        [Parameter(Mandatory)] [bool]$BaselineMeasured
    )
    return [pscustomobject]@{
        Mode                   = 'List'
        Files                  = @($PerFile).Count
        Produced               = [int](($PerFile | Measure-Object -Property Produced -Sum).Sum)
        Total                  = [int](($PerFile | Measure-Object -Property Kept -Sum).Sum)
        # Taken out inside ignored calls (#263), and not in Produced.
        Ignored                = [int](($PerFile | Measure-Object -Property Ignored -Sum).Sum)
        # Taken out on the lines -ChangedLine did not name, and not in Produced either.
        Unchanged              = [int](($PerFile | Measure-Object -Property Unchanged -Sum).Sum)
        # Always arrays, never $null, for the reason ConvertTo-PSMutationRunResult gives about
        # StaleEquivalents: a caller iterating this must not have to tell "none" from "the
        # module stopped reporting it".
        FilesWithNoCandidate   = Get-PSMutationFileWithNoCandidate -PerFile $PerFile
        FilesEmptiedByCoverage = Get-PSMutationFileEmptiedByCoverage -PerFile $PerFile
        # Whether Total is a filtered count or an upper bound. Carried rather than inferred,
        # because a caller cannot re-derive it from the numbers.
        BaselineMeasured       = $BaselineMeasured
        ExitCode               = 0
        FailureReason          = 'None'
    }
}

function Add-PSMutationReportScope {
    <#
    .SYNOPSIS
        Add the fields that say what part of the tree a scoped run measured, and nothing on a
        whole-tree run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Document,
        [string[]]$ChangedFiles = $null,
        [System.Collections.IDictionary]$ChangedLines = $null,
        [int]$Unchanged
    )
    # ADDED ONLY ON A SCOPED RUN. Written unconditionally they would put "mode": null on every
    # full report, which the schema's enum refuses -- absent is how a full run says it measured
    # everything, and null is not a third answer.
    #
    # The two go on TOGETHER: the schema requires changedFiles whenever mode is Changed, because
    # a percentage over part of a tree that does not say which part is exactly the number this
    # module exists to stop people quoting.
    if ($ChangedFiles) {
        $Document | Add-Member -NotePropertyName mode -NotePropertyValue 'Changed'
        $Document | Add-Member -NotePropertyName changedFiles -NotePropertyValue (
            ConvertTo-PSMutationList -Value $ChangedFiles)
    }
    # Only when -ChangedLine was given, the same way: absent says every file of the scope was
    # mutated whole. The count beside it is excluded from total and from both scores, as
    # skippedAsIgnoredCall is.
    if ($null -ne $ChangedLines) {
        $Document | Add-Member -NotePropertyName changedLines -NotePropertyValue ([pscustomobject]$ChangedLines)
        $Document | Add-Member -NotePropertyName skippedAsUnchanged -NotePropertyValue $Unchanged
    }
}

function Save-PSMutationReportDocument {
    <#
    .SYNOPSIS
        Serialise a report document to disk, failing the run when it cannot be written.
    #>
    param(
        [Parameter(Mandatory)] [object]$Document,
        [Parameter(Mandatory)] [string]$ReportPath
    )
    # Both statements below are NON-TERMINATING by default, and that is the whole point of
    # this function. A reportPath that is absolute, holds a wildcard bracket, is read-only or
    # is locked must not print "Report: <path>" for a file nothing has written, and exit 0 --
    # a green run with no artifact, in the one durable thing a consumer's CI reads.
    #
    # .NET rather than New-Item for the directory: New-Item has no -LiteralPath, so a bracket
    # in the path is a wildcard to it, and it reports failure without stopping the run.
    #
    # The full path first: a file name alone has no folder to create, and .NET would create the
    # folder of a relative path in the folder the process started in, not in the current location.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $full)) | Out-Null
    # -LiteralPath so a bracket is a character rather than a character class, and
    # -ErrorAction Stop so the run dies at the real error instead of carrying on to report a
    # score for output that does not exist.
    $Document | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $full -ErrorAction Stop
}

function ConvertTo-PSMutationList {
    <#
    .SYNOPSIS
        A value as a JSON array, with the phantom element `@($null)` produces removed.
    .DESCRIPTION
        `@($null)` is an array of ONE element whose value is $null -- not an empty array. So the
        idiomatic wrap that guarantees "this serialises as a JSON array" quietly manufactures an
        entry when handed nothing, and the report published `"filesWithoutTestMapping": [null]`
        on the DEFAULT path for two releases (#158). A consumer iterating the field to list the
        files that fell back to the whole suite got one entry that is not a file.

        The $null arrives by an ordinary route rather than a strange one: a PowerShell function
        returning an empty collection unrolls it to nothing, so
        `$x = Get-PSMutationUnmappedMutateFile ...` binds $null however carefully that function
        types its output.

        Used for every array the report writes: a source that happens to be an initialised
        collection today is an accident, and an accident is not a property.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] $Value)
    # Only $null is dropped. An empty string is a value a caller may legitimately hold, and
    # silently discarding it would be a second, quieter version of this same bug.
    #
    # `return ,@(...)`, and the comma is load-bearing. Without it this function walks into the
    # very bug it exists to fix, one level up: returning an empty collection unrolls it to
    # nothing, the caller binds $null, and the field serialises as `null` -- which is not even
    # the array the schema now requires. Written first without the comma, and the report came
    # back with `"filesWithoutTestMapping": null`. The unary comma wraps the result so the
    # pipeline's one level of unrolling yields the array itself.
    return , @($Value | Where-Object { $null -ne $_ })
}

function Write-PSMutationReport {
    # Write the JSON report; return the summary.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [string]$ReportPath,
        $Thresholds,
        [hashtable]$SourceHashes,
        [string[]]$Operators,
        $Equivalents,
        # One block rather than four more parameters: this signature is already long.
        [hashtable]$Provenance = @{},
        # What the coverage filter removed. A score that cannot say what it excluded is the
        # same failure as one that cannot say what it declared equivalent.
        $Exclusion = $null,
        # Mutate files with no tests entry. Not a correctness problem -- the whole suite is
        # never less thorough -- but a cost paid per mutant, and invisible until now.
        [AllowEmptyCollection()] [string[]]$UnmappedFiles = @(),
        # The files the config asked to mutate, reported as a COUNT beside the score. A score
        # has no denominator otherwise: 100% over eight files and 100% over nine are the same
        # number, and only one of them covers the ninth.
        #
        # This is the list the CALLER supplied, never a directory listing. Nothing in this
        # module walks a source tree, so a run cannot know about a file the config never
        # named -- and reporting a fraction like "8 of 9" would require exactly that
        # knowledge. What a report can honestly say is how many files it was pointed at.
        [AllowEmptyCollection()] [string[]]$MutateFiles = @(),
        # Whether each row's KilledBy names every killing test, or a truncated set. Stated at run
        # level rather than inferred from a row: the truncated form is not reliably one name --
        # measured, 20 of 118 killed mutants still carried several -- so a row's length says
        # nothing about how many tests really kill it.
        [bool]$KillersComplete = $false,
        # The mapped test files that killed nothing, from Get-PSMutationTestWithoutKill. Only
        # meaningful alongside a complete killer list, which is why the schema forbids it without one.
        [AllowEmptyCollection()] [string[]]$TestsWithoutKills = @(),
        # What each mapped test file looked like when this report was written, so a later merge
        # can tell an added test from a deleted one. Length rather than a hash: see
        # Get-PSMutationMergeFault for why "unchanged" is the wrong question.
        [hashtable]$TestFileLength = @{},
        # The files a -ChangedFile run was scoped to, or $null for a whole-tree run. NULL rather
        # than an empty array, and the schema keeps the union: absent and empty are different
        # answers, and only null may be read as a measurement of everything in `mutate`. The
        # sibling module's report carries the same distinction in the same shape.
        [string[]]$ChangedFiles = $null,
        # The lines a -ChangedLine run limited its files to, file -> sorted line numbers;
        # $null when -ChangedLine was not given. A file of the scope without an entry was mutated
        # whole, so a reader needs the map to know which files are only partly behind the score.
        [System.Collections.IDictionary]$ChangedLines = $null,
        # The subset of `mutate` this run covered, as the mutant rows name them; $null on a
        # whole-tree run. Read only to scope equivalence declarations.
        [string[]]$InScopeFile = $null,
        # The mutants a -ChangedLine run took out without evaluating them, as result rows without
        # a status. Read only to scope equivalence declarations, as InScopeFile is.
        [AllowEmptyCollection()] [object[]]$Unexamined = @(),
        # This run continued an interrupted one, and how many of the rows below it did not
        # evaluate itself. A SWITCH plus a count rather than a count with a sentinel: a resume
        # that carried over zero rows -- an interruption before the first mutant finished -- is a
        # real case, and a sentinel would make it indistinguishable from an ordinary run.
        [switch]$Resumed,
        [int]$CarriedOverUnverified = 0,
        # An incremental run's record (#255) -- { basis; files } -- or $null for any other run.
        $Incremental = $null
    )
    # The only place holding EVERY row, so the only place that can ask whether a
    # declaration matched nothing. The per-set fold no longer answers it.
    $summary = Get-PSMutationScore -Results $Results -Equivalents $Equivalents
    # Concatenated unconditionally: guarding on a non-empty $coverage adds a branch whose
    # false arm is indistinguishable from its true arm, since appending nothing changes
    # nothing. Both of that guard's mutants survived.
    $coverage = Get-PSMutationDeclarationCoverageFault -Results $Results -Equivalents $Equivalents `
        -InScopeFile $InScopeFile -Unexamined $Unexamined -Exclusion $Exclusion
    $summary.StaleEquivalents = [string[]]@(@($summary.StaleEquivalents) + @($coverage) | Where-Object { $_ })
    $document = [pscustomobject]@{
        generatedFrom = 'PSMutant'
        # Provenance first, so a reader opening the JSON sees what produced it before what
        # it says. Additive: nothing that read this report before reads any less of it.
        schemaVersion = $Provenance.schemaVersion
        producedBy    = $Provenance.producedBy
        generatedAt   = $Provenance.generatedAt
        durations     = $Provenance.durations
        mutationScore = $summary.Score
        # The same kills over EVERY mutant the operators produced, the uncovered ones counted as
        # not killed (#264). mutationScore answers "how well do the tests check the code they run";
        # this answers "how much of the code is checked at all". The thresholds still gate on
        # mutationScore.
        totalMutationScore = Get-PSMutationTotalScore -Summary $summary -Skipped ([int]$Exclusion.Skipped)
        total = $summary.Total; killed = $summary.Killed; survived = $summary.Survived
        # Additive, and included in `killed` rather than beside it: a consumer that never
        # read this field still reconciles killed + survived against total.
        timedOut = $summary.TimedOut
        # Excluded from total, not folded into killed: no verdict was observed for either.
        compileErrors = $summary.CompileErrors
        runtimeErrors = $summary.RuntimeErrors
        # Reported so the headline score can always be reconciled against the raw
        # mutant count: total EXCLUDES declared equivalents, and a reader who cannot
        # see how many were excluded cannot tell a real 100% from a declared one.
        declaredEquivalent = $summary.DeclaredEquivalent
        # Beside declaredEquivalent because it answers the same question: how much of what
        # the config asked for is NOT behind this number. This one removes far more.
        # Beside skippedAsUncovered and declaredEquivalent, for the same reason: a number
        # cannot be read without knowing what it was computed over.
        filesMutated = @($MutateFiles | Where-Object { $_ }).Count
        # The disclosure that makes every KilledBy list readable. Always written, so a consumer
        # never has to guess which shape it is holding.
        killersComplete = $KillersComplete
        # Always written, and always false: only whole covering files decide a verdict.
        # -MergeIntoBaseline and -ResumeFrom refuse a report that does not say it, because a version
        # that had the killersFirst setting could count a survivor as killed.
        killersFirst = $false
        # Always written, and always true: a TimedOut row ran out of time twice, the second time alone.
        # Both options refuse a report that has such rows and does not say it.
        unnamedKillsRepeated = $true
        # Recorded for -MergeIntoBaseline, which carries over the status of every mutant a recheck
        # did not evaluate. Those statuses are only as good as the tests that produced them, and
        # nothing else in this document says anything about the tests.
        testFiles = [pscustomobject]$TestFileLength
        # Beside the blended score, not instead of it. The blend is what the thresholds gate on;
        # this is what says whether the blend is hiding anything.
        # ASSIGNED, not wrapped in @( ). The function returns `, @(...)` so an empty run yields an
        # empty array rather than $null -- and wrapping that in @( ) gives a one-element array
        # holding the array, which serialises as [[...]]. Measured: @($r).Count is 1 for a
        # two-file run, and $r.Count is 2.
        perFile = Get-PSMutationPerFileScore -Results $Results -Equivalents $Equivalents
        skippedAsUncovered = [int]$Exclusion.Skipped
        # WHERE those are, one row each, so a reader can name the lines no test reaches rather than
        # only the files. Beside the count it explains, and as long as it: both come from one pass.
        uncoveredMutants = ConvertTo-PSMutationList -Value $Exclusion.Uncovered
        # Mutants inside calls to the commands ignoreCalls names (#263), and the commands: excluded
        # from total and from both scores, like a declared equivalent, so it is said here.
        skippedAsIgnoredCall = [int]$Exclusion.Ignored
        ignoreCalls = ConvertTo-PSMutationList -Value $Exclusion.IgnoreCall
        filesWithNoMutants = ConvertTo-PSMutationList -Value $Exclusion.FilesWithNoMutants
        filesWithNoCandidate = ConvertTo-PSMutationList -Value $Exclusion.FilesWithNoCandidate
        # Recorded beside the other disclosures: a run that took twice as long for a reason
        # nobody chose should say so somewhere a CI job can read afterwards.
        filesWithoutTestMapping = ConvertTo-PSMutationList -Value $UnmappedFiles
        staleEquivalents = ConvertTo-PSMutationList -Value $summary.StaleEquivalents
        thresholds = $Thresholds
        # Recorded so a later -RecheckFrom can prove the mutant numbering in this
        # report still refers to the same code. Mutant Ids come from AST walk order,
        # so they only mean anything for identical source and an identical operator
        # set; without these two fields a recheck could match the wrong mutants and
        # report a confident, wrong answer.
        operators = @($Operators | Sort-Object)
        sourceHashes = $SourceHashes
        survivors = @($Results | Where-Object Status -eq 'Survived')
        mutants = $Results
    }
    # ADDED ONLY WHEN THE KILLER LISTS ARE COMPLETE, and the schema refuses it otherwise. Under
    # the default early stop a test that would have killed but was skipped is indistinguishable
    # from one that cannot kill at all, so this list would name working tests as dead weight --
    # and what a reader does with it is delete them. Absent is the honest answer there.
    #
    # Nor on a -ChangedFile run: the tests of every file outside it had no mutant to kill, and one
    # that covers a file inside it may do its killing in another.
    if ($KillersComplete -and -not $ChangedFiles) {
        $document | Add-Member -NotePropertyName testsWithoutKills -NotePropertyValue (
            ConvertTo-PSMutationList -Value $TestsWithoutKills)
    }
    Add-PSMutationReportScope -Document $document -ChangedFiles $ChangedFiles -ChangedLines $ChangedLines `
        -Unchanged ([int]$Exclusion.Unchanged)
    # THE CAVEAT LIVES IN THE ARTIFACT, not only in the console, for the reason the merged report
    # gives: everything downstream reads this file as a measurement, and part of it was measured by
    # an earlier run. Added afterwards rather than written into the literal above, so an ordinary
    # report carries neither field and a consumer can tell the two apart by presence.
    #
    # A resumed run IS complete -- every mutant has a verdict -- so unlike a recheck it may carry a
    # real score. What it may not do is let a reader assume one run stood behind all of it.
    if ($Resumed) {
        $document | Add-Member -NotePropertyName resumed -NotePropertyValue $true
        $document | Add-Member -NotePropertyName carriedOverUnverified -NotePropertyValue $CarriedOverUnverified
    }
    # An incremental run's key per file, for the next one, and how many of the rows above it took
    # from the previous report rather than ran. Only on such a run, as resumed is only on a resume.
    if ($null -ne $Incremental) {
        $document | Add-Member -NotePropertyName incremental -NotePropertyValue $Incremental
        $document | Add-Member -NotePropertyName reused -NotePropertyValue @($Results | Where-Object { $_.PSObject.Properties['Reused'] }).Count
    }
    Save-PSMutationReportDocument -Document $document -ReportPath $ReportPath
    return $summary
}

function Write-PSMutationPartialReport {
    <#
    .SYNOPSIS
        Write what an INTERRUPTED run got through, marked so it cannot be read as a measurement.
    .DESCRIPTION
        A run accumulated its rows in memory and wrote the report only after the last mutant, so
        Ctrl-C, a CI cancellation or a killed agent discarded the whole run. On a large repo a run
        is long enough that this is an ordinary event, not an exceptional one -- and a cancelled
        job then produces nothing at all, not even a partial picture.

        The shape follows the recheck report rather than the full one, because it makes the same
        promise: counts, never a score. `evaluated` of `planned` is PROGRESS. A ratio over the
        mutants that happened to run first is not a measurement of anything -- the loop evaluates
        in candidate order, so an interrupted run has seen whichever files sort earliest, and
        quoting that as a percentage would be precisely the confident-number-over-a-subset failure
        this module exists to prevent. The schema enforces it: `mutationScore` is forbidden here.
    .OUTPUTS
        The path written, so the caller can name it in the message it is already about to print.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [int]$Planned,
        [Parameter(Mandatory)] [string]$ReportPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Operators,
        [Parameter(Mandatory)] [hashtable]$SourceHashes,
        # What each mapped test file measured when this run started. MANDATORY, unlike the full
        # report's optional one, because a partial report exists to be READ BACK: -ResumeFrom
        # carries over every verdict recorded here, which is only as good as the tests that
        # produced them, and Get-PSMutationMergeFault refuses outright when a report records
        # nothing about its test files. Optional here, the field would be missing on exactly the
        # reports somebody is about to resume from, and every resume would be refused -- correctly,
        # and uselessly.
        [Parameter(Mandatory)] [hashtable]$TestFileLength,
        # Whether the rows below name every killing test. A resume may run under another config, and
        # these rows are the only ones it cannot answer for itself.
        [Parameter(Mandatory)] [bool]$KillersComplete,
        [hashtable]$Provenance = @{}
    )
    $document = [pscustomobject]@{
        generatedFrom = 'PSMutant'
        # The same provenance block as both other shapes, so a consumer reads it one way from
        # any report rather than learning a third convention.
        schemaVersion = $Provenance.schemaVersion
        producedBy    = $Provenance.producedBy
        generatedAt   = $Provenance.generatedAt
        durations     = $Provenance.durations
        mode          = 'Partial'
        note          = 'Interrupted before every mutant was evaluated. Not a mutation score: the mutants below are whichever ran first, not a sample of anything, so no percentage over them means what a score means. Re-run to completion for a number.'
        evaluated     = $Results.Count
        planned       = $Planned
        # Present for the same reason the recheck report carries it: this is the list any
        # follow-up reads, and a report that names it anything else cannot seed one.
        survivors     = @($Results | Where-Object Status -eq 'Survived')
        # Carried so a later run can prove this partial was numbered against the same source.
        sourceHashes  = $SourceHashes
        operators     = @($Operators | Sort-Object)
        # Spelled the same as the full report's, because a resume reads it with the same function
        # a merge does. A second spelling would be a second thing to keep in step.
        testFiles     = [pscustomobject]$TestFileLength
        killersComplete = $KillersComplete
        # Both as in the full report. A resume refuses a report that does not say them.
        killersFirst  = $false
        unnamedKillsRepeated = $true
        mutants       = $Results
    }
    Save-PSMutationReportDocument -Document $document -ReportPath $ReportPath
    return $ReportPath
}

function Get-PSMutationDeclarationFile {
    # The file an equivalence declaration is about, from its key. Pure.
    #
    # Keys are `file:function:description` or `file:line:description`, with the file as the mutant
    # rows name it: relative to the source root, with `/`. It is everything before the first colon.
    #
    # Only used to decide whether a declaration is IN SCOPE for a run, which is why a key it
    # cannot parse yields the whole string: that then matches no scoped file and is left to the
    # ordinary staleness check, rather than being silently excused by a parse failure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Key)
    $i = $Key.IndexOf(':')
    return $i -lt 0 ? $Key : $Key.Substring(0, $i)
}

function Get-PSMutationEquivalentKeyList {
    # Every key a declaration may use for any of these rows. Pure.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rows)
    return [string[]]@(foreach ($r in $Rows) { Get-PSMutationEquivalentKey -Result $r })
}

function Get-PSMutationDeclarationCoverageFault {
    # WHOLE RUN: every declaration that matched no mutant, or matched more than one.
    #
    # Separate from Get-PSMutationScore because it is the one question in scoring that a
    # subset cannot answer. A declaration missing from a group of rows is not stale -- its
    # mutant is simply in another group -- so the check is only correct over every row the
    # run produced. Kept together with the fold in one pass, per-file scores would emit a
    # false stale-equivalence accusation for every declaration belonging to another file,
    # and that rule is the strongest correctness signal this tool has: it fires regardless
    # of thresholds, so a false positive there is worse than a wrong number.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        $Equivalents,
        # The files this run actually mutated, as the mutant rows name them, or $null for a run over
        # everything in `mutate`.
        [string[]]$InScopeFile = $null,
        # Mutants that exist but were not evaluated, as result rows: the ones -ChangedLine took out.
        [AllowEmptyCollection()] [object[]]$Unexamined = @(),
        # What the coverage filter and ignoreCalls took out, from Get-PSMutationCoverageExclusion.
        $Exclusion = $null
    )
    $declared = Get-PSMutationDeclaredEquivalent -Equivalents $Equivalents
    # A count, not a set: "matched something" and "matched exactly one" are different
    # claims, and only the second is the one a declaration makes.
    $matched = @{}
    # A mutant answering to TWO declared keys -- a config's function-keyed entry beside a
    # line-keyed one, or beside a declaration in the code (#262) -- is declared twice. The first
    # key is the one that excludes it; the other matched nothing on its own, and saying "no such
    # mutant exists" about it would send somebody looking for a mutant that is right there.
    $twice = @{}
    foreach ($r in $Results) {
        $keys = @(Get-PSMutationEquivalentKey -Result $r |
                Where-Object { $declared.ContainsKey($_) -and (Test-PSMutationDeclaredKey -Key $_ -Declared $declared) })
        if ($keys.Count -eq 0) { continue }
        $matched[$keys[0]] = 1 + [int]$matched[$keys[0]]
        foreach ($extra in @($keys | Select-Object -Skip 1)) { $twice[$extra] = $keys[0] }
    }

    # Filtered once at the end rather than guarded per key. `if ($fault)` looks like it
    # earns its place and does not: the caller drops falsy entries anyway, so adding a $null
    # here is unobservable and the guard's mutant survives. One filter, no branch.
    # THE SAME HAZARD THE COMMENT ABOVE DESCRIBES, one level up. A -ChangedFile run narrowed to
    # two files would report every declaration about the other seven as "no such mutant exists"
    # and fail the gate, for declarations that are correct and were simply never examined. That
    # is the false stale-equivalence accusation this function exists to avoid, and it would make
    # a per-PR gate unusable by any repository that declares an equivalent.
    #
    # $null, not an empty list: a whole-tree run judges every declaration, and an empty scope is
    # refused before a run starts. The two are different answers.
    $scope = $null -eq $InScopeFile ? $null :
        [System.Collections.Generic.HashSet[string]]::new([string[]]@($InScopeFile),
            [System.StringComparer]::OrdinalIgnoreCase)
    # The same hazard at the grain of a mutant: a -ChangedLine run does not evaluate the mutants on
    # the lines it was not given, so a declaration about one of them matched nothing because nothing
    # looked. Only a declaration that matched NO evaluated mutant is let off; one that matched
    # several is ambiguous whatever else it would match.
    $unmatched = @{
        Unseen  = [string[]]@(ConvertTo-PSMutationMatchKey -Key @(Get-PSMutationEquivalentKeyList -Rows $Unexamined))
        LeftOut = Get-PSMutationLeftOutReason -Exclusion $Exclusion -Results $Results
        Present = Get-PSMutationEquivalentKeyList -Rows $Results
    }
    $faults = foreach ($k in $declared.Keys) {
        if ($scope -and -not $scope.Contains((Get-PSMutationDeclarationFile -Key $k))) { continue }
        Get-PSMutationScopedDeclarationFault -Key $k -Matched $matched -Twice $twice @unmatched
    }
    # No comma-wrap: the caller concatenates this with another array.
    return [string[]]@($faults | Where-Object { $_ })
}

function Get-PSMutationScopedDeclarationFault {
    # The fault of one declaration that the run had in scope, or $null. Its own function so that
    # Get-PSMutationDeclarationCoverageFault stays under the cognitive ceiling.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Key,
        # Declared key -> how many evaluated mutants it matched.
        [Parameter(Mandatory)] [hashtable]$Matched,
        # Declared key -> the key that already declares the same mutant.
        [Parameter(Mandatory)] [hashtable]$Twice,
        # The match keys of the mutants a -ChangedLine run took out: nothing is wrong with those.
        [AllowEmptyCollection()] [string[]]$Unseen,
        # Match key -> why the run has no verdict on that mutant, from Get-PSMutationLeftOutReason.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, hashtable]]$LeftOut,
        # Every key of the mutants the run evaluated, as written there.
        [AllowEmptyCollection()] [string[]]$Present
    )
    if ($Twice.ContainsKey($Key)) { return "$Key -- declares the same mutant as $($Twice[$Key]); two arguments for one mutant drift apart, so keep one" }
    if ($Matched.ContainsKey($Key)) { return Get-PSMutationDeclarationFault -Key $Key -Hits $Matched[$Key] }
    $match = ConvertTo-PSMutationMatchKey -Key $Key
    if ($Unseen -ccontains $match) { return $null }
    # Neither of these mutants is gone, and "no such mutant exists" would send the reader to look for
    # a change in the code.
    if ($LeftOut.ContainsKey($match)) { return "$Key -- declared equivalent but not evaluated: $($LeftOut[$match].Why)" }
    foreach ($p in $Present) {
        if ($p -eq $Key) { return "$Key -- declared equivalent but no such mutant exists; $p differs from it only in upper and lower case" }
    }
    return Get-PSMutationDeclarationFault -Key $Key -Hits 0
}

function Get-PSMutationScoreRole {
    # Good at or above High, Warn at or above Low, Bad below it.
    #
    # A ROLE, not a colour: which console colour that becomes is the renderer's business.
    # Returning a colour here puts console vocabulary in a file whose job is arithmetic.
    #
    # Resolved numbers only, never a raw config value: `$score -ge $null` is $true, so an
    # unresolved band reports every score as Good rather than failing.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$Score,
        [Parameter(Mandatory)] [double]$High,
        [Parameter(Mandatory)] [double]$Low
    )
    if ($Score -ge $High) { return 'Good' }
    if ($Score -ge $Low) { return 'Warn' }
    return 'Bad'
}

function Get-PSMutationTimeoutNote {
    <#
    .SYNOPSIS
        The qualifier a score carries when mutants died on the clock, or nothing.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$TimedOut)
    # Its own function so BOTH arms are reachable from a test. Written inline in the format
    # string, the no-timeout arm is executed by every run and asserted by none, and the arm
    # that matters -- the one that qualifies a score -- would never be exercised at all.
    if ($TimedOut -eq 0) { return '' }
    return "   [$TimedOut killed on the clock, not by a failing test]"
}

function Get-PSMutationTotalScore {
    # The score with uncovered mutants counted as not killed, as Stryker's total is (#264). Pure.
    # Declared equivalents and mutants with no verdict stay out of both numbers alike.
    [OutputType([double])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Summary,
        [Parameter(Mandatory)] [int]$Skipped
    )
    return Get-PSMutationPercent -Killed $Summary.Killed -Total ($Summary.Total + $Skipped)
}

function Get-PSMutationTotalScoreLine {
    # The line that shows the total score beside the covered-code one, or nothing when they are
    # the same number -- that is, when coverage removed no mutant.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Summary,
        $Exclusion
    )
    $skipped = [int]$Exclusion.Skipped
    if ($skipped -eq 0) { return '' }
    return ("  Total score: {0}%, counting the {1} uncovered mutant(s) as not killed" -f `
            (Get-PSMutationTotalScore -Summary $Summary -Skipped $skipped), $skipped)
}

function Get-PSMutationUnscoredLine {
    <#
    .SYNOPSIS
        The line a score carries when some mutants produced no verdict at all, or nothing.
    .DESCRIPTION
        Neither kind is in the score, so a reader comparing the count to the mutant list needs
        to be told. A CompileError is this module's fault rather than the suite's -- every
        operator works on the syntax tree -- so it asks to be reported rather than fixed.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Summary)
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($Summary.CompileErrors -gt 0) {
        $parts.Add("$($Summary.CompileErrors) mutant(s) did not parse and were not tested -- a PSMutant defect, please report it")
    }
    if ($Summary.RuntimeErrors -gt 0) {
        $parts.Add("$($Summary.RuntimeErrors) mutant(s) stopped their run without a verdict")
    }
    if ($parts.Count -eq 0) { return '' }
    return "  Not in the score: $($parts -join '; ')."
}

function Get-PSMutationWeakFileLine {
    <#
    .SYNOPSIS
        The console lines for files scoring below the good band, if any.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$PerFile,
        [Parameter(Mandatory)] [double]$High,
        [Parameter(Mandatory)] [double]$Low
    )
    $lines = [System.Collections.Generic.List[object]]::new()
    # ONE file mutated means the blend IS that file, so a breakdown would restate the score under
    # a heading that implies it found something.
    if (@($PerFile).Count -lt 2) { return , $lines.ToArray() }
    $weak = @($PerFile | Where-Object { $_.score -lt $High })
    if ($weak.Count -eq 0) { return , $lines.ToArray() }
    $lines.Add((New-PSMutationLine -Role 'Muted' `
                -Text ("  {0} of {1} file(s) score below {2}%:" -f $weak.Count, @($PerFile).Count, $High)))
    foreach ($f in $weak) {
        # Coloured by the same bands as the headline, so a file in the red reads as red even when
        # the blend it sits inside is green -- which is the whole point of showing it.
        $lines.Add((New-PSMutationLine -Role (Get-PSMutationScoreRole -Score $f.score -High $High -Low $Low) `
                    -Text ("    {0,6}%  {1}  ({2} killed / {3})" -f $f.score, $f.file, $f.killed, $f.total)))
    }
    return , $lines.ToArray()
}

function Get-PSMutationSummaryLine {
    # What a completed run should say: the score, what qualified it, and the survivors to
    # go add assertions for. Pure -- it decides, Write-PSMutationOutput emits.
    #
    # No comma-wrap: this never returns fewer than three lines and its caller binds the
    # result to an [object[]] parameter, so there is no single-item case to protect.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Summary,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [double]$High,
        [Parameter(Mandatory)] [double]$Low,
        [string]$ReportPath,
        $Equivalents,
        $Exclusion,
        [AllowEmptyCollection()] [object[]]$PerFile = @()
    )
    $lines = [System.Collections.Generic.List[object]]::new()
    $lines.Add((New-PSMutationLine -Role 'Rule' -Text "`n----------------------------------------------"))
    # Resolved numbers in, not the raw config. Comparing against $Thresholds.high directly
    # compares against $null for every config without colour bands, and `$score -ge $null`
    # is $true -- so every score reads as Good, 0% included.
    $lines.Add((New-PSMutationLine -Role (Get-PSMutationScoreRole -Score $Summary.Score -High $High -Low $Low) `
                -Text ("  Mutation score: {0}%  ({1} killed / {2}){3}" -f $Summary.Score, $Summary.Killed, $Summary.Total,
                    (Get-PSMutationTimeoutNote -TimedOut $Summary.TimedOut))))
    # Beside the score for the same reason the declared-equivalent line is: the coverage
    # filter can empty a whole mutate file, and then a green 100% answers for a smaller set
    # than the config asked for. This one removes far more mutants than declarations do.
    $skipLine = Get-PSMutationExclusionLine -Exclusion $Exclusion
    if ($skipLine) { $lines.Add((New-PSMutationLine -Role 'Muted' -Text $skipLine)) }
    $totalLine = Get-PSMutationTotalScoreLine -Summary $Summary -Exclusion $Exclusion
    if ($totalLine) { $lines.Add((New-PSMutationLine -Role 'Muted' -Text $totalLine)) }
    $unscored = Get-PSMutationUnscoredLine -Summary $Summary
    if ($unscored) { $lines.Add((New-PSMutationLine -Role 'Warn' -Text $unscored)) }
    # The files the blend is hiding. Only those BELOW the good band, and only when more than one
    # file was mutated: a blended score is an average, so a strong file carries a weak one and the
    # gate passes on a number nobody would accept per file. Listing every file instead would put
    # the one that needs attention somewhere in a wall of 100%s.
    # ASSIGNED first, not wrapped in @( ). The callee returns `, $array` so an empty result stays
    # an empty array rather than $null; wrapping THAT in @( ) yields a one-element array holding
    # the array, and AddRange then adds the array itself as a line. The same trap the perFile
    # field hit one function away, in the opposite direction.
    # No emptiness guard: AddRange over an empty collection is already a no-op, so an `if` here
    # would be a branch whose two arms do the same thing -- self-mutation reported all three of
    # its mutants as survivors before it was removed.
    $weakLines = Get-PSMutationWeakFileLine -PerFile $PerFile -High $High -Low $Low
    $lines.AddRange([object[]]$weakLines)
    # Said next to the score, not buried in the report: a 100% built on a dozen declared
    # equivalents is a different claim from a 100% that killed everything.
    if ($Summary.DeclaredEquivalent -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Muted' `
                    -Text ("  {0} mutant(s) excluded as declared-equivalent (see config)" -f $Summary.DeclaredEquivalent)))
    }
    $stale = @($Summary.StaleEquivalents | Where-Object { $_ })   # @($null).Count is 1
    if ($stale.Count -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Bad' -Text '  INVALID equivalence declarations - the config is claiming something untrue:'))
        $stale | ForEach-Object { $lines.Add((New-PSMutationLine -Role 'Bad' -Text "    $_")) }
    }
    # A declared equivalent is not a survivor to go and fix: listing it here sends
    # the reader after a mutant the config already argued is unkillable, which is
    # how a good declaration gets "fixed" with a meaningless test.
    $declared = Get-PSMutationDeclaredEquivalent -Equivalents $Equivalents
    $open = @($Results | Where-Object { $_.Status -eq 'Survived' -and -not (Get-PSMutationDeclaredKey -Result $_ -Declared $declared) })
    if ($open.Count -gt 0) {
        $lines.Add((New-PSMutationLine -Role 'Warn' -Text '  Survivors (add assertions to kill these):'))
        # -Data carries the mutant row itself. A renderer emitting CI annotations needs the
        # file and line as values, and recovering them by parsing the text back out is the
        # coupling this seam exists to remove.
        $open | ForEach-Object {
            $lines.Add((New-PSMutationLine -Role 'Warn' -Data $_ `
                        -Text ("    {0}:{1}  {2}" -f $_.File, $_.Line, $_.Description)))
        }
    }
    $lines.Add((New-PSMutationLine -Role 'Detail' -Text "  Report: $ReportPath"))
    return [object[]]$lines.ToArray()
}

function ConvertTo-PSMutationRunResult {
    # The public shape of a completed run: what a consumer's CI reads off Invoke-PSMutation.
    # A published contract -- a test pins the exact field list, so widening it is a
    # decision rather than a side effect of a rename.
    #
    # It carries the REASON, not just the verdict. ExitCode 1 means either a stale equivalence
    # declaration or a score below the break threshold, and a caller that cannot tell them apart
    # has to guess -- which is how a workflow came to print "score is below the break threshold"
    # over a run scoring 100%, a false statement about the run and the only thing a destroyed
    # runner leaves behind.
    #
    # The equivalents travel with it for the same reason. The stale list is the whole content of
    # that failure, and it otherwise exists only in a JSON file nothing uploads and in a summary
    # line -Quiet suppresses -- which is to say, in CI, nowhere.
    #
    # Mode is on BOTH shapes so a caller that did not choose the mode can still tell which one it
    # received.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Summary,
        [Parameter(Mandatory)] [int]$ExitCode,
        [Parameter(Mandatory)] [string]$FailureReason,
        [string[]]$ChangedFiles = $null
    )
    return [pscustomobject]@{
        # 'Changed' when the run was scoped, so a caller that did not choose the mode can still
        # tell a project number from one over part of the tree. The report says the same thing in
        # its own `mode`, and the two are derived from the one value.
        Mode               = $ChangedFiles ? 'Changed' : 'Full'
        Score              = $Summary.Score
        Killed             = $Summary.Killed
        Survived           = $Summary.Survived
        Total              = $Summary.Total
        ExitCode           = $ExitCode
        FailureReason      = $FailureReason
        # Always an array, never $null: a consumer iterating this should not have to tell
        # "nothing was stale" from "this build of the module stopped reporting it".
        StaleEquivalents   = [string[]]@($Summary.StaleEquivalents | Where-Object { $_ })
        DeclaredEquivalent = [int]$Summary.DeclaredEquivalent
        # $null on a whole-tree run, never @(). Absent and empty are different answers, and only
        # absent may be read as a measurement of everything in `mutate`.
        ChangedFiles       = $ChangedFiles
    }
}
