# Unit tests for the pure AST operator layer. A mutation tool that mis-locates an
# offset would silently corrupt source, so the splice + every operator is pinned here.
# Also the covering suite for self-mutation (psmutant.self.config.json) - keep it pure.

BeforeAll {
    # UNIQUE PER RUN, not per process. $PID was unique enough while one process ran one suite;
    # `workers` runs several mutants of the same file at once, in separate runspaces of ONE
    # process, each running THIS file -- so a pid-named fixture is a fixture two of them share,
    # and one's cleanup deletes the other's file mid-test. Measured: it killed a mutant declared
    # equivalent, which the report then shows as a stale declaration rather than as a race.
    $script:tag = [System.Guid]::NewGuid().ToString('N')
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Operators.ps1')

    function Get-BadSyntaxFile {
        # Exactly ONE parse error. The count matters: the guard is `Count -gt 0`, and
        # a two-error file cannot tell that apart from `-gt 1`.
        param([string]$Name)
        $p = Join-Path $TestDrive $Name
        Set-Content -Path $p -Value 'if ($a) {' -Encoding utf8
        return $p
    }

    $script:fixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-ops-$PID-$($script:tag).ps1"
    @'
function Test-Fixture {
    param($x)
    if ($x -eq 1) { return $true }
    $flag = $false
    $name = 'hello'
    return (-not $flag)
}
'@ | Set-Content $script:fixture

    $script:all = 'BinaryOperator', 'BooleanLiteral', 'NumberLiteral', 'StringLiteral', 'NegationRemoval'
    $script:cands = Get-PSMutationCandidate -Path $script:fixture -Operators $script:all
}

AfterAll { Remove-Item $script:fixture -ErrorAction SilentlyContinue }

Describe 'Get-PSMutationCandidate - operators' {
    It 'maps the binary operator -eq to -ne' {
        $c = $script:cands | Where-Object Operator -eq 'BinaryOperator'
        $c.Original | Should-Be '-eq'
        $c.Mutated  | Should-Be '-ne'
    }
    It 'flips both boolean literals' {
        $b = $script:cands | Where-Object Operator -eq 'BooleanLiteral'
        ($b | Where-Object Original -eq '$true').Mutated  | Should-Be '$false'
        ($b | Where-Object Original -eq '$false').Mutated | Should-Be '$true'
    }
    It 'mutates the numeric literal to N+1' {
        ($script:cands | Where-Object Operator -eq 'NumberLiteral').Mutated | Should-Be '2'
    }
    It 'empties a quoted string but never a bareword/command name' {
        ($script:cands | Where-Object Operator -eq 'StringLiteral').Mutated | Should-Be "''"
        @($script:cands | Where-Object Original -like '*Fixture*').Count | Should-Be 0
    }
    It 'offers negation removal down to the inner expression' {
        ($script:cands | Where-Object Operator -eq 'NegationRemoval').Mutated | Should-MatchString '\$flag'
    }
    It 'assigns ids as exactly 1..N (unique, sequential, starting at 1)' {
        $ids = @($script:cands.Id)
        $ids | Should-BeCollection (1..$ids.Count)
    }
}

Describe 'Get-PSMutationCandidate - operator selection' {
    It 'excludes StringLiteral from the default set' {
        $d = Get-PSMutationCandidate -Path $script:fixture
        @($d | Where-Object Operator -eq 'StringLiteral').Count  | Should-Be 0
        @($d | Where-Object Operator -eq 'BinaryOperator').Count | Should-BeGreaterThan 0
    }
    It 'emits nothing when no operators are enabled' {
        @(Get-PSMutationCandidate -Path $script:fixture -Operators @()).Count | Should-Be 0
    }
    It 'throws on a script with parse errors' {
        $bad = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-bad-$PID-$($script:tag).ps1"
        'function {' | Set-Content $bad
        { Get-PSMutationCandidate -Path $bad } | Should-Throw
        Remove-Item $bad -ErrorAction SilentlyContinue
    }
}

Describe 'Loop guard' {
    It 'gives one range per condition, and none for a loop without one' {
        # A range without offsets covers nothing, but every candidate is compared with it.
        $ast = [System.Management.Automation.Language.Parser]::ParseInput('for (;;) { } while ($a) { }', [ref]$null, [ref]$null)
        $ranges = Get-PSMutationLoopRange -Ast $ast
        $ranges.Count | Should-Be 1
        $ranges[0].Start | Should-Be 20
    }

    It 'never emits a candidate inside a while/for condition' {
        $loop = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-loop-$PID-$($script:tag).ps1"
        "function L { `$i = 0; while (`$i -lt 10) { `$i = `$i + 1 }; for (`$j = 0; `$j -gt 3; `$j++) { } }" | Set-Content $loop
        try {
            $c = Get-PSMutationCandidate -Path $loop -Operators $script:all
            @($c | Where-Object Original -eq '-lt').Count | Should-Be 0
            @($c | Where-Object Original -eq '-gt').Count | Should-Be 0
            @($c | Where-Object { $_.Operator -eq 'BinaryOperator' -and $_.Original -eq '+' }).Count | Should-BeGreaterThan 0
        }
        finally { Remove-Item $loop -ErrorAction SilentlyContinue }
    }
}

Describe 'Test-PSMutationTypeDefinition' {
    It 'is <Expected> for <Text>' -ForEach @(
        @{ Text = 'class C { }'; Expected = $true }
        @{ Text = 'function F { . { enum E { A } } }'; Expected = $true }
        @{ Text = 'function F { [int]1 }'; Expected = $false }
    ) {
        $file = Join-Path $TestDrive "type-$([System.Guid]::NewGuid().ToString('N')).ps1"
        [System.IO.File]::WriteAllText($file, $Text)
        Test-PSMutationTypeDefinition -Path $file | Should-Be $Expected
    }
}

Describe 'Skipped constructs' {
    # Every collector has a "not this one" branch, and none of them were exercised:
    # an operator outside the map, a bareword, an empty string, and the loop guard on
    # the boolean/string/negation collectors (only the binary one was covered).
    # Each case below pairs the skipped construct with an IDENTICAL one that is not
    # skipped, so the assertion says "this is filtered" rather than merely "nothing
    # came back".
    BeforeAll {
        $script:skipFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-skips-$PID-$($script:tag).ps1"
        @'
function Skip-Cases {
    $done = $false
    $mode = 'go'
    while ($true -and -not $done -and $mode -ne 'stop') { $done = $true }
    if ($mode -like 'g*') { Write-Output 'outside' }
    if ($mode -eq 'go') { $empty = '' }
    return (-not $done)
}
'@ | Set-Content $script:skipFixture -Encoding utf8
        $script:skipCands = Get-PSMutationCandidate -Path $script:skipFixture -Operators $script:all
    }
    AfterAll { Remove-Item $script:skipFixture -ErrorAction SilentlyContinue }

    It 'ignores a binary operator it has no mutation for' {
        # -like has no opposite in the map; -eq, on the same kind of node, does.
        @($script:skipCands | Where-Object Original -eq '-like').Count | Should-Be 0
        @($script:skipCands | Where-Object Original -eq '-eq').Count   | Should-BeGreaterThan 0
    }

    It 'never empties a bareword, only a quoted string' {
        # Write-Output is a StringConstantExpressionAst too; emptying it would delete
        # the command itself rather than mutate a value.
        @($script:skipCands | Where-Object Original -like '*Write-Output*').Count | Should-Be 0
        @($script:skipCands | Where-Object Original -eq "'outside'").Count        | Should-BeGreaterThan 0
    }

    It 'ignores an already-empty string' {
        # '' -> '' is not a mutation; it would be born surviving.
        $strings = @($script:skipCands | Where-Object Operator -eq 'StringLiteral')
        @($strings | Where-Object Original -eq "''").Count | Should-Be 0
        $strings.Count | Should-BeGreaterThan 0
    }

    It 'applies the loop guard to booleans, strings and negations, not just operators' {
        # Everything in the while CONDITION is skipped -- mutating a loop condition
        # tends to hang the run rather than fail a test. The loop BODY is fair game,
        # which is what makes each pair below discriminate.
        $inCondition = @($script:skipCands | Where-Object Original -eq "'stop'")
        @($inCondition).Count | Should-Be 0                                  # string in condition
        @($script:skipCands | Where-Object Original -eq '-not $done').Count          | Should-BeGreaterThan 0  # negation outside
        @($script:skipCands | Where-Object Operator -eq 'BooleanLiteral').Count | Should-BeGreaterThan 0    # $true in the body
        # ...and the negation that sits inside the condition is not among them.
        @($script:skipCands | Where-Object { $_.Operator -eq 'NegationRemoval' }).Count | Should-Be 1
    }
}

Describe 'Set-PSMutationText' {
    It 'splices exactly the operator extent, leaving the rest intact' {
        $content = [System.IO.File]::ReadAllText($script:fixture)
        $c = $script:cands | Where-Object Operator -eq 'BinaryOperator' | Select-Object -First 1
        $mutated = Set-PSMutationText -Content $content -Candidate $c
        $mutated | Should-MatchString '\$x -ne 1'
        $mutated.Length | Should-Be $content.Length
        $mutated.Substring(0, $c.StartOffset) | Should-Be $content.Substring(0, $c.StartOffset)
    }
    It 'produces a still-parseable script' {
        $content = [System.IO.File]::ReadAllText($script:fixture)
        $c = $script:cands | Where-Object Operator -eq 'BooleanLiteral' | Select-Object -First 1
        $errs = $null
        [System.Management.Automation.Language.Parser]::ParseInput((Set-PSMutationText -Content $content -Candidate $c), [ref]$null, [ref]$errs) | Out-Null
        $errs.Count | Should-Be 0
    }
}

