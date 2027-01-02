# The dependency direction between files in src/, as a checked allowlist.
#
# The other gates are not blind to a new shortcut edge -- it still has to reach full
# coverage and survive self-mutation -- but they are blind to its DIRECTION. Nothing else
# in this repo would notice Operators.ps1 growing a call into Report.ps1, and the ordered
# list in PSMutant.psm1 cannot help: every cross-file reference resolves at call time, so
# loading the files in reverse order behaves identically. The order there is a readable
# convention, not a constraint.
#
# One blind spot, inherited from the module's own AST walk: the operator map is dispatched with
# `& $fn`, whose callee is a variable. It is within one file today, so it hides no cross-file edge.

BeforeAll {
    $script:srcDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'

    # One entry per file-to-file RELATIONSHIP, not per call site. Adding a call between two
    # files that already have an edge is free; adding the first one is a decision.
    $script:allowedEdges = @(
        # The composition root. It owns most of the graph on purpose: it is wiring, so it
        # is allowed to know about everything, and nothing is allowed to know about it.
        'Invoke-PSMutation.ps1 -> PSMutation.Config.ps1'
        # Equivalence declarations written in the code (#262): read once at start-up and merged
        # into the config's. Pure apart from parsing the mutated files.
        'Invoke-PSMutation.ps1 -> PSMutation.Inline.ps1'
        # A declaration's file is written the way Glob writes the names in `mutate` (#358).
        'PSMutation.Inline.ps1 -> PSMutation.Glob.ps1'
        # The one rule for when two declaration keys are the same key.
        'PSMutation.Inline.ps1 -> PSMutation.Report.ps1'
        # Patterns in mutate and tests, and pairing by name (#265): expanded once at start-up
        # into the plain lists the rest reads.
        'Invoke-PSMutation.ps1 -> PSMutation.Glob.ps1'
        # A pattern finds files behind a link too, so it asks for the real path of what it found, and
        # Config whether two names that differ in capitals are two files.
        'PSMutation.Glob.ps1 -> Link.ps1'
        'PSMutation.Glob.ps1 -> PSMutation.Config.ps1'
        # Following links and writing a document are the same code as in PSComplexity, in src/shared/.
        # Those files call nothing outside themselves.
        'PSMutation.Config.ps1 -> Link.ps1'
        'PSMutation.Report.ps1 -> Document.ps1'
        'PSMutation.Recheck.ps1 -> Document.ps1'
        'PSMutation.Sarif.ps1 -> Document.ps1'
        'PSMutation.MutationTestingReport.ps1 -> Document.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Incremental.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Operators.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Output.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Pester.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Recheck.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Report.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Coverage.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Preparation.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Runner.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Verdict.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Sandbox.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.Sarif.ps1'
        'Invoke-PSMutation.ps1 -> PSMutation.MutationTestingReport.ps1'

        # Config resolves the sandbox plan and the operator list, so it reads both
        # vocabularies. It decides; neither of them decides anything about config.
        'PSMutation.Config.ps1 -> PSMutation.Operators.ps1'
        'PSMutation.Config.ps1 -> PSMutation.Sandbox.ps1'

        # Recheck holds a whole feature, orchestration included, so it drives the runner
        # and reuses the report layer rather than restating either.
        # A recheck sizes each mutant's deadline from its suite's measured time with the same
        # decision a full run uses (#253), rather than a second copy of the formula.
        # An incremental run keys each file on hashes the recheck already computes, measures a
        # suite's dependencies with the baseline's coverage setting, and asks Coverage which
        # tests cover a file -- the same answer every other caller gets (#255).
        'PSMutation.Incremental.ps1 -> PSMutation.Operators.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Output.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Recheck.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Coverage.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Preparation.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Sandbox.ps1'
        'PSMutation.Incremental.ps1 -> PSMutation.Verdict.ps1'
        # The isolated Pester that measures what a suite runs.
        'PSMutation.Incremental.ps1 -> PSMutation.Pester.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Config.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Output.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Report.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Preparation.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Runner.ps1'
        'PSMutation.Recheck.ps1 -> PSMutation.Sandbox.ps1'
        # Which kills of a prior report needed a second run.
        'PSMutation.Recheck.ps1 -> PSMutation.Verdict.ps1'

        # Everything that decides what a run should SAY depends on the seam that defines
        # what a line is. The arrows point this way and must not reverse: Output.ps1
        # renders, and a renderer that knew how a score was computed would be the seam
        # dissolving back into the layers it was extracted from.
        'PSMutation.Report.ps1 -> PSMutation.Output.ps1'
        'PSMutation.Runner.ps1 -> PSMutation.Output.ps1'

        'PSMutation.Runner.ps1 -> PSMutation.Operators.ps1'
        'PSMutation.Runner.ps1 -> PSMutation.Pester.ps1'
        'PSMutation.Runner.ps1 -> PSMutation.Sandbox.ps1'
        # A worker's folder holds the temp folder of its tests, so it is removed as a sandbox is.
        'PSMutation.Pester.ps1 -> PSMutation.Sandbox.ps1'
        # The loop asks which tests cover a mutant and what a finished job says about it. Neither
        # answer knows that there are workers, so nothing points back at the runner.
        'PSMutation.Runner.ps1 -> PSMutation.Coverage.ps1'
        'PSMutation.Runner.ps1 -> PSMutation.Verdict.ps1'
        # Which run a worker does next, and when a verdict counts. The runner starts the runs and hands
        # back what they said; the schedule starts nothing.
        'PSMutation.Runner.ps1 -> PSMutation.Schedule.ps1'
        # Whether a kill names a failed test.
        'PSMutation.Schedule.ps1 -> PSMutation.Verdict.ps1'
        # The baseline gives its files to the same kind of free worker.
        'PSMutation.Preparation.ps1 -> PSMutation.Schedule.ps1'
        'PSMutation.Coverage.ps1 -> PSMutation.Operators.ps1'
        'PSMutation.Coverage.ps1 -> PSMutation.Sandbox.ps1'
        # A test file that killed nothing is judged by the files it covers.
        'PSMutation.Verdict.ps1 -> PSMutation.Coverage.ps1'
        'PSMutation.Verdict.ps1 -> PSMutation.Sandbox.ps1'
        # Preparation runs the unmutated suite through the jobs a mutant uses, so that passing there
        # means what a mutant's Passed would mean. The runner never calls back: a check started from
        # inside the loop would read as an interrupted run instead of a refused one.
        'PSMutation.Preparation.ps1 -> PSMutation.Runner.ps1'
        # Which command a call names, for the Add-Type calls no mutant may be in.
        'PSMutation.Preparation.ps1 -> PSMutation.Operators.ps1'
        # How many copies of the sandbox a set of test files is worth.
        'PSMutation.Preparation.ps1 -> PSMutation.Config.ps1'
        'PSMutation.Preparation.ps1 -> PSMutation.Coverage.ps1'
        'PSMutation.Preparation.ps1 -> PSMutation.Verdict.ps1'
        'PSMutation.Preparation.ps1 -> PSMutation.Pester.ps1'
        'PSMutation.Preparation.ps1 -> PSMutation.Sandbox.ps1'
        'PSMutation.Preparation.ps1 -> PSMutation.Output.ps1'
        # The SARIF log is a projection of the report's rows: it addresses a mutant with the
        # report's equivalence key, so an alert and the declaration that retires it agree.
        'PSMutation.Sarif.ps1 -> PSMutation.Output.ps1'
        'PSMutation.Sarif.ps1 -> PSMutation.Report.ps1'
        # The mutation testing report (#261) is the same kind of projection: it reads a
        # declaration with the report's key, and names a file the way every other output does.
        'PSMutation.MutationTestingReport.ps1 -> PSMutation.Output.ps1'
        'PSMutation.MutationTestingReport.ps1 -> PSMutation.Report.ps1'
        'PSMutation.MutationTestingReport.ps1 -> PSMutation.Sandbox.ps1'
    )

    function Get-SrcAst {
        $out = @{}
        foreach ($f in Get-ChildItem $script:srcDir -Filter *.ps1 -Recurse) {
            $out[$f.Name] = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
        }
        return $out
    }

    function Get-FileEdge {
        param($Asts)
        $definedBy = @{}
        foreach ($name in $Asts.Keys) {
            foreach ($fn in $Asts[$name].FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                $definedBy[$fn.Name] = $name
            }
        }
        $edges = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($name in $Asts.Keys) {
            foreach ($c in $Asts[$name].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $called = $c.GetCommandName()
                if ($called -and $definedBy.ContainsKey($called) -and $definedBy[$called] -ne $name) {
                    [void]$edges.Add("$name -> $($definedBy[$called])")
                }
            }
        }
        return $edges
    }
}

