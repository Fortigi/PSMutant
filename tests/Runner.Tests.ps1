# Unit tests for the runner's pure selection/coverage helpers. The execution functions
# (baseline, per-mutant Pester, loop) are integration-tested by the self-mutation run;
# here we pin the pure parts that decide WHICH mutants to evaluate.
#
# Get-PSMutationPesterPath and Get-PSMutationBoundedPesterScript are MOCKED here and
# tested in Pester.Tests.ps1. That is what keeps this file cheap enough to be the
# covering suite: mutating a timeout necessarily produces mutants that DISABLE it, and
# against a real child runspace each one burns the whole per-mutant deadline.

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
    . (Join-Path $src 'PSMutation.Pester.ps1')     # Get-PSMutationPesterPath, mocked below
    . (Join-Path $src 'PSMutation.Output.ps1')
    . (Join-Path $src 'PSMutation.Killers.ps1')
    . (Join-Path $src 'PSMutation.Runner.ps1')

    $script:fixture = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-runner-$PID-$($script:tag).ps1"
    @'
function Test-Fixture {
    param($x)
    if ($x -eq 1) { return $true }
    return $false
}
'@ | Set-Content $script:fixture

    # Stands in for the sandbox, which is where the baseline's coverage XML now goes. A real
    # directory rather than temp itself, so a test can assert the file lands INSIDE it.
    $script:coverageDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-cov-$([System.Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:coverageDir -Force | Out-Null

    # What a FINISHED job looks like from the scheduler's side. Dispatch is asynchronous, so a
    # test that wants to control a mutant's verdict mocks the PAIR: Start hands back a job whose
    # handle is already signalled, and Complete answers with the verdict under test. Nothing here
    # touches a runspace, which is what keeps this file cheap enough to be Runner.ps1's covering
    # suite -- mutating a timeout necessarily produces mutants that DISABLE it, and against a real
    # child each one burns the whole per-mutant deadline.
    # ABSOLUTE, and under temp. A stub candidate's File is a path something eventually WRITES:
    # Complete-PSMutantEvaluation restores it in a `finally`, and while the unmutated sweep never
    # reaches that for a running job, a MUTANT of the sweep does. Spelled relatively -- 'a.ps1' --
    # that write lands in the process working directory, which is the repo root, and a stray empty
    # a.ps1 appears in the working tree during self-mutation and nowhere else.
    #
    # The sandbox does not cover this. It protects tracked source from the mutants of a RUN; this
    # is a unit test's own fixture, and its path never went through the sandbox mapper at all.
    $script:stubFile = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-stub-$($script:tag).ps1"

    function StubJob {
        param($Source, [int]$Index = 0, [double]$Seconds = 0, $Original = '', [bool]$Completed = $true,
            [int]$WorkerId = 0, [int]$TimeoutSeconds = 5)
        return [pscustomobject]@{
            WorkerId        = $WorkerId
            Shell           = $null
            Async           = [pscustomobject]@{
                IsCompleted     = $Completed
                AsyncWaitHandle = [System.Threading.ManualResetEvent]::new($Completed)
            }
            Candidate       = $Source
            Source          = $Source
            Index           = $Index
            OriginalContent = $Original
            Clock           = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds($Seconds) }
            TimeoutSeconds  = $TimeoutSeconds
        }
    }
}

AfterAll {
    Remove-Item $script:fixture -ErrorAction SilentlyContinue
    Remove-Item $script:coverageDir -Recurse -Force -ErrorAction SilentlyContinue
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

Describe 'Get-PSMutationProgressLine' {
    It 'marks a survivor with . as Warn and a kill with x as Muted' -ForEach @(
        @{ Status = 'Survived'; Glyph = '.'; Role = 'Warn' }
        @{ Status = 'Killed'; Glyph = 'x'; Role = 'Muted' }
        @{ Status = 'TimedOut'; Glyph = 'x'; Role = 'Muted' }
        # No verdict: neither a survivor's '.' nor a kill's 'x', and worth a reader's eye.
        @{ Status = 'CompileError'; Glyph = '!'; Role = 'Warn' }
        @{ Status = 'RuntimeError'; Glyph = '!'; Role = 'Warn' }
    ) {
        # The glyph is how a long run is read at a glance; swapping them would invert the
        # meaning of every line of output while still "reporting progress".
        $line = Get-PSMutationProgressLine -Index 3 -Total 10 `
            -Result ([pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = $Status }) -DisplayFile 'calc.ps1'
        # -Match with an escaped pattern, NOT -BeLike: in a wildcard, "[3/10]" is a
        # character class matching one of 3 / 1 0, so the obvious assertion silently tests
        # something else entirely.
        $line.Text | Should-MatchString ([regex]::Escape("[3/10] $Glyph "))
        $line.Role | Should-Be $Role
    }

    It 'shows the file, line and the change being tried' {
        $line = Get-PSMutationProgressLine -Index 1 -Total 2 `
            -Result ([pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = 'Killed' }) -DisplayFile 'calc.ps1'
        $line.Text | Should-BeLikeString '*calc.ps1:42*-eq -> -ne*'
    }

    It 'carries the mutant row as data' {
        # So a renderer other than the console has the values without parsing the text.
        $row = [pscustomobject]@{ Line = 42; Description = '-eq -> -ne'; Status = 'Survived' }
        $line = Get-PSMutationProgressLine -Index 1 -Total 2 -Result $row -DisplayFile 'calc.ps1'
        $line.Data.Line | Should-Be 42
    }
}

# The pure scheduler decisions come FIRST in this file, and the order is load-bearing. Several
# mutants of them do not produce a wrong answer but an INFINITE LOOP in Invoke-PSMutationLoop --
# a sweep that never collects anything, a dispatch that never dispatches. Reached through a loop
# test, each costs the whole per-mutant budget and is scored TimedOut; reached through the unit
# tests below, each fails in milliseconds. Pester stops a mutant's suite at the first failure, so
# whichever Describe runs first decides which of those two happens.

Describe 'Get-PSMutationFreeWorker' {
    It 'takes the LOWEST idle worker, so the choice is a fact rather than an enumeration order' {
        Get-PSMutationFreeWorker -InFlight @('busy', $null, $null) | Should-Be 1
    }

    It 'reports -1 when every worker is busy' {
        # Not 0 and not $null: the dispatch loop compares against zero to decide whether to stop,
        # and either of those would look like "worker 0 is free" and start a second mutant on a
        # [PowerShell] instance that is already running one, which throws.
        Get-PSMutationFreeWorker -InFlight @('busy', 'busy') | Should-Be -1
    }

    It 'binds an IDLE POOL, which is an array whose every element is null' {
        # PowerShell's mandatory check unwraps a single-element collection before testing it, so a
        # one-worker pool with nothing in flight is `@($null)` and binds as null -- refused unless
        # the parameter also says [AllowNull()]. The serial case, which every other test here
        # exercises, failed at the first dispatch while every parallel one bound fine.
        Get-PSMutationFreeWorker -InFlight ([object[]]::new(1)) | Should-Be 0
    }
}

Describe 'Get-PSMutationJobState' {
    It 'asks whether the child FINISHED before it asks the clock' {
        # A child that finished a hair before its budget ran out has a verdict, and reading the
        # clock first would throw that verdict away and score the mutant Killed on a timeout it
        # did not have -- toward the flattering answer.
        Get-PSMutationJobState -Completed $true -ElapsedSeconds 99 -TimeoutSeconds 5 | Should-Be 'Complete'
    }

    It 'expires a child that is still running past its budget' {
        Get-PSMutationJobState -Completed $false -ElapsedSeconds 5 -TimeoutSeconds 5 | Should-Be 'Expired'
    }

    It 'leaves a child inside its budget running' {
        Get-PSMutationJobState -Completed $false -ElapsedSeconds 4.9 -TimeoutSeconds 5 | Should-Be 'Running'
    }

    It 'calls a job whose worker process died Crashed, whatever its clock, unless it finished (#256)' {
        Get-PSMutationJobState -Completed $false -Exited $true -ElapsedSeconds 1 -TimeoutSeconds 5 | Should-Be 'Crashed'
        Get-PSMutationJobState -Completed $false -Exited $true -ElapsedSeconds 99 -TimeoutSeconds 5 | Should-Be 'Crashed'
        Get-PSMutationJobState -Completed $true -Exited $true -ElapsedSeconds 1 -TimeoutSeconds 5 | Should-Be 'Complete'
    }
}

Describe 'Get-PSMutationWaitBudget' {
    It 'waits only as long as the SOONEST budget still has left' {
        # The least, not the average and not a fixed poll interval: a mutant is cut off on its own
        # budget, and one that expires while the scheduler is asleep on somebody else's clock has
        # overrun by however long the nap was.
        Get-PSMutationWaitBudget -RemainingSeconds @(9.0, 0.5, 7.0) -TimeoutSeconds 10 | Should-Be 500
    }

    It 'never returns zero, however far past its budget a mutant is' {
        # A zero timeout makes WaitAny a non-blocking poll, so a mutant already past its budget
        # would spin the scheduler at full speed until the sweep reached it.
        Get-PSMutationWaitBudget -RemainingSeconds @(-89) -TimeoutSeconds 10 | Should-Be 1
    }

    It 'falls back to the whole budget when nothing has started yet' {
        Get-PSMutationWaitBudget -RemainingSeconds @() -TimeoutSeconds 7 | Should-Be 7000
    }

    It 'is capped by the run-wide deadline when a per-file one is longer (#253)' {
        # A longer per-file deadline only means the scheduler looks again sooner; it must never
        # sleep past the run-wide one.
        Get-PSMutationWaitBudget -RemainingSeconds @(40.0) -TimeoutSeconds 10 | Should-Be 10000
    }
}

Describe 'Get-PSMutationLoopFault' {
    It 'reports a STALLED mutant ahead of an over-budget run' {
        # The order is the answer's quality. A mutant whose own clock says its bound never fired
        # names the CAUSE; a run past its total budget names only the symptom, and both are true
        # at once on a machine that slept mid-run.
        Get-PSMutationLoopFault -MutantSeconds 52500 -ElapsedSeconds 60000 -TimeoutSeconds 15 `
            -DeadlineSeconds 100 -Index 3 -Total 9 | Should-MatchString 'suspended or wedged'
    }

    It 'falls through to the run budget when no single mutant is to blame' {
        Get-PSMutationLoopFault -MutantSeconds 2 -ElapsedSeconds 600 -TimeoutSeconds 15 `
            -DeadlineSeconds 100 -Index 3 -Total 9 | Should-MatchString 'passed its wall-clock budget'
    }

    It 'says nothing about a run that is merely working' {
        Should-BeNull -Actual (Get-PSMutationLoopFault -MutantSeconds 2 -ElapsedSeconds 30 `
                -TimeoutSeconds 15 -DeadlineSeconds 100 -Index 3 -Total 9)
    }
}

Describe 'the scheduler retires in candidate order' {
    BeforeAll {
        $script:rowCand = [pscustomobject]@{ Id = 1; Function = 'F'; File = $script:stubFile; Line = 1
            Operator = 'BinaryOperator'; Description = 'x' }
        function StubContext {
            param($Sink, [int]$Total = 3)
            return [pscustomobject]@{
                Candidates = @(); Total = $Total; Roots = @('/s'); SandboxRoot = '/s'
                TestsByFile = @{}; AllTests = @('t.ps1'); TimeoutSeconds = 15
                RecordAllKillers = $false; Quiet = $true; DeadlineSeconds = 0
                Originals = @{}; Sink = $Sink
                RunClock = [System.Diagnostics.Stopwatch]::StartNew()
            }
        }
        function StubParked {
            param([string]$Id)
            return [pscustomobject]@{
                Row = [pscustomobject]@{ Id = $Id; File = $script:stubFile; Line = 1; Description = 'x'; Status = 'Killed' }
                Seconds = 0.0
            }
        }
    }

    It 'records finished mutants in candidate order, not completion order' {
        # Workers finish out of order -- a killed mutant stops at the first failing test and a
        # survivor runs the whole suite, a 6x spread measured on this repo's sibling -- and a
        # report whose row order depended on that would differ between two runs of one config.
        $sink = [System.Collections.Generic.List[object]]::new()
        $sched = [pscustomobject]@{
            InFlight = [object[]]::new(3)
            Parked = @{ 2 = (StubParked -Id 'third'); 0 = (StubParked -Id 'first')
                1 = (StubParked -Id 'second') }
            Next = 3; Retired = 0
        }
        Complete-PSMutationRetirement -Schedule $sched -Context (StubContext -Sink $sink)
        @($sink | ForEach-Object { $_.Id }) | Should-BeCollection @('first', 'second', 'third')
        $sched.Retired | Should-Be 3
    }

    It 'holds a finished mutant back while an earlier one is still running' {
        # Which is what makes the partial report an interrupted run writes a genuine PREFIX of
        # the full one, rather than whichever mutants happened to land first.
        $sink = [System.Collections.Generic.List[object]]::new()
        $sched = [pscustomobject]@{
            InFlight = [object[]]::new(3); Parked = @{ 1 = (StubParked -Id 'second') }
            Next = 2; Retired = 0
        }
        Complete-PSMutationRetirement -Schedule $sched -Context (StubContext -Sink $sink)
        $sink.Count | Should-Be 0
        $sched.Retired | Should-Be 0
        # And it is still parked, not dropped: the run would otherwise report fewer mutants than
        # it evaluated, which is the one arithmetic error a mutation score must never make.
        $sched.Parked.ContainsKey(1) | Should-BeTrue
    }
}

Describe 'the scheduler sweep' {
    It 'passes over an idle worker and one whose mutant is still running' {
        # Two `continue`s, and neither is decoration: sweeping an idle slot would collect a $null
        # job, and collecting a running one would EndInvoke a pipeline that has not finished.
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; File = $script:stubFile; Line = 1
            Operator = 'BinaryOperator'; Description = 'x' }
        $running = StubJob -Source $cand -Index 0 -Completed $false -WorkerId 1
        $sched = [pscustomobject]@{
            InFlight = [object[]]@($null, $running); Parked = @{}; Next = 1; Retired = 0
        }
        $ctx = [pscustomobject]@{ TimeoutSeconds = 3600; SandboxRoot = '/s' }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Complete-PSMutationSweep -Schedule $sched -Context $ctx
        $sched.Parked.Count | Should-Be 0
        [object]::ReferenceEquals($sched.InFlight[1], $running) | Should-BeTrue
        # And a worker process stopped at a breakpoint is resumed, once per sweep (#256).
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'PARKS a worker whose mutant has finished, and says it was not expired' {
        # The other arm, and the one the idle/running test cannot reach. Forcing the guard so that
        # every job looks Running leaves nothing ever swept -- which is not a wrong answer but an
        # infinite loop, so it has to be caught here rather than by a loop test discovering it as
        # a timeout.
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path ([System.IO.Path]::GetTempPath()) 'a.ps1') }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $sched = [pscustomobject]@{
            InFlight = [object[]]@((StubJob -Source $cand -Index 4 -WorkerId 0)); Parked = @{}
            Next = 5; Retired = 0
        }
        Complete-PSMutationSweep -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 3600
                SandboxRoot = [System.IO.Path]::GetTempPath() })
        # Parked under its CANDIDATE index, not the worker's, or the retirement order is scheduling.
        $sched.Parked.ContainsKey(4) | Should-BeTrue
        $sched.InFlight[0] | Should-BeNull
        # A finished job is collected for its verdict, never stopped. Reversed, every completed
        # mutant would be scored TimedOut -- which counts with the kills, so the run would look
        # fine and the report would say the suite never finished.
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { -not $Expired -and -not $Crashed }
    }

    It 'EXPIRES a worker whose mutant outlived its budget' {
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path ([System.IO.Path]::GetTempPath()) 'a.ps1') }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
        $sched = [pscustomobject]@{
            InFlight = [object[]]@((StubJob -Source $cand -Index 0 -WorkerId 0 -Seconds 99 -Completed $false))
            Parked = @{}; Next = 1; Retired = 0
        }
        Complete-PSMutationSweep -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 5
                SandboxRoot = [System.IO.Path]::GetTempPath() })
        $sched.Parked.ContainsKey(0) | Should-BeTrue
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Expired -and -not $Crashed }
    }

    It 'collects a job whose worker PROCESS died as crashed, well inside its budget (#256)' {
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1
            Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path ([System.IO.Path]::GetTempPath()) 'a.ps1') }
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 1 }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $sched = [pscustomobject]@{
            InFlight = [object[]]@($null, (StubJob -Source $cand -Index 0 -WorkerId 1 -Seconds 1 -Completed $false))
            Parked = @{}; Next = 1; Retired = 0
        }
        Complete-PSMutationSweep -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 3600
                SandboxRoot = [System.IO.Path]::GetTempPath() })
        $sched.Parked.ContainsKey(0) | Should-BeTrue
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Crashed -and -not $Expired }
    }
}


Describe 'Invoke-PSMutationLoop' {
    It 'accepts an empty candidate set and returns no results' {
        # Reachable two ways: a mutate file with no covered candidates, and a
        # -RecheckFrom run whose previous survivors are all dead. Both are ordinary
        # outcomes, so neither may throw.
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @() -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet
        @($r).Count | Should-Be 0
    }

    It 'uses the per-file test mapping when the candidate file has one' {
        # The paired case below covers the fallback. This is the mapping actually
        # being honoured -- get it wrong and every mutant runs the entire suite,
        # which is correct but turns a minutes-long run into an hours-long one.
        $script:seenTests = $null
        Mock Start-PSMutantEvaluation { $script:seenTests = $CoveringTests; $script:seenOneProcess = [bool]$Process; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }
        $map = @{ $script:fixture = @('specific.Tests.ps1') }

        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile $map -AllTests @('all-tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet

        $script:seenTests | Should-BeCollection @('specific.Tests.ps1')
        $r[0].Status | Should-Be 'Killed'
        # One worker runs in this process (#256).
        Should-BeFalse -Actual $script:seenOneProcess
    }

    It 'renders a progress line naming the mutant it just finished' {
        # Every other test here passes -Quiet, so this branch would otherwise never run.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        Mock Write-PSMutationOutput { }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }

        Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) | Out-Null

        # [[]1/1] escapes the bracket: in a wildcard a bare [1/1] is a character class.
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Lines.Text -like '*[[]1/1]*' }
        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { -not $Quiet }
    }

    It 'hands -Quiet to the renderer rather than skipping the call' {
        # The loop no longer decides whether to speak. It always renders and passes the
        # switch on, because Write-PSMutationOutput is the single place -Quiet is honoured
        # -- so what has to be proven here is that the switch is FORWARDED. A loop that
        # dropped it would print for real while any "was not called" assertion stayed green.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        Mock Write-PSMutationOutput { }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }

        Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet | Out-Null

        Should-Invoke Write-PSMutationOutput -Exactly 1 -ParameterFilter { $Quiet }
    }

    It 'falls back to the whole test set for a file with no per-file mapping' {
        # An unmapped file must still be evaluated against SOMETHING; running zero
        # tests would mark every one of its mutants Survived and quietly tank the
        # score for a config typo.
        # CLEARED first, and that is the assertion's whole validity. $script:seenTests is written
        # by the sibling test above, so without this the check below can pass on the PREVIOUS
        # test's value -- with the mock never firing at all, which is exactly the case it exists
        # to catch.
        $script:seenTests = $null
        Mock Start-PSMutantEvaluation { $script:seenTests = $CoveringTests; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cand = [pscustomobject]@{
            Id = 1; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '
        }
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('all-tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet
        $script:seenTests | Should-BeCollection @('all-tests.ps1')
        $r[0].Status     | Should-Be 'Killed'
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

Describe 'Invoke-PSMutationBaseline' {
    # The baseline run is what decides (a) whether mutation may proceed at all and
    # (b) which lines are covered, i.e. which mutants are even worth evaluating. It
    # was only ever exercised end-to-end, so its result-shaping was unpinned. Pester
    # itself is mocked here: the point is what this function does with the result.
    It 'reports a passing suite and collapses covered lines per file' {
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Passed'
                CodeCoverage = [pscustomobject]@{
                    # The shape Pester reports: Line is StartLine, and the extent travels with it.
                    CommandsExecuted = @(
                        [pscustomobject]@{ File = $script:fixture; Line = 3; StartLine = 3; StartColumn = 5; EndLine = 3 }
                        [pscustomobject]@{ File = $script:fixture; Line = 7; StartLine = 7; StartColumn = 5; EndLine = 7 }
                        # Same line reported twice -- one command per statement means
                        # this is normal, and the line must not be counted twice.
                        [pscustomobject]@{ File = $script:fixture; Line = 3; StartLine = 3; StartColumn = 20; EndLine = 3 }
                    )
                    CommandsMissed   = @(
                        [pscustomobject]@{ File = $script:fixture; Line = 5; StartLine = 5; StartColumn = 5; EndLine = 5 }
                    )
                }
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeTrue
        $key = [System.IO.Path]::GetFullPath($script:fixture)
        $r.CoveredLines[$key].Count     | Should-Be 2
        $r.CoveredLines[$key].Contains(3) | Should-BeTrue
        $r.CoveredLines[$key].Contains(7) | Should-BeTrue
        # The missed command reaches the collector too, and leaves its line uncovered.
        $r.CoveredLines[$key].Contains(5) | Should-BeFalse
        $r.DurationSeconds | Should-BeGreaterThanOrEqual 0
    }

    It 'runs the suite in a runspace of its own, never through Invoke-Pester in this module (#322)' {
        # Called from here, Pester runs the suite in this module's session state: a consumer's
        # `Mock -ModuleName $null` captures nothing and a parameter filter can read our variables.
        Mock Invoke-Pester { throw 'the baseline called Invoke-Pester from inside the module' }
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        (Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir).Passed |
            Should-BeTrue
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1
        Should-Invoke Invoke-Pester -Exactly 0
    }

    It 'measures coverage with breakpoints, which survive a class where the tracer does not (#270)' {
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }
        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.CodeCoverage.UseBreakpoints.Value -eq $true }
    }

    It 'asks Pester for no CI output of its own' {
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.Output.CIFormat.Value -eq 'None' }
    }

    It 'turns CI output off where the Pester has the setting, and adds nothing where it does not' {
        # Both arms against stand-ins: every Pester CI installs for the suite has CIFormat, so the
        # false arm would otherwise never run. Pester 5.2.2 does not have it (measured).
        $new = [pscustomobject]@{ Verbosity = 'None'; CIFormat = 'Auto' }
        Set-PSMutationCiFormatOff -Output $new
        $new.CIFormat | Should-Be 'None'
        $old = [pscustomobject]@{ Verbosity = 'None' }
        Set-PSMutationCiFormatOff -Output $old
        $old.PSObject.Properties['CIFormat'] | Should-BeNull
    }

    It 'leaves the setting alone on a Pester that does not have it' {
        # Pester 5.2.2 has no UseBreakpoints (measured): it only ever had breakpoints, and
        # assigning a property that is not there would fail the run for nothing.
        $old = [pscustomobject]@{ Enabled = $true }
        Set-PSMutationCoverageBreakpoint -CodeCoverage $old
        $old.PSObject.Properties['UseBreakpoints'] | Should-BeNull
        $new = [pscustomobject]@{ Enabled = $true; UseBreakpoints = $false }
        Set-PSMutationCoverageBreakpoint -CodeCoverage $new
        $new.UseBreakpoints | Should-BeTrue
    }

    It 'asks Pester for the result object and for coverage' {
        # Both flags are invisible to a mocked test unless the configuration itself is
        # asserted, and both are load-bearing: without PassThru there is no result
        # object to read at all, and without CodeCoverage enabled every candidate looks
        # uncovered -- so coveredLinesOnly would quietly reduce the run to nothing and
        # report a perfect score over zero mutants.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.Run.PassThru.Value -eq $true -and $Configuration.CodeCoverage.Enabled.Value -eq $true
        }
    }

    It 'leaves the tracer OFF unless asked, and still returns a usable baseline' {
        # The tracer is a +24% surcharge on this repo's own suite, and two run shapes never read
        # a covered line -- a config with coveredLinesOnly off, and any recheck. Off by default
        # so paying for it is a decision rather than the absence of one.
        Mock Invoke-PSMutationIsolatedPester { [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter { $Configuration.CodeCoverage.Enabled.Value -eq $false }
        # An EMPTY map, which is the true answer -- nothing was measured. Reaching this line at
        # all is half the test: Pester reports no CommandsExecuted with the tracer off, and
        # `$null | ForEach-Object` runs its body ONCE with $_ = $null, so the collector used to
        # hand GetFullPath an empty string and the whole run died inside the baseline.
        $r.CoveredLines.Count | Should-Be 0
        $r.Passed | Should-BeTrue
    }

    It 'keys covered lines by FULL path, whatever Pester reported' {
        # Candidates carry absolute paths, so a relative key here would match nothing
        # and every mutant would look uncovered -- an empty run reported as success.
        Push-Location ([System.IO.Path]::GetTempPath())
        try {
            $leaf = Split-Path $script:fixture -Leaf
            Mock Invoke-PSMutationIsolatedPester {
                [pscustomobject]@{
                    Result       = 'Passed'
                    CodeCoverage = [pscustomobject]@{ CommandsExecuted = @([pscustomobject]@{ File = $leaf; Line = 1; StartLine = 1; StartColumn = 1; EndLine = 1 }) }
                }
            }
            $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
            @($r.CoveredLines.Keys)[0] | Should-Be ([System.IO.Path]::GetFullPath($leaf))
        }
        finally { Pop-Location }
    }

    It 'reports a failing suite so the run can refuse to start' {
        # Mutating against a red suite is meaningless: every mutant "dies" for the
        # reason the suite was already failing.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Failed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeFalse
        $r.CoveredLines.Count | Should-Be 0
    }
}

Describe 'Invoke-PSMutationBaseline, one Pester run for each test file' {
    # PowerShell clears its cache of compiled script files at about 1024 entries, and a breakpoint
    # does not bind to a compile made after the clear. A Pester run of its own for each test file
    # sets the breakpoints again. The real cache clear is in EndToEnd.Tests.ps1; here Pester is
    # mocked, and the point is how the runs are split and joined.
    BeforeAll {
        function script:Run([string]$Result, [int[]]$Hit, [int[]]$Miss, [object[]]$Failed) {
            $cmd = { param($l) [pscustomobject]@{ File = $script:fixture; Line = $l; StartLine = $l; StartColumn = 5; EndLine = $l } }
            [pscustomobject]@{
                Result       = $Result
                CodeCoverage = [pscustomobject]@{
                    CommandsExecuted = @(foreach ($l in $Hit) { & $cmd $l })
                    CommandsMissed   = @(foreach ($l in $Miss) { & $cmd $l })
                }
                Failed       = $Failed
            }
        }
        function script:Failure([string]$Name, [string]$Message) {
            [pscustomobject]@{ ExpandedPath = $Name; ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = $Message } }) }
        }
        $script:key = [System.IO.Path]::GetFullPath($script:fixture)
    }

    It 'runs each test file in a Pester run of its own, and each test file once' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'a.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 2
        foreach ($name in 'a.Tests.ps1', 'b.Tests.ps1') {
            Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
                (@($Configuration.Run.Path.Value) -join ',') -eq $name
            }
        }
    }

    It 'covers a line that any of the runs covered' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' -Hit 3 -Miss 5, 7 } -ParameterFilter { $Configuration.Run.Path.Value -eq 'a.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' -Hit 7 -Miss 3, 5 } -ParameterFilter { $Configuration.Run.Path.Value -eq 'b.Tests.ps1' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage
        @($r.CoveredLines[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
    }

    It 'is green only when every run is green, and runs no file a second time' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Failed' -Failed (Failure 'A.one' 'bad a') } -ParameterFilter { $Configuration.Run.Path.Value -eq 'a.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Failed' -Failed (Failure 'B.two' '') } -ParameterFilter { $Configuration.Run.Path.Value -eq 'b.Tests.ps1' }
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' } -ParameterFilter { $Configuration.Run.Path.Value -eq 'c.Tests.ps1' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'c.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir
        $r.Passed | Should-BeFalse
        $r.FailedTest -join ' | ' | Should-Be 'A.one -- bad a | B.two'
        $r.Unexplained | Should-Be 1
        $r.TestFiles | Should-Be 3
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 3
    }

    It 'splits a folder into its test files, and runs a file that is named beside it once' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'sub'), (Join-Path $dir 'none') | Out-Null
        foreach ($n in 'one.Tests.ps1', 'helper.ps1', 'sub/two.Tests.ps1') { Set-Content -LiteralPath (Join-Path $dir $n) -Value '#' }
        $one = Join-Path $dir 'one.Tests.ps1'
        $none = Join-Path $dir 'none'
        # The error stream too: a path that is not there is Pester's to report, and is not looked into here.
        $got = @(Get-PSMutationBaselineTestFile -Path $dir, $one, $none, 'gone.Tests.ps1', 'gone.Tests.ps1' 2>&1)
        $got -join '|' | Should-Be (@($one, (Join-Path (Join-Path $dir 'sub') 'two.Tests.ps1'), 'gone.Tests.ps1') -join '|')
        # Nothing to run at all: the folder stays, and Pester says that it holds no test file.
        @(Get-PSMutationBaselineTestFile -Path $none) -join '|' | Should-Be $none
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        Invoke-PSMutationBaseline -TestPath $dir -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 2
    }

    It 'keeps a folder with a hidden test file whole' {
        # Pester runs a hidden file as part of its folder and refuses to open it by its own path.
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($n in 'one.Tests.ps1', '.two.Tests.ps1') { Set-Content -LiteralPath (Join-Path $dir $n) -Value '#' }
        # On Windows a leading dot hides nothing.
        if ($IsWindows) { (Get-Item -LiteralPath (Join-Path $dir '.two.Tests.ps1')).Attributes = 'Hidden' }
        @(Get-PSMutationBaselineTestFile -Path $dir) -join '|' | Should-Be $dir
    }

    It 'hands Pester a path with [ ] in it as that path, not as a wildcard' {
        # Real, because Pester is what reads the path: unescaped it finds no test file here.
        $dir = Join-Path $TestDrive 'odd[x]'
        [void][System.IO.Directory]::CreateDirectory($dir)
        [System.IO.File]::WriteAllText((Join-Path $dir 'a[1].Tests.ps1'), "Describe 'd' { It 'i' { 1 | Should -Be 1 } }")
        $r = Invoke-PSMutationBaseline -TestPath $dir -MutateFiles @() -SandboxRoot $script:coverageDir
        $r.Passed | Should-BeTrue
    }

    It 'covers a source file with [ ] in its name, and not the one its wildcard would match' {
        $dir = Join-Path $TestDrive 'oddsource'
        [void][System.IO.Directory]::CreateDirectory($dir)
        $odd = Join-Path $dir 'a[1].ps1'
        $decoy = Join-Path $dir 'a1.ps1'
        foreach ($f in $odd, $decoy) { [System.IO.File]::WriteAllText($f, "function Get-It {`n    'it'`n}") }
        $test = Join-Path $dir 'a.Tests.ps1'
        [System.IO.File]::WriteAllText($test, "Describe 'd' { It 'i' { . '$odd'; Get-It | Should -Be 'it' } }")
        $r = Invoke-PSMutationBaseline -TestPath $test -MutateFiles @($odd, $decoy) -SandboxRoot $script:coverageDir -Coverage
        $r.Passed | Should-BeTrue
        @($r.CoveredLines[$odd]) -join ',' | Should-Be '2'
        @($r.CoveredLines[$decoy] | Where-Object { $_ }).Count | Should-Be 0
    }

    It 'runs them here, one after another, when it has no worker sandbox' {
        Mock Invoke-PSMutationIsolatedPester { Run 'Passed' }
        Mock Invoke-PSMutationParallelBaseline { throw 'a serial baseline started worker processes' }
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 2
        $r.Processes | Should-Be 1
    }

    It 'runs them in worker processes, each test file once, when it has worker sandboxes' {
        # A worker process clears only its own script cache, so each run keeps its breakpoints. The
        # runs come back as plain data, and the same join makes the baseline of both paths.
        Mock Invoke-PSMutationIsolatedPester { throw 'a parallel baseline ran a test file in this process' }
        Mock Invoke-PSMutationParallelBaseline {
            , @(
                [pscustomobject]@{ Result = 'Passed'; Seconds = 1.0; Covered = @{ $script:key = @(3) }; Failed = @() }
                [pscustomobject]@{ Result = 'Passed'; Seconds = 2.0; Covered = @{ $script:key = @(7) }; Failed = @() }
            )
        }
        # One copy is enough: worker 0 runs over the primary sandbox.
        $r = Invoke-PSMutationBaseline -TestPath 'a.Tests.ps1', 'b.Tests.ps1', 'a.Tests.ps1' -MutateFiles @($script:fixture) `
            -SandboxRoot $script:coverageDir -Coverage -WorkerRoot 'w1'
        Should-Invoke Invoke-PSMutationParallelBaseline -Exactly 1 -ParameterFilter {
            ($TestPath -join ',') -eq 'a.Tests.ps1,b.Tests.ps1' -and ($WorkerRoot -join ',') -eq 'w1' -and
            $SandboxRoot -eq $script:coverageDir -and ($MutateFiles -join ',') -eq $script:fixture -and $Coverage
        }
        @($r.CoveredLines[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
        $r.Passed | Should-BeTrue
        $r.Processes | Should-Be 2
    }
}

Describe 'Invoke-PSMutationBaselineFile' {
    # The one run of one test file that a serial baseline runs here and a worker process runs there.
    # What it returns crosses a process boundary, so it is plain data: Pester's result object does
    # not survive serialization whole.
    BeforeAll {
        $script:key = [System.IO.Path]::GetFullPath($script:fixture)
    }

    It 'gives the result, the covered lines by full path, the failures with their reasons, and its time' {
        Mock Invoke-PSMutationIsolatedPester {
            $cmd = { param($l) [pscustomobject]@{ File = $script:fixture; Line = $l; StartLine = $l; StartColumn = 5; EndLine = $l } }
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @((& $cmd 3), (& $cmd 7)); CommandsMissed = @((& $cmd 5)) }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'A.one'; ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = "bad a`nat line 2" } }) }
                    [pscustomobject]@{ ExpandedPath = 'A.two'; ErrorRecord = @() }
                )
            }
        }
        $r = Invoke-PSMutationBaselineFile -TestPath 'a.Tests.ps1' -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir -Coverage
        $r.Result | Should-Be 'Failed'
        @($r.Covered[$script:key] | Sort-Object) -join ',' | Should-Be '3,7'
        @($r.Failed | ForEach-Object { "$($_.Name)=$($_.Why)" }) -join ' | ' | Should-Be 'A.one=bad a | A.two='
        $r.Seconds | Should-BeGreaterThanOrEqual 0
        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.Run.Path.Value -eq 'a.Tests.ps1' -and $Configuration.CodeCoverage.Enabled.Value -eq $true -and
            $Configuration.CodeCoverage.OutputPath.Value -eq (Join-Path $script:coverageDir 'coverage.xml')
        }
    }

    It 'times the run it makes' {
        Mock Invoke-PSMutationIsolatedPester { Start-Sleep -Milliseconds 300; [pscustomobject]@{ Result = 'Passed'; CodeCoverage = $null } }
        $r = Invoke-PSMutationBaselineFile -TestPath 'a.Tests.ps1' -MutateFiles @() -SandboxRoot $script:coverageDir
        $r.Seconds | Should-BeGreaterThanOrEqual 0.3
        $r.Covered.Count | Should-Be 0
        @($r.Failed).Count | Should-Be 0
    }
}

