# Which lines count as covered, which mutants a run keeps, and which tests cover a file. Pure, apart
# from parsing small fixtures, so this is the cheap covering suite of src/PSMutation.Coverage.ps1.

BeforeAll {
    # UNIQUE PER RUN, not per process. $PID was unique enough while one process ran one suite;
    # `workers` runs several mutants of the same file at once, in separate runspaces of ONE
    # process, each running THIS file -- so a pid-named fixture is a fixture two of them share,
    # and one's cleanup deletes the other's file mid-test. Measured: it killed a mutant declared
    # equivalent, which the report then shows as a stale declaration rather than as a race.
    $script:tag = [System.Guid]::NewGuid().ToString('N')
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Operators.ps1')
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    . (Join-Path $src 'PSMutation.Coverage.ps1')

    $script:fixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-coverage-$PID-$($script:tag).ps1"
    @'
function Test-Fixture {
    param($x)
    if ($x -eq 1) { return $true }
    return $false
}
'@ | Set-Content $script:fixture
}

AfterAll {
    Remove-Item $script:fixture -ErrorAction SilentlyContinue
}

Describe 'Test-PSMutantCovered' {
    It 'is true when the candidate line was executed' {
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(3) }
        Test-PSMutantCovered -Candidate ([pscustomobject]@{ File = $script:fixture; Line = 3 }) -CoveredLines $covered | Should-BeTrue
    }
    It 'is false when the line was not executed' {
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(99) }
        Test-PSMutantCovered -Candidate ([pscustomobject]@{ File = $script:fixture; Line = 3 }) -CoveredLines $covered | Should-BeFalse
    }
    It 'is false when the file was never covered' {
        Test-PSMutantCovered -Candidate ([pscustomobject]@{ File = $script:fixture; Line = 3 }) -CoveredLines @{} | Should-BeFalse
    }
}

Describe 'Test-PSMutantCovered and parameter attributes' {
    BeforeAll {
        $script:attrFull = [System.IO.Path]::GetFullPath($script:fixture)
        # One argument at offsets 10..15 whose function body spans lines 8 and 9.
        $script:attrRange = @([pscustomobject]@{ Start = 10; End = 15; BodyLine = [int[]]@(8, 9) })
        function AttrCandidate { param([int]$Start, [int]$End) [pscustomobject]@{ File = $script:fixture; Line = 4; StartOffset = $Start; EndOffset = $End } }
        function BodyCovered { param([int[]]$Lines) @{ $script:attrFull = [System.Collections.Generic.HashSet[int]]$Lines } }
    }

    It 'reads an argument as covered when its line is not but a body line is' -ForEach @(
        @{ Lines = @(8) }
        @{ Lines = @(9) }
    ) {
        Test-PSMutantCovered -Candidate (AttrCandidate 10 15) -CoveredLines (BodyCovered $Lines) -AttributeRanges $script:attrRange | Should-BeTrue
    }

    It 'reads it as uncovered when no body line ran' {
        # Lines next to the body, so neither end of the body can be read as reaching further.
        Test-PSMutantCovered -Candidate (AttrCandidate 10 15) -CoveredLines (BodyCovered @(7, 10)) -AttributeRanges $script:attrRange | Should-BeFalse
    }

    It 'applies only to a candidate inside the argument, start and end both' -ForEach @(
        @{ Start = 10; End = 15; Expected = $true }
        @{ Start = 11; End = 14; Expected = $true }
        @{ Start = 9; End = 15; Expected = $false }
        @{ Start = 10; End = 16; Expected = $false }
    ) {
        Test-PSMutantCovered -Candidate (AttrCandidate $Start $End) -CoveredLines (BodyCovered @(8)) -AttributeRanges $script:attrRange | Should-Be $Expected
    }

    It 'reads lines alone when no range is given' {
        Test-PSMutantCovered -Candidate (AttrCandidate 10 15) -CoveredLines (BodyCovered @(8)) | Should-BeFalse
    }

    It 'reads an argument of a function with an empty body as uncovered' {
        $empty = @([pscustomobject]@{ Start = 10; End = 15; BodyLine = $null })
        Test-PSMutantCovered -Candidate (AttrCandidate 10 15) -CoveredLines (BodyCovered @(8)) -AttributeRanges $empty | Should-BeFalse
    }
}