Describe 'the dependency graph in src/' {
    It 'has no file-to-file edge that is not declared' {
        # The message names the offender rather than reporting a count, because the useful
        # question on a red build is "which edge did I add", and the answer is either "add
        # it to the list deliberately" or "that call belongs somewhere else".
        $actual = Get-FileEdge -Asts (Get-SrcAst)
        $undeclared = @($actual | Where-Object { $_ -notin $script:allowedEdges })
        ($undeclared -join '; ') | Should-Be ''
    }

    It 'declares no edge that no longer exists' {
        # The other direction, and it matters for the same reason a stale equivalence
        # declaration does: an allowlist describing relationships the code dropped is a
        # document nobody can trust, and it silently permits an edge coming back.
        $actual = Get-FileEdge -Asts (Get-SrcAst)
        $stale = @($script:allowedEdges | Where-Object { $_ -notin $actual })
        ($stale -join '; ') | Should-Be ''
    }

    It 'is acyclic' {
        # The property the allowlist is protecting. An allowlist alone cannot give it:
        # two edges each reasonable on their own review make a cycle between them, and
        # nobody reviewing the second one is looking at the first.
        $edges = Get-FileEdge -Asts (Get-SrcAst)
        $out = @{}
        foreach ($e in $edges) {
            $parts = $e -split ' -> '
            if (-not $out.ContainsKey($parts[0])) { $out[$parts[0]] = [System.Collections.Generic.List[string]]::new() }
            $out[$parts[0]].Add($parts[1])
        }
        # Repeatedly drop files that depend on nothing still present. Anything left when no
        # more can be dropped is inside a cycle.
        $remaining = [System.Collections.Generic.List[string]]::new()
        (Get-SrcAst).Keys | ForEach-Object { $remaining.Add($_) }
        $progress = $true
        while ($progress) {
            $progress = $false
            foreach ($file in @($remaining)) {
                $deps = if ($out.ContainsKey($file)) { @($out[$file] | Where-Object { $remaining -contains $_ }) } else { @() }
                if ($deps.Count -eq 0) {
                    [void]$remaining.Remove($file)
                    $progress = $true
                }
            }
        }
        ($remaining -join ', ') | Should-Be ''
    }
}