Describe 'Join-PSMutationBaselineRun' {
    BeforeAll {
        function script:RunOf([string]$Result = 'Passed', [double]$Seconds = 0, $Covered = @{}, [object[]]$Failed = @()) {
            [pscustomobject]@{ Result = $Result; Seconds = $Seconds; Covered = $Covered; Failed = $Failed }
        }
        function script:FailureOf([string]$Name, [string]$Why) { [pscustomobject]@{ Name = $Name; Why = $Why } }
    }

    It 'covers a line that any run covered, from a set or from the list a worker process sends back' {
        # A run made here holds a HashSet; one that came from a worker holds what PowerShell made
        # of it on the way, a list.
        $here = RunOf -Covered @{ 'f1' = [System.Collections.Generic.HashSet[int]]@(3, 5) }
        $there = RunOf -Covered @{ 'f1' = [System.Collections.ArrayList]@(5, 9); 'f2' = [System.Collections.ArrayList]@() }
        $b = Join-PSMutationBaselineRun -Run $here, $there -WallSeconds 1 -Processes 2
        @($b.CoveredLines['f1'] | Sort-Object) -join ',' | Should-Be '3,5,9'
        $b.CoveredLines['f1'] -is [System.Collections.Generic.HashSet[int]] | Should-BeTrue
        $b.CoveredLines['f2'].Count | Should-Be 0
        $b.CoveredLines['f2'] -is [System.Collections.Generic.HashSet[int]] | Should-BeTrue
    }

    It 'is green only when every run passed' {
        (Join-PSMutationBaselineRun -Run (RunOf), (RunOf) -WallSeconds 1 -Processes 1).Passed | Should-BeTrue
        (Join-PSMutationBaselineRun -Run (RunOf), (RunOf 'Failed') -WallSeconds 1 -Processes 1).Passed | Should-BeFalse
        (Join-PSMutationBaselineRun -Run (RunOf 'Failed'), (RunOf) -WallSeconds 1 -Processes 1).Passed | Should-BeFalse
    }

    It 'names the failures in the order of the runs, with their reasons, and counts those without one' {
        $b = Join-PSMutationBaselineRun -WallSeconds 1 -Processes 2 -Run @(
            (RunOf 'Failed' -Failed (FailureOf 'A.one' 'bad a'), (FailureOf 'A.two' ''))
            (RunOf 'Failed' -Failed (FailureOf 'B.one' 'bad b'))
        )
        $b.FailedTest -join ' | ' | Should-Be 'A.one -- bad a | A.two | B.one -- bad b'
        $b.Unexplained | Should-Be 1
    }

    It 'gives the time of the test files, which is the wall clock of a serial baseline' {
        # One after another, the wall clock holds every run and the moments between them.
        $b = Join-PSMutationBaselineRun -Run (RunOf -Seconds 2), (RunOf -Seconds 3) -WallSeconds 6 -Processes 1
        $b.DurationSeconds | Should-Be 6
        $b.WallSeconds | Should-Be 6
        $b.Processes | Should-Be 1
    }

    It 'gives the time of the test files, which is their sum in a parallel baseline' {
        # Side by side, the wall clock is shorter than the test files took. Both are carried: the
        # report gives the test files' time, and the per-mutant timeout is sized on the wall clock.
        $b = Join-PSMutationBaselineRun -Run (RunOf -Seconds 3), (RunOf -Seconds 5) -WallSeconds 5.5 -Processes 2
        $b.DurationSeconds | Should-Be 8
        $b.WallSeconds | Should-Be 5.5
        $b.Processes | Should-Be 2
    }
}

Describe 'Get-PSMutationBaselineText' {
    It 'says how long a serial baseline took, as it always did' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 12.34; WallSeconds = 12.34; Processes = 1 } -TimeoutSeconds 49 |
            Should-Be '  Baseline green in 12.3s (per-mutant timeout 49s)'
    }

    It 'says how long a parallel baseline took, in how many processes, and the time its test files took' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 40.04; WallSeconds = 12.34; Processes = 4 } -TimeoutSeconds 641 |
            Should-Be '  Baseline green in 12.3s, 4 test files at a time (40.0s of test time; per-mutant timeout 641s)'
    }

    It 'says how long a parallel baseline of two processes took' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 3.0; WallSeconds = 2.0; Processes = 2 } -TimeoutSeconds 15 |
            Should-Be '  Baseline green in 2.0s, 2 test files at a time (3.0s of test time; per-mutant timeout 15s)'
    }

    It 'says what it always did for a baseline that does not say how it ran' {
        Get-PSMutationBaselineText -Baseline @{ DurationSeconds = 2.0 } -TimeoutSeconds 15 |
            Should-Be '  Baseline green in 2.0s (per-mutant timeout 15s)'
    }
}