Describe 'Select-PSMutationCandidate and parameter attributes' {
    BeforeAll {
        $script:mandatory = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-mandatory-$($script:tag).ps1"
        [System.IO.File]::WriteAllText($script:mandatory, ((@(
                        'function Get-Name {'                                   # 1
                        '    param('                                            # 2
                        '        [Parameter(Mandatory = $true)] [string]$Name'  # 3
                        '    )'                                                 # 4
                        '    $Name'                                             # 5
                        '}'                                                     # 6
                        'function Get-Other {'                                  # 7
                        '    param([Parameter(Mandatory = $false)] $x)'         # 8
                        '    $x'                                                # 9
                        '}'                                                     # 10
                    ) -join "`n") + "`n"))
        $script:mandatoryFull = [System.IO.Path]::GetFullPath($script:mandatory)
    }
    AfterAll { Remove-Item -LiteralPath $script:mandatory -ErrorAction SilentlyContinue }

    It 'keeps the attribute mutant of a function whose body ran, and leaves the other uncovered' {
        # The baseline covers line 5 only: Get-Name ran and Get-Other did not. Two functions in one
        # call, because a rule that read every attribute as covered, or none, would pass either alone.
        $covered = @{ $script:mandatoryFull = [System.Collections.Generic.HashSet[int]]@(5) }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:mandatory) -IgnoreCall @() `
            -Operators @('BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered
        ($sel.Candidates | ForEach-Object { "$($_.Line):$($_.Description)" }) | Should-Be '3:$true -> $false'
        ($sel.Uncovered | ForEach-Object { "$($_.Line):$($_.Description)" }) | Should-Be '8:$false -> $true'
    }

    It 'leaves every attribute mutant uncovered in a file the tests loaded and ran nothing of' {
        # Such a file has a covered set, and it is EMPTY. A binder that refuses an empty collection
        # stops the whole run there, with no report, for a file that only has no tests yet.
        $covered = @{ $script:mandatoryFull = [System.Collections.Generic.HashSet[int]]::new() }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:mandatory) -IgnoreCall @() `
            -Operators @('BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered
        $sel.Candidates.Count | Should-Be 0
        ($sel.Uncovered | ForEach-Object { $_.Line }) -join ',' | Should-Be '3,8'
    }
}

Describe 'Select-PSMutationCandidate' {
    It 'returns all candidates when coverage filtering is off' {
        $c = (Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $false -CoveredLines @{}).Candidates
        $c.Count | Should-BeGreaterThan 0
    }
    It 'reports what filtering removed, per file' {
        # The pre-filter count exists only here. Without it the caller cannot tell a file
        # that contributed nothing from one that was never in `mutate`, because the file is
        # still listed and still hashed into the report either way.
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(3) }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered
        $sel.PerFile.Count | Should-Be 1
        # Discriminating: Produced must exceed Kept here, or the fixture proves nothing about
        # a filter that removed anything.
        $sel.PerFile[0].Produced | Should-BeGreaterThan $sel.PerFile[0].Kept
        $sel.PerFile[0].Kept | Should-Be $sel.Candidates.Count
    }

    It 'keeps only candidates on covered lines when filtering is on' {
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(3) }
        $c = (Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered).Candidates
        ($c | ForEach-Object Line | Sort-Object -Unique) | Should-Be 3
    }

    It 'carries every candidate the filter removed, and none it kept' {
        # Both halves in one call: a list that held EVERY candidate, or none, would pass a test
        # that only asked about one side.
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(3) }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered
        @($sel.Uncovered).Count | Should-Be ($sel.PerFile[0].Produced - $sel.PerFile[0].Kept)
        @($sel.Uncovered).Count | Should-BeGreaterThan 0
        ($sel.Uncovered | ForEach-Object Line | Sort-Object -Unique) | Should-Be 4
        $sel.Uncovered[0].Description | Should-Be '$false -> $true'
    }

    It 'carries nothing as uncovered when the filter is off' {
        $sel = Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $false -CoveredLines @{}
        $sel.Uncovered -is [array] | Should-BeTrue
        $sel.Uncovered.Count | Should-Be 0
    }
}

Describe 'Split-PSMutationCandidateByCoverage' {
    It 'sends each candidate to exactly one list, by its own coverage' {
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@(3) }
        $on3 = [pscustomobject]@{ File = $script:fixture; Line = 3; StartOffset = 0; EndOffset = 1 }
        $on4 = [pscustomobject]@{ File = $script:fixture; Line = 4; StartOffset = 0; EndOffset = 1 }
        $split = Split-PSMutationCandidateByCoverage -Candidates @($on3, $on4) -CoveredLinesOnly $true -CoveredLines $covered
        ($split.Kept | ForEach-Object Line) | Should-Be 3
        ($split.Uncovered | ForEach-Object Line) | Should-Be 4
    }

    It 'keeps every candidate when the filter is off, and leaves Uncovered an empty array' {
        $on4 = [pscustomobject]@{ File = $script:fixture; Line = 4; StartOffset = 0; EndOffset = 1 }
        $split = Split-PSMutationCandidateByCoverage -Candidates @($on4) -CoveredLinesOnly $false -CoveredLines @{}
        $split.Kept.Count | Should-Be 1
        $split.Uncovered -is [array] | Should-BeTrue
        $split.Uncovered.Count | Should-Be 0
    }
}