Describe 'New-PSMutationCandidate' {
    It 'stamps line/offsets from the extent' {
        $c = $script:cands | Select-Object -First 1
        $c.Line | Should-BeGreaterThan 0
        $c.EndOffset | Should-BeGreaterThan $c.StartOffset
    }

    It 'ends a one-line candidate on the line it starts on' {
        # -ChangedLine keeps a candidate when a changed line lies in Line..EndLine, so a
        # one-line candidate must not reach the line after it.
        $c = @($script:cands | Where-Object Operator -eq 'BinaryOperator')[0]
        $c.Line | Should-Be 3
        $c.EndLine | Should-Be 3
    }

    It 'ends a multi-line candidate on its LAST line, not its first' {
        $p = Join-Path $TestDrive 'multi-line.ps1'
        Set-Content -LiteralPath $p -Encoding utf8 -Value @(
            'function Get-Span {'
            '    if ($a -and'
            '        $b) { return 1 }'
            '}'
        )
        $forced = @(Get-PSMutationCandidate -Path $p -Operators @('ConditionForcing') | Where-Object Original -like '*-and*')
        $forced.Count | Should-BeGreaterThan 0
        $forced[0].Line | Should-Be 2
        $forced[0].EndLine | Should-Be 3
        # An operator covers its own token, so a change on line 3 alone does not select it. The help
        # and the README say so.
        $and = @(Get-PSMutationCandidate -Path $p -Operators @('BinaryOperator') | Where-Object Original -eq '-and')
        $and.Count | Should-Be 1
        "$($and[0].Line)-$($and[0].EndLine)" | Should-Be '2-2'
    }

    It 'carries exactly the documented fields' {
        # The candidate is the shape every operator emits and every later stage reads, so a
        # field added or lost is a decision rather than a side effect.
        $c = $script:cands | Select-Object -First 1
        @($c.PSObject.Properties.Name) | Should-BeCollection @('Id', 'Function', 'File', 'Line', 'EndLine',
            'StartOffset', 'EndOffset', 'ChangeOffset', 'Original', 'Mutated', 'Operator', 'Description')
    }
}

Describe 'Get-PSMutationCandidate - unparseable input' {
    It 'refuses a file with a single syntax error' {
        # One error, not two: the guard is `Count -gt 0`, and a two-error fixture
        # passes just as happily against `-gt 1` -- under which a file with exactly
        # one syntax error would be parsed anyway and mutated from a broken AST.
        { Get-PSMutationCandidate -Path (Get-BadSyntaxFile 'one-error.ps1') } |
            Should-Throw -ExceptionMessage '*parse errors*'
    }

    It 'reports the FIRST parse error message, not an empty one' {
        # The message comes from $errors[0]. Read as $errors[1], a single-error file
        # yields $null and the throw says "parse errors:" with nothing after it --
        # still an error, but one that tells you nothing about what is wrong.
        { Get-PSMutationCandidate -Path (Get-BadSyntaxFile 'one-error-msg.ps1') } |
            Should-Throw -ExceptionMessage "*Missing closing '}'*"
    }

    It 'reports the first of several parse errors, not the last' {
        # A one-error file cannot tell $errors[0] from $errors[-1] (#260).
        $p = Join-Path $TestDrive 'two-errors.ps1'
        Set-Content -LiteralPath $p -Encoding utf8 -Value "`$a = (1`n`$b = @{"
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$errors)
        $errors.Count | Should-BeGreaterThan 1
        $errors[0].Message | Should-NotBe $errors[-1].Message
        { Get-PSMutationCandidate -Path $p } | Should-Throw -ExceptionMessage "*parse errors: $($errors[0].Message)"
    }

    It 'names the file it could not parse' {
        $p = Get-BadSyntaxFile 'named.ps1'
        { Get-PSMutationCandidate -Path $p } | Should-Throw -ExceptionMessage '*named.ps1*'
    }
}