Describe 'Invoke-PSMutationParallelBaseline' {
    # The scheduler alone: Start and Receive are mocked, so no process starts here. Each worker runs
    # one test file at a time, the runs come back in the order of the test files whichever finishes
    # first, and every worker it used is ended when it returns or throws.
    BeforeAll {
        # The two members of an invocation's async result that the scheduler reads: the handle it
        # waits on, and whether the run is over. The second is read off the first, as a real one
        # sets both together.
        function script:AsyncOf([System.Threading.WaitHandle]$Handle) {
            $async = [pscustomobject]@{ AsyncWaitHandle = $Handle }
            $async | Add-Member -MemberType ScriptProperty -Name IsCompleted -Value { $this.AsyncWaitHandle.WaitOne(0) }
            $async
        }
        function script:BaselineJob([int]$WorkerId, [int]$Index, [System.Threading.ManualResetEvent]$Done) {
            [pscustomobject]@{
                WorkerId = $WorkerId; Index = $Index; Root = "root$WorkerId"; TestPath = "t$Index"
                Async = (AsyncOf -Handle $Done)
            }
        }
    }

    BeforeEach {
        $script:busy = [System.Collections.Generic.HashSet[int]]::new()
        $script:started = [System.Collections.Generic.List[string]]::new()
        $script:events = @{}
        $script:states = [System.Collections.Generic.List[string]]::new()
        Mock Start-PSMutationBaselineJob {
            # A worker that already has a job in flight is never handed another.
            if (-not $script:busy.Add($WorkerId)) { throw "worker $WorkerId was given a second test file" }
            $script:started.Add("$($WorkerId):$TestPath")
            $index = [array]::IndexOf($script:paths, $TestPath)
            # The first test file finishes only once the second has been collected: out of order.
            $script:events[$index] = [System.Threading.ManualResetEvent]::new($index -ne 0)
            BaselineJob -WorkerId $WorkerId -Index $index -Done $script:events[$index]
        }
        Mock Receive-PSMutationBaselineJob {
            [void]$script:busy.Remove($Job.WorkerId)
            $script:states.Add("$($Job.Index):$State")
            if ($Job.Index -eq 1) { [void]$script:events[0].Set() }
            [pscustomobject]@{ Result = 'Passed'; Seconds = 1; Covered = @{}; Failed = @(); Index = $Job.Index }
        }
        Mock Close-PSMutationWarmRunspace { }
        Mock Stop-PSMutationWarmRunspace { }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Mock Test-PSMutationWorkerExited { $false }
    }

    It 'runs every test file once, one at a time in each worker, and returns the runs in the order of the test files' {
        # A schedule that stops receiving waits forever. Bounded here, it fails this test at once,
        # where it would otherwise hold the suite until the run cut it off.
        $script:waits = 0
        Mock Wait-PSMutationBaselineJob {
            if (++$script:waits -gt 20) { throw 'the baseline kept waiting and received no run' }
            $handles = [System.Threading.WaitHandle[]]@(foreach ($j in $Schedule.InFlight) { if ($null -ne $j) { $j.Async.AsyncWaitHandle } })
            [void][System.Threading.WaitHandle]::WaitAny($handles, 100)
        }
        $script:paths = [string[]]@('t0', 't1', 't2')
        $runs = Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @('m') -SandboxRoot 'root0' -WorkerRoot 'root1'
        @($runs | ForEach-Object { $_.Index }) -join ',' | Should-Be '0,1,2'
        $script:started.Count | Should-Be 3
        @($script:started | ForEach-Object { $_.Split(':')[1] } | Sort-Object) -join ',' | Should-Be 't0,t1,t2'
        # Both workers took a file at the start, before either had finished one.
        $script:started[0] | Should-Be '0:t0'
        $script:started[1] | Should-Be '1:t1'
        # Each was read once it had finished, and not before: the first only after the second.
        $script:states -join ',' | Should-Be '1:Complete,0:Complete,2:Complete'
    }

    It 'keeps waiting, a second at a time, for a test file still running, and resumes its worker at each look' {
        # Finishes 1.3s in: after the first one-second slice. A worker process that ends completes
        # no handle, so the scheduler must look again at least that often.
        Mock Start-PSMutationBaselineJob {
            $late = [System.Threading.Tasks.Task]::Delay(1300)
            [pscustomobject]@{
                WorkerId = $WorkerId; Index = 0; Root = 'root0'; TestPath = $TestPath
                Async = (AsyncOf -Handle ([System.IAsyncResult]$late).AsyncWaitHandle)
            }
        }
        $script:paths = [string[]]@('t0')
        $runs = Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1'
        @($runs).Count | Should-Be 1
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 2 -ParameterFilter { $WorkerId -eq 0 }
        $script:states -join ',' | Should-Be '0:Complete'
    }

    It 'gives each worker its own sandbox and the primary sandbox to worker 0' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @('m') -SandboxRoot 'root0' -WorkerRoot 'root1' -Coverage | Out-Null
        Should-Invoke Start-PSMutationBaselineJob -Exactly 1 -ParameterFilter {
            $WorkerId -eq 0 -and $WorkerRoot -eq 'root0' -and $SandboxRoot -eq 'root0' -and $TestPath -eq 't0' -and $Coverage -and ($MutateFiles -join ',') -eq 'm'
        }
        Should-Invoke Start-PSMutationBaselineJob -Exactly 1 -ParameterFilter {
            $WorkerId -eq 1 -and $WorkerRoot -eq 'root1' -and $SandboxRoot -eq 'root0' -and $TestPath -eq 't1'
        }
    }

    It 'starts no more workers than there are test files, and ends every worker it started' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1', 'root2' | Out-Null
        Should-Invoke Start-PSMutationBaselineJob -Exactly 0 -ParameterFilter { $WorkerId -eq 2 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 2
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 0
    }

    It 'resumes a worker stopped at a breakpoint while its test file runs' {
        $script:paths = [string[]]@('t0', 't1')
        Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' | Out-Null
        Should-Invoke Resume-PSMutationWorkerBreakpoint -ParameterFilter { $WorkerId -eq 0 }
    }

    It 'hands a worker whose process ended to Receive as Crashed' {
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 1 }
        Mock Receive-PSMutationBaselineJob {
            [void]$script:busy.Remove($Job.WorkerId)
            if ($State -eq 'Crashed') { throw "crashed: $($Job.TestPath)" }
            [pscustomobject]@{ Result = 'Passed'; Seconds = 1; Covered = @{}; Failed = @() }
        }
        # Never finishes on its own: only the ended process can let the scheduler go on.
        Mock Start-PSMutationBaselineJob {
            BaselineJob -WorkerId $WorkerId -Index ([array]::IndexOf($script:paths, $TestPath)) -Done ([System.Threading.ManualResetEvent]::new($WorkerId -eq 0))
        }
        $script:paths = [string[]]@('t0', 't1')
        { Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' } |
            Should-Throw -ExceptionMessage 'crashed: t1'
    }

    It 'ends a worker still running at once, and closes an idle one, when a run fails' {
        # A worker still busy is stopped, not closed: closing it would wait for its test file.
        $script:paths = [string[]]@('t0', 't1')
        Mock Start-PSMutationBaselineJob {
            $index = [array]::IndexOf($script:paths, $TestPath)
            BaselineJob -WorkerId $WorkerId -Index $index -Done ([System.Threading.ManualResetEvent]::new($index -eq 1))
        }
        Mock Receive-PSMutationBaselineJob { throw 'the run of t1 failed' }
        { Invoke-PSMutationParallelBaseline -TestPath $script:paths -MutateFiles @() -SandboxRoot 'root0' -WorkerRoot 'root1' } |
            Should-Throw -ExceptionMessage 'the run of t1 failed'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 0 -ParameterFilter { $WorkerId -eq 0 }
    }
}

Describe 'Receive-PSMutationBaselineJob' {
    BeforeAll {
        $script:primary = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-primary-$($script:tag)"
        $script:copy = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-copy-$($script:tag)"
        Mock Stop-PSMutationWarmRunspace { }
        function script:FinishedJob([string]$Root, $Run, [string]$State = 'Complete') {
            $ps = [PowerShell]::Create().AddScript('param($run) $run').AddParameter('run', $Run)
            $async = $ps.BeginInvoke()
            [void]$async.AsyncWaitHandle.WaitOne()
            [pscustomobject]@{ WorkerId = 1; Index = 0; Root = $Root; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async }
        }
    }

    It 'names the covered files as the primary sandbox names them' {
        # A worker ran the copy of the source in its own sandbox. The candidates are files of the
        # primary sandbox, and a covered line keyed by the copy would leave every one uncovered.
        $inCopy = [System.IO.Path]::GetFullPath((Join-Path $script:copy 'src/a.ps1'))
        $run = [pscustomobject]@{ Result = 'Passed'; Seconds = 1.5; Covered = @{ $inCopy = @(3, 4) }; Failed = @() }
        $r = Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $run) -SandboxRoot $script:primary -State 'Complete'
        $key = [System.IO.Path]::GetFullPath((Join-Path $script:primary 'src/a.ps1'))
        @($r.Covered.Keys) -join ',' | Should-Be $key
        @($r.Covered[$key]) -join ',' | Should-Be '3,4'
        $r.Result | Should-Be 'Passed'
        $r.Seconds | Should-Be 1.5
    }

    It 'reads the LAST object the worker wrote as the result of its run' {
        # An object written ahead of the result -- by a source file as the worker loads it, say --
        # read as part of the result would join its verdict to the run's: a green file read red.
        $stray = [pscustomobject]@{ Result = 'Failed'; Seconds = 9.0; Covered = @{}; Failed = @() }
        $run = [pscustomobject]@{ Result = 'Passed'; Seconds = 1.5; Covered = @{}; Failed = @() }
        $ps = [PowerShell]::Create().AddScript('param($stray, $run) $stray; $run').AddParameter('stray', $stray).AddParameter('run', $run)
        $async = $ps.BeginInvoke()
        [void]$async.AsyncWaitHandle.WaitOne()
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async
        }
        $r = Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete'
        $r.Result | Should-Be 'Passed'
        $r.Seconds | Should-Be 1.5
    }

    It 'refuses the baseline when the process of a worker ended under a test file, and names the file' {
        { Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $null) -SandboxRoot $script:primary -State 'Crashed' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 ended the worker process running it*'
        # Ended at once: a runspace whose process is gone can wait for it forever.
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'refuses the baseline when the pipe to a worker broke under a test file' {
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1')
            Shell = [pscustomobject]@{ InvocationStateInfo = [pscustomobject]@{ Reason = [System.Management.Automation.Remoting.PSRemotingTransportException]::new('pipe') } }
        }
        { Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 ended the worker process running it*'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 1 }
    }

    It 'names the test file when its run threw in the worker' {
        $ps = [PowerShell]::Create().AddScript('throw "Pester returned no result"')
        $async = $ps.BeginInvoke()
        [void]$async.AsyncWaitHandle.WaitOne()
        $job = [pscustomobject]@{
            WorkerId = 1; Index = 0; Root = $script:copy; TestPath = (Join-Path $script:primary 'tests/a.Tests.ps1'); Shell = $ps; Async = $async
        }
        { Receive-PSMutationBaselineJob -Job $job -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 failed in its worker: Pester returned no result'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 0
    }

    It 'refuses a worker that gave no result rather than reading it as a red suite' {
        { Receive-PSMutationBaselineJob -Job (FinishedJob -Root $script:copy -Run $null) -SandboxRoot $script:primary -State 'Complete' } |
            Should-Throw -ExceptionMessage 'The baseline run of tests/a.Tests.ps1 gave no result*'
    }
}

Describe 'Invoke-PSMutationBaselineWorker' {
    It 'loads its sources, goes to the location, and runs one baseline file with the arguments' {
        # Its TEXT is what a worker process runs, where this module is not loaded.
        $source = Join-Path $TestDrive 'stand-in.ps1'
        Set-Content -LiteralPath $source -Value @'
function Invoke-PSMutationBaselineFile {
    param($TestPath, [switch]$Coverage)
    [pscustomobject]@{ TestPath = $TestPath; Coverage = [bool]$Coverage; Location = (Get-Location).ProviderPath }
}
'@
        Push-Location ([System.IO.Path]::GetTempPath())
        try { $r = Invoke-PSMutationBaselineWorker -Source $source -Location $TestDrive -Arguments @{ TestPath = 't'; Coverage = $true } }
        finally { Pop-Location }
        $r.TestPath | Should-Be 't'
        $r.Coverage | Should-BeTrue
        $r.Location | Should-Be (Get-Item $TestDrive).FullName
    }
}

Describe 'Start-PSMutationBaselineJob' {
    # The text of Invoke-PSMutationBaselineWorker, run as a worker runs it, over a stand-in for the
    # sources that hands back what it was given -- in a runspace of this process, with no Pester run,
    # because every mutant of this file runs this suite. A real run in a worker process, with
    # coverage, is proven in EndToEnd.Tests.ps1.
    BeforeAll {
        $script:sproot = Join-Path $TestDrive 'primary'
        $script:wroot = Join-Path $TestDrive 'worker'
        $script:standIn = Join-Path $TestDrive 'stand-in.ps1'
        Set-Content -LiteralPath $script:standIn -Value @'
function Invoke-PSMutationBaselineFile {
    param($TestPath, $MutateFiles, $SandboxRoot, [switch]$Coverage)
    [pscustomobject]@{
        TestPath = $TestPath; MutateFiles = @($MutateFiles); SandboxRoot = $SandboxRoot
        Coverage = [bool]$Coverage; Location = (Get-Location).ProviderPath
    }
}
'@
    }

    It 'starts one test file of the primary sandbox in the sandbox of its worker, with coverage, at this location' {
        Mock Get-PSMutationWarmShell { [PowerShell]::Create() }
        $real = $script:PSMutationBaselineSource
        $script:PSMutationBaselineSource = @($script:standIn)
        # Somewhere a fresh runspace does not start, so the location is the one handed over.
        Push-Location -LiteralPath $TestDrive
        try {
            $job = Start-PSMutationBaselineJob -WorkerId 1 -WorkerRoot $script:wroot -SandboxRoot $script:sproot -Index 4 `
                -TestPath (Join-Path $script:sproot 'tests/b.Tests.ps1') -MutateFiles @(Join-Path $script:sproot 'src/b.ps1') -Coverage
        }
        finally { Pop-Location; $script:PSMutationBaselineSource = $real }
        try {
            $run = $job.Shell.EndInvoke($job.Async) | Select-Object -Last 1
            $job.WorkerId | Should-Be 1
            $job.Index | Should-Be 4
            $job.Root | Should-Be $script:wroot
            $job.TestPath | Should-Be (Join-Path $script:sproot 'tests/b.Tests.ps1')
            $run.TestPath | Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:wroot 'tests/b.Tests.ps1')))
            @($run.MutateFiles) -join ',' | Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:wroot 'src/b.ps1')))
            $run.SandboxRoot | Should-Be $script:wroot
            $run.Coverage | Should-BeTrue
            $run.Location | Should-Be ((Get-Item -LiteralPath $TestDrive).FullName)
            Should-Invoke Get-PSMutationWarmShell -Exactly 1 -ParameterFilter { $WorkerId -eq 1 -and $Process }
        }
        finally { $job.Shell.Dispose() }
    }

    It 'has a worker load the two files of this module that a baseline run calls into' {
        @(foreach ($s in $script:PSMutationBaselineSource) { Split-Path -Leaf $s }) -join ',' |
            Should-Be 'PSMutation.Runner.ps1,PSMutation.Pester.ps1'
        foreach ($s in $script:PSMutationBaselineSource) { Test-Path -LiteralPath $s | Should-BeTrue }
    }
}

Describe 'Get-PSMutationVerdict' {
    It 'reports Survived only when the suite still fully passes' {
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() })).Status |
            Should-Be 'Survived'
    }

    It 'reports RuntimeError, with no killers, for a pass over no test at all (#251)' {
        # A mutant that ended the tests' discovery: nothing looked at it, so it neither survived
        # nor was killed.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 0; Killers = @('x') })
        $v.Status | Should-Be 'RuntimeError'
        @($v.Killers).Count | Should-Be 0
    }

    It 'still reports Killed for a failing run, whatever its count' {
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Ran = 0; Killers = @() })).Status | Should-Be 'Killed'
    }

    It 'reports TimedOut apart from Killed, because a hang is not evidence' {
        # The bounded runner has always distinguished this; the verdict was discarded one
        # line later, so a suite that was merely too slow scored kills it never earned.
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @() })).Status |
            Should-Be 'TimedOut'
    }

    It 'reports Killed for any outcome that is not a clean pass' {
        # Anything but Passed is a kill, which is why an outcome that means "we could
        # not tell" must never reach here -- see Receive-PSMutationJob.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @('a test'); FailedFile = @('tests/a.Tests.ps1') })
        $v.Status | Should-Be 'Killed'
        $v.Killers | Should-BeCollection @('a test')
        $v.KillerFile | Should-BeCollection @('tests/a.Tests.ps1')
    }

    It 'carries an EMPTY killer list for a survivor and a timeout, never none' {
        # "Nothing killed it" and "we did not look" must not be the same value, and they differ
        # most at exactly these two verdicts.
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @('x') })).Killers).Count | Should-Be 0
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @('x') })).Killers).Count | Should-Be 0
    }

    It 'reports Killed, naming no test, for a mutant that ended its worker process (#256)' {
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() })
        $v.Status | Should-Be 'Killed'
        @($v.Killers).Count | Should-Be 0
        @($v.KillerPath | Where-Object { $_ }).Count | Should-Be 0
    }

    It 'carries what Pester reported on a kill that no test made (#329)' {
        # A failed AfterAll, or a TestDrive Pester could not remove, fails no test. Without the error
        # the report cannot tell such a kill from a kill by a test.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('d: teardown failed') })
        "$($v.Status)|$($v.Errors -join '|')" | Should-Be 'Killed|d: teardown failed'
    }

    It 'leaves the errors out beside a failed test' {
        # Pester 6.1.0 replaces the error of a failed BeforeAll, which fails its tests, with the text
        # of its own guard for break and continue. Beside a failed test, the error misleads.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @('a test'); Errors = @('d: guard text') })
        @($v.Errors).Count | Should-Be 0
    }

    It 'carries no error for a run that returned none' {
        # A crashed run, and a child of an older PSMutant, return no Errors at all.
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() })).Errors).Count | Should-Be 0
    }

    It 'refuses an outcome it does not model rather than scoring it' {
        # The collapse below is toward the FLATTERING answer: an unmodelled value would be
        # scored Killed, so a Pester that grew a third run-level state would report a perfect
        # score with no test failing and nothing to notice. A rename fails loudly at the
        # baseline; a widening does not, which is why the set is closed here.
        { Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Inconclusive'; Killers = @() }) } |
            Should-Throw -ExceptionMessage '*flatters the score*'
        # Asserted on the LAST fragment of the message, not the first. Breaking a `+` between
        # the fragments raises a conversion error that QUOTES its left operand, so a pattern
        # taken from an earlier fragment matches the mutant's own failure and the assertion
        # passes against a message that was never built.
    }
}

Describe 'Get-PSMutationOutsideTestError' {
    It 'gives the first line of each error, after the path of its block or the name of its file' {
        $lines = Get-PSMutationOutsideTestError -Errors @(
            [pscustomobject]@{ Where = 'Add-One'; Message = "teardown failed`nat <ScriptBlock>, a.Tests.ps1: line 9" }
            [pscustomobject]@{ Where = 'b.Tests.ps1'; Message = 'file teardown failed' }
        )
        ($lines -join '|') | Should-Be 'Add-One: teardown failed|b.Tests.ps1: file teardown failed'
    }

    It 'gives the error under the header of a failure of Pester''s own teardown' {
        # Measured on Pester 6.1.0 and 6.2.0: a TestDrive that Pester could not remove is
        # "Framework failed:", then the error, then the stack.
        $message = "Framework failed:`r`n  Result 2 - Error 1:MethodInvocationException: locked  `r`n`r`nat Remove-TestDrive"
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = 'a.Tests.ps1'; Message = $message }) |
            Should-Be 'a.Tests.ps1: Result 2 - Error 1:MethodInvocationException: locked'
    }

    It 'skips the blank lines before the error' {
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = 'd'; Message = "`n   `nfailed" }) | Should-Be 'd: failed'
    }

    It 'gives the line alone when the error names no block or file' {
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = ''; Message = 'failed' }) | Should-Be 'failed'
    }

    It 'leaves out an error with no line to show' {
        $lines = @(Get-PSMutationOutsideTestError -Errors @(
                [pscustomobject]@{ Where = 'd'; Message = "Framework failed:`n " }
                [pscustomobject]@{ Where = 'e'; Message = 'second' }
            ))
        ($lines -join '|') | Should-Be 'e: second'
    }

    It 'gives nothing for a run that returned no errors' {
        # A child of an older PSMutant, or a stub, returns no Errors at all.
        @(Get-PSMutationOutsideTestError -Errors $null).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationKillerReason' {
    It 'gives each failed test with the first line of its error that is not blank, in the order of the run' {
        # The worker refusal reads as the baseline refusal does. A CRLF message would otherwise keep a
        # carriage return in the middle of the one line of the refusal.
        $lines = Get-PSMutationKillerReason -KillerError @(
            [pscustomobject]@{ Name = 'B.second'; Message = "`r`n   `r`n  Expected 1, but got 2.  `r`nat <ScriptBlock>" }
            [pscustomobject]@{ Name = 'A.first'; Message = 'locked' }
        )
        ($lines -join '|') | Should-Be 'B.second -- Expected 1, but got 2.|A.first -- locked'
    }

    It 'gives the name alone when the error has no line to show' {
        # "A.one -- " would read as a reason that was lost.
        $lines = Get-PSMutationKillerReason -KillerError @(
            [pscustomobject]@{ Name = 'A.empty'; Message = '' }
            [pscustomobject]@{ Name = 'A.blank'; Message = "  `n " }
            [pscustomobject]@{ Name = 'A.null'; Message = $null }
        )
        ($lines -join '|') | Should-Be 'A.empty|A.blank|A.null'
    }

    It 'gives nothing for a run that returned no failed test' {
        # A stub returns no KillerError at all.
        @(Get-PSMutationKillerReason -KillerError $null).Count | Should-Be 0
    }
}

Describe 'New-PSMutationResultRow' {
    BeforeAll {
        $script:rowCandidate = [pscustomobject]@{ Id = 3; Function = 'F'; Line = 2; Operator = 'BinaryOperator'; Description = '-gt -> -le' }
    }

    It 'adds KilledByError, as a list, to a kill that no test made (#329)' {
        $row = New-PSMutationResultRow -Candidate $script:rowCandidate -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @(); Errors = @('d: teardown failed') })
        ($row.PSObject.Properties.Name -join ',') | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy,KilledByError'
        Should-BeTrue -Actual ($row.KilledByError -is [object[]])
        ($row.KilledByError -join '|') | Should-Be 'd: teardown failed'
    }

    It 'keeps the shape of every other row' {
        # On every row the field would widen the published shape for the few rows that need it.
        $row = New-PSMutationResultRow -Candidate $script:rowCandidate -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @('t'); Errors = @() })
        ($row.PSObject.Properties.Name -join ',') | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy'
    }
}