Describe 'ConvertTo-PSMutationUncoveredRow' {
    It 'keeps a mutant row''s fields up to Status, with the file as the report names it' {
        $root = Split-Path $script:fixture
        $c = [pscustomobject]@{ Id = 7; Function = 'Test-Fixture'; File = $script:fixture; Line = 4
            StartOffset = 1; EndOffset = 2; Original = '$false'; Mutated = '$true'; Operator = 'BooleanLiteral'; Description = '$false -> $true' }
        $rows = ConvertTo-PSMutationUncoveredRow -Candidates @($c) -SandboxRoot $root
        $rows.Count | Should-Be 1
        # The exact list, joined so the ORDER is part of the claim as well: this is a published shape.
        ($rows[0].PSObject.Properties.Name -join ',') | Should-Be 'Id,Function,File,Line,Operator,Description'
        $rows[0].File | Should-Be (Split-Path $script:fixture -Leaf)
        $rows[0].Id | Should-Be 7
        $rows[0].Function | Should-Be 'Test-Fixture'
        $rows[0].Line | Should-Be 4
        $rows[0].Operator | Should-Be 'BooleanLiteral'
        $rows[0].Description | Should-Be '$false -> $true'
    }

    It 'returns an empty array, not $null, for no candidates' {
        $rows = ConvertTo-PSMutationUncoveredRow -Candidates @() -SandboxRoot (Split-Path $script:fixture)
        $rows -is [array] | Should-BeTrue
        $rows.Count | Should-Be 0
    }
}

Describe 'Select-PSMutationCandidate and ignored calls (#263)' {
    BeforeAll {
        $script:loud = Join-Path $TestDrive 'loud.ps1'
        Set-Content -LiteralPath $script:loud -Encoding utf8 -Value @(
            'function Get-Loud {'
            '    Write-Verbose ("{0}" -f (1 + 2))'
            '    return 3 + 4'
            '}'
        )
    }

    It 'takes out the mutants inside an ignored call, counts them, and leaves every id where it was' {
        $all = Select-PSMutationCandidate -MutateFiles @($script:loud) -Operators @('BinaryOperator', 'NumberLiteral') -IgnoreCall @() -CoveredLinesOnly $false
        $some = Select-PSMutationCandidate -MutateFiles @($script:loud) -Operators @('BinaryOperator', 'NumberLiteral') -IgnoreCall @('write-verbose') -CoveredLinesOnly $false
        $inside = @($all.Candidates | Where-Object Line -EQ 2)
        $inside.Count | Should-BeGreaterThan 0
        @($some.Candidates | Where-Object Line -EQ 2).Count | Should-Be 0
        $some.PerFile[0].Ignored | Should-Be $inside.Count
        $some.PerFile[0].Produced | Should-Be ($all.PerFile[0].Produced - $inside.Count)
        $some.PerFile[0].Kept | Should-Be $some.Candidates.Count
        $all.PerFile[0].Ignored | Should-Be 0
        # Numbered over everything, so a mutant keeps its id whatever the list says.
        @($some.Candidates.Id) | Should-BeCollection @($all.Candidates | Where-Object Line -NE 2 | ForEach-Object Id)
    }

    It 'hands on the mutants inside an ignored call, and only those' {
        $all = Select-PSMutationCandidate -MutateFiles @($script:loud) -Operators @('BinaryOperator', 'NumberLiteral') -IgnoreCall @() -CoveredLinesOnly $false
        $some = Select-PSMutationCandidate -MutateFiles @($script:loud) -Operators @('BinaryOperator', 'NumberLiteral') -IgnoreCall @('write-verbose') -CoveredLinesOnly $false
        @($some.IgnoredCall.Id) | Should-BeCollection @($all.Candidates | Where-Object Line -EQ 2 | ForEach-Object Id)
        @($all.IgnoredCall).Count | Should-Be 0
    }

    It 'takes them out before the coverage filter, so none is also counted as uncovered' {
        $covered = @{ ([System.IO.Path]::GetFullPath($script:loud)) = [System.Collections.Generic.HashSet[int]]@(3) }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:loud) -Operators @('BinaryOperator', 'NumberLiteral') -IgnoreCall @('Write-Verbose') -CoveredLinesOnly $true -CoveredLines $covered
        $sel.PerFile[0].Produced | Should-Be $sel.PerFile[0].Kept
    }

    It 'carries the count into the display tally' {
        $tally = ConvertTo-PSMutationDisplayPerFile -PerFile @([pscustomobject]@{ File = $script:loud; Produced = 3; Kept = 2; Ignored = 4; Unchanged = 5; ByOperator = @{} }) -SandboxRoot (Split-Path $script:loud)
        $tally[0].Ignored | Should-Be 4
        $tally[0].Unchanged | Should-Be 5
    }
}