Describe 'Mutant ids' {
    It 'numbers candidates from 1, contiguously, within a file' {
        # -RecheckFrom matches survivors by (file, id), so the numbering is a
        # contract, not an implementation detail: a gap or a restart would make a
        # recheck select the wrong mutants.
        $ids = @($script:cands | ForEach-Object Id)
        $ids | Should-BeCollection @(1..$ids.Count)
    }

    It 'leaves an unnumbered candidate at the 0 sentinel' {
        # Candidates are built with Id = 0 and numbered afterwards. The sentinel has
        # to be outside the real range: at 1 it would be indistinguishable from a
        # genuine first mutant, so a candidate that never got numbered would look
        # like a valid recheck target.
        $c = New-PSMutationCandidate -Extent ([pscustomobject]@{ StartLineNumber = 7; StartOffset = 1; EndOffset = 2 }) `
            -File 'f.ps1' -Original 'a' -Mutated 'b' -Operator 'BinaryOperator'
        $c.Id | Should-Be 0
    }
}

Describe 'Structural operators (opt-in)' {
    BeforeAll {
        # Decisions that live in STRUCTURE rather than in an expression: a bare variable
        # guard, a reference-fallback chain, a boundary comparison, a returned value.
        $script:structFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-struct-$PID-$($script:tag).ps1"
        @'
function Test-Structural {
    param($Ref, $Sync, $i)
    $step = -$i
    if ($Sync) { Write-Output 'sync' }
    if ($Ref.Value) { return $Ref.Value }
    elseif ($Ref.Name) { return 'named' }
    if ($true) { Write-Output 'always' }
    if ($Ref.Kind -eq 'user') { return $null }
    while ($i -lt 3) { $i = $i + $step }
    if ($i -gt 2) { return $i }
    return
}
'@ | Set-Content $script:structFixture -Encoding utf8

        # A whole file whose only decision is a bare guard -- the shape that scores a
        # vacuous 100% today, taken from the two files named in the issue.
        $script:bareFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-bare-$PID-$($script:tag).ps1"
        @'
function Invoke-Phase {
    param($SyncUsers)
    if ($SyncUsers) { Write-Output 'ran' }
}
'@ | Set-Content $script:bareFixture -Encoding utf8

        # The two constructs the operator used to be blind to, alongside the shapes it must
        # still decline. `switch` is the idiomatic PowerShell multi-way decision and a ternary
        # compiles to no if-node at all, so a consumer leaning on either saw ConditionForcing
        # report almost nothing.
        $script:decisionFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-decision-$PID-$($script:tag).ps1"
        @'
function Get-Kind {
    param($x, $mode)
    $kind = switch ($x) {
        1              { 'one' }
        { $_ -gt 5 }   { 'big' }
        { $mode }      { 'moded' }
        default        { 'none' }
    }
    $label = $x ? 'set' : 'unset'
    while ($x ? $true : $false) { break }
    return "$kind/$label"
}
'@ | Set-Content $script:decisionFixture -Encoding utf8
    }

    AfterAll {
        Remove-Item $script:structFixture, $script:bareFixture, $script:decisionFixture -ErrorAction SilentlyContinue
    }

    Context 'ConditionForcing' {
        BeforeAll {
            $script:forced = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ConditionForcing'))
        }

        It 'reaches a decision the whole default set cannot touch' {
            # THE reason this operator exists. A phase guard is a real decision -- does
            # this phase run for this config? -- but it holds no comparison, no literal
            # and no negation, so every default operator emits nothing and the file
            # scores 100% while nothing has been tested at all.
            @(Get-PSMutationCandidate -Path $script:bareFixture).Count | Should-Be 0
            @(Get-PSMutationCandidate -Path $script:bareFixture -Operators @('ConditionForcing')).Count | Should-Be 2
        }

        It 'forces each condition BOTH ways' {
            # One direction alone is not enough: a test that only ever exercises the
            # true branch is killed by forcing $false and never notices forcing $true.
            $sync = @($script:forced | Where-Object Original -eq '$Sync')
            $sync.Mutated | Should-BeCollection @('$true', '$false') -IgnoreOrder
        }

        It 'forces an elseif clause, not just the leading if' {
            # Clauses after the first are where a fallback CHAIN lives, and precedence
            # between them is exactly the risk in a chain of reference lookups.
            @($script:forced | Where-Object Original -eq '$Ref.Name').Count | Should-Be 2
        }

        It 'forces a TERNARY condition, which compiles to no if-node at all' {
            # A reader sees an obvious branch; the AST has no IfStatementAst, so the operator
            # was blind to it -- and every expression operator is blind too when the condition
            # is a bare variable, which is the usual shape.
            $tern = @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object { $_.Line -eq 9 })
            @($tern).Count | Should-Be 2
            ($tern.Mutated | Sort-Object) | Should-BeCollection @('$false', '$true')
        }

        It 'forces a SCRIPT-BLOCK switch clause, both ways' {
            # A script-block clause is evaluated as a condition, so forcing it behaves exactly
            # like an if: { $true } always matches and shadows every later clause, { $false }
            # never matches.
            $sb = @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object Original -eq '{ $_ -gt 5 }')
            @($sb).Count | Should-Be 2
            ($sb.Mutated | Sort-Object) | Should-BeCollection @('{ $false }', '{ $true }')
        }

        It 'forces a VALUE switch clause to always match and to never match' {
            # This replaces a test that asserted the opposite, and the reversal is the fix.
            #
            # The earlier reading was that forcing a value clause could not force a decision --
            # true of splicing a bare `$true` over `1`, which merely changes what the clause is
            # compared against. Wrapping it in a SCRIPT BLOCK makes it a condition, and that is an
            # ordinary offset splice like every other operator, not the syntax rewrite the issue
            # and I both assumed it needed.
            $vals = @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object Original -eq '1')
            @($vals).Count | Should-Be 2
            ($vals.Mutated | Sort-Object) | Should-BeCollection @('{ $false }', '{ $true }')
        }

        It 'forces a value clause to a SCRIPT BLOCK, never to a bare $true' {
            # The distinction the whole change turns on. PowerShell matches a clause with
            # `$_ -eq <clause>`, so a bare `$true` spliced over `1` stops matching x=1 and starts
            # matching x=$true -- a value substitution with murky semantics. The script-block form
            # always matches, which is what forcing means everywhere else in this operator.
            @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object { $_.Mutated -eq '$true' -and $_.Original -eq '1' }) | Should-BeCollection @()
        }

        It 'forces the DEFAULT clause, which is a token rather than an AST node' {
            # This replaces a test that asserted the opposite, and it is the SECOND time on this
            # one operator that "it needs statement removal / a syntax rewrite" was written down
            # before anyone tried it. `default` is not in Clauses -- SwitchStatementAst carries the
            # BODY separately and there is no condition node -- but the keyword is an ordinary
            # token, so forcing it is the same offset splice as everything else.
            $def = @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object Original -eq 'default')
            @($def).Count | Should-Be 2
            ($def.Mutated | Sort-Object) | Should-BeCollection @('{ $false }', '{ $true }')
        }

        It 'locates the default keyword by POSITION, not by searching the text' {
            # A block comment sitting in the gap can contain the word "default" and defeat an
            # IndexOf. The keyword forced must be the real one -- asserted by its column, since
            # both the comment and the keyword are on the same line.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-defcomment-$PID-$($script:tag).ps1"
            # Built rather than written literally: a comment-close sequence inside the here-string
            # of THIS file would end the wrong comment.
            $open = '<' + '#'; $close = '#' + '>'
            $prefix = "function T { param(`$x) switch (`$x) { 1 { 'a' } $open default $close "
            "$prefix default { 'b' } } }" | Set-Content $f -Encoding utf8
            try {
                $def = @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing') |
                        Where-Object Original -eq 'default')
                @($def).Count | Should-Be 2
                # The EXACT offset of the real keyword, which is one past the prefix ending in the
                # comment. An IndexOf over the gap text would have returned the word in the comment,
                # at an offset inside it -- so this discriminates rather than merely passing.
                $def[0].StartOffset | Should-Be ($prefix.Length + 1)
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'forces a default in a switch that has NO other clauses' {
            # The window has to open after the switch CONDITION when there is no last clause to
            # open it after -- the arm of that branch a switch with clauses never exercises.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-defonly-$PID-$($script:tag).ps1"
            "function T { param(`$x) switch (`$x) { default { 'only' } } }" | Set-Content $f -Encoding utf8
            try {
                @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing') |
                        Where-Object Original -eq 'default').Count | Should-Be 2
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'emits only the clause candidates for a switch with no default at all' {
            # The other side of that pair: the walk must skip the default work entirely rather
            # than reach for a keyword that is not there. Two candidates, both from the clause.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-nodef-$PID-$($script:tag).ps1"
            "function T { param(`$x) switch (`$x) { 1 { 'a' } } }" | Set-Content $f -Encoding utf8
            try {
                $got = @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing'))
                @($got).Count | Should-Be 2
                @($got | Where-Object Original -eq 'default') | Should-BeCollection @()
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'forces the KEYWORD, not whatever token happens to sit above the body' {
            # The token list is filtered to Default tokens, and this is the fixture that proves the
            # filter does work. Comments ARE in the token stream, so with a comment between the
            # keyword and its body the nearest token above the body is the COMMENT -- an unfiltered
            # search picks that and forces `<# c #>` instead of `default`. Every other fixture here
            # has the keyword directly above the body, where filtered and unfiltered agree.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-defgap-$PID-$($script:tag).ps1"
            $open = '<' + '#'; $close = '#' + '>'
            "function T { param(`$x) switch (`$x) { 1 { 'a' } default $open c $close { 'b' } } }" |
                Set-Content $f -Encoding utf8
            try {
                $got = @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing'))
                @($got | Where-Object Original -eq 'default').Count | Should-Be 2
                @($got | Where-Object { $_.Original -like "*$open*" }) | Should-BeCollection @()
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'reaches a default keyword that ENDS exactly where its body begins' {
            # `default{ 'a' }` with no space is legal PowerShell, and it closes the gap between the
            # keyword's end offset and the body block's start offset to ZERO. The bound has to be
            # inclusive to see it, so this is the one fixture that tells `-le` from `-lt`.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-deftight-$PID-$($script:tag).ps1"
            "function T { param(`$x) switch (`$x) { 1 { 'a' } default{ 'b' } } }" |
                Set-Content $f -Encoding utf8
            try {
                @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing') |
                        Where-Object Original -eq 'default').Count | Should-Be 2
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'gives a NESTED switch its own default, not the outer one twice' {
            # The window is the gap between a switch's last clause body and its own default block,
            # so an inner default -- which sits inside a clause body -- cannot be picked up by the
            # outer switch. Two defaults in, two distinct extents out.
            $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-defnest-$PID-$($script:tag).ps1"
            @'
function T {
    param($x, $y)
    switch ($x) {
        1 { switch ($y) { 2 { 'inner' } default { 'innerdef' } } }
        default { 'outerdef' }
    }
}
'@ | Set-Content $f -Encoding utf8
            try {
                $def = @(Get-PSMutationCandidate -Path $f -Operators @('ConditionForcing') |
                        Where-Object Original -eq 'default')
                @($def).Count | Should-Be 4
                @($def.Line | Sort-Object -Unique) | Should-BeCollection @(4, 5)
            } finally { Remove-Item $f -ErrorAction SilentlyContinue }
        }

        It 'reports FILE offsets when handed a subtree, not offsets into the fragment' {
            # The tokens are re-derived from the root of whatever tree the operator is given,
            # because only a ROOT extent's offsets are file offsets. Handed a subtree and
            # tokenising ITS text, the default would be spliced at an offset short by the length
            # of everything above it -- and the result would still parse, so nothing else here
            # would notice. The prefix is deliberately long enough that the two cannot coincide.
            $src = @'
function Outer {
    param($x)
    switch ($x) { 1 { 'a' } default { 'b' } }
}
'@
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$null, [ref]$null)
            $body = $ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)[0].Body
            $got = @(Get-PSMutationSwitchConditionCandidate -Ast $body -File 'f.ps1' |
                    Where-Object Original -eq 'default')
            @($got).Count | Should-Be 2
            $got[0].StartOffset | Should-Be $src.IndexOf('default')
            # Not the fragment offset, which is what a subtree tokenisation would have produced.
            $got[0].StartOffset | Should-NotBe $body.Extent.Text.IndexOf('default')
        }

        It 'leaves a ternary in a LOOP CONDITION alone' {
            # The shared no-mutate zone, which the two new constructs have to respect exactly as
            # the if does: forcing `while ($x ? $true : $false)` to $true is an unconditional
            # hang, not a fault worth reporting. Line 10 is the while; line 9 is the assignment
            # above it, and the test above proves that one IS forced -- so this is a pair, not a
            # bare absence that would pass if the operator emitted nothing at all.
            @(Get-PSMutationCandidate -Path $script:decisionFixture -Operators @('ConditionForcing') |
                    Where-Object { $_.Line -eq 10 }) | Should-BeCollection @()
        }

        It 'skips a condition that is already the value it would be forced to' {
            # `if ($true)` forced to $true splices identical source: an unkillable
            # mutant that can only inflate the survivor list.
            $already = @($script:forced | Where-Object Original -eq '$true')
            @($already | Where-Object Mutated -eq '$true').Count  | Should-Be 0
            @($already | Where-Object Mutated -eq '$false').Count | Should-Be 1
        }

        It 'knows a switch clause written with other spacing is already the value too' {
            $p = Join-Path $TestDrive 'spaced.ps1'
            Set-Content -LiteralPath $p -Value "switch (`$x) {`n    {  `$true  } { 'a' }`n}" -Encoding utf8
            $c = @(Get-PSMutationCandidate -Path $p -Operators @('ConditionForcing') | Where-Object Original -eq '{  $true  }')
            @($c | ForEach-Object Mutated) | Should-BeCollection @('{ $false }')
        }

        It 'never forces a loop condition' {
            # Forcing `while (X)` to $true is an unconditional hang, not a fault worth
            # reporting -- the same reason the other operators skip loop conditions.
            @($script:forced | Where-Object Original -like '*$i -lt 3*').Count | Should-Be 0
            # ...while an `if` on the same variable IS mutated, so this says "filtered"
            # rather than merely "nothing came back".
            @($script:forced | Where-Object Original -eq '$i -gt 2').Count | Should-Be 2
        }
    }

    Context 'ConditionalBoundary' {
        BeforeAll {
            $script:bounds = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ConditionalBoundary'))
        }

        It 'shifts the boundary by one instead of negating it' {
            # The distinction that makes this operator worth having: BinaryOperator
            # already turns -gt into -le, which flips the branch outright. Only -ge
            # produces the off-by-one that a boundary test is meant to catch.
            ($script:bounds | Where-Object Original -eq '-gt').Mutated | Should-Be '-ge'
            $binary = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('BinaryOperator'))
            ($binary | Where-Object Original -eq '-gt').Mutated | Should-Be '-le'
        }

        It 'leaves operators that have no boundary alone' {
            # -eq has no adjacent boundary; mutating it here would duplicate what
            # BinaryOperator already does.
            @($script:bounds | Where-Object Original -eq '-eq').Count | Should-Be 0
        }

        It 'never mutates inside a loop condition' {
            @($script:bounds | Where-Object Original -eq '-lt').Count | Should-Be 0
        }
    }

    Context 'ReturnValue' {
        BeforeAll {
            $script:returns = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ReturnValue'))
        }

        It 'replaces a returned value with $null' {
            # Catches a result nothing asserts on -- the function still runs, still has
            # its side effects, and only the answer is wrong.
            ($script:returns | Where-Object Original -eq "'named'").Mutated | Should-Be '$null'
        }

        It 'ignores a bare return' {
            # `return` already yields nothing, so there is no value to replace.
            @($script:returns | Where-Object Original -eq 'return').Count | Should-Be 0
            $script:returns.Count | Should-BeGreaterThan 0
        }
    }

    Context 'guards' {
        It 'never offers negation removal for a unary that is not a negation' {
            # Unary minus is a UnaryExpressionAst too; "removing" it would silently
            # flip the sign of a value rather than drop a negation.
            $neg = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('NegationRemoval'))
            @($neg | Where-Object Original -like '*-$i*').Count | Should-Be 0
        }

        It 'never replaces a return that is already $null' {
            # `return $null` -> `return $null` is not a mutation; it would be born
            # surviving and could only ever inflate the survivor list.
            #
            # Collected HERE rather than read from the sibling ReturnValue Context. Reading
            # $script:returns across Contexts made this test unrunnable on its own -- under
            # -FullNameFilter, or VS Code's Pester adapter, it failed on a $null that has nothing
            # to do with what it asserts. The guard-rail line below made that loud rather than
            # silent, which is why it was an ergonomics defect and not a correctness one; one line
            # of collection removes it either way.
            $returns = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ReturnValue'))
            @($returns | Where-Object Original -eq '$null').Count | Should-Be 0
            # Kept: an empty set would satisfy the line above for the wrong reason.
            $returns.Count | Should-BeGreaterThan 0
        }

        It 'refuses an operator name it does not know, naming the alternatives' {
            # THE inversion of #24. This test used to assert the opposite -- that an
            # unknown name was ignored so a typo could not take the run down -- and that
            # was the bug: a repo opting into ConditionForcing and misspelling it got its
            # old vacuous score back, with the typo written into the report's `operators`
            # array as though it had been applied. Asking for an operator that does not
            # exist is a broken config, not an empty result.
            { Get-PSMutationCandidate -Path $script:structFixture -Operators @('NoSuchOperator') } |
                Should-Throw -ExceptionMessage "*Unknown mutation operator 'NoSuchOperator'*ConditionForcing*"
        }

        It 'still emits for a valid operator, so the refusal above is not blanket' {
            # Pairs the rejected name with an accepted one. Without this, a change that
            # made EVERY operator throw would keep the test above green.
            @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ReturnValue')).Count |
                Should-BeGreaterThan 0
        }
    }

    Context 'opt-in wiring' {
        It 'keeps all three out of the default operator set' {
            # Adding one to the default set roughly doubles a consumer's mutant count
            # and lowers their score, so a repo gating on thresholds.break would go red
            # purely from upgrading the module.
            $default = @(Get-PSMutationCandidate -Path $script:structFixture)
            @($default | Where-Object Operator -in 'ConditionForcing', 'ConditionalBoundary', 'ReturnValue').Count |
                Should-Be 0
        }

        It 'emits each one when the config asks for it by name' {
            $named = @(Get-PSMutationCandidate -Path $script:structFixture -Operators @('ConditionForcing', 'ConditionalBoundary', 'ReturnValue'))
            @($named | Where-Object Operator -eq 'ConditionForcing').Count     | Should-BeGreaterThan 0
            @($named | Where-Object Operator -eq 'ConditionalBoundary').Count  | Should-BeGreaterThan 0
            @($named | Where-Object Operator -eq 'ReturnValue').Count          | Should-BeGreaterThan 0
        }
    }
}