Describe 'one mutant, started and completed' {
    BeforeEach {
        $script:target = Join-Path $TestDrive 'mutable.ps1'
        $script:before = "function Get-Thing { return 1 }`n"
        [System.IO.File]::WriteAllText($script:target, $script:before)
        $script:candidate = [pscustomobject]@{ File = $script:target }
        $script:stub = [pscustomobject]@{
            WorkerId = 0; Shell = $null; Async = $null
            Candidate = $script:candidate; Source = $script:candidate; Index = 0
            OriginalContent = $script:before
            Clock = [pscustomobject]@{ Elapsed = [timespan]::Zero }
        }
    }

    It 'writes the mutant into the file, and puts it back when the job is collected' {
        # The restore is what lets the next mutant on this worker start from clean source. Miss
        # it and every later mutant is evaluated against an accumulating pile of earlier ones.
        # Split across the pair now, so both halves are asserted where they happen.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }' }

        $job = Start-PSMutantEvaluation -Candidate $script:candidate -Source $script:candidate -Index 0 `
            -MutatedContent 'MUTATED' -OriginalContent $script:before -CoveringTests @('t.Tests.ps1') -WorkerId 0 -SandboxRoot $TestDrive
        [System.IO.File]::ReadAllText($script:target) | Should-Be 'MUTATED'

        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        (Complete-PSMutantEvaluation -Job $job).Status | Should-Be 'Survived'
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'restores the file even when the covering run throws' {
        # A child that cannot be evaluated throws rather than scoring a kill, so the restore has
        # to survive that path too -- otherwise one broken mutant leaves the sandbox corrupted
        # for every mutant after it.
        [System.IO.File]::WriteAllText($script:target, 'MUTATED')
        Mock Receive-PSMutationJob { throw 'child exploded' }
        { Complete-PSMutantEvaluation -Job $script:stub } | Should-Throw
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'collects an EXPIRED job by stopping it, not by asking it for a verdict' {
        # The scheduler decides which of the two happened, because only it knows what else is in
        # flight. Asking here would mean a second clock reading and a second answer to a question
        # already settled -- and a job that is still running has no verdict to end-invoke for.
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = 'TimedOut'; Killers = @() } }
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        (Complete-PSMutantEvaluation -Job $script:stub -Expired).Status | Should-Be 'TimedOut'
        Should-Invoke Stop-PSMutationJob -Exactly 1
    }

    It 'collects a job whose worker died by ending the worker, scores it Killed, and restores the file (#256)' {
        [System.IO.File]::WriteAllText($script:target, 'MUTATED')
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome; Killers = @() } }
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        (Complete-PSMutantEvaluation -Job $script:stub -Crashed).Status | Should-Be 'Killed'
        Should-Invoke Stop-PSMutationJob -Exactly 1 -ParameterFilter { $Outcome -eq 'Crashed' }
        [System.IO.File]::ReadAllText($script:target) | Should-Be $script:before
    }

    It 'stops a job as TimedOut unless told its worker died, and ends that worker either way (#256)' {
        Mock Stop-PSMutationWarmRunspace { }
        (Stop-PSMutationJob -Job ([pscustomobject]@{ WorkerId = 3 })).Result | Should-Be 'TimedOut'
        (Stop-PSMutationJob -Job ([pscustomobject]@{ WorkerId = 3 }) -Outcome Crashed).Result | Should-Be 'Crashed'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 2 -ParameterFilter { $WorkerId -eq 3 }
    }
}

Describe 'a proof or a first pass whose worker died (#256)' {
    It 'proves nothing from a crashed proof, and ends its worker' {
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome; Killers = @() } }
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        $ctx = [pscustomobject]@{ Killers = (New-PSMutationKillerMemory) }
        Complete-PSMutationProofJob -Job ([pscustomobject]@{ WorkerId = 0; Proof = @('D.a') }) -State 'Crashed' -Context $ctx
        $ctx.Killers.Proven.Count | Should-Be 0
        Should-Invoke Stop-PSMutationJob -Exactly 1
    }

    It 'collects a finished mutant as crashed only when it crashed' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1; Operator = 'BinaryOperator'; Description = 'x'
            File = (Join-Path ([System.IO.Path]::GetTempPath()) 'a.ps1') }
        $null = Get-PSMutationFinishedMutant -Job (StubJob -Source $cand) -State 'Crashed' -SandboxRoot ([System.IO.Path]::GetTempPath())
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Crashed -and -not $Expired }
    }
}

Describe "a worker's child runspace" {
    # Get-PSMutationPesterPath is NOT mocked here. The runspace is warmed once per worker and
    # reused, and warming it means really importing Pester -- so a fake path would break the
    # import rather than being ignored the way it was when the child script carried it.
    BeforeAll {
        $script:childCand = [pscustomobject]@{ File = (Join-Path $TestDrive 'child.ps1') }
        Set-Content -LiteralPath $script:childCand.File -Value 'x'

        # Defined in BeforeAll, not beside it. A bare `function` inside a Describe is declared
        # during DISCOVERY and is gone by the time a test runs, so every test here failed with
        # "not recognized" while the file read perfectly well.
        function Invoke-ChildForTest {
            param([int]$TimeoutSeconds = 10)
            $job = Start-PSMutantEvaluation -Candidate $script:childCand -Source $script:childCand -Index 0 `
                -MutatedContent 'x' -OriginalContent 'x' -CoveringTests @('t.Tests.ps1') -WorkerId 0 -SandboxRoot $TestDrive
            $done = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds($TimeoutSeconds))
            return $done ? (Receive-PSMutationJob -Job $job) : (Stop-PSMutationJob -Job $job)
        }
    }

    It 'hands back the verdict the child produced' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 4; Killers = @() }' }
        $r = Invoke-ChildForTest
        $r.Result | Should-Be 'Passed'
        # And how many tests it ran, which is what tells a pass from a pass over nothing (#251).
        $r.Ran | Should-Be 4
    }

    It 'fails loudly when the child returns no verdict, and says what the child said' {
        # A child that returned nothing proved nothing, but the verdict reader takes
        # anything-but-Passed as a kill -- so silence used to score as a caught fault.
        # That is how the Pester version collision produced a fake 100%.
        #
        # Both halves of the message are asserted deliberately. Matching only the
        # literal prefix is not discriminating: if the concatenation breaks, the
        # resulting conversion error QUOTES the prefix, so a prefix-only pattern still
        # matches and the diagnosis is silently lost.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Write-Error "child said no"' }
        { Invoke-ChildForTest } | Should-Throw -ExceptionMessage '*produced no result*child said no*'
    }

    It 'takes the LAST thing the child emitted as the verdict' {
        # A covering test file can write its own output before Pester's result -- a
        # stray Write-Output, a warning surfacing as an object. Only the final value is
        # the verdict; carrying any of the noise with it stops the string ever matching
        # 'Passed', which silently turns every survivor into a kill.
        # TWO records, not noise-then-record. Since the child began returning an object, taking
        # more than the last one no longer concatenates into an unusable string -- PowerShell
        # enumerates .Result across the collection and the first value can still look like a
        # verdict. Two records with DIFFERENT verdicts is what distinguishes "last" from "any":
        # take both and the outcome is 'Failed Passed', which no known outcome matches.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Killers = @() }; [pscustomobject]@{ Result = "Passed"; Killers = @() }' }
        (Invoke-ChildForTest).Result | Should-Be 'Passed'
    }

    It 'cuts off a child that overruns and reports TimedOut' {
        # The real non-terminating case is proven in tests/Mutant.Tests.ps1. Here the
        # child merely sleeps, so the deadline is reached in seconds rather than by
        # spinning a mutated loop -- same branch, a fraction of the wall clock.
        #
        # ONE second, not two, and the second matters more than it looks. This file is the
        # covering suite for src/PSMutation.Runner.ps1, so every one of that file's mutants
        # re-runs this test and waits out the deadline.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outcome = (Invoke-ChildForTest -TimeoutSeconds 1).Result
        $sw.Stop()

        $outcome | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20   # cut off, not waited out
    }

    It 'cuts off a child stuck in a BLOCKING .NET call without waiting for the call (#250)' {
        # Start-Sleep above is a cmdlet, which a stop interrupts. Thread.Sleep is not: a synchronous
        # Stop() waited the whole call out, and every other worker waited with it.
        # Sized to stay cheap -- this file covers Runner.ps1, so every one of its mutants that gets
        # here pays for it. A 4s sleep with a 1s budget: a waiting stop returns after 4s, a
        # non-waiting one after the budget plus the warm-up. The parked runspace is NOT waited out:
        # it finishes its sleep in the background and is disposed by a later sweep, which is the
        # behaviour under test, and waiting here cost 9s of every run of this file.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [System.Threading.Thread]::Sleep(4000)' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outcome = (Invoke-ChildForTest -TimeoutSeconds 1).Result
        $sw.Stop()
        $outcome | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 3.5
    }

    It 'discards the worker whose child it had to stop' {
        # Stop() leaves a runspace unusable, so handing it to the next mutant would fail every
        # one of them -- and anything-but-Passed is a kill, so the run would report a perfect
        # score after the first timeout.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }
        $null = Invoke-ChildForTest -TimeoutSeconds 1
        $script:PSMutationWarmShell.ContainsKey(0) | Should-BeFalse
    }
}

Describe 'the baseline coverage XML' {
    It 'points Pester at the sandbox, not at shared temp' {
        # It used to be "psmut-coverage-$PID.xml" in temp, and nothing ever deleted it: the startup
        # sweep matched DIRECTORIES named psmut-sandbox-*, so it could not match this file by
        # construction, and they accumulated for the life of the machine -- 67 of them on the box
        # this was found on. Inside the sandbox it is removed by the cleanup that already exists.
        #
        # Pester is MOCKED, as everywhere else in this Describe. The first draft of this
        # test let the real one run, and -TestPath @('tests') is the whole suite -- which contains
        # EndToEnd.Tests.ps1, which starts real mutation runs of its own. The suite went from 33
        # seconds to not finishing.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.CodeCoverage.OutputPath.Value -eq (Join-Path $script:coverageDir 'coverage.xml')
        }
    }

    It 'no longer names the file after the process, anywhere' {
        # The other half. Asserting only where it DOES point would pass just as well if the path
        # were built from both -- and the whole complaint is the temp-shaped name.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() } }
        }

        Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir | Out-Null

        Should-Invoke Invoke-PSMutationIsolatedPester -Exactly 1 -ParameterFilter {
            $Configuration.CodeCoverage.OutputPath.Value -notlike '*psmut-coverage-*'
        }
    }
}

Describe 'Invoke-PSMutationBaseline, on a red suite' {
    It 'carries the first line of each failure, without a stray carriage return' {
        # Two claims on one fixture, because the line does two things. A Pester message is an
        # expectation, then the actual, then a stack -- index 1 would report "at <ScriptBlock>"
        # as the reason, which is a fact about nothing.
        #
        # And the fixture uses CRLF on purpose: splitting on "`n" alone leaves the carriage
        # return on the end of the first line, which then travels into the exception the gate
        # throws and prints as a stray break in the middle of its one line of output.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Recheck.annotates under a CI'
                        ErrorRecord  = [pscustomobject]@{
                            Exception = [pscustomobject]@{
                                Message = "Expected 1 call, but was 0.`r`nat <ScriptBlock>, Recheck.Tests.ps1:389"
                            }
                        }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.Passed | Should-BeFalse
        @($r.FailedTest).Count | Should-Be 1
        $r.FailedTest[0] | Should-Be 'Recheck.annotates under a CI -- Expected 1 call, but was 0.'
    }

    It 'skips a LEADING BLANK line rather than reporting an empty reason' {
        # A Pester message can begin with a blank line -- it does on the CI runners and did not on
        # the machine the original was written on, so the first form of this took index 0 and the
        # gate printed "Failed: Some.Test -- ." on CI only.
        #
        # That empty reason is the bare test name this field exists to improve on: a -Quiet gate
        # prints one line, and a name with no reason sends the reader to reproduce a failure that
        # is not happening on their machine. Found by an end-to-end test going red on both legs.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Get-Sign.is pos'
                        ErrorRecord  = [pscustomobject]@{
                            Exception = [pscustomobject]@{
                                Message = "`r`n   `r`nThe term 'Get-Sign' is not recognized.`r`nat <ScriptBlock>, calc.Tests.ps1:2"
                            }
                        }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be "Get-Sign.is pos -- The term 'Get-Sign' is not recognized."
    }

    It 'reports a message that is ONE line, blank-padded, as just that line' {
        # The commonest real shape, and the one no other fixture here has: exactly one non-empty
        # line. The two-line fixtures above cannot distinguish `-gt 0` from `-gt 1` -- both take
        # index 0 when there are two -- so the boundary was unpinned and the mutation gate found
        # it. With one line and `-gt 1`, the guard falls through to the whole raw message, blank
        # padding and all.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Solo.Test'
                        ErrorRecord  = [pscustomobject]@{ Exception = [pscustomobject]@{ Message = "`r`nonly this line`r`n" } }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Solo.Test -- only this line'
    }

    It 'names the test ALONE when there is no reason to give' {
        # A dangling "Some.Test -- " reads as a reason that was lost; the bare name reads as one
        # that never existed, which is the truth. This happens for real: when a BeforeAll dies
        # under ErrorActionPreference = Stop -- which is how CI runs the suite and how a developer
        # machine usually does not -- Pester marks every test in the block Failed and attaches the
        # error to the CONTAINER, so the test carries no error record at all.
        #
        # The container's record is deliberately not reached for: it holds Pester's own
        # break/continue guard text, which says nothing about the consumer's failure.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{
                        ExpandedPath = 'Some.Test'
                        ErrorRecord  = [pscustomobject]@{ Exception = [pscustomobject]@{ Message = "`r`n  `r`n" } }
                    }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Some.Test'
    }

    It 'names the test alone when Pester attaches no error record at all' {
        # The shape that actually occurs, rather than the degenerate all-blank message above: an
        # EMPTY ErrorRecord collection. ErrorRecord is a List, and reading .Exception.Message off
        # the list works only by member enumeration -- which yields the inner value for one element
        # and nothing for zero or many. That is why this is read as a collection.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'Blocked.Test'; ErrorRecord = @() }
                )
            }
        }

        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir

        $r.FailedTest[0] | Should-Be 'Blocked.Test'
        $r.Unexplained | Should-Be 1
    }

    It 'counts only the failures that came back with nothing to say' {
        # One of each, so a count that included every failure, or none, is wrong here. The blank
        # message is the second shape of "nothing": an error record whose text is only whitespace.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{
                Result       = 'Failed'
                CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }
                Failed       = @(
                    [pscustomobject]@{ ExpandedPath = 'Blocked.Test'; ErrorRecord = @() }
                    [pscustomobject]@{ ExpandedPath = 'Blank.Test'
                        ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = " `r`n " } }) }
                    [pscustomobject]@{ ExpandedPath = 'Said.Test'
                        ErrorRecord = @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = 'Expected 1, got 2' } }) }
                )
            }
        }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        $r.Unexplained | Should-Be 2
    }

    It 'counts no unexplained failure on a green run' {
        # Failed is null when nothing failed. A pipeline over it runs once with $null and would
        # count a phantom failure -- harmless today, because the guard reads it only when the run
        # is red, and exactly the kind of harmless that stops being so.
        Mock Invoke-PSMutationIsolatedPester {
            [pscustomobject]@{ Result = 'Passed'; CodeCoverage = [pscustomobject]@{ CommandsExecuted = @() }; Failed = $null }
        }
        $r = Invoke-PSMutationBaseline -TestPath @('t.Tests.ps1') -MutateFiles @($script:fixture) -SandboxRoot $script:coverageDir
        $r.Unexplained | Should-Be 0
    }
}

Describe 'Get-PSMutationFailedTestReason' {
    BeforeAll {
        function Rec([string]$Message) { [pscustomobject]@{ Exception = [pscustomobject]@{ Message = $Message } } }
    }

    It 'gives the first non-blank line of the first record, trimmed' {
        $t = [pscustomobject]@{ ErrorRecord = @((Rec "`r`n  Expected 1, got 2  `r`nat <ScriptBlock>")) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be 'Expected 1, got 2'
    }

    It 'takes the FIRST record of several, not a later one' {
        $t = [pscustomobject]@{ ErrorRecord = @((Rec 'first'), (Rec 'second')) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be 'first'
    }

    It 'does not fall through to a later record when the first one is blank' {
        # The first record is the reason; a later one is usually cascade from it, and promoting it
        # would name a consequence as the cause.
        $t = [pscustomobject]@{ ErrorRecord = @((Rec " `r`n "), (Rec 'cascade')) }
        Get-PSMutationFailedTestReason -Test $t | Should-Be ''
    }

    It 'answers empty for a test with no record, under StrictMode' {
        # The BeforeAll-died case. Indexing an empty collection throws under StrictMode, so this is
        # the shape the function must walk rather than index.
        $r = & {
            Set-StrictMode -Version Latest
            Get-PSMutationFailedTestReason -Test ([pscustomobject]@{ ErrorRecord = @() })
        }
        $r | Should-Be ''
    }
}

Describe 'Assert-PSMutationBaselineGreen' {
    It 'refuses to mutate against a red suite' {
        # The most misleading result this tool could produce: against a failing
        # suite every mutant "dies" for the reason the suite was already red, and
        # the run reports a perfect score.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false }) } |
            Should-Throw -ExceptionMessage '*Baseline suite is not green*'
    }
    It 'lets a green baseline through' {
        # A guard that lets the run continue emits nothing at all. Calling it directly
        # covers the refusal case too: an exception here fails the test on its own,
        # which is why v6 offers no "does not throw" assertion to wrap it in.
        Should-BeNull -Actual (Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $true }))
    }

    It 'names the tests that failed' {
        # The gate that reports a red baseline runs -Quiet, so the whole run prints one line.
        # "Not green" without a name sends the reader to reproduce a failure that, by
        # definition, is not happening on the machine they are standing on -- which is exactly
        # what it cost when this message had no detail.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Output.annotates a survivor', 'Recheck.still surviving')
                }) } | Should-Throw -ExceptionMessage '*Failed: Output.annotates a survivor; Recheck.still surviving.*'
    }

    It 'caps the list and says how many it left out' {
        # A wholly broken suite would otherwise paste hundreds of names into one exception and
        # bury the first, which is the one most likely to explain the rest.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @(1..14 | ForEach-Object { "T$_" })
                }) } | Should-Throw -ExceptionMessage '*T10 (and 4 more).*'
    }

    It 'names a single failure rather than losing it' {
        # Exactly ONE. The guard reads `-gt 0`, and as `-gt 1` a lone failure loses its name
        # while the run still fails -- putting the reader back to reproducing something they
        # cannot see, which is the whole cost this message exists to remove. Two names or more
        # pass under either reading, so only a fixture of one discriminates.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Only.one -- Expected 1, got 0')
                }) } | Should-Throw -ExceptionMessage '*Failed: Only.one -- Expected 1, got 0.*'
    }

    It 'says where to look when NO failure carried a reason' {
        # Anchored at the refusal's first word and running through the hint, so the hint is shown
        # to be part of THIS message rather than matched somewhere inside a quoted one.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.One', 'Blocked.Two'); Unexplained = 2
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: Blocked.One; Blocked.Two. None of them carried an error.*Install-Module Pester*-Force.'
    }

    It 'gives the hint for a single unexplained failure too' {
        # Exactly one, so a guard that wanted "more than one" before speaking is caught: a single
        # dead BeforeAll in a one-test file is the commonest way to land here.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.Only'); Unexplained = 1
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: Blocked.Only. None of them carried an error.*'
    }

    It 'gives no hint when any failure did carry a reason' {
        # One failure explained itself, so the reader has somewhere to start and the hint would
        # send them away from it.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('Blocked.One', 'Said.Two -- Expected 1'); Unexplained = 1
                })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*Failed: Blocked.One; Said.Two -- Expected 1.'
        $message | Should-NotBeLikeString '*None of them*'
    }

    It 'says that each test file runs on its own when there were several' {
        # Two, the fewest that can depend on each other. Such a suite is green in the consumer's CI,
        # so without this the refusal reads as wrong.
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('B.two -- Expected 1'); TestFiles = 2
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: B.two -- Expected 1. Each test file runs on its own here, so one that passes only after another file has run fails. Run the file alone to check.'
    }

    It 'does not say so for a single test file' {
        { Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @('B.two -- Expected 1'); TestFiles = 1
                }) } | Should-Throw -ExceptionMessage 'Baseline suite is not green*Failed: B.two -- Expected 1.'
    }

    It 'gives no hint when it has no names at all' {
        # Zero of zero is "every failure unexplained" by arithmetic and by nothing else: there is
        # no failure to explain, and a hint about failures that were never named reads as noise.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @(); Unexplained = 0 })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-NotBeLikeString '*None of them*'
    }

    It 'says nothing about names it does not have' {
        # The refusal is the point and the names are a courtesy -- but a courtesy that fires on
        # an empty list reads " Failed: ." which is worse than silence. Asserted as an ABSENCE,
        # because a message that merely still contains the refusal passes either way.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{ Passed = $false; FailedTest = @() })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*fix the tests before mutating*'
        $message | Should-NotBeLikeString '*Failed:*'
    }

    It 'claims no remainder when it showed every name' {
        # Exactly ten, the cap itself. Read as at-or-over, the message ends "(and 0 more)" --
        # a remainder that does not exist, on the one input where the two readings differ.
        $message = $null
        try {
            Assert-PSMutationBaselineGreen -Baseline ([pscustomobject]@{
                    Passed = $false; FailedTest = @(1..10 | ForEach-Object { "T$_" })
                })
        }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*T10.*'
        $message | Should-NotBeLikeString '*more)*'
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

Describe 'the mutant row the report publishes' {
    It 'carries exactly the fields the report contract names' {
        # Built here, not by Write-PSMutationReport, which serialises whatever it is handed
        # -- so this is the only place the shape is really decided.
        #
        # It is a PROJECTION of the internal candidate: StartOffset, EndOffset, Original and
        # Mutated are deliberately absent. Widening it to project the whole candidate would
        # re-publish the undeclared nine-field object #48 just withdrew, through the report
        # instead of through an export.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cand = [pscustomobject]@{
            Id = 7; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
            Description = '-eq -> -ne'; StartOffset = 0; EndOffset = 1; Mutated = ' '
            Original = '-eq'
        }
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet

        # Function joined this list in #3, deliberately: an equivalence declaration keyed on
        # a line number goes stale whenever anything above the mutant is edited, so the row
        # carries the function it lives in. Widening the contract is what this assertion is
        # for -- it failed when the field was added, which is the pin working.
        @($r)[0].PSObject.Properties.Name |
            Should-BeCollection @('Id', 'Function', 'File', 'Line', 'Operator', 'Description', 'Status', 'KilledBy')
    }
}