Describe 'Test-PSMutationOnChangedLine' {
    BeforeAll {
        # A candidate spanning lines 10 to 12, as a multi-line condition does.
        $script:span = [pscustomobject]@{ File = 'C:/sb/src/a.ps1'; Line = 10; EndLine = 12 }
        function script:OnLines { param([int[]]$Lines)
            Test-PSMutationOnChangedLine -Candidate $script:span -ChangedLines @{ 'C:/sb/src/a.ps1' = [System.Collections.Generic.HashSet[int]]$Lines }
        }
    }

    It 'keeps a candidate with a changed line <Name>' -ForEach @(
        @{ Name = 'on its first line'; Lines = @(10) }
        @{ Name = 'on its last line'; Lines = @(12) }
        @{ Name = 'between its first and last line'; Lines = @(11) }
        # Only the third line of a condition that starts above it changed: still changed code.
        @{ Name = 'below the line it starts on, and none on that line'; Lines = @(3, 12, 40) }
    ) {
        OnLines -Lines $Lines | Should-BeTrue
    }

    It 'drops a candidate whose changed lines are all <Name>' -ForEach @(
        @{ Name = 'above it'; Lines = @(9) }
        @{ Name = 'below it'; Lines = @(13) }
        @{ Name = 'outside it on both sides'; Lines = @(9, 13) }
        @{ Name = 'absent, the file having no changed line left'; Lines = @() }
    ) {
        OnLines -Lines $Lines | Should-BeFalse
    }

    It 'keeps every candidate of a file the map has no entry for' {
        # The file of -ChangedFile with no key, which the consumer relies on to measure it whole.
        Test-PSMutationOnChangedLine -Candidate $script:span -ChangedLines @{ 'C:/sb/src/b.ps1' = [System.Collections.Generic.HashSet[int]]@(1) } |
            Should-BeTrue
    }

    It 'keeps every candidate when there is no map at all' {
        Test-PSMutationOnChangedLine -Candidate $script:span -ChangedLines $null | Should-BeTrue
    }
}