Describe 'the functions in src/' {
    BeforeAll {
        function script:Get-UnusedFunction {
            # The functions nothing outside themselves names: not as a command, as text in a table of
            # names, or as ${function:Name}.
            param($Asts)
            $named = foreach ($ast in $Asts) {
                foreach ($n in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                            $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
                    @{ Node = $n; Name = $n.Value ?? ($n.VariablePath.UserPath -replace '^function:', '') }
                }
            }
            $byName = $named | Group-Object { $_.Name } -AsHashTable -AsString
            foreach ($ast in $Asts) {
                foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                    $outside = @($byName[$fn.Name] | Where-Object { $_ -and -not ($_.Node.Extent.File -eq $fn.Extent.File -and
                                $_.Node.Extent.StartOffset -ge $fn.Extent.StartOffset -and $_.Node.Extent.EndOffset -le $fn.Extent.EndOffset) })
                    if ($outside.Count -eq 0) { $fn.Name }
                }
            }
        }
    }

    It 'are all used by src/ itself, or exported' {
        # A function only its own test calls is covered and its mutants are killed, so no other gate sees it.
        $exported = (Import-PowerShellDataFile (Join-Path (Split-Path -Parent $PSScriptRoot) 'PSMutant.psd1')).FunctionsToExport
        $unused = @(Get-UnusedFunction -Asts (Get-SrcAst).Values)
        # The exported one is called by nobody here, which shows that the search finds something.
        ($unused | Sort-Object) -join ', ' | Should-Be (($exported | Sort-Object) -join ', ')
    }

    It 'count as unused when only they themselves, or a comment, name them' {
        $code = 'function A { A; B } # C', 'function B { 1 }', 'function C { ${function:D} }', 'function D { 1 }' -join "`n"
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$null)
        @(Get-UnusedFunction -Asts @($ast)) | Should-BeCollection @('A', 'C')
    }
}