Describe 'the mutate file is read once per FILE, not twice per mutant' {
    # It used to be read twice for every mutant: once in the loop to splice against, and again
    # inside Invoke-PSMutant to restore from -- the same unchanged bytes off disk twice, producing
    # two strings equal by construction. A file contributes MANY candidates (125 for the largest in
    # this repo's sibling), so that was per mutant, not per file.
    #
    # Asserted as a CONTRACT rather than by counting reads: [System.IO.File] is a .NET type and
    # cannot be mocked, and a wall-clock assertion could not tell 0.16 ms from noise on Linux --
    # issue #101 reports a far larger cost on Windows. What makes one read enough is that every
    # mutant is HANDED the original text instead of fetching it, and that is observable.
    It 'hands every mutant of a file the same original text, read by the loop' {
        $script:seenOriginals = @()
        Mock Start-PSMutantEvaluation { $script:seenOriginals += $OriginalContent; StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cands = 1..5 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = ''; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) -TestsByFile @{} -AllTests @('t.Tests.ps1') `
            -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet

        @($r).Count | Should-Be 5
        # Five mutants, five identical originals -- and each is the file's real text, so the loop
        # read it rather than passing something it happened to have.
        @($script:seenOriginals).Count | Should-Be 5
        $expected = [System.IO.File]::ReadAllText($script:fixture)
        @($script:seenOriginals | Sort-Object -Unique) | Should-BeCollection @($expected)
    }

    It 'splices every mutant against the ORIGINAL text even if the file changes mid-run' {
        # The half that makes the cache a CORRECTNESS property rather than a speed one, and the
        # only thing that tells a cached read from a repeated one -- re-reading returns the same
        # bytes and is invisible, which is exactly what the mutation gate reported.
        #
        # The scenario is a restore that did not happen: Invoke-PSMutant writes the mutant, runs,
        # and restores in a finally, but a process killed between the write and the restore leaves
        # the sandbox mutated. A loop that re-read the file would then splice the NEXT mutant onto
        # the previous one -- mutants stacking, and a score describing code that never existed.
        $original = [System.IO.File]::ReadAllText($script:fixture)
        $script:seenOriginals = @()
        $script:calls = 0
        Mock Start-PSMutantEvaluation {
            $script:calls++
            $script:seenOriginals += $OriginalContent
            # Corrupt the file behind the loop's back, once, after the first mutant.
            if ($script:calls -eq 1) { [System.IO.File]::WriteAllText($script:fixture, 'CORRUPTED') }
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId
        }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cands = 1..2 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = ''; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        try {
            $null = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) -TestsByFile @{} -AllTests @('t.Tests.ps1') `
                -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet
            # The second mutant must have been handed the original, not what was on disk by then.
            @($script:seenOriginals).Count | Should-Be 2
            $script:seenOriginals[1] | Should-Be $original
            $script:seenOriginals[1] | Should-NotBe 'CORRUPTED'
        }
        finally { [System.IO.File]::WriteAllText($script:fixture, $original) }
    }
}

Describe 'Get-PSMutationStalledFault' {
    It 'says nothing for a mutant that merely ran, or merely timed out' -ForEach @(
        @{ Seconds = 2; Why = 'an ordinary mutant' }
        @{ Seconds = 16; Why = 'one that hit its own timeout' }
        @{ Seconds = 50; Why = 'a slow one on a loaded machine' }
    ) {
        # The bound must not fire on a working run, or it is switched off within a week. A
        # timed-out mutant already costs its full budget plus discarding and rebuilding the
        # runspace, so the limit sits well clear of it.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $Seconds -TimeoutSeconds 15 -Index 3 -Total 9)
    }

    It 'reports a mutant whose wall clock says the bound did not fire' {
        # What an overnight hang looks like from inside: the child is given a budget and its
        # handle is waited on for exactly that, so a mutant far past it did not run slowly -- the
        # mechanism that should have stopped it never fired. The observed case was 875 minutes of
        # wall clock against 333 seconds of CPU.
        $f = Get-PSMutationStalledFault -MutantSeconds 52500 -TimeoutSeconds 15 -Index 3 -Total 9
        $f | Should-MatchString 'took 52500s against a per-mutant budget of 15s'
        # It must name the CAUSE, not just the number, or the reader is sent to tune a timeout.
        $f | Should-MatchString 'suspended or wedged'
    }

    It 'scales its limit with the budget rather than fixing a number' {
        # A repo with a slow suite has a large per-mutant budget, and a fixed limit would either
        # fire on its ordinary mutants or never fire on a fast repo's hang.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds 300 -TimeoutSeconds 120 -Index 1 -Total 2)
        Should-NotBeNull -Actual (Get-PSMutationStalledFault -MutantSeconds 300 -TimeoutSeconds 5 -Index 1 -Total 2)
    }
}

Describe 'the loop is bounded as a whole' {
    BeforeAll {
        $script:dCand = [pscustomobject]@{ Id = 1; File = (Join-Path $TestDrive 'd.ps1'); Line = 1
            Operator = 'BinaryOperator'; Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = ' '; Function = 'F' }
        Set-Content -LiteralPath $script:dCand.File -Value 'x'
    }

    It 'stops when the run passes its wall-clock budget, naming how far it got' {
        # Checked BETWEEN mutants, so it can never interrupt one mid-flight and leave a spliced
        # file behind. A deadline of 0 elapsed seconds fires on the first check.
        # 600ms a mutant against a 1s budget: the check after the first passes, the one after the
        # second does not. Three candidates so the throw is demonstrably mid-loop rather than
        # something that only happens once there is nothing left to do.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { Start-Sleep -Milliseconds 600; [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        { Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) `
                -Candidates @($script:dCand, $script:dCand, $script:dCand) -TestsByFile @{} -AllTests @('t.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $TestDrive -Quiet -DeadlineSeconds 1 } |
            Should-Throw -ExceptionMessage '*passed its wall-clock budget*'
    }

    It 'leaves the rows it finished in the caller''s sink, so a stopped run still has evidence' {
        # The whole point of stopping BETWEEN mutants rather than at the end. The orchestrator's
        # finally writes a partial report from this list, so a hang now says how far it got
        # instead of leaving the zero-byte report the observed case did.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { Start-Sleep -Milliseconds 600; [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $sink = [System.Collections.Generic.List[object]]::new()
        try {
            Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink $sink -Candidates @($script:dCand, $script:dCand, $script:dCand) `
                -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $TestDrive `
                -Quiet -DeadlineSeconds 1
        }
        catch {
            # Swallowed on purpose: the throw is asserted by the test above, and what THIS test
            # is about is what the sink holds afterwards. Re-throwing here would fail the test
            # for the behaviour it is checking.
            Write-Verbose "expected: $($_.Exception.Message)"
        }
        $sink.Count | Should-BeGreaterThan 0
    }

    It 'stops on a stalled mutant, and keeps what it finished' {
        # The detector is tested directly above; what this covers is the loop ACTING on it. It
        # is mocked rather than provoked because the real limit has a 30-second floor -- there so
        # an ordinary overrun cannot trip it -- and waiting that out would buy nothing this
        # assertion does not already say.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        Mock Get-PSMutationStalledFault { 'the handle never came back' }
        $sink = [System.Collections.Generic.List[object]]::new()
        { Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink $sink -Candidates @($script:dCand, $script:dCand) `
                -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $TestDrive `
                -Quiet -DeadlineSeconds 0 } | Should-Throw -ExceptionMessage '*handle never came back*'
        # Checked AFTER the first mutant, so the row it finished is already recorded -- which is
        # what lets the partial report say how far a hung run got.
        $sink.Count | Should-Be 1
    }

    It 'runs to completion when the budget is zero' {
        # Zero disables the bound, for a harness that already kills wedged jobs. Without this arm
        # a caller who does not want the bound would have to invent a number they do not care about.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates @($script:dCand, $script:dCand) -TestsByFile @{} -AllTests @('t.ps1') `
            -TimeoutSeconds 5 -SandboxRoot $TestDrive -Quiet -DeadlineSeconds 0
        $r.Count | Should-Be 2
    }
}

Describe 'the run bounds at their boundaries' {
    It 'treats a mutant exactly AT the stall limit as fine, and one second past it as stalled' -ForEach @(
        @{ Budget = 15; At = 60; Past = 61; Which = 'the four-times-budget arm' }
        @{ Budget = 5; At = 35; Past = 36; Which = 'the plus-thirty floor' }
    ) {
        # Two rows because the limit is a max() of two arms and only one wins at a time. With a
        # 15s budget the multiple wins (60 > 45); with a 5s budget the floor does (35 > 20). A
        # fixture on one arm cannot see the other change at all -- measured: every mutant of the
        # multiplier, the addend and the comparison survived tests that used only round numbers
        # far from either boundary.
        Should-BeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $At -TimeoutSeconds $Budget -Index 1 -Total 2) `
            -Because "exactly at the limit is not yet stalled, on $Which"
        Should-NotBeNull -Actual (Get-PSMutationStalledFault -MutantSeconds $Past -TimeoutSeconds $Budget -Index 1 -Total 2) `
            -Because "one second past it is, on $Which"
    }

    It 'treats elapsed exactly AT the run budget as fine, and past it as over' {
        # The reason this decision was extracted from the loop: elapsed wall-clock never lands
        # exactly on the budget, so inline nothing could tell -gt from -ge.
        Should-BeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 100 -DeadlineSeconds 100 -Index 1 -Total 2)
        Should-NotBeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 100.5 -DeadlineSeconds 100 -Index 1 -Total 2)
    }

    It 'never fires when the budget is zero or negative' {
        # Zero is "disabled". Without this arm a disabled budget would read as a budget of zero
        # seconds, which every run exceeds immediately.
        foreach ($d in 0, -1) {
            Should-BeNull -Actual (Get-PSMutationOverBudgetFault -ElapsedSeconds 9999 -DeadlineSeconds $d -Index 1 -Total 2)
        }
    }

    It 'says what to do about it, in the part of the message built last' {
        # Asserted against the LAST operand of the concatenation, not the first. PowerShell fails
        # a string subtraction by converting to Int32 and quotes the whole left operand back, so a
        # wildcard matching early text still passes for a message that was never built -- the trap
        # this repo has already paid for once.
        $f = Get-PSMutationOverBudgetFault -ElapsedSeconds 200 -DeadlineSeconds 100 -Index 7 -Total 9
        $f | Should-MatchString 'set it to 0 if something else already kills wedged runs'
        $f | Should-MatchString 'after 7 of 9'
    }
}

Describe 'the test files a mutant was killed by' {
    BeforeAll {
        $script:kfCand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1; Operator = 'BinaryOperator'; Description = 'x' }
    }

    It 'carries them on a killed row, as an array even for one' {
        $row = New-PSMutationResultRow -Candidate $script:kfCand -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @('t'); KillerFile = @('tests/a.Tests.ps1') })
        Should-BeTrue -Actual ($row.KilledByFile -is [array])
        $row.KilledByFile -join '|' | Should-Be 'tests/a.Tests.ps1'
    }

    It 'leaves the field off a kill that no file can be named for' {
        # A worker process that died, through the verdict that a crashed run gets: it has no list of
        # files, and an empty name in place of one makes the whole report fail its schema.
        $row = New-PSMutationResultRow -Candidate $script:kfCand -DisplayFile 'src/a.ps1' `
            -Verdict (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() }))
        $row.Status | Should-Be 'Killed'
        $row.PSObject.Properties.Name -join ',' | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy'
    }
}

Describe 'Get-PSMutationTestWithoutKill' {
    BeforeAll {
        # Sandbox paths in, as the plan holds them. A fixture already in the report's spelling would
        # pass over a list that compares the two and so names every file.
        $script:wkRoot = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-wk-$([System.Guid]::NewGuid().ToString('N'))"
        function script:WkPath([string[]]$Name) { foreach ($n in $Name) { Join-Path $script:wkRoot $n } }
        function script:WkRow($File, $Status, $By) {
            $row = [pscustomobject]@{ File = $File; Status = $Status }
            if ($By) { $row | Add-Member -NotePropertyName KilledByFile -NotePropertyValue @($By) }
            return $row
        }
        function script:WkList($Rows) {
            # a.ps1 is covered by a and shared, b.ps1 by b and shared, and c.ps1 has no tests entry.
            $byFile = @{
                (script:WkPath 'src/a.ps1') = @(script:WkPath 'tests/a.Tests.ps1', 'tests/shared.Tests.ps1')
                (script:WkPath 'src/b.ps1') = @(script:WkPath 'tests/b.Tests.ps1', 'tests/shared.Tests.ps1')
            }
            $all = @(script:WkPath 'tests/a.Tests.ps1', 'tests/shared.Tests.ps1', 'tests/b.Tests.ps1', 'tests/shared.Tests.ps1')
            $list = Get-PSMutationTestWithoutKill -Results @($Rows) -TestsByFile $byFile -AllTests $all -SandboxRoot $script:wkRoot
            return $list -join '|'
        }
    }

    It 'names the mapped files that killed nothing, once each and by their repo-relative paths' {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'tests/a.Tests.ps1') | Should-Be 'tests/shared.Tests.ps1|tests/b.Tests.ps1'
    }

    It 'names none when every file killed something, as an array and not as nothing' {
        $rows = @((script:WkRow -File 'src/a.ps1' -Status 'Killed' -By @('tests/a.Tests.ps1', 'tests/shared.Tests.ps1')), (script:WkRow -File 'src/b.ps1' -Status 'Killed' -By 'tests/b.Tests.ps1'))
        script:WkList $rows | Should-Be ''
        $none = Get-PSMutationTestWithoutKill -Results @() -TestsByFile @{} -AllTests @() -SandboxRoot $script:wkRoot
        Should-BeTrue -Actual ($none -is [array])
    }

    It 'names a file whose mutants <Status>, because that is no kill' -ForEach @(
        @{ Status = 'Survived' }
        @{ Status = 'RuntimeError' }
    ) {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status $Status) | Should-Be 'tests/a.Tests.ps1|tests/shared.Tests.ps1|tests/b.Tests.ps1'
    }

    It 'leaves off every file that covers a mutant killed by none in particular: <Case>' -ForEach @(
        @{ Case = 'a timeout'; Status = 'TimedOut'; By = $null }
        @{ Case = 'a worker process that died'; Status = 'Killed'; By = $null }
        @{ Case = 'a file that is not mapped'; Status = 'Killed'; By = 'elsewhere/a.Tests.ps1' }
    ) {
        # Any of them may have done it, and a reader deletes what this list names. b.Tests.ps1 does
        # not cover the mutant, so it stays: one timeout does not empty the list.
        script:WkList (script:WkRow -File 'src/a.ps1' -Status $Status -By $By) | Should-Be 'tests/b.Tests.ps1'
    }

    It 'leaves off every file when such a mutant is in a file with no tests entry' {
        script:WkList (script:WkRow -File 'src/c.ps1' -Status 'TimedOut') | Should-Be ''
    }

    It 'leaves off a mapped directory when a file in it killed, and only that directory' {
        # KilledByFile names the file. 'tests/un' is a prefix of the killer's path and not its
        # directory, and 'tests/unit/' is the directory with the slash a config may end it in.
        $all = @(script:WkPath 'tests/unit/', 'tests/un', 'tests/other')
        $list = Get-PSMutationTestWithoutKill -Results @(script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'tests/unit/a.Tests.ps1') `
            -TestsByFile @{} -AllTests $all -SandboxRoot $script:wkRoot
        $list -join '|' | Should-Be 'tests/un|tests/other'
    }

    It 'matches a file whose casing differs from the config''s' {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'Tests/A.Tests.ps1') | Should-Be 'tests/shared.Tests.ps1|tests/b.Tests.ps1'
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

Describe 'Get-PSMutationRunBaseline' {
    BeforeAll {
        $script:plan = @{ AllTests = @('t.Tests.ps1'); Mutate = @('a.ps1') }
    }

    It 'reports no time taken and no coverage when it did not measure' {
        # Asserted DIRECTLY, which is the reason this is a function at all. The zeros reach the
        # timeout through Get-PSMutationTimeout, where the floor swallows any small value -- so
        # a mutant turning 0.0 into 1.0 produces the identical budget and would survive every
        # test that only looks at the run.
        $b = Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 0 -Subtrees @('tests')
        $b.DurationSeconds | Should-Be 0
        $b.WallSeconds | Should-Be 0
        $b.CoveredLines.Count | Should-Be 0
    }

    It 'carries no Passed flag when it did not measure' {
        # The one thing a skipped baseline did not establish. Fabricating a green verdict here
        # is the "a number nobody measured, reported as one" failure this module exists to catch.
        $b = Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 0 -Subtrees @('tests')
        # The exact field list, not an absence: an absence certifies whatever the code happens
        # to return, and would still pass if the function stopped returning anything at all.
        @($b.PSObject.Properties.Name) | Should-BeCollection @('DurationSeconds', 'WallSeconds', 'CoveredLines')
    }

    It 'measures, and refuses a red suite, when asked to' {
        Mock Invoke-PSMutationBaseline { @{ Passed = $false; DurationSeconds = 3.0; CoveredLines = @{} } }
        { Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 0 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1
    }

    It 'returns the measured baseline when the suite is green' {
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 7.5; CoveredLines = @{ 'a.ps1' = @(1) } } }
        $b = Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 0 -Subtrees @('tests') -Measure -Quiet
        $b.DurationSeconds | Should-Be 7.5
        $b.CoveredLines.Count | Should-Be 1
    }

    It 'makes no worker copy when it does not measure' {
        Mock New-PSMutationWorkerSandbox { throw 'a baseline that does not run made a sandbox copy' }
        $b = Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 3 -Subtrees @('tests')
        $b.DurationSeconds | Should-Be 0
    }

    It 'runs the baseline over the worker copies it was asked for, and removes them afterwards' {
        # The copies of the baseline are its own. Two test files that ran side by side in one tree
        # could meet in a file they both write, and a run that fails for that is not one the
        # consumer's CI ever shows.
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1', 'copy2') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $true; DurationSeconds = 1.0; CoveredLines = @{} } }
        Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 2 -Subtrees 'src', 'tests' -Measure -Quiet | Out-Null
        Should-Invoke New-PSMutationWorkerSandbox -Exactly 1 -ParameterFilter {
            $Count -eq 2 -and $SandboxRoot -eq $script:coverageDir -and ($Subtrees -join ',') -eq 'src,tests'
        }
        Should-Invoke Invoke-PSMutationBaseline -Exactly 1 -ParameterFilter { ($WorkerRoot -join ',') -eq 'copy1,copy2' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy2' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 2
    }

    It 'removes its worker copies when the baseline is red' {
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { @{ Passed = $false; DurationSeconds = 1.0; CoveredLines = @{}; FailedTest = @('T') } }
        { Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 1 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw -ExceptionMessage 'Baseline suite is not green*'
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
    }

    It 'removes its worker copies when the baseline throws' {
        Mock New-PSMutationWorkerSandbox { , [string[]]@('copy1') }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationBaseline { throw 'a worker process ended' }
        { Get-PSMutationRunBaseline -Plan $script:plan -SandboxRoot $script:coverageDir -Copies 1 -Subtrees @('tests') -Measure -Quiet } |
            Should-Throw -ExceptionMessage 'a worker process ended'
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
    }
}


Describe 'the worker pool the loop is given' {
    It 'spreads mutants across every worker, each in its OWN sandbox' {
        # The isolation the whole feature rests on. Two workers writing the same file would
        # splice one mutant over another and score both against source neither chose -- and the
        # TESTS are re-rooted too, which is the half that is easy to forget: a worker running the
        # primary sandbox's test files would dot-source unmutated source and every mutant would
        # survive.
        $root = [System.IO.Path]::GetTempPath()
        $script:seenWorkers = @()
        $script:seenFiles = @()
        $script:seenSuites = @()
        $script:seenProcess = @()
        Mock Start-PSMutantEvaluation {
            $script:seenProcess += [bool]$Process
            $script:seenWorkers += $WorkerId
            $script:seenFiles += $Candidate.File
            $script:seenSuites += $CoveringTests[0]
            StubJob -Source $Source -Index $Index -WorkerId $WorkerId
        }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cands = 1..3 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = 'F'; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $w1 = Join-Path $root 'psmut-w1'
        $w2 = Join-Path $root 'psmut-w2'

        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) `
            -TestsByFile @{} -AllTests @((Join-Path $root 'all.Tests.ps1')) -TimeoutSeconds 5 `
            -SandboxRoot $root -WorkerSandbox @($w1, $w2) -Quiet

        @($r).Count | Should-Be 3
        @($script:seenWorkers | Sort-Object) | Should-BeCollection @(0, 1, 2)
        # Three workers: each runs in a process of its own (#256).
        @($script:seenProcess | Sort-Object -Unique) | Should-BeCollection @($true)
        # Worker 0 mutates the PRIMARY sandbox -- that identity is what keeps a serial run
        # byte-identical to what it was before workers existed -- and the other two do not.
        $script:seenFiles[0] | Should-Be $script:fixture
        $script:seenFiles[1] | Should-Be (Join-Path $w1 (Split-Path $script:fixture -Leaf))
        $script:seenSuites[2] | Should-Be (Join-Path $w2 'all.Tests.ps1')
    }

    It 'still reports every row against the PRIMARY sandbox, whichever worker ran it' {
        # Which worker ran a mutant is scheduling, and scheduling must not be visible in the
        # answer: a row naming a per-worker temp directory would differ between two runs of the
        # same config, and a consumer diffing reports would see churn that means nothing.
        $root = [System.IO.Path]::GetTempPath()
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $cands = 1..2 | ForEach-Object {
            [pscustomobject]@{
                Id = $_; Function = 'F'; File = $script:fixture; Line = 3; Operator = 'BinaryOperator'
                Description = "m$_"; StartOffset = 0; EndOffset = 1; Mutated = ' '
            }
        }
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cands) `
            -TestsByFile @{} -AllTests @((Join-Path $root 'all.Tests.ps1')) -TimeoutSeconds 5 `
            -SandboxRoot $root -WorkerSandbox @((Join-Path $root 'psmut-w1')) -Quiet

        @($r | ForEach-Object { $_.File } | Sort-Object -Unique) |
            Should-BeCollection @((Split-Path $script:fixture -Leaf))
    }
}