Describe 'Select-PSMutationCandidate and changed lines' {
    BeforeAll {
        $script:lined = Join-Path $TestDrive 'lined.ps1'
        Set-Content -LiteralPath $script:lined -Encoding utf8 -Value @(
            'function Get-Lined {'
            '    $a = 1 + 2'
            '    $b = 3 + 4'
            '    return 5 + 6'
            '}'
        )
        $script:whole = Join-Path $TestDrive 'whole.ps1'
        Set-Content -LiteralPath $script:whole -Encoding utf8 -Value 'function Get-Whole { return 7 + 8 }'
        $script:ops = @('BinaryOperator', 'NumberLiteral')
        function script:Lines { param([string]$File, [int[]]$Line) @{ $File = [System.Collections.Generic.HashSet[int]]$Line } }
    }

    It 'keeps only the candidates on a changed line, counts the rest as Unchanged, and leaves every id where it was' {
        $all = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false
        $some = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false `
            -ChangedLines (Lines -File $script:lined -Line 3)
        $onThree = @($all.Candidates | Where-Object Line -EQ 3)
        $onThree.Count | Should-BeGreaterThan 0
        @($some.Candidates.Id) | Should-BeCollection @($onThree.Id)
        @($some.Candidates | Where-Object Line -NE 3).Count | Should-Be 0
        $some.PerFile[0].Unchanged | Should-Be ($all.Candidates.Count - $onThree.Count)
        $some.PerFile[0].Produced | Should-Be $onThree.Count
        $some.PerFile[0].Kept | Should-Be $onThree.Count
        $all.PerFile[0].Unchanged | Should-Be 0
    }

    It 'hands back the candidates it took out, in the order they were found, and none without a line filter' {
        $all = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false
        $some = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false `
            -ChangedLines (Lines -File $script:lined -Line 3)
        (@($some.Unchanged.Id) -join ',') | Should-Be (@($all.Candidates | Where-Object Line -NE 3 | ForEach-Object Id) -join ',')
        @($all.Unchanged).Count | Should-Be 0
    }

    It 'mutates a file without an entry whole, beside one that has an entry' {
        $sel = Select-PSMutationCandidate -MutateFiles @($script:lined, $script:whole) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false `
            -ChangedLines (Lines -File $script:lined -Line 2)
        $whole = @($sel.Candidates | Where-Object File -EQ $script:whole)
        $whole.Count | Should-Be $sel.PerFile[1].Produced
        $sel.PerFile[1].Unchanged | Should-Be 0
        $sel.PerFile[1].Produced | Should-BeGreaterThan 0
        $sel.PerFile[0].Unchanged | Should-BeGreaterThan 0
    }

    It 'yields no candidate of a file whose changed lines are an empty list' {
        $sel = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false `
            -ChangedLines (Lines -File $script:lined -Line @())
        $sel.Candidates.Count | Should-Be 0
        $sel.PerFile[0].Produced | Should-Be 0
        $sel.PerFile[0].Unchanged | Should-BeGreaterThan 0
    }

    It 'takes them out before the coverage filter, so none is also counted as uncovered' {
        # Lines 2 and 3 changed, only line 2 covered: the line-4 candidates are Unchanged, the
        # line-3 ones are the only uncovered ones.
        $covered = @{ ([System.IO.Path]::GetFullPath($script:lined)) = [System.Collections.Generic.HashSet[int]]@(2) }
        $sel = Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $true -CoveredLines $covered `
            -ChangedLines (Lines -File $script:lined -Line 2, 3)
        $perLine = @(Select-PSMutationCandidate -MutateFiles @($script:lined) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false).Candidates
        $sel.PerFile[0].Unchanged | Should-Be @($perLine | Where-Object Line -EQ 4).Count
        ($sel.PerFile[0].Produced - $sel.PerFile[0].Kept) | Should-Be @($perLine | Where-Object Line -EQ 3).Count
        @($sel.Candidates | ForEach-Object Line | Sort-Object -Unique) | Should-BeCollection @(2)
    }

    It 'counts an ignored-call mutant as Ignored, never also as Unchanged' {
        $quiet = Join-Path $TestDrive 'quiet.ps1'
        Set-Content -LiteralPath $quiet -Encoding utf8 -Value @(
            'function Get-Quiet {'
            '    Write-Verbose ("{0}" -f (1 + 2))'
            '    return 3 + 4'
            '}'
        )
        $sel = Select-PSMutationCandidate -MutateFiles @($quiet) -Operators $script:ops -IgnoreCall @('Write-Verbose') -CoveredLinesOnly $false `
            -ChangedLines (Lines -File $quiet -Line 3)
        $all = Select-PSMutationCandidate -MutateFiles @($quiet) -Operators $script:ops -IgnoreCall @() -CoveredLinesOnly $false
        @($all.Candidates | Where-Object Line -EQ 2).Count | Should-BeGreaterThan 0
        $sel.PerFile[0].Ignored | Should-Be @($all.Candidates | Where-Object Line -EQ 2).Count
        $sel.PerFile[0].Unchanged | Should-Be 0
        @($sel.Unchanged).Count | Should-Be 0
        $sel.PerFile[0].Produced | Should-Be @($all.Candidates | Where-Object Line -EQ 3).Count
    }
}

Describe 'ConvertTo-PSMutationUnexaminedRow' {
    It 'names each candidate as the report names its file, with the fields an equivalence key reads' {
        $root = Join-Path $TestDrive 'sb'
        $c = [pscustomobject]@{ Id = 4; File = (Join-Path $root 'src/a.ps1'); Function = 'Get-A'; Line = 7; EndLine = 8
            Operator = 'BinaryOperator'; Description = '-gt -> -le'; StartOffset = 1; EndOffset = 2; Original = 'x'; Mutated = 'y' }
        $rows = ConvertTo-PSMutationUnexaminedRow -Candidates @($c) -SandboxRoot $root
        $rows.Count | Should-Be 1
        (@($rows[0].PSObject.Properties.Name) -join ',') | Should-Be 'File,Function,Line,Description'
        "$($rows[0].File)|$($rows[0].Function)|$($rows[0].Line)|$($rows[0].Description)" | Should-Be 'src/a.ps1|Get-A|7|-gt -> -le'
    }

    It 'gives an empty array for no candidate' {
        $rows = ConvertTo-PSMutationUnexaminedRow -Candidates @() -SandboxRoot $TestDrive
        Should-BeCollection -Actual $rows -Expected @()
        $rows.GetType().Name | Should-Be 'Object[]'
    }
}

