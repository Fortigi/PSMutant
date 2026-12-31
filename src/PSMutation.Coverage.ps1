# Which mutants a run evaluates, and which tests cover them: the covered lines from what Pester
# measured, the candidates on those lines, and the covering suite of a file.
#
# Pure, apart from parsing the mutated files. A candidate a filter takes out is always handed back
# beside the ones it kept, because a mutant left out unseen makes the score too good.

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
    $ignoredCall = [System.Collections.Generic.List[object]]::new()
    $perFile = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $MutateFiles) {
        # Ignored calls are taken out AFTER numbering, like the coverage filter and for the same
        # reason: an id must not move when the list changes. Produced counts what is left, so the
        # coverage arithmetic and both vacuous-100% checks read exactly as before; Ignored is the
        # number taken out, reported beside them.
        $all = @(Get-PSMutationCandidate -Path $file -Operators $Operators)
        $ignored = Get-PSMutationIgnoredCallRange -Path $file -Command $IgnoreCall
        # Carried, not only counted: an accepted survivor among them was not killed by anybody.
        $inside, $called = $all.Where({ Test-PSMutationInIgnoredCall -Candidate $_ -Ranges $ignored }, 'Split')
        $ignoredCall.AddRange([object[]]@($inside))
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
    return [pscustomobject]@{ Candidates = $out.ToArray(); PerFile = $perFile.ToArray(); Uncovered = $uncovered.ToArray(); Unchanged = $unchanged.ToArray(); IgnoredCall = $ignoredCall.ToArray() }
}

function Test-PSMutationWithinReach {
    <#
    .SYNOPSIS
        Whether another test file could still reach one of these uncovered candidates. Pure.
    .DESCRIPTION
        A line that no command spans, such as a `param()` default, reads as uncovered whatever runs. Run
        the other test files for that and every file with such a line would wait for all of them. A file
        that no run instrumented says nothing about its lines, so it counts as within reach.
    .PARAMETER Coverable
        The lines a command spans, whether it ran or not: file -> set of line numbers.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Uncovered,
        [Parameter(Mandatory)] [hashtable]$Coverable
    )
    foreach ($file in $Uncovered | Group-Object -Property File) {
        if (-not $Coverable.ContainsKey([System.IO.Path]::GetFullPath($file.Name))) { return $true }
        $ranges = @(Get-PSMutationParamAttributeRange -Path $file.Name)
        foreach ($c in $file.Group) {
            if (Test-PSMutantCovered -Candidate $c -CoveredLines $Coverable -AttributeRanges $ranges) { return $true }
        }
    }
    return $false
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

function Get-PSMutationScopedTest {
    # The test files that cover any of these mutate files, in the config's order. Pure. All of them for the
    # files of a whole run, and none when there is nothing to mutate.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$File,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests
    )
    $wanted = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($f in $File) { $wanted.UnionWith([string[]](Get-PSMutationCoveringSuite -File $f -TestsByFile $TestsByFile -AllTests $AllTests)) }
    return , [string[]]@($AllTests | Where-Object { $wanted.Contains($_) })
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