Describe 'the operators BinaryOperator never reached (#258)' {
    BeforeAll {
        $script:moreFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-more-$PID-$($script:tag).ps1"
        @'
function Test-More {
    param($a, $b)
    if ($a -like 'x*') { 'pattern' }
    if ($a -CNotMatch '^y') { 'regex' }
    if ($a -in $b) { 'member' }
    if ($a -is [int]) { 'type' }
    if ($a -ceq $b) { 'exact' }
    if ($a -IEQ $b) { 'loose' }
    if ($a -eq $b) { 'bare' }
    $mask = $a -band 4
    $t = $a -replace 'x', 'y'
    $parts = -split $a
    $joined = $b -join ','
    while (($a -replace 'z') -ne '') { $a = $a -csplit ',' }
}
'@ | Set-Content $script:moreFixture -Encoding utf8
        $script:more = @(Get-PSMutationCandidate -Path $script:moreFixture -Operators @(
                'ComparisonOperator', 'CaseSensitivity', 'BitwiseOperator', 'StringOperatorRemoval'))
        function Get-MoreMutation {
            param([string]$Operator, [string]$Original)
            @($script:more | Where-Object { $_.Operator -eq $Operator -and $_.Original -ceq $Original } | ForEach-Object Mutated)
        }
    }
    AfterAll { Remove-Item $script:moreFixture -ErrorAction SilentlyContinue }

    It 'negates the pattern, membership and type tests' {
        Get-MoreMutation 'ComparisonOperator' '-like' | Should-BeCollection @('-notlike')
        Get-MoreMutation 'ComparisonOperator' '-CNotMatch' | Should-BeCollection @('-cmatch')
        Get-MoreMutation 'ComparisonOperator' '-in' | Should-BeCollection @('-notin')
        Get-MoreMutation 'ComparisonOperator' '-is' | Should-BeCollection @('-isnot')
    }

    It 'negates the -c and -i spellings, whatever their case, and leaves the bare one to BinaryOperator' {
        Get-MoreMutation 'ComparisonOperator' '-ceq' | Should-BeCollection @('-cne')
        Get-MoreMutation 'ComparisonOperator' '-IEQ' | Should-BeCollection @('-ine')
        @(Get-MoreMutation 'ComparisonOperator' '-eq').Count | Should-Be 0
        # ...which does reach it, so the bare -eq is mutated once, not twice.
        $binary = @(Get-PSMutationCandidate -Path $script:moreFixture -Operators @('BinaryOperator'))
        @($binary | Where-Object Original -ceq '-eq').Count | Should-Be 1
        @($binary | Where-Object Original -ceq '-ceq').Count | Should-Be 0
    }

    It 'changes case sensitivity in the direction a missing test hides' {
        Get-MoreMutation 'CaseSensitivity' '-ceq' | Should-BeCollection @('-eq')
        Get-MoreMutation 'CaseSensitivity' '-IEQ' | Should-BeCollection @('-ceq')
        Get-MoreMutation 'CaseSensitivity' '-CNotMatch' | Should-BeCollection @('-notmatch')
        # Bare to -c is an equivalent on a number, so the bare spelling is never touched.
        @(Get-MoreMutation 'CaseSensitivity' '-eq').Count | Should-Be 0
        @(Get-MoreMutation 'CaseSensitivity' '-like').Count | Should-Be 0
    }

    It 'swaps a bitwise operator' {
        Get-MoreMutation 'BitwiseOperator' '-band' | Should-BeCollection @('-bor')
    }

    It 'skips a binary -replace or -join, leaving its left operand' {
        Get-MoreMutation 'StringOperatorRemoval' "`$a -replace 'x', 'y'" | Should-BeCollection @('$a')
        Get-MoreMutation 'StringOperatorRemoval' "`$b -join ','" | Should-BeCollection @('$b')
        # The splice of the whole expression, not of the operator token.
        $c = $script:more | Where-Object { $_.Operator -eq 'StringOperatorRemoval' -and $_.Mutated -eq '$b' }
        $content = [System.IO.File]::ReadAllText($script:moreFixture)
        Set-PSMutationText -Content $content -Candidate $c | Should-MatchString '\$joined = \$b\r?\n'
    }

    It 'leaves a -join alone that is the whole of a $() in a string, and only that one' {
        # There, removing it changes only the separator. Built as a value it is a real mutant, and
        # so is a -replace in the same place: that one changes the text, not its punctuation.
        $p = Join-Path $TestDrive 'joins.ps1'
        Set-Content -LiteralPath $p -Encoding utf8 -Value @'
"files: $($a -join ', ')"
"in a list: $(($a -join ', '), 'x')"
"replaced: $($a -replace 'x')"
$v = $a -join ', '
$s = $($a -JOIN ', ')
$w = $a -eq 1
'@
        # Line 5 is a $() outside any string, so the value is the join's; line 6 is no string
        # operator at all; and the spelling's case is not the operator's.
        $got = @(Get-PSMutationCandidate -Path $p -Operators @('StringOperatorRemoval'))
        @($got | ForEach-Object Original) | Should-BeCollection @("`$a -join ', '", "`$a -replace 'x'", "`$a -join ', '", "`$a -JOIN ', '")
        @($got | ForEach-Object Line) | Should-BeCollection @(2, 3, 4, 5)
    }

    It 'answers a plain false, not nothing, for an operator that is not -join' {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput('"r: $($a -replace ''x'')"', [ref]$null, [ref]$null)
        $node = $ast.Find({ $args[0] -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true)
        $r = Test-PSMutationInterpolatedJoin -Node $node
        $r -is [bool] | Should-BeTrue
        Should-BeFalse -Actual $r
    }

    It 'leaves a unary -split alone, as it has no operand to fall back to' {
        @($script:more | Where-Object Original -eq '-split $a').Count | Should-Be 0
    }

    It 'never mutates inside a loop condition, but does in the loop body' {
        @($script:more | Where-Object Original -like "*'z'*").Count | Should-Be 0
        Get-MoreMutation 'StringOperatorRemoval' "`$a -csplit ','" | Should-BeCollection @('$a')
        Get-MoreMutation 'CaseSensitivity' '-csplit' | Should-BeCollection @('-split')
    }

    It 'keeps all four out of the default operator set' {
        $default = @(Get-PSMutationCandidate -Path $script:moreFixture)
        @($default | Where-Object Operator -in 'ComparisonOperator', 'CaseSensitivity', 'BitwiseOperator', 'StringOperatorRemoval').Count |
            Should-Be 0
        @($default | Where-Object Operator -eq 'BinaryOperator').Count | Should-BeGreaterThan 0
    }
}

Describe 'Get-PSMutationNumberBoundaryValue (#260)' {
    It 'turns an integer into N-1 and 0' {
        Get-PSMutationNumberBoundaryValue -Value 7 | Should-BeCollection @('6', '0')
        Get-PSMutationNumberBoundaryValue -Value 2 | Should-BeCollection @('1', '0')
    }

    It 'reaches a long as well as an int' {
        Get-PSMutationNumberBoundaryValue -Value 5000000000 | Should-BeCollection @('4999999999', '0')
    }

    It 'gives 1 only 0, and 0 only -1, rather than repeating a value or the original' {
        Get-PSMutationNumberBoundaryValue -Value 1 | Should-BeCollection @('0')
        Get-PSMutationNumberBoundaryValue -Value 0 | Should-BeCollection @('(-1)')
    }

    It 'brackets a negative result, so a splice after a unary minus still parses' {
        Get-PSMutationNumberBoundaryValue -Value (-3) | Should-BeCollection @('(-4)', '0')
    }

    It 'turns a fractional number into N+1, N-1 and 0, which NumberLiteral never reaches' {
        Get-PSMutationNumberBoundaryValue -Value 1.5 | Should-BeCollection @('2.5', '0.5', '0')
        Get-PSMutationNumberBoundaryValue -Value ([decimal]2.25) | Should-BeCollection @('3.25', '1.25', '0')
        Get-PSMutationNumberBoundaryValue -Value 1.0 | Should-BeCollection @('2', '0')
        Get-PSMutationNumberBoundaryValue -Value 0.5 | Should-BeCollection @('1.5', '(-0.5)', '0')
    }

    It 'gives nothing for a value that is not a number' {
        @(Get-PSMutationNumberBoundaryValue -Value 'text').Count | Should-Be 0
        @(Get-PSMutationNumberBoundaryValue -Value $null).Count | Should-Be 0
        @(Get-PSMutationNumberBoundaryValue -Value $true).Count | Should-Be 0
    }
}

Describe 'the number and arithmetic operators (#260)' {
    BeforeAll {
        $script:arithFixture = Join-Path $TestDrive "arith-$($script:tag).ps1"
        @'
$a += 2; $b -= 3; $c *= 4; $d /= 5; $e %= 6; $f = 7 % 8; $g = 9
$h++; $i--; ++$j; --$k; $l = -$h; $m = -not $h
for ($n = 10; $n -lt 11; $n++) { $o = 1.5; $n += 12 }
for ($p = 13; $p -lt 14;) { $p++ }
for ($v = 20; $v -lt 21; $v += 1) { $v %= 22 }
while (($q += 15) -lt 16) { $q %= 17 }
while ($r++ -lt 18) { }
while (($s % 19) -eq 0) { }
$t = 'text' + "$u"
'@ | Set-Content -LiteralPath $script:arithFixture -Encoding utf8
        $script:arith = @(Get-PSMutationCandidate -Path $script:arithFixture -Operators @('NumberBoundary', 'ArithmeticOperator'))
        function Get-ArithMutation {
            param([string]$Operator, [string]$Original)
            @($script:arith | Where-Object { $_.Operator -eq $Operator -and $_.Original -ceq $Original } | ForEach-Object Mutated)
        }
    }

    It 'turns each integer literal into N-1 and 0' {
        Get-ArithMutation 'NumberBoundary' '9' | Should-BeCollection @('8', '0') -IgnoreOrder
        Get-ArithMutation 'NumberBoundary' '1.5' | Should-BeCollection @('2.5', '0.5', '0') -IgnoreOrder
        # A string is no number: neither the literal nor the expandable string gives a mutant.
        @($script:arith | Where-Object { $_.Operator -eq 'NumberBoundary' -and $_.Line -eq 9 }).Count | Should-Be 0
    }

    It 'turns % into *, and swaps each compound assignment' {
        Get-ArithMutation 'ArithmeticOperator' '%' | Should-BeCollection @('*')
        Get-ArithMutation 'ArithmeticOperator' '+=' | Should-BeCollection @('-=', '-=')
        Get-ArithMutation 'ArithmeticOperator' '-=' | Should-BeCollection @('+=')
        Get-ArithMutation 'ArithmeticOperator' '*=' | Should-BeCollection @('/=')
        Get-ArithMutation 'ArithmeticOperator' '/=' | Should-BeCollection @('*=')
        Get-ArithMutation 'ArithmeticOperator' '%=' | Should-BeCollection @('*=', '*=', '*=')
        # A plain assignment has no arithmetic in it.
        @(Get-ArithMutation 'ArithmeticOperator' '=').Count | Should-Be 0
    }

    It 'swaps an increment for a decrement, on either side of its operand' {
        Get-ArithMutation 'ArithmeticOperator' '$h++' | Should-BeCollection @('$h--')
        Get-ArithMutation 'ArithmeticOperator' '$i--' | Should-BeCollection @('$i++')
        Get-ArithMutation 'ArithmeticOperator' '++$j' | Should-BeCollection @('--$j')
        Get-ArithMutation 'ArithmeticOperator' '--$k' | Should-BeCollection @('++$k')
        Get-ArithMutation 'ArithmeticOperator' '$p++' | Should-BeCollection @('$p--')
        # A negation or a -not is a unary expression too, and not an increment.
        @($script:arith | Where-Object { $_.Operator -eq 'ArithmeticOperator' -and $_.Line -eq 2 }).Count | Should-Be 4
    }

    It 'splices the whole increment, operand included' {
        $c = $script:arith | Where-Object { $_.Operator -eq 'ArithmeticOperator' -and $_.Original -ceq '++$j' }
        $content = [System.IO.File]::ReadAllText($script:arithFixture)
        Set-PSMutationText -Content $content -Candidate $c | Should-MatchString '\$i--; --\$j; --\$k;'
    }

    It 'leaves a for loop''s iterator alone, but not its body or a for loop without one' {
        @(Get-ArithMutation 'ArithmeticOperator' '$n++').Count | Should-Be 0
        @($script:arith | Where-Object { $_.Operator -eq 'ArithmeticOperator' -and $_.Line -eq 3 } | ForEach-Object Original) |
            Should-BeCollection @('+=')
        # Two loops with an iterator, so the zone holds two ranges: one range alone reads the same
        # whether or not the list was nested a level too deep.
        @($script:arith | Where-Object { $_.Operator -eq 'ArithmeticOperator' -and $_.Line -eq 5 } | ForEach-Object Original) |
            Should-BeCollection @('%=')
        # The iterator's NUMBERS are still NumberBoundary's: only the arithmetic would hang.
        Get-ArithMutation 'NumberBoundary' '10' | Should-BeCollection @('9', '0') -IgnoreOrder
    }

    It 'never mutates inside a loop condition, but does in the loop body' {
        @($script:arith | Where-Object { $_.Line -in 7, 8 }).Count | Should-Be 0
        @($script:arith | Where-Object { $_.Line -eq 6 } | ForEach-Object Original) | Should-BeCollection @('%=', '17', '17')
    }

    It 'keeps both out of the default operator set' {
        $default = @(Get-PSMutationCandidate -Path $script:arithFixture)
        @($default | Where-Object Operator -in 'NumberBoundary', 'ArithmeticOperator').Count | Should-Be 0
        @($default | Where-Object Operator -eq 'NumberLiteral').Count | Should-BeGreaterThan 0
    }
}

Describe 'Get-PSMutationIteratorRange' {
    It 'is the extent of each for loop''s iterator, and nothing for a loop without one' {
        $src = 'for ($i = 0; $i -lt 3; $i++) { }; for (;;) { break }; while ($x) { }'
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$null, [ref]$null)
        $r = @(Get-PSMutationIteratorRange -Ast $ast)
        $r.Count | Should-Be 1
        $src.Substring($r[0].Start, $r[0].End - $r[0].Start) | Should-Be '$i++'
    }

    It 'is an empty array, not $null, for a file with no for loop' {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput('$x = 1', [ref]$null, [ref]$null)
        $r = Get-PSMutationIteratorRange -Ast $ast
        $r -is [array] | Should-BeTrue
        $r.Count | Should-Be 0
    }
}