Describe 'Get-PSMutationCoveredLine' {
    BeforeAll {
        # One Pester command record. Line is what Pester reports as StartLine, kept so the
        # fixture has the real shape rather than only the fields read today.
        function script:Cmd {
            param([int]$Start, [int]$End = $Start, [int]$Column = 1, [string]$File = $script:fixture)
            [pscustomobject]@{ File = $File; Line = $Start; StartLine = $Start; StartColumn = $Column; EndLine = $End }
        }
        function script:LinesOf {
            param($Covered)
            @($Covered[[System.IO.Path]::GetFullPath($script:fixture)] | Sort-Object) -join ','
        }
    }

    It 'covers every continuation line of a statement that ran, through its last' {
        # The shape that was dropped: `return "..." +` with three more lines of string. Pester
        # reports one command on line 10 spanning to 13; lines 11-13 start nothing. Line 13 is the
        # LAST line, so a stack that popped a command on its own last line would lose it.
        LinesOf (Get-PSMutationCoveredLine -Executed @((Cmd 10 13))) | Should-Be '10,11,12,13'
    }

    It 'leaves the continuation lines of a statement that did NOT run uncovered' {
        LinesOf (Get-PSMutationCoveredLine -Executed @((Cmd 1)) -Missed @((Cmd 10 13))) | Should-Be '1'
    }

    It 'does not let a command that ran speak for the script block inside it that did not' {
        # `Get-X | ForEach-Object {` on line 1, closing on line 5: the pipeline ran, its body never
        # did. Line 3 is a continuation of a body statement (2-3), line 4 a body statement alone.
        # Read as "any command spanning it", lines 2-4 would all be covered and their mutants come
        # back as survivors nothing could have killed.
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 1 5)) -Missed @((Cmd 2 3 -Column 5), (Cmd 4 -Column 5))
        LinesOf $r | Should-Be '1,5'
    }

    It 'covers a body that ran inside a command that ran, continuation included' {
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 1 5), (Cmd 2 3 -Column 5), (Cmd 4 -Column 5))
        LinesOf $r | Should-Be '1,2,3,4,5'
    }

    It 'covers a start line when ANY command starting on it ran, and not when none did' {
        # `$a = 1; $b = 2` style: two commands on line 2, one ran. Line 3 has two commands and
        # neither ran -- the half that fails a rule which covers every start line.
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 2 -Column 1)) -Missed @((Cmd 2 -Column 9), (Cmd 3 -Column 1), (Cmd 3 -Column 9))
        LinesOf $r | Should-Be '2'
    }

    It 'returns to the outer command once an inner one has ended' {
        # Outer 1-6 ran; inner 2-3 did not. Line 4 starts nothing and sits inside the outer only, so
        # the outer decides it -- which needs the inner popped first.
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 1 6)) -Missed @((Cmd 2 3 -Column 5))
        LinesOf $r | Should-Be '1,4,5,6'
    }

    It 'leaves a gap between two commands uncovered' {
        # A line no command spans -- a blank line, a param() default -- has nothing that can say
        # whether it ran. The first command is the FIRST record, so skipping it shows up here too.
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 1), (Cmd 4))
        LinesOf $r | Should-Be '1,4'
    }

    It 'reads commands in document order whatever order Pester lists them in' {
        # Executed and missed arrive as two lists, so the inner missed command comes AFTER the outer
        # one in the input and BEFORE it in nothing. Unsorted, the outer would be pushed last and
        # speak for line 3.
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 4), (Cmd 1 5)) -Missed @((Cmd 2 3 -Column 5))
        LinesOf $r | Should-Be '1,4,5'
    }

    It 'keys each file by its full path and keeps files apart' {
        $other = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-cov-$([guid]::NewGuid().ToString('N')).ps1"
        $r = Get-PSMutationCoveredLine -Executed @((Cmd 1 2), (Cmd 7 -File $other)) -Missed @((Cmd 9 -File $other))
        LinesOf $r | Should-Be '1,2'
        @($r[[System.IO.Path]::GetFullPath($other)] | Sort-Object) -join ',' | Should-Be '7'
    }

    It 'runs under StrictMode, which a consumer may well have on' {
        # Strict mode turns an out-of-range index into an error. Without it, reading one past the
        # last command quietly yields $null and every boundary on the command index looks fine.
        $r = & {
            Set-StrictMode -Version Latest
            Get-PSMutationCoveredLine -Executed @((Cmd 1 2), (Cmd 3)) -Missed @((Cmd 5))
        }
        LinesOf $r | Should-Be '1,2,3'
    }

    It 'covers nothing when Pester measured nothing' {
        # The tracer off: both lists null. An empty map, not an exception.
        $r = Get-PSMutationCoveredLine -Executed $null -Missed $null
        $r.Count | Should-Be 0
    }

    It 'knows a file whose every command was missed, and covers none of it' {
        $r = Get-PSMutationCoveredLine -Executed @() -Missed @((Cmd 1 3))
        $r.ContainsKey([System.IO.Path]::GetFullPath($script:fixture)) | Should-BeTrue
        LinesOf $r | Should-Be ''
    }
}