Describe 'Get-PSMutationSuiteGroup' {
    It 'yields each distinct suite once, in the order candidates first use it' {
        # Two files mapped to the same tests are ONE suite to prove, and every candidate of a file
        # shares its file's -- so without the dedupe the check would run a suite once per mutant.
        $c = @(
            [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'a.ps1' },
            [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'c.ps1' }
        )
        $map = @{ 'a.ps1' = @('a.Tests.ps1'); 'b.ps1' = @('b.Tests.ps1', 'x.Tests.ps1'); 'c.ps1' = @('a.Tests.ps1') }
        $groups = Get-PSMutationSuiteGroup -Candidates $c -TestsByFile $map -AllTests @('all.Tests.ps1')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'b.Tests.ps1+x.Tests.ps1 | a.Tests.ps1'
    }

    It 'tells two suites apart that would read alike run together with spaces' {
        # A path may hold a space: 'a b' + 'c' and 'a' + 'b c' are two suites.
        $c = @([pscustomobject]@{ File = 'p.ps1' }, [pscustomobject]@{ File = 'q.ps1' })
        $map = @{ 'p.ps1' = @('a b', 'c'); 'q.ps1' = @('a', 'b c') }
        $groups = Get-PSMutationSuiteGroup -Candidates $c -TestsByFile $map -AllTests @('all')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'a b+c | a+b c'
    }

    It 'falls back to the whole suite for an unmapped file, as a mutant of it would' {
        $groups = Get-PSMutationSuiteGroup -Candidates @([pscustomobject]@{ File = 'z.ps1' }) -TestsByFile @{} `
            -AllTests @('one.Tests.ps1', 'two.Tests.ps1')
        (@($groups | ForEach-Object { $_ -join '+' }) -join ' | ') | Should-Be 'one.Tests.ps1+two.Tests.ps1'
    }

    It 'yields nothing for no candidates' {
        # Not wrapped in @(): the result is comma-returned, and @() would count the empty array as one.
        (Get-PSMutationSuiteGroup -Candidates @() -TestsByFile @{} -AllTests @('t.ps1')).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationWorkerGreenFault' {
    It 'says nothing about a suite that passed' {
        Should-BeNull -Actual (Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }) `
                -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5)
    }

    It 'refuses a suite that passed by running no test (#251)' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 0; Killers = @() }) `
            -Suite @('tests/a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5
        $f | Should-Be 'The unmutated covering suite ran no test in a clean runspace: tests/a.Tests.ps1 in worker 1. Every test in it was skipped or never discovered, so it cannot pass a verdict on any mutant it covers.'
    }

    It 'names the suite, the worker and the failed tests, and what may differ between the two' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one', 'A.two') }) `
            -Suite @('tests/a.Tests.ps1', 'tests/b.Tests.ps1') -WorkerId 2 -TimeoutSeconds 5
        # Anchored at both ends, so a broken concatenation -- which QUOTES the text so far -- cannot match.
        $f | Should-BeLikeString 'The covering suite passed the baseline but fails in a worker*'
        $f | Should-BeLikeString '*: tests/a.Tests.ps1, tests/b.Tests.ps1 in worker 2. Failed: A.one; A.two. Both are clean runspaces*'
        $f | Should-BeLikeString '*a worker runs its own copy, so an absolute path into another copy*'
        $f | Should-BeLikeString '*scored Killed by that failure rather than by a test.'
    }

    It 'caps the names at ten and counts the rest' {
        $eleven = @(1..11 | ForEach-Object { "T.$_" })
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = $eleven }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*Failed: T.1; T.2; T.3; T.4; T.5; T.6; T.7; T.8; T.9; T.10 (and 1 more). Both*'
    }

    It 'names exactly ten without counting a remainder' {
        # The boundary: ten names is the cap, not past it.
        $ten = @(1..10 | ForEach-Object { "T.$_" })
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = $ten }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*Failed: T.1;*; T.10. Both*'
        $f | Should-NotBeLikeString '*more)*'
    }

    It 'sends the reader to the file alone when no test failed and Pester reported no error' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. No test failed, and Pester reported no error of a block or a test file: run the file alone in a new session to see it. Both are clean runspaces*'
    }

    It 'gives what Pester reported when no test failed (#329)' {
        # A failed AfterAll, or a TestDrive Pester could not remove, fails no test, and the file run
        # alone passes when the failure is the worker's own. The error is the one clue.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('Add-One: locked') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. No test failed, but Pester reported: Add-One: locked. Both are clean runspaces*'
    }

    It 'ends an error that ends its own sentence with one full stop' {
        # Measured: the error of a TestDrive that Pester could not remove ends with a full stop.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('Add-One: in use by another process.') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*Pester reported: Add-One: in use by another process. Both are clean runspaces*'
    }

    It 'caps the errors at ten and counts the rest' {
        $eleven = @(1..11 | ForEach-Object { "E.$_" })
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = $eleven }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*Pester reported: E.1; E.2; E.3; E.4; E.5; E.6; E.7; E.8; E.9; E.10 (and 1 more). Both*'
    }

    It 'names a failed test, and not the error of its block' {
        # Pester 6.1.0 replaces the error of a failed BeforeAll, which fails its tests, with the text
        # of its own guard for break and continue.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one'); Errors = @('A: guard text') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. Failed: A.one. Both are clean runspaces*'
    }

    It 'gives the error of the block when no failed test carries one' {
        # A failed BeforeAll: Pester keeps its error on the block, so the names alone say nothing.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one', 'A.two'); Unexplained = 2; Errors = @('A: setup failed.') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. Failed: A.one; A.two. None of them carried an error, but Pester reported: A: setup failed. Both are clean runspaces*'
    }

    It 'leaves the error of the block out when one failed test carries its own' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked', 'A.two'); Unexplained = 1; Errors = @('A: teardown') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. Failed: A.one -- locked; A.two. Both are clean runspaces*'
    }

    It 'leaves out the guard text that Pester 6.1.0 puts in place of the error, and keeps the rest' {
        $guard = "A: A 'break' or 'continue' statement with a label that does not match any enclosing loop escaped from your code."
        $run = [pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one'); Unexplained = 1; Errors = @($guard) }
        Get-PSMutationWorkerGreenFault -Run $run -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5 |
            Should-BeLikeString '*in worker 0. Failed: A.one. Both are clean runspaces*'
        $run.Errors = @($guard, 'B: setup failed')
        Get-PSMutationWorkerGreenFault -Run $run -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5 |
            Should-BeLikeString '*Failed: A.one. None of them carried an error, but Pester reported: B: setup failed. Both*'
    }

    It 'gives the error of each failed test, with one full stop after the last (#329)' {
        # The file run alone in a new session passes when the failure is the worker's own, so the
        # error is the one clue. Measured on Pester 6: an assertion message ends with a full stop.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked', 'A.two -- Expected 1, but got 2.') }) `
            -Suite @('a.Tests.ps1') -WorkerId 0 -TimeoutSeconds 5
        $f | Should-BeLikeString '*in worker 0. Failed: A.one -- locked; A.two -- Expected 1, but got 2. Both are clean runspaces*'
    }

    It 'says an unmutated suite that ended its worker process would kill every mutant (#256)' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 7
        $f | Should-Be 'The unmutated covering suite ended the worker process running it: a.Tests.ps1 in worker 1. Something in it calls [Environment]::Exit or overflows the stack, and every mutant it covers would be scored Killed by that rather than by a test.'
    }

    It 'says an unmutated suite that overran would time out every mutant' {
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @() }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 7
        $f | Should-Be 'The unmutated covering suite did not finish within the per-mutant timeout of 7 s: a.Tests.ps1 in worker 1. Every mutant it covers would time out, and a timeout scores with the kills.'
    }
}

Describe 'the schedule of the unmutated check' {
    # No process and no Pester: each job is a stub, so these say which worker runs which suite, in
    # which order, and nothing about running one.
    BeforeAll {
        $script:schedRoot = Join-Path $TestDrive 'sched'
        $script:schedMap = @{}
        $script:schedCand = @(foreach ($n in 'a', 'b', 'c') {
                $f = Join-Path $script:schedRoot "src/$n.ps1"
                $script:schedMap[$f] = @(Join-Path $script:schedRoot "tests/$n.Tests.ps1")
                [pscustomobject]@{ File = $f }
            })
        # Suite b has two test files: its time is found by both names together, not by each alone.
        $script:schedMap[(Join-Path $script:schedRoot 'src/b.ps1')] += Join-Path $script:schedRoot 'tests/b2.Tests.ps1'
        function Invoke-ScheduleForTest {
            param([string[]]$WorkerSandbox, [object[]]$Candidates = $script:schedCand)
            Assert-PSMutationWorkerGreen -Candidates $Candidates -TestsByFile $script:schedMap -AllTests @() `
                -TimeoutSeconds 30 -SandboxRoot $script:schedRoot -WorkerSandbox $WorkerSandbox
        }
    }
    BeforeEach {
        $script:log = [System.Collections.Generic.List[string]]::new()
        Mock New-PSMutationGreenJob {
            $name = (Split-Path $Suite[0] -Leaf)[0]
            $script:log.Add("ready $name$WorkerId $(Split-Path $WorkerRoot -Leaf)")
            $shell = [pscustomobject]@{ Name = "$name$WorkerId" }
            $shell | Add-Member -MemberType ScriptMethod -Name BeginInvoke -Value { $script:log.Add("start $($this.Name)"); 'started' }
            [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = $shell; Async = $null }
        }
        # Suite b is the slowest, so the second pass starts with it.
        Mock Wait-PSMutationGreenJob {
            $script:log.Add("read $($Job.Shell.Name) $($Job.Async)")
            if ($Job.Suite[0] -like '*b.Tests.ps1') { Start-Sleep -Milliseconds 60 }
            [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }
        }
    }

    It 'makes every worker ready before it starts the first one' {
        # A process takes about a second to come up. Started one by one, two copies of a short suite
        # that need the same port run one after the other, and the check passes.
        $null = Invoke-ScheduleForTest -WorkerSandbox @('w1') -Candidates @($script:schedCand[0])
        (@($script:log | Select-Object -First 6) -join ',') |
            Should-Be 'ready a0 sched,ready a1 w1,start a0,start a1,read a0 started,read a1 started'
    }

    It 'runs each suite in every worker, and then each suite once more, the slowest first' {
        # The second pass is what meets the state that a LATER suite left behind. Divided over the
        # workers, because by then each of them has run every suite.
        $null = Invoke-ScheduleForTest -WorkerSandbox @('w1')
        $started = @($script:log | Where-Object { $_ -like 'start *' } | ForEach-Object { $_ -replace 'start ' })
        (@($started | Select-Object -First 7) -join ',') | Should-Be 'a0,a1,b0,b1,c0,c1,b0'
        $started.Count | Should-Be 9
        (@($started | Select-Object -Skip 6 | ForEach-Object { $_[0] } | Sort-Object) -join ',') | Should-Be 'a,b,c'
        (@($started | Select-Object -Skip 6 | ForEach-Object { $_[1] }) -join ',') | Should-Be '0,1,0'
    }

    It 'takes the time of a suite from the first pass only' {
        # In the second pass a suite runs in one worker, beside other suites: not the load that a
        # deadline is meant for.
        $script:reads = 0
        Mock Wait-PSMutationGreenJob {
            if (++$script:reads -eq 2) { Start-Sleep -Milliseconds 1500 }
            [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }
        }
        $seconds = Invoke-ScheduleForTest -WorkerSandbox @() -Candidates @($script:schedCand[0])
        $script:reads | Should-Be 2
        @($seconds.Values)[0] | Should-BeLessThan 1
    }

    It 'refuses a suite that fails only in the second pass, and says that something was left behind' {
        $script:reads = 0
        Mock Wait-PSMutationGreenJob {
            $script:reads++
            $red = $script:reads -gt 3 -and $Job.Suite[0] -like '*a.Tests.ps1'
            [pscustomobject]@{ Result = $red ? 'Failed' : 'Passed'; Ran = 1; KillerReason = @('A.empty') }
        }
        { Invoke-ScheduleForTest -WorkerSandbox @() } |
            Should-Throw -ExceptionMessage 'The covering suite passed in a worker but fails when it runs again*tests/a.Tests.ps1 in worker 0. Failed: A.empty. Either a test file leaves*'
    }

    It 'reads every job of a round before it refuses, and starts no other round' {
        Mock Wait-PSMutationGreenJob {
            $script:log.Add("read $($Job.Shell.Name)")
            [pscustomobject]@{ Result = 'Failed'; Ran = 1; KillerReason = @("red.$($Job.WorkerId)") }
        }
        { Invoke-ScheduleForTest -WorkerSandbox @('w1') } | Should-Throw -ExceptionMessage '*tests/a.Tests.ps1 in worker 0. Failed: red.0.*'
        ($script:log -join ',') | Should-Be 'ready a0 sched,ready a1 w1,start a0,start a1,read a0,read a1'
    }
}

Describe 'the unmutated suite, in every worker, before any mutant' {
    # Real worker runspaces with Pester really imported, running stub child scripts -- the same
    # shape as "a worker's child runspace" above. The stub decides its verdict from the paths it
    # was handed, which is what shows each worker got ITS OWN re-rooted copy of the suite.
    BeforeAll {
        $script:primary = Join-Path $TestDrive 'primary'
        $script:second = Join-Path $TestDrive 'second'
        New-Item -ItemType Directory -Path (Join-Path $script:primary 'tests'), (Join-Path $script:second 'tests') -Force | Out-Null
        $script:greenCand = @(
            [pscustomobject]@{ File = (Join-Path $script:primary 'src/a.ps1') },
            [pscustomobject]@{ File = (Join-Path $script:primary 'src/b.ps1') }
        )
        $script:greenMap = @{
            (Join-Path $script:primary 'src/a.ps1') = @(Join-Path $script:primary 'tests/a.Tests.ps1')
            (Join-Path $script:primary 'src/b.ps1') = @(Join-Path $script:primary 'tests/b.Tests.ps1')
        }
        function Invoke-GreenForTest {
            param([int]$TimeoutSeconds = 30, [switch]$OneWorker)
            $extra = $OneWorker ? @() : @($script:second)
            Assert-PSMutationWorkerGreen -Candidates $script:greenCand -TestsByFile $script:greenMap -AllTests @() `
                -TimeoutSeconds $TimeoutSeconds -SandboxRoot $script:primary -WorkerSandbox $extra
        }
    }
    # Closed once, after the block, not after every test: with two workers each is a process (#256),
    # and starting two per test cost every mutant of Runner.ps1 about twenty seconds.
    AfterAll { Close-PSMutationWarmRunspacePool }

    It 'passes when every suite is green in every worker' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }' }
        $seconds = Invoke-GreenForTest
        # And it says how long each mutate file's suite took, which sizes its deadline (#253).
        (@($seconds.Keys | Sort-Object | ForEach-Object { Split-Path $_ -Leaf }) -join ',') | Should-Be 'a.ps1,b.ps1'
        foreach ($k in $seconds.Keys) { $seconds[$k] | Should-BeGreaterThan 0 }
    }

    It 'refuses a suite red in the PRIMARY worker, naming it and the failed tests' {
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = ($tests -like "*primary*b.Tests.ps1") ? "Failed" : "Passed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.needs the session"; Message = "`nExpected 1, but got 2.`nat <ScriptBlock>" }) }'
        }
        # Relative to the source root, as the report names files -- not the temp sandbox path.
        # With the first line of its error, which the worker hands back whole (#329).
        { Invoke-GreenForTest } | Should-Throw -ExceptionMessage '*runs: tests/b.Tests.ps1 in worker 0. Failed: B.needs the session -- Expected 1, but got 2. Both*'
    }

    It 'adds the error of the block only when no failed test carries one' {
        # A failed BeforeAll leaves its tests without an error. A test with its own error is the
        # cause, and the error of the block beside it is not.
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.x"; Message = "" }); Errors = @([pscustomobject]@{ Where = "B"; Message = "setup failed" }) }'
        }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: B.x. None of them carried an error, but Pester reported: B: setup failed. Both*'
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "B.x"; Message = "locked" }); Errors = @([pscustomobject]@{ Where = "B"; Message = "teardown failed" }) }'
        }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: B.x -- locked. Both*'
    }

    It 'refuses a suite red only in ANOTHER worker''s sandbox, after a worker where it passed' {
        # Every worker, not one: a suite red in one copy kills that worker's mutants only. And the
        # fault comes from the SECOND job, after a passing first -- so the first fault is found
        # past the empty answer a green worker gives.
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers) [pscustomobject]@{ Result = ($tests -like "*second*a.Tests.ps1") ? "Failed" : "Passed"; Ran = 1; KillerError = @([pscustomobject]@{ Name = "A.copy"; Message = "" }) }'
        }
        # Named as the PRIMARY copy is: which sandbox a worker ran is scheduling, and the worker
        # number says it.
        { Invoke-GreenForTest } | Should-Throw -ExceptionMessage '*runs: tests/a.Tests.ps1 in worker 1. Failed: A.copy.*'
    }

    It 'refuses a suite that ends its worker PROCESS, without waiting out the timeout (#256)' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [System.Environment]::Exit(3)' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Invoke-GreenForTest -TimeoutSeconds 60 } | Should-Throw -ExceptionMessage '*ended the worker process running it: tests/a.Tests.ps1 in worker 0.*'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20
    }

    It 'asks for EVERY failing test, not the first' {
        # Paid once per run, and read by a person who has to act on it.
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) [pscustomobject]@{ Result = "Failed"; KillerError = @([pscustomobject]@{ Name = "all=$recordAllKillers"; Message = "" }) }' }
        { Invoke-GreenForTest -OneWorker } | Should-Throw -ExceptionMessage '*Failed: all=True.*'
    }

    It 'refuses a suite that overruns the per-mutant timeout, and discards the runspace it stopped' {
        Mock Get-PSMutationWarmPesterScript { 'param($tests, $recordAllKillers) Start-Sleep -Seconds 30' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Invoke-GreenForTest -TimeoutSeconds 1 -OneWorker } | Should-Throw -ExceptionMessage '*did not finish within the per-mutant timeout of 1 s*'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20
        $script:PSMutationWarmShell.ContainsKey(0) | Should-BeFalse
    }

    It 'runs the suites in worker processes when there is more than one worker, and in this one otherwise (#256)' {
        $script:greenProcess = @()
        Mock New-PSMutationGreenJob {
            $script:greenProcess += [bool]$Process
            [pscustomobject]@{ WorkerId = $WorkerId; Suite = $Suite; Shell = [powershell]::Create().AddScript('1'); Async = $null }
        }
        Mock Wait-PSMutationGreenJob { [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() } }
        $null = Invoke-GreenForTest
        @($script:greenProcess | Sort-Object -Unique) | Should-BeCollection @($true)
        $script:greenProcess = @()
        $null = Invoke-GreenForTest -OneWorker
        @($script:greenProcess | Sort-Object -Unique) | Should-BeCollection @($false)
    }

    It 'runs nothing for no candidates' {
        Mock Get-PSMutationSuiteShell { throw 'must not run' }
        (Assert-PSMutationWorkerGreen -Candidates @() -TestsByFile @{} -AllTests @('t.ps1') `
                -TimeoutSeconds 5 -SandboxRoot $script:primary).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationWorkerGreenFault, for a suite that runs again' {
    It 'says that something was left behind, not that the sandbox differs' {
        # The suite passed in a worker before, so the sandbox is not what broke it.
        $f = Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked') }) `
            -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5 -Again
        $f | Should-Be ('The covering suite passed in a worker but fails when it runs again after the other covering suites, as it does between mutants: ' +
            'a.Tests.ps1 in worker 1. Failed: A.one -- locked. Either a test file leaves something behind, such as an environment variable, a global variable or a file -- this suite itself or another one -- ' +
            'or two suites need the same port or file at the same moment. ' +
            'Every mutant it covers would be scored Killed by that failure rather than by a test.')
    }

    It 'refuses nothing when the suite passes again' {
        Should-BeNull -Actual (Get-PSMutationWorkerGreenFault -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() }) `
                -Suite @('a.Tests.ps1') -WorkerId 1 -TimeoutSeconds 5 -Again)
    }
}

Describe 'Wait-PSMutationGreenJob (#256)' {
    BeforeAll {
        function script:GreenStub { param([bool]$Done) [pscustomobject]@{ WorkerId = 4; Async = [pscustomobject]@{ AsyncWaitHandle = [System.Threading.ManualResetEvent]::new($Done) } } }
    }

    It 'hands back what a finished job said' {
        Mock Receive-PSMutationJob { [pscustomobject]@{ Result = 'Passed' } }
        Mock Stop-PSMutationJob { throw 'must not be asked' }
        (Wait-PSMutationGreenJob -Job (GreenStub $true) -TimeoutSeconds 5).Result | Should-Be 'Passed'
    }

    It 'keeps waiting, slice after slice, for a job that is still running inside its timeout' {
        # Finishes 1.3s in: after the first one-second slice, before the timeout.
        Mock Test-PSMutationWorkerExited { $false }
        Mock Resume-PSMutationWorkerBreakpoint { }
        Mock Receive-PSMutationJob { [pscustomobject]@{ Result = 'Passed' } }
        Mock Stop-PSMutationJob { throw 'must not be stopped' }
        $late = [System.Threading.Tasks.Task]::Delay(1300)
        $job = [pscustomobject]@{ WorkerId = 4; Async = [pscustomobject]@{ AsyncWaitHandle = ([System.IAsyncResult]$late).AsyncWaitHandle } }
        (Wait-PSMutationGreenJob -Job $job -TimeoutSeconds 10).Result | Should-Be 'Passed'
        # Resumed at every slice, so a worker stopped at a breakpoint does not wait out the timeout.
        Should-Invoke Resume-PSMutationWorkerBreakpoint -Exactly 2 -ParameterFilter { $WorkerId -eq 4 }
    }

    It 'says Crashed for a job whose worker died, at the next slice rather than at the timeout' {
        Mock Test-PSMutationWorkerExited { $WorkerId -eq 4 }
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome } }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        (Wait-PSMutationGreenJob -Job (GreenStub $false) -TimeoutSeconds 60).Result | Should-Be 'Crashed'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2
    }

    It 'says TimedOut for a job still running at its timeout, and no sooner' {
        Mock Test-PSMutationWorkerExited { $false }
        Mock Stop-PSMutationJob { [pscustomobject]@{ Result = $Outcome } }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        (Wait-PSMutationGreenJob -Job (GreenStub $false) -TimeoutSeconds 1).Result | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 0.9
    }
}

Describe 'a mutant that ends its worker process (#256)' {
    # Two real worker processes. The stub child reads its worker's copy of the mutated file and
    # ends its own process when the mutant asks it to -- as [Environment]::Exit in a mutant, or a
    # stack overflow, would.
    BeforeAll {
        $script:crashPrimary = Join-Path $TestDrive 'crash-primary'
        $script:crashSecond = Join-Path $TestDrive 'crash-second'
        foreach ($r in $script:crashPrimary, $script:crashSecond) {
            New-Item -ItemType Directory -Path (Join-Path $r 'src') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $r 'src/a.ps1') -Value 'function F { 1 }' -NoNewline
        }
    }
    AfterEach { Close-PSMutationWarmRunspacePool }

    It 'is scored Killed, its file is put back, and the run goes on in a new worker' {
        Mock Get-PSMutationWarmPesterScript {
            'param($tests, $recordAllKillers, $sandboxRoot) if ((Get-Content -Raw -LiteralPath (Join-Path $sandboxRoot "src/a.ps1")) -match "EXIT") { [System.Environment]::Exit(3) }; [pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }'
        }
        $file = Join-Path $script:crashPrimary 'src/a.ps1'
        $cands = @(1, 2, 3) | ForEach-Object {
            [pscustomobject]@{ Id = $_; Function = 'F'; File = $file; Line = 1; Operator = 'NumberLiteral'
                Description = "m$_"; StartOffset = 13; EndOffset = 14; Mutated = (($_ -eq 2) ? 'EXIT' : '2') }
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $rows = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates $cands -TestsByFile @{} -AllTests @((Join-Path $script:crashPrimary 'a.Tests.ps1')) -TimeoutSeconds 60 `
            -SandboxRoot $script:crashPrimary -WorkerSandbox @($script:crashSecond) -Quiet
        @($rows | ForEach-Object { $_.Status }) | Should-BeCollection @('Survived', 'Killed', 'Survived')
        @($rows[1].KilledBy).Count | Should-Be 0
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 30
        foreach ($r in $script:crashPrimary, $script:crashSecond) {
            Get-Content -Raw -LiteralPath (Join-Path $r 'src/a.ps1') | Should-Be 'function F { 1 }'
        }
    }

    It 'is scored Killed, and the run goes on, when another process holds its file for a moment after the worker ended' {
        # The worker starts a process that opens the mutated file without write sharing, as a child
        # process of a test can, and then ends. On Windows the restore of the file then fails until
        # that process lets go. Measured on a run with four workers: the failed restore stopped the
        # run after 92 mutants. Elsewhere an open file can be written, and the run is the same.
        $holder = Join-Path $TestDrive 'hold.ps1'
        Set-Content -LiteralPath $holder -Value @'
param($File, $Marker)
$h = [System.IO.File]::Open($File, 'Open', 'Read', 'Read')
Set-Content -LiteralPath $Marker -Value 'held'
Start-Sleep -Milliseconds 1500
$h.Dispose()
'@
        $script:holderScript = $holder
        Mock Get-PSMutationWarmPesterScript {
            ('param($tests, $recordAllKillers, $sandboxRoot) $f = Join-Path $sandboxRoot "src/a.ps1"; if ((Get-Content -Raw -LiteralPath $f) -match "HOLD") { ' +
                '$m = Join-Path $sandboxRoot "held"; Start-Process -FilePath (Join-Path $PSHOME "pwsh") -NoNewWindow -ArgumentList "-NoLogo", "-NoProfile", "-NonInteractive", "-File", "HOLDER", $f, $m; ' +
                'while (-not (Test-Path -LiteralPath $m)) { Start-Sleep -Milliseconds 20 }; [System.Environment]::Exit(3) }; ' +
                '[pscustomobject]@{ Result = "Passed"; Ran = 1; Killers = @() }').Replace('HOLDER', $script:holderScript)
        }
        Mock Start-Sleep { [System.Threading.Thread]::Sleep($Milliseconds) }
        $file = Join-Path $script:crashPrimary 'src/a.ps1'
        $cands = @(1, 2, 3, 4) | ForEach-Object {
            [pscustomobject]@{ Id = $_; Function = 'F'; File = $file; Line = 1; Operator = 'NumberLiteral'
                Description = "m$_"; StartOffset = 13; EndOffset = 14; Mutated = (($_ -eq 2) ? 'HOLD' : '2') }
        }
        $rows = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) `
            -Candidates $cands -TestsByFile @{} -AllTests @((Join-Path $script:crashPrimary 'a.Tests.ps1')) -TimeoutSeconds 60 `
            -SandboxRoot $script:crashPrimary -WorkerSandbox @($script:crashSecond) -Quiet
        # Joined, because the order is part of the claim.
        @($rows | ForEach-Object { $_.Status }) -join ',' | Should-Be 'Survived,Killed,Survived,Survived'
        foreach ($r in $script:crashPrimary, $script:crashSecond) {
            Get-Content -Raw -LiteralPath (Join-Path $r 'src/a.ps1') | Should-Be 'function F { 1 }'
        }
        # On Windows the restore met the held file and waited for it.
        if ($IsWindows) { Should-Invoke Start-Sleep -ParameterFilter { $Milliseconds -eq $script:PSMutationSandboxWriteWaitMs } }
    }
}