Describe 'Test-PSMutationInLoop' {
    # The no-mutate zone's own predicate. It was only ever exercised THROUGH the
    # operators, so its boundaries were never pinned -- and an off-by-one here either
    # lets a loop-condition mutant through (which hangs a run) or silently drops a
    # legitimate one.
    BeforeAll {
        $script:range = @([pscustomobject]@{ Start = 10; End = 20 })
        function Get-FakeExtent {
            param([int]$Start, [int]$End)
            return [pscustomobject]@{ StartOffset = $Start; EndOffset = $End }
        }
    }

    It 'counts an extent starting exactly at the range start as inside' {
        # -ge, not -gt: the first character of a loop condition is part of it.
        Test-PSMutationInLoop -Extent (Get-FakeExtent 10 15) -Ranges $script:range | Should-BeTrue
    }

    It 'counts an extent ending exactly at the range end as inside' {
        # -le, not -lt: so is the last character.
        Test-PSMutationInLoop -Extent (Get-FakeExtent 15 20) -Ranges $script:range | Should-BeTrue
    }

    It 'excludes an extent starting one character before the range' {
        Test-PSMutationInLoop -Extent (Get-FakeExtent 9 15) -Ranges $script:range | Should-BeFalse
    }

    It 'excludes an extent ending one character after the range' {
        Test-PSMutationInLoop -Extent (Get-FakeExtent 15 21) -Ranges $script:range | Should-BeFalse
    }

    It 'returns an actual $false, not merely something falsy' {
        # Every caller consumes this as `if (...) { continue }`, where $null and $false
        # are indistinguishable -- so only a strict assertion pins the contract.
        Test-PSMutationInLoop -Extent (Get-FakeExtent 99 100) -Ranges @() | Should-BeFalse
    }
}

Describe 'Loop-condition guard across every operator' {
    # A `$( )` subexpression lets an `if` -- and even a `return` -- sit inside a loop
    # CONDITION, so the guard on those operators is reachable rather than defensive.
    # Each construct below appears once inside the condition and once in the body, so
    # every assertion says "this one was filtered" rather than "nothing came back".
    BeforeAll {
        $script:loopFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-loopguard-$PID-$($script:tag).ps1"
        @'
function Test-LoopGuard {
    param($a, $i)
    while ($(if ($a) { return 7 } else { $true }) -and $i -lt 3) { $i = $i + 1; $stop = $false }
    if ($i -gt 0) { Write-Output 'positive' }
    return $i
}
'@ | Set-Content $script:loopFixture -Encoding utf8
        $script:guard = @(Get-PSMutationCandidate -Path $script:loopFixture -Operators @(
                'BinaryOperator', 'BooleanLiteral', 'NumberLiteral', 'NegationRemoval',
                'ConditionalBoundary', 'ConditionForcing', 'ReturnValue'))
    }
    AfterAll { Remove-Item $script:loopFixture -ErrorAction SilentlyContinue }

    It 'skips a boolean literal in the condition but keeps one in the body' {
        @($script:guard | Where-Object { $_.Operator -eq 'BooleanLiteral' -and $_.Original -eq '$true' }).Count | Should-Be 0
        @($script:guard | Where-Object { $_.Operator -eq 'BooleanLiteral' -and $_.Original -eq '$false' }).Count | Should-Be 1
    }

    It 'skips numeric literals in the condition but keeps one in the body' {
        @($script:guard | Where-Object { $_.Operator -eq 'NumberLiteral' -and $_.Original -in '7', '3' }).Count | Should-Be 0
        @($script:guard | Where-Object { $_.Operator -eq 'NumberLiteral' -and $_.Original -eq '1' }).Count | Should-Be 1
    }

    It 'skips an if-condition nested in the loop condition but keeps one outside' {
        @($script:guard | Where-Object { $_.Operator -eq 'ConditionForcing' -and $_.Original -eq '$a' }).Count | Should-Be 0
        @($script:guard | Where-Object { $_.Operator -eq 'ConditionForcing' -and $_.Original -eq '$i -gt 0' }).Count | Should-Be 2
    }

    It 'skips a return nested in the loop condition but keeps one outside' {
        @($script:guard | Where-Object { $_.Operator -eq 'ReturnValue' -and $_.Original -eq '7' }).Count | Should-Be 0
        @($script:guard | Where-Object { $_.Operator -eq 'ReturnValue' -and $_.Original -eq '$i' }).Count | Should-Be 1
    }

    It 'skips a boundary comparison in the condition but keeps one outside' {
        @($script:guard | Where-Object { $_.Operator -eq 'ConditionalBoundary' -and $_.Original -eq '-lt' }).Count | Should-Be 0
        @($script:guard | Where-Object { $_.Operator -eq 'ConditionalBoundary' -and $_.Original -eq '-gt' }).Count | Should-Be 1
    }
}

Describe 'the list of a foreach (#459)' {
    It 'is mutated, because it is read once and cannot loop for ever, and the condition of a while around it is not' {
        $path = Join-Path $TestDrive 'foreach-list.ps1'
        Set-Content -LiteralPath $path -Encoding utf8 -Value @'
foreach ($x in $items | Where-Object { $_.Size -gt 10 }) { $x + 1 }
while ($(foreach ($y in 1..3) { $y }) -lt 5) { break }
for ($i = 0; $i -lt 7; $i++) { }
'@
        # `0`, the start of the for, was never part of its condition.
        @(Get-PSMutationCandidate -Path $path | ForEach-Object Original) | Should-BeCollection @('-gt', '10', '+', '1', '0') -IgnoreOrder
    }
}

Describe 'Get-PSMutationOperatorList' {
    It 'uses the operators the config names' {
        Get-PSMutationOperatorList -Cfg ([pscustomobject]@{ operators = @('BinaryOperator') }) |
            Should-BeCollection @('BinaryOperator')
    }
    It 'falls back to the default set when the config is silent' {
        $ops = Get-PSMutationOperatorList -Cfg ([pscustomobject]@{})
        $ops | Should-ContainCollection 'BinaryOperator'
        $ops | Should-ContainCollection 'BooleanLiteral'
        $ops | Should-ContainCollection 'NumberLiteral'
        $ops | Should-ContainCollection 'NegationRemoval'
        # StringLiteral is NOT on by default: emptying every string in a repo produces
        # a flood of survivors that say nothing about behaviour.
        $ops | Should-NotContainCollection 'StringLiteral'
    }
}