Describe 'ids are assigned before the coverage filter, not after' {
    It 'keeps a candidate id the same whether or not covered-lines filtering ran' {
        # The invariant #59 named: numbering happens in Get-PSMutationCandidate over the
        # UNFILTERED set, and Select-PSMutationCandidate filters afterwards. It is what lets
        # a recheck match survivors by id across a coverage change -- and coverage changing
        # is precisely what happens when you write the assertions that kill survivors, so
        # the compatibility gate can stay narrow and not inspect coverage at all.
        #
        # This test fails the moment someone "optimises" by filtering first, or by moving
        # the numbering into Select-PSMutationCandidate. That refactor looks obviously
        # correct and silently makes a recheck answer about the wrong mutants.
        # Assigned directly, NOT wrapped in @(). Select-PSMutationCandidate comma-wraps its
        # return to preserve a single-element array, so @(...) hands back one item that IS
        # the array and every count below reads 1 (see the convention note in #38).
        $all = (Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $false).Candidates
        $all.Count | Should-BeGreaterThan 1

        # Admit only the lines of the LAST candidate, so any renumbering shows up as id 1.
        $full = [System.IO.Path]::GetFullPath($script:fixture)
        $last = $all[-1]
        $covered = @{ $full = [System.Collections.Generic.HashSet[int]]@($last.Line) }
        $filtered = (Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() `
            -Operators @('BinaryOperator', 'BooleanLiteral') -CoveredLinesOnly $true -CoveredLines $covered).Candidates

        $filtered.Count | Should-BeLessThan $all.Count
        # The surviving candidate keeps the id it had in the full set. Renumbering after
        # filtering would make this 1.
        $filtered[-1].Id | Should-Be $last.Id
    }
}

Describe 'Get-PSMutationScopedTest' {
    It 'gives the tests of the files, once each and in the order of the config' {
        $map = @{ a = @('t2', 't1'); b = @('t1'); c = @('t3') }
        $some = Get-PSMutationScopedTest -File 'a', 'b' -TestsByFile $map -AllTests 't1', 't3', 't2'
        $some | Should-BeCollection @('t1', 't2')
    }

    It 'gives all of them for a file without tests of its own, and none for no file' {
        $all = Get-PSMutationScopedTest -File 'a', 'x' -TestsByFile @{ a = @('t1') } -AllTests 't1', 't3'
        $all | Should-BeCollection @('t1', 't3')
        $none = Get-PSMutationScopedTest -File @() -TestsByFile @{ a = @('t1') } -AllTests 't1'
        $none.GetType().Name | Should-Be 'String[]'
        $none.Count | Should-Be 0
    }
}

Describe 'Test-PSMutationWithinReach' {
    BeforeAll {
        $script:reach = Join-Path $TestDrive 'reach.ps1'
        "function Get-R {`n    param(`n        [Parameter(Mandatory = `$true)]`n        [int]`$n = 1`n    )`n    `$n -gt 1`n}" | Set-Content -LiteralPath $script:reach
        $script:all = Get-PSMutationCandidate -Path $script:reach -Operators 'BinaryOperator', 'BooleanLiteral', 'NumberLiteral'
        function script:On([int]$Line) { @($script:all | Where-Object Line -EQ $Line) }
    }

    It 'is <Want> for <What>' -ForEach @(
        @{ What = 'no uncovered mutant'; Lines = @(); Spanned = @(6); Want = $false }
        @{ What = 'a line that a command spans'; Lines = @(6); Spanned = @(6); Want = $true }
        @{ What = 'a default, which none spans'; Lines = @(4); Spanned = @(6); Want = $false }
        @{ What = 'both'; Lines = @(4, 6); Spanned = @(6); Want = $true }
        @{ What = 'an attribute, which follows the body'; Lines = @(3); Spanned = @(6); Want = $true }
    ) {
        $uncovered = @(foreach ($l in $Lines) { On $l })
        $uncovered.Count | Should-BeGreaterThanOrEqual $Lines.Count
        Test-PSMutationWithinReach -Uncovered $uncovered -Coverable @{ $script:reach = [System.Collections.Generic.HashSet[int]][int[]]$Spanned } | Should-Be $Want
    }

    It 'is true for a file that no run instrumented' {
        Test-PSMutationWithinReach -Uncovered (On 4) -Coverable @{} | Should-BeTrue
    }
}

Describe 'Get-PSMutationCoveringSuite' {
    It 'uses the file''s OWN mapping when it has one' {
        # Getting this wrong runs every mutant against the whole suite -- correct, but it turns a
        # minutes-long run into an hours-long one.
        $suite = Get-PSMutationCoveringSuite -File 'src/a.ps1' `
            -TestsByFile @{ 'src/a.ps1' = @('tests/a.Tests.ps1') } -AllTests @('tests/all.Tests.ps1')
        $suite | Should-BeCollection @('tests/a.Tests.ps1')
    }

    It 'falls back to the whole suite when it has none' {
        # The other arm, and the safe direction: a file with no mapping must be covered by
        # everything rather than by nothing, or its mutants die for want of a test that ran.
        $suite = Get-PSMutationCoveringSuite -File 'src/b.ps1' `
            -TestsByFile @{ 'src/a.ps1' = @('tests/a.Tests.ps1') } -AllTests @('tests/all.Tests.ps1')
        $suite | Should-BeCollection @('tests/all.Tests.ps1')
    }
}