Describe 'Invoke-PSMutationSandboxWrite' {
    # Each write of a sandbox file waits while another process holds the file open: on Windows the
    # write fails at once with a sharing violation, and a mutant's restore that failed stopped the run.
    BeforeEach {
        $script:savedAttempts = $script:PSMutationSandboxWriteAttempts
        $script:calls = 0
        Mock Start-Sleep { }
    }
    AfterEach { $script:PSMutationSandboxWriteAttempts = $script:savedAttempts }

    It 'writes the text, or the bytes, once when nothing holds the file' {
        $text = Join-Path $TestDrive 'w-text.ps1'
        $bytes = Join-Path $TestDrive 'w-bytes.ps1'
        $empty = Join-Path $TestDrive 'w-empty.ps1'
        Invoke-PSMutationSandboxWrite -Path $text -Content "function $([char]0xC4) { 1 }"
        Invoke-PSMutationSandboxWrite -Path $bytes -Content ([byte[]](0xEF, 0xBB, 0xBF, 0x31))
        Invoke-PSMutationSandboxWrite -Path $empty -Content ''
        # UTF-8 without a BOM, as the file was read; the bytes exactly, a BOM included.
        [System.IO.File]::ReadAllBytes($text) -join ',' | Should-Be (([System.Text.UTF8Encoding]::new($false)).GetBytes("function $([char]0xC4) { 1 }") -join ',')
        [System.IO.File]::ReadAllBytes($bytes) -join ',' | Should-Be '239,187,191,49'
        (Get-Item -LiteralPath $empty).Length | Should-Be 0
        Should-Invoke Start-Sleep -Exactly 0
    }

    It 'waits while another process holds the file (Windows error <Code>), then writes' -ForEach @(
        @{ Code = 32; HResult = -2147024864 }
        @{ Code = 33; HResult = -2147024863 }
    ) {
        $script:hresult = $HResult
        # As a .NET call throws it into PowerShell: wrapped.
        Mock Write-PSMutationFile {
            if (++$script:calls -lt 3) {
                throw [System.Management.Automation.MethodInvocationException]::new('Exception calling "WriteAllText"',
                    [System.IO.IOException]::new('The file is in use.', $script:hresult))
            }
        }
        Invoke-PSMutationSandboxWrite -Path 'a.ps1' -Content 'x'
        $script:calls | Should-Be 3
        Should-Invoke Write-PSMutationFile -Exactly 3 -ParameterFilter { $Path -eq 'a.ps1' -and $Content -eq 'x' }
        Should-Invoke Start-Sleep -Exactly 2 -ParameterFilter { $Milliseconds -eq $script:PSMutationSandboxWriteWaitMs }
    }

    It 'stops after its attempts, naming the file and why the run cannot go on' {
        $script:PSMutationSandboxWriteAttempts = 3
        Mock Write-PSMutationFile { $script:calls++; throw [System.IO.IOException]::new('The file is in use.', -2147024864) }
        { Invoke-PSMutationSandboxWrite -Path 'C:\box\a.ps1' -Content 'x' } |
            Should-Throw -ExceptionMessage 'Another process held the sandbox file C:\box\a.ps1 through 3 attempts to write it, so the sandbox cannot be put back, and the mutants after it would run against the wrong code: The file is in use.'
        $script:calls | Should-Be 3
    }

    It 'throws at once an error that is not a file in use' {
        { Invoke-PSMutationSandboxWrite -Path (Join-Path -Path $TestDrive -ChildPath 'no-such-folder' -AdditionalChildPath 'a.ps1') -Content 'x' } |
            Should-Throw -ExceptionType ([System.Management.Automation.MethodInvocationException])
        Mock Write-PSMutationFile { $script:calls++; throw 'not a file error' }
        { Invoke-PSMutationSandboxWrite -Path 'a.ps1' -Content 'x' } | Should-Throw -ExceptionMessage 'not a file error'
        $script:calls | Should-Be 1
        Should-Invoke Start-Sleep -Exactly 0
    }

    It 'tries three hundred times, a tenth of a second apart' {
        # Decisions, pinned: the tests above are written in terms of the variables. Thirty seconds
        # cover a worker that ends and a child of its tests; the scheduler waits for them.
        $script:savedAttempts | Should-Be 300
        $script:PSMutationSandboxWriteWaitMs | Should-Be 100
    }
}

Describe 'Get-PSMutationReloadFault (#249)' {
    # Two things PowerShell keeps for the life of the PROCESS, measured: a module loaded with
    # `using module <path>` (stale even in a fresh runspace) and a type compiled by Add-Type.
    # Every mutant runs in this one process, so their mutants would be judged on code that did
    # not run. The rest -- Import-Module with or without -Force -- is unloaded per mutant.
    BeforeEach {
        $script:box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:box 'src'), (Join-Path $script:box 'tests') -Force | Out-Null
        $script:mod = Join-Path $script:box 'src/M.psm1'
        'class K { }' | Set-Content -LiteralPath $script:mod
        function script:Put { param([string]$Rel, [string]$Text)
            $p = Join-Path $script:box $Rel; Set-Content -LiteralPath $p -Value $Text; return $p }
    }

    It 'says nothing when nothing is loaded that way' {
        $t = Put 'tests/a.Tests.ps1' "BeforeAll { Import-Module `$PSScriptRoot/../src/M.psm1 }"
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box)
    }

    It 'refuses `using module` of a path inside the sandbox, naming file, line and statement' -ForEach @(
        @{ Spelling = '../src/M.psm1' }
        @{ Spelling = '..\src\M.psm1' }
    ) {
        $t = Put 'tests/a.Tests.ps1' "# header`nusing module $Spelling`nDescribe 'a' { }"
        $f = Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box
        $f | Should-BeLikeString 'PSMutant evaluates many mutants in each PowerShell process, and PowerShell keeps these for a process''s whole life*'
        # ? for each backtick: in a -like pattern a backtick is the escape character. And ${Spelling}
        # braced, because PowerShell 7 allows ? in a variable name: "$Spelling?" names another variable.
        $f | Should-BeLikeString "*`n  tests/a.Tests.ps1:2 loads the code under test with ?using module ${Spelling}?, which the process keeps*Import it with Import-Module, or dot-source it, in a BeforeAll."
    }

    It 'refuses a manifest by path too' {
        $psd = Put 'src/M.psd1' "@{ RootModule = 'M.psm1'; ModuleVersion = '1.0' }"
        $t = Put 'tests/a.Tests.ps1' "using module ./../src/M.psd1"
        (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box) |
            Should-BeLikeString '*tests/a.Tests.ps1:1 loads*'
        Test-Path $psd | Should-BeTrue
    }

    It 'leaves alone <Name>' -ForEach @(
        @{ Name = 'a module by bare name, which is installed and never mutated'; Code = 'using module Pester' }
        @{ Name = 'a path that resolves outside the sandbox'; Code = 'using module ../../elsewhere/Other.psm1' }
        @{ Name = 'using namespace, which loads nothing'; Code = 'using namespace System.Text' }
    ) {
        $t = Put 'tests/a.Tests.ps1' $Code
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t) -Candidates @() -SandboxRoot $script:box)
    }

    It 'checks the mutate files as well as the tests' {
        $m = Put 'src/user.ps1' 'using module ./M.psm1'
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @() -SandboxRoot $script:box) |
            Should-BeLikeString '*src/user.ps1:1 loads*'
    }

    It 'refuses a mutant INSIDE an Add-Type call, and only that one' {
        $src = "function Get-T { 1 }`nAdd-Type -TypeDefinition 'public class T249 { }'`n`$x = 'after'"
        $m = Put 'src/t.ps1' $src
        $inside = $src.IndexOf("'public")
        $after = $src.IndexOf("'after'")
        $cands = @(
            [pscustomobject]@{ File = $m; Line = 2; StartOffset = $inside; EndOffset = $inside + 5; Description = 'inside' }
            [pscustomobject]@{ File = $m; Line = 3; StartOffset = $after; EndOffset = $after + 7; Description = 'outside' }
        )
        $f = Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates $cands -SandboxRoot $script:box
        $f | Should-BeLikeString "*`n  src/t.ps1:2 has a mutant inside an Add-Type call (inside), and a compiled type cannot be compiled again in the process. Leave StringLiteral out of 'operators' for this file's run."
        $f | Should-NotBeLikeString '*(outside)*'
    }

    It 'finds an Add-Type call inside a function body, where it usually lives' {
        # Nested script blocks are searched: a function body is one, and a search of the top level
        # alone would miss every Add-Type that is not at the top of the file.
        $src = "function Initialize-T {`n    Add-Type -TypeDefinition 'public class T249n { }'`n}"
        $m = Put 'src/nested.ps1' $src
        $at = $src.IndexOf("'public")
        $c = [pscustomobject]@{ File = $m; Line = 2; StartOffset = $at; EndOffset = $at + 5; Description = 'nested' }
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($c) -SandboxRoot $script:box) |
            Should-BeLikeString '*src/nested.ps1:2 has a mutant inside an Add-Type call (nested)*'
    }

    It 'counts a mutant at either edge of the Add-Type call as inside' {
        # The two comparisons are inclusive: a mutant spanning the whole call still changes it.
        $src = "Add-Type -TypeDefinition 'x'"
        $m = Put 'src/edge.ps1' $src
        $whole = [pscustomobject]@{ File = $m; Line = 1; StartOffset = 0; EndOffset = $src.Length; Description = 'whole' }
        (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($whole) -SandboxRoot $script:box) |
            Should-BeLikeString '*(whole)*'
        $past = [pscustomobject]@{ File = $m; Line = 1; StartOffset = 0; EndOffset = $src.Length + 1; Description = 'past' }
        Should-BeNull -Actual (Get-PSMutationReloadFault -MutateFiles @($m) -TestFiles @() -Candidates @($past) -SandboxRoot $script:box)
    }

    It 'lists every fault, one per line' {
        $t1 = Put 'tests/a.Tests.ps1' 'using module ../src/M.psm1'
        $t2 = Put 'tests/b.Tests.ps1' 'using module ../src/M.psm1'
        $f = Get-PSMutationReloadFault -MutateFiles @($script:mod) -TestFiles @($t1, $t2) -Candidates @() -SandboxRoot $script:box
        @($f -split "`n" | Where-Object { $_ -like '  tests/*' }).Count | Should-Be 2
    }
}