Describe 'PipelineStageRemoval (#259)' {
    BeforeAll {
        function script:Get-StageMutation {
            # Each mutant as `original -> mutated`, for the source given as lines.
            param([string[]]$Line, [string[]]$Operators = 'PipelineStageRemoval')
            $path = Join-Path $TestDrive "stage-$([System.Guid]::NewGuid().ToString('N')).ps1"
            [System.IO.File]::WriteAllText($path, ($Line -join "`n"))
            @(Get-PSMutationCandidate -Path $path -Operators $Operators)
        }
    }

    It 'skips each filter, sort and select step, and no other step' {
        $got = Get-StageMutation '$a | Where-Object { $_ } | ForEach-Object { 1 } | Sort-Object -Unique | Select-Object -First 1'
        @($got | ForEach-Object Description) | Should-BeCollection @(
            '$a | Where-Object { $_ } -> $a'
            'ForEach-Object { 1 } | Sort-Object -Unique -> ForEach-Object { 1 }'
            'Sort-Object -Unique | Select-Object -First 1 -> Sort-Object -Unique')
    }

    It 'knows <Name>, whatever its case' -ForEach @(
        @{ Name = 'where' }, @{ Name = '?' }, @{ Name = 'SORT' }, @{ Name = 'select' }, @{ Name = 'Microsoft.PowerShell.Core\Where-Object' }
    ) {
        (Get-StageMutation "`$a | $Name X").Mutated | Should-Be '$a'
    }

    It 'leaves a pipeline that runs without the step, and the lines it covers' {
        $line = '$x = Get-A |', '    Where-Object B |', '    Out-Null', '$y = 1'
        $c = Get-StageMutation $line
        Set-PSMutationText -Content ($line -join "`n") -Candidate $c | Should-Be "`$x = Get-A |`n    Out-Null`n`$y = 1"
        $c.Line | Should-Be 1
        $c.EndLine | Should-Be 2
    }

    It 'leaves alone a first step, a step whose command is not written out, and a loop condition' {
        $got = Get-StageMutation 'Sort-Object -InputObject $a | Out-Null', '$a | & $step', 'while ($a | Where-Object { $_ }) { $b | Sort-Object }'
        @($got | ForEach-Object Original) | Should-BeCollection @('$b | Sort-Object')
    }

    It 'is not in the default set' {
        $got = Get-StageMutation '$a | Where-Object { $_ -eq 1 }' -Operators (Get-PSMutationOperatorList -Cfg $null)
        @($got | ForEach-Object Operator | Sort-Object -Unique) | Should-BeCollection @('BinaryOperator', 'NumberLiteral')
    }
}