Describe 'Get-PSMutationCandidateByOperator' {
    BeforeAll {
        $script:prod = @(
            [pscustomobject]@{ Operator = 'BinaryOperator'; Line = 1 }
            [pscustomobject]@{ Operator = 'BinaryOperator'; Line = 2 }
            [pscustomobject]@{ Operator = 'BinaryOperator'; Line = 3 }
            [pscustomobject]@{ Operator = 'BooleanLiteral'; Line = 4 }
        )
    }

    It 'counts what each operator produced' {
        $by = Get-PSMutationCandidateByOperator -Produced $script:prod -Kept $script:prod
        $by['BinaryOperator'].Produced | Should-Be 3
        $by['BooleanLiteral'].Produced | Should-Be 1
    }

    It 'counts produced and kept SEPARATELY' {
        # The pair is the whole point. One number cannot tell "no operator matched this file" --
        # which no test can fix -- from "the mapped suite reaches none of its lines", which is
        # a test to write. Kept must not be read off Produced.
        $by = Get-PSMutationCandidateByOperator -Produced $script:prod -Kept @($script:prod[0])
        $by['BinaryOperator'].Produced | Should-Be 3
        $by['BinaryOperator'].Kept | Should-Be 1
        $by['BooleanLiteral'].Produced | Should-Be 1
        $by['BooleanLiteral'].Kept | Should-Be 0
    }

    It 'lists only the operators that matched, in first-seen order' {
        # Ordered, so the preview reads the same way twice for the same file. An operator that
        # produced nothing is absent rather than a zero row: a page of zeros buries the counts
        # that matter.
        $by = Get-PSMutationCandidateByOperator -Produced $script:prod -Kept @()
        @($by.Keys) | Should-BeCollection @('BinaryOperator', 'BooleanLiteral')
    }

    It 'returns an empty map for a file that produced nothing' {
        (Get-PSMutationCandidateByOperator -Produced @() -Kept @()).Count | Should-Be 0
    }
}

Describe 'Select-PSMutationCandidate per-operator tally' {
    It 'carries the breakdown on every per-file row' {
        # Through the real selection, not the helper alone: the tally is only useful if the
        # thing that builds the rows actually attaches it.
        $sel = Select-PSMutationCandidate -MutateFiles @($script:fixture) -IgnoreCall @() -Operators @('BinaryOperator') `
            -CoveredLinesOnly $false
        $sel.PerFile[0].ByOperator['BinaryOperator'].Produced | Should-Be $sel.PerFile[0].Produced
        $sel.PerFile[0].ByOperator['BinaryOperator'].Kept | Should-Be $sel.PerFile[0].Kept
    }
}

Describe 'ConvertTo-PSMutationDisplayPerFile' {
    It 'replaces the sandbox path with the repo-relative one' {
        # The rows come out of the sandbox, so File is an absolute path under a temp directory
        # whose name changes every run and which is deleted before a reader sees it. That value
        # reached the report and the summary caveat.
        $sb = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-display-fixture'
        $rows = @([pscustomobject]@{ File = (Join-Path $sb 'src/a.ps1'); Produced = 4; Kept = 2; ByOperator = [ordered]@{} })
        $out = ConvertTo-PSMutationDisplayPerFile -PerFile $rows -SandboxRoot $sb
        # The exact string, not "does not contain the sandbox": a separator assertion is a
        # platform assumption, and an absence certifies whatever the code happens to do.
        $out[0].File | Should-Be 'src/a.ps1'
    }

    It 'carries the counts and the breakdown through unchanged' {
        $sb = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-display-fixture'
        $rows = @([pscustomobject]@{ File = (Join-Path $sb 'src/a.ps1'); Produced = 4; Kept = 2
                ByOperator = [ordered]@{ BinaryOperator = @{ Produced = 4; Kept = 2 } }
            })
        $out = ConvertTo-PSMutationDisplayPerFile -PerFile $rows -SandboxRoot $sb
        $out[0].Produced | Should-Be 4
        $out[0].Kept | Should-Be 2
        $out[0].ByOperator['BinaryOperator'].Kept | Should-Be 2
    }

    It 'returns an empty ARRAY for an empty selection, not $null' {
        # `, @()` and an assignment at the call site. Wrapped or piped, an empty result becomes
        # $null and every count downstream reads 1 or throws.
        $out = ConvertTo-PSMutationDisplayPerFile -PerFile @() -SandboxRoot '/tmp/whatever'
        $out.Count | Should-Be 0
    }
}