Describe 'the files a baseline worker loads' {
    It 'hold every function of this module that one baseline run calls, and nothing else' {
        # The worker process has no module, only these files. A function that moves to another file
        # breaks every baseline with more than one worker, while a serial run keeps working.
        $asts = Get-SrcAst
        $definition = @{}
        foreach ($name in $asts.Keys) {
            foreach ($fn in $asts[$name].FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $definition[$fn.Name] = @{ File = $name; Ast = $fn } }
        }
        $reached = [System.Collections.Generic.HashSet[string]]::new()
        $todo = [System.Collections.Generic.Queue[string]]::new()
        $todo.Enqueue('Invoke-PSMutationBaselineFile')
        while ($todo.Count -gt 0) {
            $fn = $todo.Dequeue()
            if (-not $reached.Add($fn)) { continue }
            foreach ($c in $definition[$fn].Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $called = $c.GetCommandName()
                if ($called -and $definition.ContainsKey($called)) { $todo.Enqueue($called) }
            }
        }
        $needed = @($reached | ForEach-Object { $definition[$_].File } | Sort-Object -Unique)
        $list = $asts['PSMutation.Preparation.ps1'].Find({ param($n)
                $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:PSMutationBaselineSource' }, $true)
        $loaded = @($list.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -like '*.ps1' }, $true).Value | Sort-Object)
        ($needed -join ', ') | Should-Be ($loaded -join ', ')
    }
}

Describe 'the console seam' {
    It 'keeps every Write-Host in src/ inside the one renderer' {
        # The seam's whole value is that output has a single choke point: one renderer to
        # give CI annotations or markdown, one place -Quiet is honoured, and no formatting
        # decisions loose in the scoring layer. A second Write-Host anywhere in src/ takes
        # that away silently -- the output still looks right, and every other gate passes.
        #
        # PSAvoidUsingWriteHost cannot do this job: it is excluded repo-wide because the
        # gate scripts in tools/ print for a living.
        $sites = foreach ($name in (Get-SrcAst).Keys) {
            $found = @((Get-SrcAst)[$name].FindAll({
                        param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Host'
                    }, $true))
            if ($found.Count -gt 0) { "${name}:$($found.Count)" }
        }
        (@($sites) -join ', ') | Should-Be 'PSMutation.Output.ps1:1'
    }
}

Describe 'module state' {
    It 'never reads a $script: variable from the file that did not write it' {
        # Locality: a constant one file writes while another reads leaves neither readable
        # on its own. Two such reads existed once and were removed in opposite directions
        # -- one default moved to its reader, the other stayed and its resolver came to it.
        # This is what stops a third appearing.
        $asts = Get-SrcAst
        $writtenIn = @{}
        foreach ($name in $asts.Keys) {
            foreach ($a in $asts[$name].FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
                if ($a.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    $a.Left.VariablePath.UserPath -like 'script:*') {
                    $writtenIn[$a.Left.VariablePath.UserPath] = $name
                }
            }
        }
        $foreign = foreach ($name in $asts.Keys) {
            foreach ($v in $asts[$name].FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
                $path = $v.VariablePath.UserPath
                if ($path -like 'script:*' -and $writtenIn.ContainsKey($path) -and $writtenIn[$path] -ne $name) {
                    "$name reads `$$path from $($writtenIn[$path])"
                }
            }
        }
        (@($foreign) -join '; ') | Should-Be ''
    }
}