Describe 'SwitchParameter (#259)' {
    BeforeAll {
        function script:Get-SwitchMutation {
            param([string[]]$Line, [string[]]$Operators = 'SwitchParameter')
            $path = Join-Path $TestDrive "switch-$([System.Guid]::NewGuid().ToString('N')).ps1"
            [System.IO.File]::WriteAllText($path, ($Line -join "`n"))
            @(Get-PSMutationCandidate -Path $path -Operators $Operators)
        }
    }

    It 'takes away a switch in front of another parameter and one at the end, and says so' {
        $got = Get-SwitchMutation 'Get-ChildItem $p -Force -Recurse'
        @($got | ForEach-Object Description) | Should-BeCollection @('$p -Force -> $p', '-Force -Recurse -> -Force')
        Set-PSMutationText -Content 'Get-ChildItem $p -Force -Recurse' -Candidate $got[0] | Should-Be 'Get-ChildItem $p -Recurse'
    }

    It 'leaves alone a parameter with a value or with something behind it that may be one' {
        $got = Get-SwitchMutation 'Get-ChildItem -Path $p -Force:$f -Recurse x -File'
        @($got | ForEach-Object Original) | Should-BeCollection @('x -File')
    }

    It 'keeps the redirection in front of a switch, and none behind it' {
        $got = Get-SwitchMutation 'Get-A x > out.txt -Force', 'Get-B > o y -Two', 'Get-C x -Three 2>&1', 'Get-D x 2>&1 > o -Four', 'Get-E x 2>&1-Five'
        @($got | ForEach-Object Description) | Should-BeCollection @(
            '> out.txt -Force -> > out.txt', 'y -Two -> y', 'x -Three -> x', '> o -Four -> > o', '2>&1-Five -> 2>&1')
    }

    It 'takes a path for a program, also one in a folder, and not for the command it is named after' {
        # Split-Path is the one command that keeps a switch.
        $got = Get-SwitchMutation 'M\Split-Path $a -Parent', 'M.N\Split-Path $b -Parent', '.\Split-Path $c -Parent', '..\Split-Path $d -Parent', 'C:\x\Split-Path $e -Parent', 'x\y\Split-Path $f -Parent'
        @($got | ForEach-Object Original) | Should-BeCollection @()
        Get-PSMutationCallName -Call ([scriptblock]::Create('.\Split-Path').Ast.Find({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) | Should-Be '.\Split-Path'
    }

    It 'never takes away <Name>, and does take away the switch beside it' -ForEach @(
        @{ Name = '-WhatIf' }, @{ Name = '-whati' }, @{ Name = '-wi' }, @{ Name = '-Confirm' }, @{ Name = '-CF' }
    ) {
        # A test would really remove the files.
        $got = Get-SwitchMutation "Remove-Item `$p $Name -Recurse"
        @($got | ForEach-Object Original) | Should-BeCollection @("$Name -Recurse")
    }

    It 'leaves -Parent of Split-Path alone, which does the same without it, and not its other switches' {
        $got = Get-SwitchMutation 'Split-Path $p -Parent; Split-Path $p -Leaf; Get-A $p -Parent; Microsoft.PowerShell.Management\Split-Path $q -Parent'
        @($got | ForEach-Object Original) | Should-BeCollection @('$p -Leaf', '$p -Parent')
    }

    It 'reads a command named Verb-Noun, also with its module, and no program, alias or name that is not written out' {
        $got = Get-SwitchMutation 'git push -n', 'gci -Force', '& $c -Quiet', 'M\Get-A -One', 'Get-B -Two', 'x-y-z -Three'
        @($got | ForEach-Object Original) | Should-BeCollection @('M\Get-A -One', 'Get-B -Two')
    }

    It 'leaves a loop condition alone, and not its body' {
        $got = Get-SwitchMutation 'while (Get-A -One) { Get-B -Two }'
        @($got | ForEach-Object Original) | Should-BeCollection @('Get-B -Two')
    }

    It 'is not in the default set' {
        $got = Get-SwitchMutation 'Get-A -One; $true' -Operators (Get-PSMutationOperatorList -Cfg $null)
        @($got | ForEach-Object Operator) | Should-BeCollection @('BooleanLiteral')
    }
}

Describe 'Get-PSMutationKnownOperator' {
    It 'names every operator the dispatcher can run' {
        # The config validator quotes this list back at a user who misspelled an operator,
        # so a name missing here reads as "not a valid operator" for something that is.
        # Asserting the exact set also fails loudly when an operator is added without a
        # thought for whether it belongs in the default set.
        Get-PSMutationKnownOperator | Should-BeCollection @(
            'BinaryOperator', 'BitwiseOperator', 'BooleanLiteral', 'CaseSensitivity', 'ComparisonOperator',
            'ConditionalBoundary', 'ConditionForcing', 'NegationRemoval', 'NumberLiteral', 'ReturnValue',
            'StringLiteral', 'StringOperatorRemoval', 'NumberBoundary', 'ArithmeticOperator', 'PipelineStageRemoval', 'SwitchParameter') -IgnoreOrder
    }

    It 'lists them sorted, so the error message reads predictably' {
        # The test above ignores order, so it cannot make this claim. Joined and compared as a string.
        (Get-PSMutationKnownOperator) -join ',' | Should-Be (((Get-PSMutationKnownOperator) | Sort-Object) -join ',')
    }
}

Describe 'mutant ids do not depend on the order operators were listed in' {
    BeforeAll {
        # Two operators that interleave in the source, so walk order and source order
        # genuinely differ -- a fixture where one operator's candidates all preceded the
        # other's would pass no matter how ids were assigned.
        $script:orderFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-order-$PID-$($script:tag).ps1"
        @'
function Test-Thing {
    param($a, $b)
    if ($a -eq 1) { return $true }
    if (-not $b) { return $false }
    return $a + 2
}
'@ | Set-Content $script:orderFixture
    }

    AfterAll { Remove-Item $script:orderFixture -ErrorAction SilentlyContinue }

    It 'assigns the same id to the same mutant whichever order the operators are listed in' {
        # THE #29 defect. Ids came from walk order, so swapping two entries in a config's
        # `operators` array renumbered everything -- while Write-PSMutationReport records
        # that array SORTED, so Test-PSMutationRecheckCompatible saw no change and a
        # recheck matched survivors by id against a different set of mutants.
        $forward = Get-PSMutationCandidate -Path $script:orderFixture -Operators @('BinaryOperator', 'BooleanLiteral')
        $reverse = Get-PSMutationCandidate -Path $script:orderFixture -Operators @('BooleanLiteral', 'BinaryOperator')

        $key = { param($c) '{0}|{1}|{2}' -f $c.Id, $c.StartOffset, $c.Description }
        @($reverse | ForEach-Object { & $key $_ }) |
            Should-BeCollection @($forward | ForEach-Object { & $key $_ })
    }

    It 'numbers in source order, so an id means a position in the file' {
        # Pins WHICH canonical order, not merely that one exists. Without this, sorting by
        # something arbitrary but stable would satisfy the test above and still make ids
        # unreadable.
        #
        # Joined to a string, because the order is the claim: a comparison that ignores it passes
        # against `51,124,67,101`, the very defect this test exists to catch.
        $c = @(Get-PSMutationCandidate -Path $script:orderFixture -Operators @('BinaryOperator', 'BooleanLiteral'))
        $byId = @($c | Sort-Object Id | ForEach-Object { $_.StartOffset }) -join ','
        $ascending = @($c | ForEach-Object { $_.StartOffset } | Sort-Object) -join ','
        $byId | Should-Be $ascending
    }

    It 'separates two mutants that share an offset and an operator' {
        # ConditionForcing emits both the $true and the $false forcing at ONE extent, so
        # (StartOffset, Operator) is not a unique key. If the sort were keyed only on those,
        # the tie would fall back to walk order and #29 would survive for this operator.
        $forward = Get-PSMutationCandidate -Path $script:orderFixture -Operators @('ConditionForcing', 'ReturnValue')
        $reverse = Get-PSMutationCandidate -Path $script:orderFixture -Operators @('ReturnValue', 'ConditionForcing')

        @($forward | Where-Object { $_.Operator -eq 'ConditionForcing' }).Count | Should-BeGreaterThan 1
        @($reverse | ForEach-Object { '{0}|{1}' -f $_.Id, $_.Description }) |
            Should-BeCollection @($forward | ForEach-Object { '{0}|{1}' -f $_.Id, $_.Description })
    }
}

Describe 'every description names what was mutated' {
    BeforeAll {
        $script:descFixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-desc-$PID-$($script:tag).ps1"
        @'
function Test-Desc {
    param($done, $ref)
    if (-not $done) { return $ref }
    if ($ref.Value) { return 'text' }
    return $done
}
'@ | Set-Content $script:descFixture
    }

    AfterAll { Remove-Item $script:descFixture -ErrorAction SilentlyContinue }

    It 'derives <Operator> descriptions from the source, not a fixed phrase' -ForEach @(
        @{ Operator = 'NegationRemoval'; Expect = '-not $done -> $done' }
        @{ Operator = 'ReturnValue';     Expect = '$ref -> $null' }
        @{ Operator = 'ConditionForcing'; Expect = '$ref.Value -> $false' }
        @{ Operator = 'StringLiteral';   Expect = "'text' -> ''" }
    ) {
        # These four used to emit a fixed phrase -- 'remove negation', 'return value -> $null',
        # "condition -> $false", "string -> ''" -- identical for every such mutant on a line.
        # Since the equivalence key is File:Line:Description, one declaration then excluded all
        # of them silently (#28). The description now says which construct was changed.
        @(Get-PSMutationCandidate -Path $script:descFixture -Operators @($Operator)).Description |
            Should-ContainCollection $Expect
    }

    It 'collapses whitespace so a multi-line construct stays one line' {
        # An extent can span lines. A raw multi-line condition would put newlines into a
        # console line and into a config key, where neither survives being pasted back.
        $multi = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-desc-multi-$PID-$($script:tag).ps1"
        try {
            @'
function Test-Multi {
    param($a, $b)
    if ($a -and
        $b) { return 1 }
}
'@ | Set-Content $multi
            $d = @(Get-PSMutationCandidate -Path $multi -Operators @('ConditionForcing')).Description
            $d | Should-ContainCollection '$a -and $b -> $true'
            ($d -join '') | Should-NotBeLikeString "*`n*"
        }
        finally { Remove-Item $multi -ErrorAction SilentlyContinue }
    }

    It 'keeps a description of exactly the limit intact' -ForEach @(
        # `<original> -> $null` is original + 4 + 5 characters, so a 111-character variable
        # name lands the description on exactly 120 -- the boundary itself.
        @{ NameLength = 111; Truncated = $false }
        @{ NameLength = 112; Truncated = $true }
    ) {
        # The boundary, not a comfortable value. A limit of 121, or `-ge` instead of `-gt`,
        # both survive any test that only checks "long things get shortened" -- which is
        # what the first version of this test did, and the self-mutation gate said so.
        $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-desc-len-$NameLength-$PID-$($script:tag).ps1"
        try {
            $name = '$' + ('a' * ($NameLength - 1))
            "function Test-Len { return $name }" | Set-Content $f
            $d = @(Get-PSMutationCandidate -Path $f -Operators @('ReturnValue')).Description
            $full = "$name -> `$null"
            if ($Truncated) {
                # Asserting the exact text pins where the cut starts as well as where it
                # ends: Substring(1, ...) would drop the leading $ and still be 120 long.
                @($d)[0] | Should-Be ($full.Substring(0, 120) + '...')
            }
            else {
                @($d)[0] | Should-Be $full
                @($d)[0].Length | Should-Be 120
            }
        }
        finally { Remove-Item $f -ErrorAction SilentlyContinue }
    }
}

Describe 'an equivalence declaration survives an unrelated edit' {
    BeforeAll {
        $script:stableSrc = @'
function Get-Thing {
    param($n)
    return $n + 1
}
'@
    }

    It 'keeps the function-form key when a line is inserted above the mutant' {
        # THE #3 defect, reproduced. A declaration keyed on the line number goes stale
        # whenever anything ABOVE it is edited -- a comment, an import, another function --
        # although the mutant it argues about has not changed. It happened on the first run
        # after the feature shipped, and twice more while fixing #28.
        $f = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-stable-$PID-$($script:tag).ps1"
        try {
            $script:stableSrc | Set-Content $f
            $before = @(Get-PSMutationCandidate -Path $f -Operators @('NumberLiteral'))[0]

            # An edit that changes nothing about the mutant: a comment, above it.
            "# an unrelated comment`n" + $script:stableSrc | Set-Content $f
            $after = @(Get-PSMutationCandidate -Path $f -Operators @('NumberLiteral'))[0]

            # The line moved -- that is the whole premise of the test.
            ($after.Line -eq $before.Line) | Should-BeFalse
            # The function-form key did not.
            $after.Function | Should-Be $before.Function
            $after.Description | Should-Be $before.Description
        }
        finally { Remove-Item $f -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-PSMutationEnclosingFunction' {
    BeforeAll {
        $script:nested = @'
function Outer {
    function Inner { return 1 }
    return 2
}
$topLevel = 3
'@
        $script:nestedFile = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-nested-$PID-$($script:tag).ps1"
        $script:nested | Set-Content $script:nestedFile
    }

    AfterAll { Remove-Item $script:nestedFile -ErrorAction SilentlyContinue }

    It 'names the innermost function, not the outermost' {
        # A nested function is the more specific answer and the one a reader would name.
        # Returning the outer one would make two different mutants share a key.
        $c = @(Get-PSMutationCandidate -Path $script:nestedFile -Operators @('NumberLiteral'))
        ($c | Where-Object Description -eq '1 -> 2').Function | Should-Be 'Inner'
        ($c | Where-Object Description -eq '2 -> 3').Function | Should-Be 'Outer'
    }

    It 'returns empty for code at file scope' {
        # Module top-level statements are mutable too and have no function to be addressed
        # by, so they keep falling back to the line number rather than getting a wrong name.
        $c = @(Get-PSMutationCandidate -Path $script:nestedFile -Operators @('NumberLiteral'))
        ($c | Where-Object Description -eq '3 -> 4').Function | Should-BeEmptyString
    }

    It 'returns empty when there are no functions at all' {
        Get-PSMutationEnclosingFunction -Offset 5 -Ranges @() | Should-BeEmptyString
    }

    It 'treats <Case> as <Expected>' -ForEach @(
        # The range is half-open: Start is inside, End is not. Boundary values, because a
        # comfortable offset in the middle passes against -gt as happily as -ge.
        @{ Case = 'the first character of a function'; Offset = 10; Expected = 'F' }
        @{ Case = 'one before the function';           Offset = 9;  Expected = '' }
        @{ Case = 'the last character of a function';  Offset = 19; Expected = 'F' }
        @{ Case = 'the end offset itself';             Offset = 20; Expected = '' }
    ) {
        $ranges = @([pscustomobject]@{ Name = 'F'; Start = 10; End = 20 })
        Get-PSMutationEnclosingFunction -Offset $Offset -Ranges $ranges | Should-Be $Expected
    }

    It 'requires the offset to be inside BOTH bounds, not either' {
        # Guards the -and. With -or, an offset past the end still satisfies "at or after
        # start" and every mutant in the file would be attributed to the last function.
        $ranges = @([pscustomobject]@{ Name = 'F'; Start = 10; End = 20 })
        Get-PSMutationEnclosingFunction -Offset 99 -Ranges $ranges | Should-BeEmptyString
    }

    It 'takes the last containing range, which document order makes the innermost' {
        # The ordering invariant the implementation leans on, pinned rather than assumed:
        # FindAll returns functions in document order and a nested function always follows
        # the one enclosing it, so "last containing" and "innermost" are the same range.
        $ranges = @(
            [pscustomobject]@{ Name = 'Outer'; Start = 0;  End = 100 }
            [pscustomobject]@{ Name = 'Inner'; Start = 20; End = 40 }
        )
        Get-PSMutationEnclosingFunction -Offset 30 -Ranges $ranges | Should-Be 'Inner'
        # Outside the nested one, the enclosing function is still the answer.
        Get-PSMutationEnclosingFunction -Offset 50 -Ranges $ranges | Should-Be 'Outer'
    }
}

Describe 'the per-file AST index' {
    BeforeAll {
        $script:P = [System.Management.Automation.Language.Parser]
        $script:L = 'System.Management.Automation.Language.'
    }

    It 'answers an -is query with every SUBTYPE, not just the exact type' {
        # The one place a type-keyed index can silently change behaviour. StringConstantExpressionAst
        # IS A ConstantExpressionAst, and NumberLiteral asks for the base type -- so an index keyed
        # on exact types alone would stop seeing string constants and quietly shrink the mutant set.
        # A smaller set scoring the same is precisely what this module exists to catch elsewhere.
        ([type]("$($script:L)StringConstantExpressionAst")).IsSubclassOf(
            [type]("$($script:L)ConstantExpressionAst")) | Should-BeTrue
        $ast = $script:P::ParseInput('$a = 1; $b = "two"', [ref]$null, [ref]$null)
        $consts = @(Get-PSMutationNodeByKind -Ast $ast -Type ([type]("$($script:L)ConstantExpressionAst")))
        # Both the number and the string, because both ARE constant expressions.
        @($consts | ForEach-Object { $_.Extent.Text } | Sort-Object) | Should-BeCollection @('1', '"two"' | Sort-Object)
    }

    It 'returns nodes in the same order FindAll does' {
        # Candidate ids are assigned from a canonical sort, and a report records survivors by id.
        # A traversal-order change renumbers every mutant while the recheck compatibility gate sees
        # no change, so it would match survivors against a different set.
        $ast = $script:P::ParseInput('if ($a) { if ($b) { 1 } }; if ($c) { 2 }', [ref]$null, [ref]$null)
        $t = [type]("$($script:L)IfStatementAst")
        $viaFindAll = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true))
        $viaIndex = @(Get-PSMutationNodeByKind -Ast $ast -Type $t)
        @($viaIndex).Count | Should-Be @($viaFindAll).Count
        for ($i = 0; $i -lt $viaFindAll.Count; $i++) {
            $viaIndex[$i].Extent.StartOffset | Should-Be $viaFindAll[$i].Extent.StartOffset
        }
    }

    It 'does not serve one tree the PREVIOUS tree nodes' {
        # A type-keyed table cannot be shared the way a node-reference-keyed one can: appended to
        # rather than replaced, it hands back the file before it -- a fixture reporting an `if`
        # from the previous file, which is how this was found.
        $one = $script:P::ParseInput('if ($first) { 1 }', [ref]$null, [ref]$null)
        $two = $script:P::ParseInput('if ($second) { 2 }', [ref]$null, [ref]$null)
        $t = [type]("$($script:L)IfStatementAst")
        @(Get-PSMutationNodeByKind -Ast $one -Type $t).Count | Should-Be 1
        $got = @(Get-PSMutationNodeByKind -Ast $two -Type $t)
        @($got).Count | Should-Be 1
        $got[0].Clauses[0].Item1.Extent.Text | Should-Be '$second'
    }

    It 'searches only the SUBTREE it was given' {
        # The index is keyed on the Ast object handed in, not on its root, because that is what
        # FindAll does. Rooting it instead would let an operator handed a subtree emit candidates
        # for code outside it -- offsets that are real, for a unit nobody asked about.
        $ast = $script:P::ParseInput("function A { if (`$x) { 1 } }`nfunction B { if (`$y) { 2 } }", [ref]$null, [ref]$null)
        $fnB = @($ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) |
            Where-Object { $_.Name -eq 'B' }
        $got = @(Get-PSMutationNodeByKind -Ast $fnB.Body -Type ([type]("$($script:L)IfStatementAst")))
        @($got).Count | Should-Be 1
        $got[0].Clauses[0].Item1.Extent.Text | Should-Be '$y'
    }

    It 'builds the index ONCE per tree and reuses it' {
        # A cache's two arms differ only in SPEED, so comparing output can never catch a mutant
        # that disables it -- and this cache is the whole point of the change, not a micro
        # optimisation: without it every operator rebuilds and the walk count goes back up.
        #
        # Proved the way a memo has to be: plant a value and show that a rebuild would overwrite
        # it. Force the guard to $false and this test gets the real nodes back
        # instead of the sentinel.
        $ast = $script:P::ParseInput('if ($a) { 1 }', [ref]$null, [ref]$null)
        $ty = [type]("$($script:L)IfStatementAst")
        $null = Get-PSMutationNodeByKind -Ast $ast -Type $ty
        $planted = [System.Collections.Generic.List[object]]::new()
        $planted.Add('sentinel')
        $script:PSMutationIndex[$ty] = $planted
        @(Get-PSMutationNodeByKind -Ast $ast -Type $ty) | Should-BeCollection @('sentinel')
    }

    It 'returns an empty collection for a type the file does not contain' {
        $ast = $script:P::ParseInput('$a = 1', [ref]$null, [ref]$null)
        @(Get-PSMutationNodeByKind -Ast $ast -Type ([type]("$($script:L)SwitchStatementAst"))) |
            Should-BeCollection @()
    }
}

Describe 'ignored calls (#263)' {
    BeforeAll {
        $script:calls = Join-Path $TestDrive 'calls.ps1'
        # Line 1: ignored, written plainly. Line 2: ignored, qualified and in another case.
        # Line 3: not ignored. Line 4: a name that is not written out.
        [System.IO.File]::WriteAllText($script:calls, ((@(
                        'Write-Verbose (1 + 2)'
                        'microsoft.powershell.utility\write-verbose -Message 3'
                        'Write-Output 4'
                        '& $cmd 5'
                    ) -join "`n") + "`n"))
        $script:text = [System.IO.File]::ReadAllText($script:calls)
    }

    It 'gives the arguments of each call to a listed command, by name, qualifier and case aside' {
        $r = Get-PSMutationIgnoredCallRange -Path $script:calls -Command @('Write-Verbose', 'Write-Debug')
        $r.Count | Should-Be 2
        $script:text.Substring($r[0].Start, $r[0].End - $r[0].Start) | Should-Be ' (1 + 2)'
        $script:text.Substring($r[1].Start, $r[1].End - $r[1].Start) | Should-Be ' -Message 3'
    }

    It 'gives nothing for an empty list, and an array either way' {
        $r = Get-PSMutationIgnoredCallRange -Path $script:calls -Command @()
        Should-BeTrue -Actual ($r -is [object[]])
        $r.Count | Should-Be 0
        $none = Get-PSMutationIgnoredCallRange -Path $script:calls -Command @('Write-Host')
        Should-BeTrue -Actual ($none -is [object[]])
    }

    It 'reads a candidate as inside a range from its start up to, not including, the end' {
        $ranges = @([pscustomobject]@{ Start = 10; End = 20 }, [pscustomobject]@{ Start = 30; End = 40 })
        foreach ($case in @(@(9, $false), @(10, $true), @(19, $true), @(20, $false), @(35, $true), @(40, $false))) {
            Test-PSMutationInIgnoredCall -Candidate ([pscustomobject]@{ ChangeOffset = $case[0] }) -Ranges $ranges | Should-Be $case[1]
        }
        Test-PSMutationInIgnoredCall -Candidate ([pscustomobject]@{ ChangeOffset = 15 }) -Ranges @() | Should-BeFalse
    }

    It 'finds a switch in an ignored call by the text it takes away, also when the name in front of it stays' {
        $path = Join-Path $TestDrive 'ignored-switch.ps1'
        $line = "Write-Host -NoNewline 'a'", 'Write-Host -NoNewline', 'Get-A -One', 'if ($x -gt 1) { 1 }'
        [System.IO.File]::WriteAllText($path, ($line -join "`n"))
        $ranges = Get-PSMutationIgnoredCallRange -Path $path -Command @('Write-Host')
        $got = @(Get-PSMutationCandidate -Path $path -Operators @('SwitchParameter', 'ConditionalBoundary'))
        @($got | ForEach-Object { "$($_.Line) $(Test-PSMutationInIgnoredCall -Candidate $_ -Ranges $ranges)" }) | Should-BeCollection @('2 True', '3 False', '4 False')
        # Any other mutant changes its text from the start.
        $got[2].ChangeOffset | Should-Be $got[2].StartOffset
    }
}

Describe 'Test-PSMutationParsable (#252)' {
    It 'is true for source that parses, including none at all' {
        Test-PSMutationParsable -Content 'function F { if ($a -eq 1) { 2 } }' | Should-BeTrue
        Test-PSMutationParsable -Content '' | Should-BeTrue
    }

    It 'is false for source that does not' {
        # An unclosed block: what a statement-deletion operator that removed one brace would leave.
        Test-PSMutationParsable -Content 'function F { if ($a -eq 1) { 2 }' | Should-BeFalse
    }
}

Describe 'parameter attribute ranges' {
    BeforeAll {
        # One line per construct, so a range can be named by the text it covers and a body by its
        # lines. Line numbers are the claim in several tests below, so do not reflow this.
        $script:attrs = Join-Path $TestDrive 'attrs.ps1'
        [System.IO.File]::WriteAllText($script:attrs, ((@(
                        'function Get-One {'                                                    # 1
                        '    [CmdletBinding(SupportsShouldProcess = $true)]'                    # 2
                        '    param('                                                            # 3
                        '        [Parameter(Mandatory = $true, Position = 0)] [string]$Name,'   # 4
                        '        [ValidateRange(1, 10)] [int]$N = 3,'                           # 5
                        '        [ValidateScript({ $_ -gt 0 })] [int]$M = 1'                    # 6
                        '    )'                                                                 # 7
                        '    [Parameter(Mandatory = $true)] $v = 1'                             # 8
                        '    "$Name $N $v"'                                                     # 9
                        '}'                                                                     # 10
                        'function Get-Two([Parameter(Mandatory = $false)] $y) {'                # 11
                        '    begin { $a = 1 }'                                                  # 12
                        '    process {'                                                         # 13
                        '        $y +'                                                          # 14
                        '            1'                                                         # 15
                        '    }'                                                                 # 16
                        '}'                                                                     # 17
                        'function Get-Three { param([System.Management.Automation.ParameterAttribute(Position = 1)] $z) }' # 18
                        'class Holder {'                                                        # 19
                        '    [OutputType(1)] [int] Get([int]$x) { return $x }'                 # 20
                        '}'                                                                     # 21
                    ) -join "`n") + "`n"))
        $script:attrText = [System.IO.File]::ReadAllText($script:attrs)
        $script:attrRanges = Get-PSMutationParamAttributeRange -Path $script:attrs
        function RangeText { param($Range) $script:attrText.Substring($Range.Start, $Range.End - $Range.Start) }
    }

    It 'gives each argument of Parameter and CmdletBinding, on a param block or an inline parameter' {
        # Document order, and every argument once: the CmdletBinding one, both of Parameter's, the
        # inline parameter's and the empty-bodied function's, which spells the type out in full.
        (@($script:attrRanges | ForEach-Object { RangeText $_ }) -join '|') |
            Should-Be '$true|$true|0|$false|1'
    }

    It 'leaves out a validation attribute, and an attribute on a body variable or a class method' {
        # Validation runs only when its parameter is bound, so a body that ran says nothing about
        # it. Paired with the kept ones above: ValidateRange, ValidateScript, the variable's and
        # the method's are on lines 5, 6, 8 and 20, and no range starts on any of them.
        $starts = @($script:attrRanges | ForEach-Object { $script:attrText.Substring(0, $_.Start).Split("`n").Count })
        $starts | Should-BeCollection @(2, 4, 4, 11, 18)
    }

    It 'gives the lines of the body statements, not of the param block' {
        $script:attrRanges[0].BodyLine | Should-BeCollection @(8, 9)
        # begin and process blocks both count, a statement over several lines counts whole.
        ($script:attrRanges[3].BodyLine -join ',') | Should-Be '12,14,15'
    }

    It 'gives no body line for a function with an empty body' {
        @($script:attrRanges[4].BodyLine).Count | Should-Be 0
    }

    It 'gives an array, empty when the file has no parameter attribute' {
        $plain = Join-Path $TestDrive 'plain.ps1'
        [System.IO.File]::WriteAllText($plain, "function f { param(`$x) [Parameter(Mandatory = `$true)] `$v = 1 }`n")
        $r = Get-PSMutationParamAttributeRange -Path $plain
        Should-BeTrue -Actual ($r -is [object[]])
        $r.Count | Should-Be 0
    }

    It 'names the script block an attribute decorates, and nothing for any other' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:attrs, [ref]$null, [ref]$null)
        $all = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AttributeAst] }, $true)
        $named = @($all | ForEach-Object { $b = Get-PSMutationAttributeBody -Attribute $_; if ($b) { $b.Parent.Name } else { '-' } })
        # The one on the class method is left out: a method has a Body too, so an owner check that
        # took any node with one would name it. (PowerShell refuses a validation attribute on a
        # method PARAMETER when it compiles the class, so that case never runs.)
        ($named -join ',') | Should-Be 'Get-One,Get-One,Get-One,Get-One,-,Get-Two,Get-Three,-'
    }
}