Describe 'a mutant that does not parse (#252)' {
    # Parsed before it is written. One that does not parse fails its tests for a reason that has
    # nothing to do with them, and was scored a kill; now it is recorded CompileError without a
    # test run, through the same retirement as every other mutant.
    BeforeEach {
        $script:brokenFile = Join-Path $TestDrive "broken-$([System.Guid]::NewGuid().ToString('N')).ps1"
        $script:brokenText = 'function F { if ($x) { 1 } }'
        Set-Content -LiteralPath $script:brokenFile -Value $script:brokenText -NoNewline
        # Removes the closing brace of the function: what a statement-deletion operator gone
        # wrong would leave.
        $at = $script:brokenText.LastIndexOf('}')
        $script:brokenCand = [pscustomobject]@{
            Id = 1; File = $script:brokenFile; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '} -> '; StartOffset = $at; EndOffset = $at + 1; Mutated = ''
        }
    }

    It 'is recorded CompileError, with no test run and the file never written' {
        Mock Start-PSMutantEvaluation { throw 'a mutant that does not parse must not be run' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($script:brokenCand) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet
        $r[0].Status | Should-Be 'CompileError'
        # Collected AT ONCE, not when its 5s budget runs out: a decided job is complete when it is
        # made. A job left incomplete, or a handle never set, would be found only by the clock.
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2
        @($r[0].KilledBy).Count | Should-Be 0
        Should-Invoke Start-PSMutantEvaluation -Exactly 0
        [System.IO.File]::ReadAllText($script:brokenFile) | Should-Be $script:brokenText
    }

    It 'still runs a mutant that DOES parse' {
        # The pairing: a guard that refused everything would satisfy the case above.
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $ok = $script:brokenCand.PSObject.Copy()
        $ok.Mutated = ' }'
        $r = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($ok) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot ([System.IO.Path]::GetTempPath()) -Quiet
        $r[0].Status | Should-Be 'Killed'
        Should-Invoke Start-PSMutantEvaluation -Exactly 1
    }

    It 'is collected by its verdict, without asking a runspace' {
        Mock Receive-PSMutationJob { throw 'must not be asked' }
        Mock Stop-PSMutationJob { throw 'must not be asked' }
        $job = New-PSMutationDecidedJob -Candidate $script:brokenCand -Source $script:brokenCand -Index 0 -WorkerId 0 `
            -OriginalContent $script:brokenText -Status 'CompileError'
        $job.Async.IsCompleted | Should-BeTrue
        $job.Async.AsyncWaitHandle.WaitOne(0) | Should-BeTrue
        Should-BeNull -Actual $job.Shell
        (Complete-PSMutantEvaluation -Job $job).Status | Should-Be 'CompileError'
        # Expired or not, a decided job's verdict stands: there is nothing running to stop.
        (Complete-PSMutantEvaluation -Job $job -Expired).Status | Should-Be 'CompileError'
    }
}

Describe 'each mutant runs under its own file''s deadline (#253)' {
    BeforeEach {
        $script:dlFile = Join-Path $TestDrive "dl-$([System.Guid]::NewGuid().ToString('N')).ps1"
        Set-Content -LiteralPath $script:dlFile -Value 'function F { 1 -eq 1 }' -NoNewline
        $script:dlCand = [pscustomobject]@{ Id = 1; File = $script:dlFile; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '-eq -> -ne'; StartOffset = 15; EndOffset = 18; Mutated = '-ne' }
        function script:New-DeadlineContext { param([hashtable]$ByFile)
            [pscustomobject]@{ Candidates = @($script:dlCand); Originals = @{}; Roots = @($TestDrive); SandboxRoot = $TestDrive
                TestsByFile = @{}; AllTests = @('t.ps1'); TimeoutSeconds = 3600; TimeoutByFile = $ByFile; RecordAllKillers = $false
                Killers = New-PSMutationKillerMemory }
        }
    }

    It 'gives a dispatched mutant <Name>' -ForEach @(
        @{ Name = 'its file''s measured deadline'; ByFile = 'own'; Expected = 7 }
        @{ Name = 'the run-wide deadline when its file was not measured'; ByFile = 'none'; Expected = 3600 }
    ) {
        Mock Start-PSMutantEvaluation { StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        $map = ($ByFile -eq 'own') ? @{ $script:dlFile = 7 } : @{}
        $job = Start-PSMutationWorkerJob -Schedule ([pscustomobject]@{ Next = 0 }) -Context (New-DeadlineContext -ByFile $map) -WorkerId 0
        $job.TimeoutSeconds | Should-Be $Expected
    }

    It 'gives a mutant that does not parse a deadline too, so the sweep can read one' {
        $broken = $script:dlCand.PSObject.Copy()
        $broken.Mutated = '-ne ('
        $ctx = New-DeadlineContext -ByFile @{ $script:dlFile = 7 }
        $ctx.Candidates = @($broken)
        (Start-PSMutationWorkerJob -Schedule ([pscustomobject]@{ Next = 0 }) -Context $ctx -WorkerId 0).TimeoutSeconds | Should-Be 7
    }

    It 'expires a mutant on ITS deadline, not the run-wide one' {
        # 6 seconds in, under a 5-second deadline of its own and a run-wide one of an hour.
        $job = StubJob -Source $script:dlCand -Index 0 -Completed $false -Seconds 6 -TimeoutSeconds 5
        $sched = [pscustomobject]@{ InFlight = [object[]]@($job); Parked = @{}; Next = 1; Retired = 0 }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'TimedOut'; Killers = @() } }
        Complete-PSMutationSweep -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 3600; SandboxRoot = $TestDrive })
        $sched.Parked.ContainsKey(0) | Should-BeTrue
        Should-Invoke Complete-PSMutantEvaluation -Exactly 1 -ParameterFilter { $Expired }
    }

    It 'carries the deadline a finished mutant ran under, for the stall check' {
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $job = StubJob -Source $script:dlCand -Index 0 -TimeoutSeconds 9
        (Get-PSMutationFinishedMutant -Job $job -State 'Complete' -SandboxRoot $TestDrive).TimeoutSeconds | Should-Be 9
    }
}

Describe 'Get-PSMutationFileSecond (#253)' {
    It 'gives each file its covering suite''s time, shared where files share a suite' {
        $c = @([pscustomobject]@{ File = 'a.ps1' }, [pscustomobject]@{ File = 'b.ps1' }, [pscustomobject]@{ File = 'c.ps1' })
        $map = @{ 'a.ps1' = @('x.Tests.ps1'); 'b.ps1' = @('x.Tests.ps1') }
        $by = Get-PSMutationFileSecond -Candidates $c -TestsByFile $map -AllTests @('all.Tests.ps1', 'x.Tests.ps1') `
            -SuiteSeconds @{ 'x.Tests.ps1' = 2.5; "all.Tests.ps1`nx.Tests.ps1" = 9.0 }
        "$($by['a.ps1'])/$($by['b.ps1'])/$($by['c.ps1'])" | Should-Be '2.5/2.5/9'
    }
}

Describe 'Wait-PSMutationWorker wakes for the soonest OWN deadline (#253)' {
    It 'looks again when a mutant''s own deadline runs out, not after the run-wide one' {
        # 0.9s into a 1s deadline of its own, under a run-wide one of 30s, and still running: the
        # scheduler must be back within a fraction of a second to cut it off, not 30 -- or 1.9,
        # which is what reading the deadline the wrong way round would give.
        $cand = [pscustomobject]@{ File = $script:stubFile }
        $job = StubJob -Source $cand -Completed $false -Seconds 0.9 -TimeoutSeconds 1
        $sched = [pscustomobject]@{ InFlight = [object[]]@($job) }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule $sched -Context ([pscustomobject]@{ TimeoutSeconds = 30 })
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 0.8
    }

    It 'waits out the soonest deadline when its one worker runs in this process' {
        $job = StubJob -Source ([pscustomobject]@{ File = $script:stubFile }) -Completed $false -Seconds 0.5 -TimeoutSeconds 2
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule ([pscustomobject]@{ InFlight = [object[]]@($job) }) `
            -Context ([pscustomobject]@{ TimeoutSeconds = 30; Process = $false })
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 1.3
    }

    It 'looks again within a second when its workers are processes, whose death signals nothing (#256)' {
        $job = StubJob -Source ([pscustomobject]@{ File = $script:stubFile }) -Completed $false -Seconds 0 -TimeoutSeconds 5
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Wait-PSMutationWorker -Schedule ([pscustomobject]@{ InFlight = [object[]]@($job) }) `
            -Context ([pscustomobject]@{ TimeoutSeconds = 30; Process = $true })
        $sw.Elapsed.TotalSeconds | Should-BeGreaterThan 0.9
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 2
    }
}

Describe 'covering tests marked per mutant where a class is under test (#270)' {
    # PowerShell caches a compiled script by its TEXT, and a type literal in it stays bound to the
    # first class it saw. Marking each covering test file per mutant changes the text, so the test
    # is recompiled against the class that mutant defines.
    BeforeEach {
        $script:mk = Join-Path $TestDrive "mk-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:mk | Out-Null
        function script:Put { param([string]$Name, [string]$Text)
            $p = Join-Path $script:mk $Name; [System.IO.File]::WriteAllText($p, $Text); return $p }
    }

    It 'knows a run that defines <Name>' -ForEach @(
        @{ Name = 'a class'; Code = 'class K { }'; Expected = $true }
        @{ Name = 'an enum'; Code = 'enum E { A }'; Expected = $true }
        @{ Name = 'a class inside a function body'; Code = 'function F { class N { } }'; Expected = $true }
        @{ Name = 'functions only'; Code = 'function F { 1 }'; Expected = $false }
    ) {
        $f = Put 'm.ps1' $Code
        Test-PSMutationDefinesType -Path @((Put 'other.ps1' 'function G { 2 }'), $f) | Should-Be $Expected
    }

    It 'is false for no files, and for a file that is not there' {
        Test-PSMutationDefinesType -Path @() | Should-BeFalse
        Test-PSMutationDefinesType -Path @((Join-Path $script:mk 'missing.ps1')) | Should-BeFalse
    }

    It 'appends the marker at the END, on its own line, and keeps the original bytes' {
        $t = Put 'a.Tests.ps1' "Describe 'a' {`n  It 'x' { 1 }`n}"
        $kept = Set-PSMutationTestMarker -Tests @($t) -Id '42'
        $now = [System.IO.File]::ReadAllText($t)
        $now | Should-BeLikeString "Describe 'a' {*  It 'x' { 1 }*}*# psmutant mutant 42 -- appended so PowerShell recompiles this file*"
        # Every original line is where it was, so no failure message points at another line.
        ($now -split "`n")[0..2] -join "`n" | Should-Be "Describe 'a' {`n  It 'x' { 1 }`n}"
        @($kept).Count | Should-Be 1
        $kept[0].Path | Should-Be $t
        [System.Text.Encoding]::UTF8.GetString($kept[0].Bytes) | Should-Be "Describe 'a' {`n  It 'x' { 1 }`n}"
    }

    It 'marks every covering file, each with the mutant''s own id' {
        $one = Put 'one.Tests.ps1' 'x'
        $two = Put 'two.Tests.ps1' 'y'
        $kept = Set-PSMutationTestMarker -Tests @($one, $two) -Id '7'
        @($kept).Count | Should-Be 2
        foreach ($p in $one, $two) { [System.IO.File]::ReadAllText($p) | Should-BeLikeString '*# psmutant mutant 7 *' }
    }

    It 'restores a marked test file byte for byte when the mutant is collected, even if it threw' {
        # A byte-order mark and no final newline: what ReadAllText/WriteAllText would not round-trip.
        $t = Join-Path $script:mk 'bom.Tests.ps1'
        $orig = [byte[]](@(0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::ASCII.GetBytes("Describe 'b' { }"))
        [System.IO.File]::WriteAllBytes($t, $orig)
        $kept = Set-PSMutationTestMarker -Tests @($t) -Id '1'
        $src = Put 'src' 'b.ps1' 'function F { 1 }'
        $job = [pscustomobject]@{ WorkerId = 0; Shell = $null; Async = $null
            Candidate = [pscustomobject]@{ File = $src }; Source = $null; Index = 0; OriginalContent = 'function F { 1 }'
            Clock = $null; TestOriginals = @($kept) }
        Mock Receive-PSMutationJob { throw 'child exploded' }
        { Complete-PSMutantEvaluation -Job $job } | Should-Throw
        ([System.IO.File]::ReadAllBytes($t) -join ',') | Should-Be ($orig -join ',')
    }

    It 'marks the tests a dispatched mutant runs only when the run asks for it' -ForEach @(
        @{ Mark = $true }
        @{ Mark = $false }
    ) {
        $t = Put 'c.Tests.ps1' 'Describe c { }'
        $f = Put 'c.ps1' 'function F { 1 -eq 1 }'
        $cand = [pscustomobject]@{ Id = 3; File = $f; Line = 1; Operator = 'BinaryOperator'; Function = 'F'
            Description = '-eq -> -ne'; StartOffset = 15; EndOffset = 18; Mutated = '-ne' }
        $script:seenTest = $null
        Mock Start-PSMutantEvaluation { $script:seenTest = [System.IO.File]::ReadAllText($CoveringTests[0]); StubJob -Source $Source -Index $Index -WorkerId $WorkerId }
        $ctx = [pscustomobject]@{ Candidates = @($cand); Originals = @{}; Roots = @($script:mk); SandboxRoot = $script:mk
            TestsByFile = @{ $f = @($t) }; AllTests = @($t); TimeoutSeconds = 30; TimeoutByFile = @{}; RecordAllKillers = $false; MarkTests = $Mark
            Killers = New-PSMutationKillerMemory }
        $job = Start-PSMutationWorkerJob -Schedule ([pscustomobject]@{ Next = 0 }) -Context $ctx -WorkerId 0
        if ($Mark) {
            $script:seenTest | Should-BeLikeString '*# psmutant mutant 3 *'
            @($job.TestOriginals).Count | Should-Be 1
        }
        else {
            $script:seenTest | Should-Be 'Describe c { }'
            @($job.TestOriginals).Count | Should-Be 0
        }
    }

    It 'decides to mark from the candidates the loop is given' {
        $cls = Put 'cls.ps1' 'class Q { [int] V() { return 1 -eq 1 } }'
        $cand = [pscustomobject]@{ Id = 1; File = $cls; Line = 1; Operator = 'BinaryOperator'; Function = 'V'
            Description = 'x'; StartOffset = 0; EndOffset = 1; Mutated = 'c' }
        Mock Start-PSMutationWorkerJob { $script:ctxSeen = $Context; StubJob -Source $cand -Index 0 }
        Mock Complete-PSMutantEvaluation { [pscustomobject]@{ Status = 'Killed'; Killers = @() } }
        $null = Invoke-PSMutationLoop -TimeoutRule ([pscustomobject]@{ Factor = 4; Floor = 15 }) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates @($cand) `
            -TestsByFile @{} -AllTests @('t.ps1') -TimeoutSeconds 5 -SandboxRoot $script:mk -Quiet
        $script:ctxSeen.MarkTests | Should-BeTrue
    }
}

Describe 'the tests that killed a neighbour run first (#254)' {
    # Real worker runspaces running a stub child. The stub logs whether every killer was asked for
    # ('all' -- a proof, here), the names it was told to run, and the source it saw; and answers by
    # name: 'D.alone' passes alone, 'D.needs' fails alone (it depends on another test), a mutant
    # spelled with a K is killed by both in a whole run and by any name tried first, one with an H
    # hangs a first pass, and one with a Q is killed by 'D.alone' alone.
    BeforeEach {
        $script:kfSrc = Join-Path $TestDrive "kf-$([System.Guid]::NewGuid().ToString('N')).ps1"
        $script:kfLog = "$script:kfSrc.log"
        Set-Content -LiteralPath $script:kfSrc -Value 'x' -NoNewline
        $script:kfStub = @"
param(`$tests, `$recordAllKillers, `$sandboxRoot, `$filter)
`$src = [System.IO.File]::ReadAllText('$script:kfSrc')
`$named = @(`$filter).Count -gt 0
Add-Content -LiteralPath '$script:kfLog' -Value ('{0}|{1}|{2}' -f (`$recordAllKillers ? 'all' : 'one'), (@(`$filter) -join ','), `$src)
if (`$named -and `$recordAllKillers) {
    if (`$src -eq 'slow') { Start-Sleep -Seconds 30 }
    return [pscustomobject]@{ Result = 'Failed'; Ran = 2; Killers = @(); FailedPath = @('D.needs'); PassedPath = @('D.alone') }
}
if (`$named -and `$src -like '*H*') { Start-Sleep -Seconds 30 }
if (`$named -and `$src -like '*K*') {
    return [pscustomobject]@{ Result = 'Failed'; Ran = 1; Killers = @('alone'); FailedPath = @(`$filter)[0]; PassedPath = @() }
}
if (`$named) { return [pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @(); FailedPath = @(); PassedPath = @(`$filter) } }
if (`$src -like '*Q*') {
    return [pscustomobject]@{ Result = 'Failed'; Ran = 1; Killers = @('alone'); FailedPath = @('D.alone'); PassedPath = @() }
}
if (`$src -like '*K*') {
    return [pscustomobject]@{ Result = 'Failed'; Ran = 2; Killers = @('alone', 'needs'); FailedPath = @('D.alone', 'D.needs'); PassedPath = @() }
}
[pscustomobject]@{ Result = 'Passed'; Ran = 2; Killers = @(); FailedPath = @(); PassedPath = @('D.alone', 'D.needs') }
"@
        Mock Get-PSMutationWarmPesterScript { $script:kfStub }
        function script:KfCand { param([int]$Id, [string]$Text, [string]$Function = 'F')
            [pscustomobject]@{ Id = $Id; Function = $Function; File = $script:kfSrc; Line = 1; Operator = 'BinaryOperator'
                Description = "x -> $Text"; StartOffset = 0; EndOffset = 1; Mutated = $Text }
        }
        function script:KfLoop { param([object[]]$Cands, [int]$Timeout = 30, [switch]$All, [bool]$On = $true, $Rule = [pscustomobject]@{ Factor = 4; Floor = 15 })
            Invoke-PSMutationLoop -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates $Cands `
                -TestsByFile @{} -AllTests @((Join-Path $TestDrive 'all.Tests.ps1')) -TimeoutSeconds $Timeout `
                -SandboxRoot $TestDrive -Quiet -RecordAllKillers:$All -KillersFirst $On -TimeoutRule $Rule
        }
        function script:KfLog { @(Get-Content -LiteralPath $script:kfLog) }
    }
    AfterEach { Close-PSMutationWarmRunspacePool }

    It 'proves what a kill taught on unmutated source, then tries only the proven test first' {
        $r = KfLoop @((KfCand 1 'K1'), (KfCand 2 'K2'), (KfCand 3 'S'))
        @($r | ForEach-Object Status) | Should-BeCollection @('Killed', 'Killed', 'Survived')
        # The second kill came from the first test alone, and is named by it.
        @($r[1].KilledBy) | Should-BeCollection @('alone')
        # Proved between mutants, against the source as it was before any of them; 'D.needs' failed
        # alone and is never tried; the survivor's first test passed, so its whole files ran after.
        KfLog | Should-BeCollection @('one||K1', 'all|D.alone,D.needs|x', 'one|D.alone|K2', 'one|D.alone|S', 'one||S')
    }

    It 'proves a single learned name too' {
        # One killer is one name waiting, and a proof starts for it.
        $null = KfLoop @((KfCand 1 'Q1'), (KfCand 2 'K2'))
        KfLog | Should-BeCollection @('one||Q1', 'all|D.alone|x', 'one|D.alone|K2')
    }

    It 'proves a name once, however many mutants it kills' {
        $null = KfLoop @((KfCand 1 'K1'), (KfCand 2 'K2'), (KfCand 3 'K3'))
        @(KfLog | Where-Object { $_ -like 'all*' }).Count | Should-Be 1
    }

    It 'does none of it when <Why>' -ForEach @(
        @{ Why = 'every killer is recorded'; All = $true; On = $true; Kind = 'all' }
        @{ Why = 'the config turns it off'; All = $false; On = $false; Kind = 'one' }
    ) {
        $r = KfLoop @((KfCand 1 'K1'), (KfCand 2 'K2')) -All:$All -On $On
        @($r | ForEach-Object Status) | Should-BeCollection @('Killed', 'Killed')
        KfLog | Should-BeCollection @("$Kind||K1", "$Kind||K2")
    }

    It 'trusts nothing from a proof that ran out of time, and still finishes the run' {
        # The source reads 'slow' between mutants here, so the proof hangs and is cut off.
        Set-Content -LiteralPath $script:kfSrc -Value 'slow' -NoNewline
        $c1 = KfCand 1 'K1'; $c1.EndOffset = 4
        $c2 = KfCand 2 'K2'; $c2.EndOffset = 4
        $r = KfLoop @($c1, $c2) -Timeout 2
        @($r | ForEach-Object Status) | Should-BeCollection @('Killed', 'Killed')
        KfLog | Should-BeCollection @('one||K1', 'all|D.alone,D.needs|slow', 'one||K2')
    }

    It 'cuts off a first pass that hangs, on its own short deadline, and lets the whole files decide' {
        # The first pass is sized from the proof -- here the floor, one second -- not from the
        # mutant's own deadline, and its expiry is not a TimedOut verdict: the whole run kills it.
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = KfLoop @((KfCand 1 'K1'), (KfCand 2 'KH2')) -Rule ([pscustomobject]@{ Factor = 1; Floor = 1 })
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20
        @($r | ForEach-Object Status) | Should-BeCollection @('Killed', 'Killed')
        KfLog | Should-BeCollection @('one||K1', 'all|D.alone,D.needs|x', 'one|D.alone|KH2', 'one||KH2')
    }

    It 'stops proving once every mutant has been dispatched' {
        # The last mutant's kill teaches something nobody is left to use.
        $null = KfLoop @((KfCand 1 'K1'))
        KfLog | Should-BeCollection @('one||K1')
    }
}
