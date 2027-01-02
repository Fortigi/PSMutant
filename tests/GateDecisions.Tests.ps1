# Unit tests for the CI gates' pass/fail decisions (tools/GateDecisions.ps1).
#
# These exist because tools/ was the only code in the project that nothing examined -- the
# scripts asserting "100% coverage" and "Pester >= 5 works" had no tests, no coverage and no
# mutants (#27). The failure they guard against is a gate that stops being able to fail: an
# inverted comparison or a lowered default, after which the build stays green while the
# number it prints becomes fiction.
#
# Only the DECISIONS are tested. The orchestration around them -- running Pester, staging a
# package, spawning a child process -- is side effects end to end, and is exercised by
# actually running the gates in CI.

BeforeAll {
    . (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'tools' -AdditionalChildPath 'GateDecisions.ps1')
}

Describe 'Get-GateLintFault' {
    It 'passes a run that found nothing' {
        Should-BeNull -Actual (Get-GateLintFault -FindingCount 0)
    }

    It 'fails on a single finding' {
        # One, not many: severity plays no part and no -Severity filter reaches the analyzer, so
        # anything reported at all is a rule somebody decided to keep. A gate that needed two
        # would let every lone Information-severity finding through -- which is the band that
        # was invisible to this gate before the two workflows were made to share one script.
        Get-GateLintFault -FindingCount 1 | Should-BeLikeString '*lint gate failed*'
    }

    It 'says how many it found' {
        # The count reaches the message. A gate that reports a failure without a number sends
        # the reader back to run it again to find out how much work it is.
        Get-GateLintFault -FindingCount 7 | Should-BeLikeString '*7 PSScriptAnalyzer finding*'
    }
}

Describe 'Get-PSMutantCoverageFailure' {
    It 'passes coverage that meets the minimum exactly' {
        # The boundary, and the case the gate exists to allow: 100 against a required 100.
        # `-lt` not `-le`, or the target would be unmeetable and the gate unmeetable with it.
        Should-BeNull -Actual (Get-PSMutantCoverageFailure -Percent 100 -Minimum 100)
    }

    It 'fails coverage a hair below the minimum' {
        # A hair, not a landslide: an off-by-one in the comparison shows up here and nowhere
        # else, because any wider gap passes under either operator.
        Get-PSMutantCoverageFailure -Percent 99.99 -Minimum 100 |
            Should-BeLikeString '*below the required*'
    }

    It 'passes coverage above the minimum' {
        Should-BeNull -Actual (Get-PSMutantCoverageFailure -Percent 100 -Minimum 90)
    }

    It 'rejects a red suite before it looks at the percentage' {
        # Lines are still executed on the way to a failure, so a broken build can measure
        # 100%. Reporting that number is worse than reporting nothing, so the test count is
        # checked first -- note the percentage here would otherwise pass.
        Get-PSMutantCoverageFailure -Percent 100 -Minimum 100 -FailedTestCount 1 |
            Should-BeLikeString '*test(s) failed*'
    }
}

Describe 'Get-PSMutantMutationFailure' {
    It 'accepts a run with both kills and survivors' {
        # The shape both gates' fixtures are built to produce.
        Should-BeNull -Actual (Get-PSMutantMutationFailure -Total 3 -Killed 1 -Survived 2)
    }

    It 'rejects a run where everything was killed' {
        # THE #16 failure. A child runspace that cannot start produces silence, and silence
        # used to be scored as a kill -- a perfect, entirely fake result. Against a fixture
        # whose covering test is deliberately weak, all-killed is broken, not excellent.
        Get-PSMutantMutationFailure -Total 3 -Killed 3 -Survived 0 |
            Should-BeLikeString '*every mutant killed*'
    }

    It 'rejects a run where nothing was killed' {
        # The opposite failure, and it must not be mistaken for the one above: the covering
        # tests never ran at all.
        Get-PSMutantMutationFailure -Total 3 -Killed 0 -Survived 3 |
            Should-BeLikeString '*killed nothing*'
    }

    It 'rejects a run that evaluated no mutants' {
        # A vacuous pass: with no mutants, "nothing survived" is trivially true, so this has
        # to be caught before the survivor check.
        Get-PSMutantMutationFailure -Total 0 -Killed 0 -Survived 0 |
            Should-BeLikeString '*no mutants*'
    }

    It 'names the subject so two gates can share one message' {
        Get-PSMutantMutationFailure -Total 0 -Killed 0 -Survived 0 -Subject 'The staged package' |
            Should-BeLikeString 'The staged package*'
    }
}

Describe 'Get-PSMutantUnloadedFile' {
    It 'names a shipped file the root module never dot-sources' {
        # The realistic packaging failure: Copy-Item -Recurse ships it, the explicit load
        # list does not mention it, and the package imports cleanly while missing functions.
        $psm1 = ". (Join-Path `$src 'PSMutation.Operators.ps1')"
        @(Get-PSMutantUnloadedFile -RootModuleText $psm1 -ShippedName @('PSMutation.Operators.ps1', 'PSMutation.Orphan.ps1')) |
            Should-BeCollection @('PSMutation.Orphan.ps1')
    }

    It 'returns nothing when every shipped file is loaded' {
        $psm1 = "'PSMutation.Operators.ps1', 'PSMutation.Report.ps1'"
        @(Get-PSMutantUnloadedFile -RootModuleText $psm1 -ShippedName @('PSMutation.Operators.ps1', 'PSMutation.Report.ps1')) |
            Should-BeCollection -Count 0
    }

    It 'accepts an empty shipped list without deciding anything' {
        @(Get-PSMutantUnloadedFile -RootModuleText 'anything' -ShippedName @()) |
            Should-BeCollection -Count 0
    }

    It 'treats a file name as a literal, not as a pattern' {
        # File names contain dots, which are regex wildcards. Without escaping,
        # "PSMutationXOperators.ps1" would satisfy a search for "PSMutation.Operators.ps1"
        # and an unloaded file would go unreported.
        $psm1 = "'PSMutationXOperatorsYps1'"
        @(Get-PSMutantUnloadedFile -RootModuleText $psm1 -ShippedName @('PSMutation.Operators.ps1')) |
            Should-BeCollection @('PSMutation.Operators.ps1')
    }
}

Describe 'Get-GatePinValue' {
    BeforeAll {
        # Shaped like the real .github/pins.env: comments, blank lines, a value containing
        # spaces, and keys that are prefixes of one another.
        $script:pins = @(
            '# Single source of truth for the pinned dependencies.'
            ''
            'PESTER_VERSION=6.1.0'
            '  # indented comment'
            'PSSA_PATHS=./src ./tests ./tools ./PSMutant.psm1 ./PSMutant.psd1'
            'PSSA_VERSION=1.25.0'
            'PSSA_VERSION_EXTRA=should-not-be-found-as-PSSA_VERSION'
        )
    }

    It 'reads a simple value' {
        Get-GatePinValue -Line $script:pins -Name 'PESTER_VERSION' | Should-Be '6.1.0'
    }

    It 'keeps the spaces in a space-separated value' {
        # PSSA_PATHS is a list. A parser that split on whitespace, or trimmed too eagerly,
        # would hand the analyzer one path or none -- and a gate that scans nothing passes.
        Get-GatePinValue -Line $script:pins -Name 'PSSA_PATHS' |
            Should-Be './src ./tests ./tools ./PSMutant.psm1 ./PSMutant.psd1'
    }

    It 'matches the key in full, not as a prefix' {
        # PSSA_VERSION and PSSA_VERSION_EXTRA both start the same way. A prefix match would
        # silently pin the analyzer to whichever line came first.
        Get-GatePinValue -Line $script:pins -Name 'PSSA_VERSION' | Should-Be '1.25.0'
    }

    It 'splits on the first = only, so a value may contain one' {
        Get-GatePinValue -Line @('K=a=b') -Name 'K' | Should-Be 'a=b'
    }

    It 'ignores comment lines even when they mention the key' {
        Should-BeNull -Actual (Get-GatePinValue -Line @('# PESTER_VERSION=9.9.9') -Name 'PESTER_VERSION')
    }

    It 'returns nothing for a key that is not there' {
        # The caller turns this into an error naming the key. It has to be distinguishable
        # from an empty value, or a missing pin reads as a deliberate blank.
        Should-BeNull -Actual (Get-GatePinValue -Line $script:pins -Name 'NO_SUCH_PIN')
    }

    It 'returns nothing for an empty file' {
        Should-BeNull -Actual (Get-GatePinValue -Line @() -Name 'PESTER_VERSION')
    }

    It 'ignores a line with no = at all' {
        Should-BeNull -Actual (Get-GatePinValue -Line @('PESTER_VERSION') -Name 'PESTER_VERSION')
    }

    It 'trims surrounding whitespace from the value' {
        Get-GatePinValue -Line @('K=  v  ') -Name 'K' | Should-Be 'v'
    }

    It 'reads the real pins.env this repo ships' {
        # The end-to-end check: the parser and the actual file agree. A format change to
        # pins.env that this parser cannot read would otherwise only show up in CI.
        $real = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github' -AdditionalChildPath 'pins.env'
        Get-GatePinValue -Line (Get-Content $real) -Name 'PSSA_PATHS' | Should-BeLikeString '*./src*'
        Should-NotBeNull -Actual (Get-GatePinValue -Line (Get-Content $real) -Name 'PSSA_VERSION')
    }
}

Describe 'Get-GateTestRunFault' {
    It 'says nothing about a run where every container passed' {
        Get-GateTestRunFault -FailedCount 0 -ContainerResult @('Passed', 'Passed') -ContainerName @('a', 'b') |
            Should-BeNull
    }

    It 'catches a file that never ran, which FailedCount cannot see' {
        # The whole point. A test file with a parse error contributes zero tests AND zero
        # failures, so every gate asking only about the failure count reports green over a
        # suite that is missing an entire file.
        Get-GateTestRunFault -FailedCount 0 -ContainerResult @('Passed', 'Failed') -ContainerName @('ok.Tests.ps1', 'broken.Tests.ps1') |
            Should-BeLikeString '*broken.Tests.ps1*'
    }

    It 'reports failing tests FIRST when there are both' {
        # A genuinely failing test marks its container 'Failed' as well, so both conditions
        # hold. "3 tests failed" points the reader somewhere better than "a file did not run".
        Get-GateTestRunFault -FailedCount 3 -ContainerResult @('Failed') -ContainerName @('a.Tests.ps1') |
            Should-BeLikeString '*3 test(s) failed*'
    }

    It 'allows a deliberately skipped container' {
        # Paired with the catch above: treating every non-Passed result as a fault would
        # fail the build on a legitimate -Skip, and the fix for that would be to delete the
        # check entirely.
        Get-GateTestRunFault -FailedCount 0 -ContainerResult @('Passed', 'Skipped') -ContainerName @('a', 'b') |
            Should-BeNull
    }

    It 'names every unrun file rather than only the first' {
        Get-GateTestRunFault -FailedCount 0 -ContainerResult @('Failed', 'Failed') -ContainerName @('x.Tests.ps1', 'y.Tests.ps1') |
            Should-BeLikeString '*x.Tests.ps1, y.Tests.ps1*'
    }

    It 'does not claim that the file never ran, because a failing AfterAll looks the same' {
        Get-GateTestRunFault -FailedCount 0 -ContainerResult @('Failed') -ContainerName @('x.Tests.ps1') |
            Should-Be '1 test file(s) failed without a failing test: x.Tests.ps1. Either the file did not load, for example because of a parse error, or something outside its tests failed, such as an AfterAll.'
    }
}

Describe 'Get-PSMutantTestFailureLine' {
    BeforeAll {
        # Shaped like Pester's own result object, which keeps three separate lists.
        function script:Failure([string]$Message) { , @([pscustomobject]@{ Exception = [pscustomobject]@{ Message = $Message } }) }
        function script:Block([string]$File, [string]$Path, $ErrorRecord) {
            [pscustomobject]@{ ScriptBlock = [pscustomobject]@{ File = "/t/$File" }; ExpandedPath = $Path; ErrorRecord = $ErrorRecord }
        }
        $script:run = [pscustomobject]@{
            Failed           = @((Block 'a.Tests.ps1' 'd.adds' (Failure "`nExpected 2,`nbut got 1.")), (Block 'b.Tests.ps1' 'e.runs' @()))
            FailedBlocks     = @(Block 'b.Tests.ps1' 'e' (Failure 'no server'))
            FailedContainers = @([pscustomobject]@{ Item = '/t/c.Tests.ps1'; ErrorRecord = (Failure "At /t/c.Tests.ps1:1 char:15`n+ Describe {`n+  ~`nMissing closing '}'.") })
        }
    }

    It 'names the failed tests, blocks and files, each with its reason' {
        @(Get-PSMutantTestFailureLine -Result $script:run) | Should-BeCollection @(
            "b.Tests.ps1: a setup or clean-up block of 'e' -- no server"
            "c.Tests.ps1: the file itself -- At /t/c.Tests.ps1:1 char:15 Missing closing '}'."
            'a.Tests.ps1: d.adds -- Expected 2,'
            'b.Tests.ps1: e.runs -- it did not run, because its setup failed')
    }

    It 'stops at the limit and says how many there are more' {
        @(Get-PSMutantTestFailureLine -Result $script:run -Limit 4).Count | Should-Be 4
        $f = @(Get-PSMutantTestFailureLine -Result $script:run -Limit 1)
        $f | Should-BeCollection @("b.Tests.ps1: a setup or clean-up block of 'e' -- no server", 'and 3 more.')
    }

    It 'says nothing about a green run' {
        @(Get-PSMutantTestFailureLine -Result ([pscustomobject]@{ Failed = @(); FailedBlocks = @(); FailedContainers = @() })).Count | Should-Be 0
    }

    It 'is printed by the coverage script, which runs Pester without output' {
        $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Measure-PSMutantCoverage.ps1') -Raw
        $text | Should-MatchString '(?m)^    Get-PSMutantTestFailureLine -Result \$result \|'
    }
}

Describe 'the coverage of a suite in parts' {
    BeforeAll {
        function script:Ran([int]$Line, [bool]$Ran, [string]$Command = 'Get-A') {
            [pscustomobject]@{ File = 'src/a.ps1'; Line = $Line; Column = 1; EndLine = $Line; EndColumn = 9; Command = $Command; Ran = $Ran }
        }
        $script:one = @((Ran 1 $true), (Ran 2 $false), (Ran 3 $false))
        $script:two = @((Ran 1 $false), (Ran 2 $true), (Ran 3 $false))
    }

    It 'counts a command that ran in one part, and names the one that ran in none' {
        $all = Join-PSMutantCoverage -Part $script:one, $script:two
        @($all | Where-Object Ran | ForEach-Object Line) | Should-BeCollection @(1, 2)
        @($all | Where-Object { -not $_.Ran } | ForEach-Object Line) | Should-BeCollection @(3)
    }

    It 'refuses parts that measured different commands' {
        { Join-PSMutantCoverage -Part $script:one, @($script:two[0..1]) } |
            Should-Throw -ExceptionMessage 'The parts of the suite did not measure the same commands. src/a.ps1:3 is in 1 of 2.'
    }

    It 'never rounds up to the whole, and calls nothing at all nothing' {
        Get-PSMutantCoveragePercent -Command @((Ran 1 $true), (Ran 2 $true), (Ran 3 $false)) | Should-Be 66.66
        Get-PSMutantCoveragePercent -Command @((Ran 1 $true)) | Should-Be 100
        Get-PSMutantCoveragePercent -Command @() | Should-Be 0
    }

    It 'is judged by the coverage script from the files of the parts' {
        $files = foreach ($p in $script:one, $script:two) {
            $file = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
            ConvertTo-Json -InputObject $p | Set-Content -LiteralPath $file
            $file
        }
        $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Measure-PSMutantCoverage.ps1'
        { & $script -FromFile $files 6>$null } | Should-Throw -ExceptionMessage 'Coverage 66.66% is below the required 100%'
        & $script -FromFile $files -Minimum 66 6>$null | Should-BeNull
    }
}

Describe 'the suite in two processes' {
    BeforeAll {
        $script:part = Get-PSMutantTestPart -Name 'A.Tests.ps1', 'Slow.Tests.ps1', 'B.Tests.ps1' -Named 'Slow.Tests.ps1'
        function script:Run([string]$Part, [int]$ExitCode, [int]$Count) {
            [pscustomobject]@{ Part = $Part; ExitCode = $ExitCode; Output = @('[+] a test', (Get-PSMutantTestPartMark -Part $Part -FileCount $Count)) }
        }
    }

    It 'puts every test file in exactly one part, one that nobody named too' {
        @($script:part.Keys) | Should-BeCollection @('named-files', 'other-files')
        $script:part['named-files'] | Should-BeCollection @('Slow.Tests.ps1')
        $script:part['other-files'] | Should-BeCollection @('A.Tests.ps1', 'B.Tests.ps1')
    }

    It 'refuses a part without files' {
        { Get-PSMutantTestPart -Name 'A.Tests.ps1', 'S.Tests.ps1' -Named 'S.Tests.ps1', 'Gone.Tests.ps1' } | Should-Throw -ExceptionMessage '*there is no Gone.Tests.ps1. Correct*'
        { Get-PSMutantTestPart -Name 'S.Tests.ps1' -Named 'S.Tests.ps1' } | Should-Throw -ExceptionMessage '*there is no test file for the second.'
    }

    It 'divides the reversed run in another way, so that files apart in one run meet in the other' {
        @($script:PSMutantReversedTestPart | Where-Object { $_ -in $script:PSMutantFirstTestPart }).Count | Should-Be 0
        $have = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' | ForEach-Object Name)
        foreach ($list in $script:PSMutantReversedTestPart, $script:PSMutantFirstTestPart) { (Get-PSMutantTestPart -Name $have -Named $list).Count | Should-Be 2 }
    }

    It 'passes when both parts ran all their files' {
        Get-PSMutantTestPartFault -Part $script:part -Run (Run 'other-files' 0 2), (Run 'named-files' 0 1) | Should-BeNull
    }

    It 'fails, and says which part, when one <Name>' -ForEach @(
        @{ Name = 'failed'; Code = 1; Count = 2; Say = 'other-files failed with exit code 1.' }
        # The mark is there and says less than the files that were asked for.
        @{ Name = 'ran a file less'; Code = 0; Count = 1; Say = 'other-files ended without saying that all its 2 test file(s) ran.' }
    ) {
        Get-PSMutantTestPartFault -Part $script:part -Run (Run 'named-files' 0 1), (Run 'other-files' $Code $Count) |
            Should-Be "The suite is not green. $Say The output of each part is above."
    }

    It 'fails when a part did not run, and names both when both are wrong' {
        Get-PSMutantTestPartFault -Part $script:part -Run @(Run 'named-files' 3 1) |
            Should-Be 'The suite is not green. named-files failed with exit code 3. other-files did not run. The output of each part is above.'
        Get-PSMutantTestPartFault -Part $script:part -Run @() | Should-BeLikeString '*named-files did not run. other-files did not run.*'
    }

    It 'runs both parts for real, and is not fooled by a test that ends its process' {
        # Exit code 0, and the tests after it never ran.
        $dir = Join-Path $TestDrive 'suite'
        $null = New-Item -ItemType Directory -Path (Join-Path $dir 'deeper')
        # In a subfolder, where it counts too.
        Set-Content -LiteralPath (Join-Path $dir 'deeper/B.Tests.ps1') -Value "Describe 'b' { It 'fails' { 1 | Should-Be 2 } }"
        Set-Content -LiteralPath (Join-Path $dir 'A.Tests.ps1') -Value "Describe 'a' { It 'passes' { 1 | Should-Be 1 } }"
        foreach ($file in $script:PSMutantFirstTestPart) {
            Set-Content -LiteralPath (Join-Path $dir $file) -Value "Describe 'e' { It 'ends' { [Environment]::Exit(0) } }"
        }
        $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Invoke-PSMutantUnitTest.ps1'
        { & $script -Path $dir -PesterVersion (Get-Module Pester).Version 6>$null } |
            Should-Throw -ExceptionMessage "The suite is not green. named-files ended without saying that all its $($script:PSMutantFirstTestPart.Count) test file(s) ran. other-files failed with exit code 1. The output of each part is above."
        # Hidden, and its tests would pass: left out without a word, nobody would know that it never ran.
        $hidden = Join-Path $dir 'deeper/.C.Tests.ps1'
        Set-Content -LiteralPath $hidden -Value "Describe 'c' { It 'passes' { 1 | Should-Be 1 } }"
        if ($IsWindows) { [System.IO.File]::SetAttributes($hidden, [System.IO.FileAttributes]::Hidden) }
        { & $script -Path $dir -PesterVersion (Get-Module Pester).Version 6>$null } |
            Should-Throw -ExceptionMessage 'These test files are hidden: .C.Tests.ps1. Pester does not open a hidden file by its own path. Make them visible.'
    }

    It 'runs each part in the reversed order, and names a variable that a test left behind' {
        $dir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'reversed')).FullName
        $seen = Join-Path $dir 'seen.txt'
        foreach ($file in @('A.Tests.ps1', 'B.Tests.ps1') + $script:PSMutantReversedTestPart) {
            Set-Content -LiteralPath (Join-Path $dir $file) -Value "Describe 'x' { It 'notes' { Add-Content -LiteralPath '$seen.$($file -like '?.Tests.ps1')' -Value '$file' } }"
        }
        $ask = @{ Path = $dir; PesterVersion = (Get-Module Pester).Version; Reverse = $true }
        $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Invoke-PSMutantUnitTest.ps1'
        & $script @ask 6>$null | Should-BeLikeString 'The whole suite passed: 7 test file(s) in 2 processes.'
        Get-Content -LiteralPath "$seen.True" | Should-BeCollection @('B.Tests.ps1', 'A.Tests.ps1')
        Get-Content -LiteralPath "$seen.False" | Should-BeCollection @($script:PSMutantReversedTestPart | Sort-Object -Descending)
        $leak = 'PSMUT_LEFT'
        Set-Content -LiteralPath (Join-Path $dir 'A.Tests.ps1') -Value "Describe 'x' { It 'leaves' { [Environment]::SetEnvironmentVariable('$leak', 'secret') } }"
        $out = [System.Collections.Generic.List[string]]::new()
        { & $script @ask 6>&1 | ForEach-Object { $out.Add("$_") } } | Should-Throw -ExceptionMessage '*other-files failed with exit code 1.*'
        $out -join "`n" | Should-BeLikeString "*env:$leak*"
        $out -join "`n" | Should-NotBeLikeString '*secret*'
    }

    It 'writes per part which lines of src/ its tests ran' {
        # Without these files the caller has nothing to put together, and a line that no test runs goes unseen.
        $dir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'measured')).FullName
        $root = Split-Path -Parent $PSScriptRoot
        foreach ($file in $script:PSMutantFirstTestPart) { Set-Content -LiteralPath (Join-Path $dir $file) -Value "Describe 'x' { It 'runs nothing' { 1 | Should-Be 1 } }" }
        Set-Content -LiteralPath (Join-Path $dir 'A.Tests.ps1') -Value "Describe 'x' { It 'loads one' { . '$root/src/PSMutation.Operators.ps1' } }"
        $null = & (Join-Path $root 'tools/Invoke-PSMutantUnitTest.ps1') -Path $dir -PesterVersion (Get-Module Pester).Version -CoverageFolder $dir 6>$null
        $named, $other = 'named-files', 'other-files' | ForEach-Object { , (Get-Content -LiteralPath (Join-Path $dir "$_.json") -Raw | ConvertFrom-Json) }
        $named.Count | Should-Be $other.Count
        @($named | Where-Object Ran).Count | Should-Be 0
        @($other | Where-Object Ran | ForEach-Object { Split-Path -Leaf $_.File } | Sort-Object -Unique) | Should-BeCollection @('PSMutation.Operators.ps1')
    }
}

Describe 'Get-PSMutantTimedOutLine' {
    It 'names the mutants that ran out of time in this run' {
        $row = { param($Status, $Line, $Reused) [pscustomobject]@{ File = 'src/a.ps1'; Line = $Line; Function = 'Get-A'; Description = '-lt -> -ge'; Status = $Status; Reused = $Reused } }
        $report = [pscustomobject]@{ mutants = @((& $row 'Killed' 1 $null), (& $row 'TimedOut' 2 $null), (& $row 'TimedOut' 3 $true), (& $row 'TimedOut' 4 $null)) }
        $lines = Get-PSMutantTimedOutLine -Report $report
        $lines.Count | Should-Be 3
        $lines[0] | Should-BeLikeString '2 mutant(s) ran out of time, each twice.*'
        $lines[1..2] | Should-BeCollection @('  src/a.ps1:2 Get-A: -lt -> -ge', '  src/a.ps1:4 Get-A: -lt -> -ge')
    }

    It 'says nothing when none did' {
        @(Get-PSMutantTimedOutLine -Report ([pscustomobject]@{ mutants = @([pscustomobject]@{ Status = 'Killed' }) })).Count | Should-Be 0
    }

    It 'is printed by the script that runs a part, before it can fail' {
        $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Invoke-PSMutantMutationPart.ps1') -Raw
        $text | Should-MatchString '(?s)\nGet-PSMutantTimedOutLine -Report \$report \|.*Get-GateSelfMutationFault'
    }
}

Describe 'Get-GatePesterLegFault' {
    It 'blames the module only for a child that started and failed: exit code <Code>' -ForEach @(
        @{ Code = 1; Say = 'Pester 5.7.1: PSMutant does not work correctly under it*' }
        @{ Code = 134; Say = 'Pester 5.7.1: PSMutant does not work correctly under it*' }
        @{ Code = 2; Say = 'Pester 5.7.1: unusable on this PowerShell*' }
        @{ Code = 3; Say = 'Pester 5.7.1: not installed*' }
    ) {
        Get-GatePesterLegFault -Module PSMutant -HostVersion 7.6.0 -Version '5.7.1' -ExitCode $Code -Output 'STARTED 7.6.0', 'x' | Should-BeLikeString $Say
    }

    It 'says that a child which wrote no STARTED line never started, whatever its exit code: <Code>' -ForEach @{ Code = 134 }, @{ Code = 0 }, @{ Code = 2 } {
        foreach ($output in $null, @(), @('No usable version of libssl was found')) {
            Get-GatePesterLegFault -Module PSMutant -HostVersion 7.6.0 -Version '5.7.1' -ExitCode $Code -Output $output |
                Should-BeLikeString "Pester 5.7.1: that PowerShell never started (exit code $Code), so nothing was proven about this module.*"
        }
    }

    It 'passes a leg that started and ended well' {
        Get-GatePesterLegFault -Module PSMutant -HostVersion 7.6.0 -Version '5.7.1' -ExitCode 0 -Output 'STARTED 7.6.0' | Should-BeNull
    }
}

Describe 'Get-PSMutantHostSuitePlan' {
    It 'runs a file on the chosen minors and the newest, a long one on the oldest, first, and a tool test nowhere' {
        # 7.10 is newer than 7.9, which a comparison as text gets wrong.
        $plan = Get-PSMutantHostSuitePlan -Version '7.10.1', '7.0.13', '7.8.3', '7.9.2' -File 'a', 'long', 'tool', 'b' -ToolFile 'tool' -OldestFile 'long' -Minor '7.0', '7.9'
        @($plan | ForEach-Object { "$($_.File) $($_.Version)" }) | Should-BeCollection @(
            'long 7.0.13', 'a 7.0.13', 'a 7.9.2', 'a 7.10.1', 'b 7.0.13', 'b 7.9.2', 'b 7.10.1')
    }

    It 'runs every version with -Full, and a long file on the oldest and the newest, once when that is the same one' {
        $rest = @{ File = 'a', 'long', 'tool'; ToolFile = 'tool'; OldestFile = 'long'; Minor = '7.0'; Full = $true }
        $plan = Get-PSMutantHostSuitePlan -Version '7.10.1', '7.0.13', '7.8.3' @rest
        @($plan | ForEach-Object { "$($_.File) $($_.Version)" }) | Should-BeCollection @(
            'long 7.0.13', 'long 7.10.1', 'a 7.0.13', 'a 7.8.3', 'a 7.10.1')
        @(Get-PSMutantHostSuitePlan -Version '7.8.3' @rest | Where-Object File -EQ 'long').Count | Should-Be 1
    }

    It 'runs everything on one version by itself, whichever it is' {
        # How a fault on a version that runs no tests in CI is looked into.
        $plan = Get-PSMutantHostSuitePlan -Version '7.2.24' -File 'a', 'long' -OldestFile 'long' -Minor '7.0'
        @($plan | ForEach-Object { "$($_.File) $($_.Version)" }) | Should-BeCollection @('long 7.2.24', 'a 7.2.24')
    }

    It 'names only files that exist' {
        # A renamed file would run where it was meant not to, and its old name would say nothing.
        foreach ($f in $script:PSMutantToolTestFile + $script:PSMutantOldestVersionTestFile) {
            Should-BeTrue -Actual (Test-Path -LiteralPath (Join-Path $PSScriptRoot $f)) -Because $f
        }
    }

    It 'leaves out no suite that covers a source file' {
        $config = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'psmutant.self.config.json') -Raw | ConvertFrom-Json
        $covering = @($config.tests.PSObject.Properties.Value | ForEach-Object { $_ } | Split-Path -Leaf | Select-Object -Unique)
        $plan = Get-PSMutantHostSuitePlan -Version '7.0.13', '7.1.7', '7.7.1' -File $covering
        $covering.Count | Should-BeGreaterThan 0
        @($plan).Count | Should-Be (3 * $covering.Count)
    }
}

Describe 'Get-PSMutantHostLegFault' {
    It 'passes a leg that ran as the version meant, and says otherwise why not: <Say>' -ForEach @(
        @{ Code = 0; Output = @('STARTED 7.2.24', 'PowerShell 7.2.24: identical'); Say = $null }
        # Another version in the folder of this one: its own small run passes, and 7.2 was never tried.
        @{ Code = 0; Output = @('STARTED 7.1.7', 'PowerShell 7.1.7: identical'); Say = 'PowerShell 7.2.24: another version ran (STARTED 7.1.7)*' }
        @{ Code = 0; Output = @(); Say = 'PowerShell 7.2.24: that PowerShell never started (exit code 0)*' }
        @{ Code = 3; Output = @('STARTED 7.2.24'); Say = 'PowerShell 7.2.24: Pester 5.7.1 not visible*' }
        @{ Code = 4; Output = @('STARTED 7.2.24'); Say = 'PowerShell 7.2.24: the FIXTURE does not run there*' }
        @{ Code = 1; Output = @('STARTED 7.2.24'); Say = 'PowerShell 7.2.24: PSMutant does not behave identically on it (exit code 1).' }
    ) {
        $fault = Get-PSMutantHostLegFault -Version '7.2.24' -ExitCode $Code -Output $Output -PesterVersion '5.7.1'
        if ($null -eq $Say) { $fault | Should-BeNull } else { $fault | Should-BeLikeString $Say }
    }
}

Describe 'Get-PSMutantHostSuiteFault' {
    BeforeAll {
        function LegFault {
            param([int]$Code = 0, [switch]$TimedOut, $Output = @('STARTED 7.0.13'), $Found = @("a.ps1`tone", "a.ps1`ttwo", "b.ps1`tthree"), $Passed = @("a.ps1`tone", "a.ps1`ttwo"))
            Get-PSMutantHostSuiteFault -Version '7.0.13' -File 'a.ps1' -ExitCode $Code -Output $Output -Found $Found -Passed $Passed -TimedOut:$TimedOut
        }
    }

    It 'passes when every test this host finds in the file passed there' {
        LegFault | Should-BeNull
    }

    It 'says why nothing was proven: <Say>' -ForEach @(
        @{ Case = @{ Output = @('No usable version of libssl was found'); Code = 134 }; Say = '*never started (exit code 134)*' }
        @{ Case = @{ Output = $null }; Say = '*never started (exit code 0)*' }
        @{ Case = @{ Output = @('STARTED 7.0.1') }; Say = '*another version ran (STARTED 7.0.1)*' }
        @{ Case = @{ Code = 2 }; Say = '*Pester did not load there*' }
        @{ Case = @{ Code = -1; TimedOut = $true }; Say = '*still running at its time limit*' }
        @{ Case = @{ Found = @("b.ps1`tthree") }; Say = '*this host found no test in it*' }
        @{ Case = @{ Passed = $null }; Say = '*stopped before their end*' }
    ) {
        LegFault @Case | Should-BeLikeString "PowerShell 7.0.13, a.ps1: $Say"
    }

    It 'blames a test for any other exit code: <Code>' -ForEach @{ Code = 1 }, @{ Code = 134 } {
        LegFault -Code $Code | Should-BeLikeString '*a test fails there, named above*'
    }

    It 'names a test that did not run there, and only that one' {
        LegFault -Passed "a.ps1`tone" | Should-Be 'PowerShell 7.0.13, a.ps1: 1 test(s) that run on this host were skipped or not found there: two.'
        # A run without any passed test comes to its end too, with an empty list.
        LegFault -Passed @() | Should-BeLikeString '*2 test(s)*'
    }

    It 'misses a test that needs PowerShell 7.4 from that version on, and not before' {
        $found = @("a.ps1`tone", "a.ps1`ttwo`tNeedsPowerShell7.4")
        LegFault -Found $found -Passed "a.ps1`tone" | Should-BeNull
        Get-PSMutantHostSuiteFault -Version '7.4.22' -File 'a.ps1' -ExitCode 0 -Output 'STARTED 7.4.22' -Found $found -Passed "a.ps1`tone" |
            Should-BeLikeString '*: two.'
        # Only that tag. Any other one says nothing about a version.
        LegFault -Found "a.ps1`tone", "a.ps1`ttwo`tOther" -Passed "a.ps1`tone" | Should-BeLikeString '*: two.'
    }

    It 'counts the cases of a test, and tells names apart by case' {
        LegFault -Found "a.ps1`tone", "a.ps1`tone" -Passed "a.ps1`tone" | Should-BeLikeString '*: one.'
        LegFault -Found "a.ps1`tone", "a.ps1`tONE" -Passed "a.ps1`tone", "a.ps1`tone" | Should-BeLikeString '*: ONE.'
    }
}

Describe 'ConvertFrom-GateYamlScalar' {
    It 'reads <Text> as <Value>' -ForEach @(
        @{ Text = ' Unit tests '; Value = 'Unit tests' }
        @{ Text = ' "Unit tests" # why'; Value = 'Unit tests' }
        @{ Text = " 'it''s # one'"; Value = "it's # one" }
        @{ Text = " Main's report # why"; Value = "Main's report" }
        @{ Text = ' a#b'; Value = 'a#b' }
        @{ Text = ' # only a comment'; Value = '' }
        # Not decoded, so it is refused instead of guessed.
        @{ Text = ' "a\tb"'; Value = '"a\tb"' }
    ) {
        ConvertFrom-GateYamlScalar -Text $Text | Should-Be $Value
    }
}

Describe 'Get-GateProcessStateFault' {
    It 'says nothing about a run that put everything back' {
        Get-GateProcessStateFault -Before @{ 'env:PATH' = '/usr/bin'; 'env:HOME' = '/home/x' } `
            -After @{ 'env:PATH' = '/usr/bin'; 'env:HOME' = '/home/x' } | Should-BeNull
    }

    It 'says nothing when there was nothing to compare' {
        # Paired with the case above rather than left out: an empty environment must read as
        # clean, not as every variable having been removed.
        Get-GateProcessStateFault -Before @{} -After @{} | Should-BeNull
    }

    It 'names a variable the run added' {
        Get-GateProcessStateFault -Before @{} -After @{ 'env:PSMUT_LEAK' = '1' } |
            Should-BeLikeString '*added: env:PSMUT_LEAK*'
    }

    It 'names a variable the run removed' {
        # This repo's actual failure: Output.Tests.ps1 cleared GITHUB_ACTIONS in an AfterEach and
        # never put it back, so every file after it ran in a different environment.
        Get-GateProcessStateFault -Before @{ 'env:GITHUB_ACTIONS' = 'true' } -After @{} |
            Should-BeLikeString '*removed: env:GITHUB_ACTIONS*'
    }

    It 'names a variable the run changed' {
        Get-GateProcessStateFault -Before @{ 'env:TERM' = 'xterm' } -After @{ 'env:TERM' = 'dumb' } |
            Should-BeLikeString '*changed: env:TERM*'
    }

    It 'treats a change of CASE as a change' {
        # The comparison is -cne, not -ne. A case-insensitive compare calls 'true' and 'True'
        # equal, and a variable read case-sensitively downstream is then reported as untouched.
        # The one input that tells the two operators apart.
        Get-GateProcessStateFault -Before @{ 'env:CI' = 'true' } -After @{ 'env:CI' = 'TRUE' } |
            Should-BeLikeString '*changed: env:CI*'
    }

    It 'withholds the values' {
        # Not tidiness. An environment variable holds tokens as often as it holds flags, and this
        # message is printed into a build log anyone can read. The key says which variable; the
        # value would say what it was.
        $fault = Get-GateProcessStateFault -Before @{ 'env:TOKEN' = 'ghp_secret' } `
            -After @{ 'env:TOKEN' = 'ghp_other' }
        $fault | Should-BeLikeString '*env:TOKEN*'
        $fault | Should-NotBeLikeString '*ghp_secret*'
        $fault | Should-NotBeLikeString '*ghp_other*'
    }

    It 'reports all three kinds at once, and every key in each' {
        # One fault per run, so a message that stopped at the first kind would send the reader
        # back for another round per variable.
        $fault = Get-GateProcessStateFault `
            -Before @{ 'env:GONE_A' = '1'; 'env:GONE_B' = '1'; 'env:SAME' = 'x'; 'env:MOVED' = 'x' } `
            -After @{ 'env:SAME' = 'x'; 'env:MOVED' = 'y'; 'env:NEW' = '1' }
        $fault | Should-BeLikeString '*added: env:NEW*'
        $fault | Should-BeLikeString '*removed: env:GONE_A, env:GONE_B*'
        $fault | Should-BeLikeString '*changed: env:MOVED*'
        $fault | Should-NotBeLikeString '*env:SAME*'
    }
}

Describe 'a pin is watched, not just written down' {
    # A pin is a decision that was correct on the day it was made. Nothing watched them, and
    # the failure is asymmetric: a stale pin never breaks the build, it just quietly stops
    # protecting you. A consumer's pin on a gating module sat at 0.1.0 across two majors --
    # one of which fixed a bug that scored every mutant killed -- and its CI stayed green.

    It 'reports a pin the gallery has moved past' {
        Get-GateStalePinFault -Name 'Pester' -Pinned '5.0.0' -Latest '6.1.0' |
            Should-MatchString ([regex]::Escape('6.1.0 is available'))
    }

    It 'says nothing when the pin is the newest release' {
        # First kept case: a checker that faulted on every pin would pass the test above and
        # file an issue every week about nothing.
        Should-BeNull -Actual (Get-GateStalePinFault -Name 'Pester' -Pinned '6.1.0' -Latest '6.1.0')
    }

    It 'says nothing when the pin is ahead of the gallery' {
        # Compared as versions, not strings: as text, 6.1.0 sorts after 10.0.0. A prerelease
        # or a yanked version leaves a pin ahead, and calling that stale would send someone to
        # downgrade.
        Should-BeNull -Actual (Get-GateStalePinFault -Name 'Pester' -Pinned '10.0.0' -Latest '6.1.0')
    }

    It 'reports an unreachable gallery as unknown, not as current' {
        # The case that decides whether this is worth having. Find-Module returns nothing both
        # when a module is current and when the gallery cannot be reached, so treating them
        # alike would make every run report all-clear -- a watcher that has silently stopped
        # being able to fail, which is the very shape it was built to catch.
        Get-GateStalePinFault -Name 'Pester' -Pinned '6.1.0' -Latest '' |
            Should-MatchString 'freshness is unknown'
    }
}

Describe 'the compatibility legs are judged on reach, not freshness' {
    # "Is there a newer version" is the WRONG QUESTION here, and asking it was a real mistake:
    # the first version of the watcher reported 5.8.0 as stale against 6.1.0. Taking that advice
    # would have made the compatibility guard run under the same Pester as the suite, proving
    # nothing about the range the manifest promises while looking more up to date.
    #
    # The pin became a LIST in #161, and the invariant moved with it: not "differs from the
    # estate pin" -- the newest leg legitimately IS the estate version -- but "still reaches
    # below it, and covers the declared floor".

    It 'accepts the list this repo actually ships' {
        Should-BeNull -Actual (Get-PSMutantCompatPinFault -EstateVersion '6.1.0' `
                -CompatVersion @('5.2.2', '5.3.3', '5.8.0', '6.1.0') -FloorVersion '5.2.0')
    }

    It 'refuses a list with no leg older than the estate pin' {
        # The list creeping up until every leg matches the suite's own Pester. It would pass
        # every other gate and prove nothing.
        Get-PSMutantCompatPinFault -EstateVersion '6.1.0' -CompatVersion @('6.1.0') -FloorVersion '5.2.0' |
            Should-MatchString 'proves nothing'
    }

    It 'refuses a list that does not cover the declared floor' {
        # #161 itself: the number consumers are given was never executed. A leg has to cover the
        # floor's MINOR -- the exact patch is free to advance under the newest-patch rule.
        Get-PSMutantCompatPinFault -EstateVersion '6.1.0' -CompatVersion @('5.8.0') -FloorVersion '5.2.0' |
            Should-MatchString 'no leg on Pester 5.2'
    }

    It 'accepts a leg on the floor MINOR with a different patch' {
        # The other half of that pair, so the test above pins "covers the minor" rather than
        # "equals the floor exactly" -- which would freeze the one leg the rule says should move.
        Should-BeNull -Actual (Get-PSMutantCompatPinFault -EstateVersion '6.1.0' `
                -CompatVersion @('5.2.9', '6.1.0') -FloorVersion '5.2.0')
    }

    It 'refuses a duplicated leg' {
        Get-PSMutantCompatPinFault -EstateVersion '6.1.0' -CompatVersion @('5.2.2', '5.2.2') -FloorVersion '5.2.0' |
            Should-MatchString 'twice'
    }

    It 'refuses an empty list' {
        Get-PSMutantCompatPinFault -EstateVersion '6.1.0' -CompatVersion @() -FloorVersion '5.2.0' |
            Should-MatchString 'must both be set'
    }

    It 'refuses a missing floor rather than skipping the floor check' {
        Get-PSMutantCompatPinFault -EstateVersion '6.1.0' -CompatVersion @('5.2.2') -FloorVersion '' |
            Should-MatchString 'floor is not set'
    }
}

Describe 'Get-PSMutantPesterFloor' {
    # The floor is READ from the guard that enforces it, not repeated. #161 is what happens when
    # the manifest, the README and the code each carry their own copy and nothing compares them.

    It 'reads the version the guard actually enforces' {
        Get-PSMutantPesterFloor -Line @(
            "    if (`$loaded.Version -lt [version]'5.2.0') { throw `$x }") | Should-Be '5.2.0'
    }

    It 'follows the guard when it moves, rather than pinning a number here' {
        Get-PSMutantPesterFloor -Line @(
            "    if (`$loaded.Version -lt [version]'7.9.1') { throw `$x }") | Should-Be '7.9.1'
    }

    It 'returns null when no guard is present, so the caller refuses rather than guesses' {
        Should-BeNull -Actual (Get-PSMutantPesterFloor -Line @('# nothing here', '$x = 1'))
    }
}

Describe 'the shipped pins.env is itself a claim, so it is asserted here' {
    # The gate proves whatever PESTER_COMPAT_VERSIONS names, so the LIST IS the compatibility
    # claim. A leg silently dropped narrows the promise without narrowing what the README says,
    # and the run stays green -- the shape this project refuses everywhere else.
    BeforeAll {
        $script:repoRoot = Split-Path -Parent $PSScriptRoot
        $script:pinLines = Get-Content -LiteralPath (Join-Path $script:repoRoot '.github/pins.env')
    }

    It 'declares every key the workflows require' {
        # The workflows assert this at run time; asserting it here means a missing pin fails in
        # the suite rather than five minutes into a job.
        foreach ($k in 'PESTER_VERSION', 'PESTER_COMPAT_VERSIONS', 'PESTER_COMPAT_EXEMPT_MINORS',
            'PS_COMPAT_VERSIONS', 'PS_COMPAT_EXEMPT_MINORS', 'PS_COMPAT_PESTER', 'PSSA_VERSION',
            'PSCOMPLEXITY_VERSION', 'CONVERTTOSARIF_VERSION', 'PSSA_PATHS') {
            Get-GatePinValue -Line $script:pinLines -Name $k |
                Should-NotBeNull -Because "pins.env must define $k"
        }
    }

    It 'lists a leg for every supported Pester minor, from the floor upward' {
        # Minors, not exact patches: a patch may be superseded and the pin bumped, but a whole
        # minor disappearing means a range nobody tests any more. No exact-version assertion
        # here for the same reason -- every leg is the newest patch of its minor, including the
        # floor's, so pinning one exactly would freeze the single leg the rule says should move.
        $versions = @((Get-GatePinValue -Line $script:pinLines -Name 'PESTER_COMPAT_VERSIONS') -split ' ' |
                Where-Object { $_ })
        $minors = @($versions | ForEach-Object { $v = [version]$_; "$($v.Major).$($v.Minor)" })
        foreach ($m in '5.2', '5.3', '5.4', '5.5', '5.6', '5.7', '5.8', '5.9', '6.0', '6.1', '6.2', '6.3') {
            $minors | Should-ContainCollection $m -Because "no leg covers Pester $m"
        }
    }

    It 'states in CLAUDE.md the estate pin the pins file actually names' {
        # CLAUDE.md is where a maintainer reads which Pester the estate runs, and it carried the
        # previous pin after pins.env moved -- nothing compared them. It ALSO names older Pesters on
        # purpose, as measurements in recorded history, so neither "every version here is pinned"
        # nor "this version is pinned somewhere" can be the rule: the first fails on correct history
        # and the second passed on the stale number, which is still a compatibility leg.
        #
        # So the claim is one anchored sentence the file carries deliberately, and it is compared
        # for EQUALITY. Rewording that sentence fails here rather than leaving it unchecked.
        $claude = Get-Content -LiteralPath (Join-Path $script:repoRoot 'CLAUDE.md') -Raw
        $estate = Get-GatePinValue -Line $script:pinLines -Name 'PESTER_VERSION'
        $pattern = '\*\*The test estate\*\* is pinned to exactly \*\*(?<v>\d+\.\d+\.\d+)\*\*'
        $found = [regex]::Match($claude, $pattern)
        $found.Success | Should-BeTrue -Because "CLAUDE.md no longer matches /$pattern/, so nothing checks the estate pin it states"
        $found.Groups['v'].Value | Should-Be $estate
    }

    It 'states the estate pin the pins file actually names' {
        # The README writes the estate pin out TWICE -- once in prose, once in a runnable
        # Import-Module line -- and it is a PACKAGED file, so it goes stale on every bump and
        # nothing noticed: it said 6.1.0 while pins.env had moved on, telling a contributor to
        # install a Pester CI does not run. A sentence nobody checks is what this repo replaces
        # with a test.
        #
        # Equality, not membership, and that is the whole point: the version it went stale AT is
        # still a compatibility leg, so a rule that only asked "is this version pinned somewhere"
        # would have passed on exactly the wording that was wrong.
        $readme = Get-Content -LiteralPath (Join-Path $script:repoRoot 'README.md') -Raw
        $estate = Get-GatePinValue -Line $script:pinLines -Name 'PESTER_VERSION'

        foreach ($pattern in 'written against \*\*Pester (?<v>\d+\.\d+\.\d+)\*\*',
            'Import-Module Pester -RequiredVersion (?<v>\d+\.\d+\.\d+)') {
            $found = [regex]::Match($readme, $pattern)
            # A rewording must FAIL here rather than pass quietly. A claim-checking test that
            # stops finding its claim has stopped checking anything, which is the same defect as
            # the stale sentence it was written for.
            $found.Success | Should-BeTrue -Because "README no longer matches /$pattern/, so nothing checks the estate pin it states"
            $found.Groups['v'].Value | Should-Be $estate
        }
    }

    It 'names no other Pester the pins file does not' {
        # The backstop under the two exact claims above: every OTHER Pester version the README
        # hands a contributor must be one the pins name, or the floor the module's own guard
        # enforces. Membership is right here -- the README legitimately cites the floor as the
        # promise and one leg as an example, and which number belongs in which sentence is the
        # README's business rather than this test's.
        $readme = @(Get-Content -LiteralPath (Join-Path $script:repoRoot 'README.md'))
        $named = @($readme | Where-Object { $_ -match 'Pester' } |
                ForEach-Object { [regex]::Matches($_, '\d+\.\d+\.\d+') | ForEach-Object { $_.Value } } |
                Sort-Object -Unique)
        # Without this the assertion below passes against a README naming no version at all,
        # which is the vacuous shape every other list check here is written to avoid.
        $named.Count | Should-BeGreaterThan 0 -Because 'a README naming no Pester would pass this vacuously'

        $allowed = @(Get-GatePinValue -Line $script:pinLines -Name 'PESTER_VERSION') +
            @((Get-GatePinValue -Line $script:pinLines -Name 'PESTER_COMPAT_VERSIONS') -split ' ' |
                Where-Object { $_ }) +
            @(Get-PSMutantPesterFloor -Line (Get-Content -LiteralPath (Join-Path $script:repoRoot 'src/PSMutation.Pester.ps1')))
        foreach ($v in $named) {
            $allowed | Should-ContainCollection $v -Because "the README tells a contributor about Pester $v, which is neither the estate pin, a compatibility leg, nor the floor"
        }
    }

    It 'lists a PowerShell version for every supported minor' {
        # The manifest's PowerShellVersion is the floor consumers are told; this list is what
        # executes against it. A minor quietly dropped here narrows what is PROVEN without
        # narrowing what is PROMISED, and the run stays green -- which is the shape the whole
        # freshness watcher exists to catch, caught here a week earlier and for free.
        #
        # The ceiling is open on purpose: the runners' own PowerShell is newer than anything
        # listed, the ordinary suite covers it, and that exemption is declared in pins.env
        # rather than left as a silence.
        $versions = @((Get-GatePinValue -Line $script:pinLines -Name 'PS_COMPAT_VERSIONS') -split ' ' |
                Where-Object { $_ })
        $minors = @($versions | ForEach-Object { $v = [version]$_; "$($v.Major).$($v.Minor)" })

        $manifest = Import-PowerShellDataFile (Join-Path $script:repoRoot 'PSMutant.psd1')
        $floor = [version]$manifest.PowerShellVersion
        $minors | Should-ContainCollection "$($floor.Major).$($floor.Minor)" `
            -Because 'the declared floor must be one of the versions actually run'
        foreach ($m in '7.0', '7.1', '7.2', '7.3', '7.4', '7.5', '7.7') {
            $minors | Should-ContainCollection $m -Because "no leg covers PowerShell $m"
        }
    }

    It 'exempts only minors that are neither covered nor imaginary, in <ExemptKey>' -ForEach @(
        @{ ExemptKey = 'PESTER_COMPAT_EXEMPT_MINORS'; ListKey = 'PESTER_COMPAT_VERSIONS' }
        @{ ExemptKey = 'PS_COMPAT_EXEMPT_MINORS'; ListKey = 'PS_COMPAT_VERSIONS' }
    ) {
        # An exemption is a claim, and the watcher fails a claim that stopped describing
        # anything. Asserting the shape here means a typo fails in the suite rather than as a
        # weekly issue nobody reads. Both lists, because the watcher reads both: a rule asserted
        # for one of them is how the two came to differ without anybody deciding they should.
        $exempt = @((Get-GatePinValue -Line $script:pinLines -Name $ExemptKey) -split ' ' |
                Where-Object { $_ })
        $minors = @((Get-GatePinValue -Line $script:pinLines -Name $ListKey) -split ' ' |
                Where-Object { $_ } | ForEach-Object { $v = [version]$_; "$($v.Major).$($v.Minor)" })
        $minors.Count | Should-BeGreaterThan 0 -Because "$ListKey must hold legs, or there is nothing to compare an exemption with"
        foreach ($e in $exempt) {
            $e | Should-MatchString '^\d+\.\d+$' -Because 'an exemption names a minor, not a full version'
            $minors | Should-NotContainCollection $e -Because "$e is exempted and also covered by a leg; one of the two is wrong"
        }
    }

    It 'exempts from the PowerShell legs only the PowerShell this runner ships' -Skip:($env:GITHUB_ACTIONS -ne 'true') {
        # The exemption's REASON is that the ordinary suite already runs under that minor -- true
        # only on the runner, so only checked there. Every CI leg runs this suite, so the first PR
        # after the runner image moves fails here, naming the cause, instead of the old minor
        # losing all coverage while the weekly watcher stays quiet. Reading the variable is safe
        # beside parallel workers; only WRITING process state races.
        $exempt = @((Get-GatePinValue -Line $script:pinLines -Name 'PS_COMPAT_EXEMPT_MINORS') -split ' ' |
                Where-Object { $_ })
        $faults = @(Get-GateExemptHostFault -ExemptMinor $exempt -HostVersion $PSVersionTable.PSVersion)
        $faults -join [Environment]::NewLine | Should-Be '' -Because "this host runs PowerShell $($PSVersionTable.PSVersion)"
    }

    It 'starts the legs at the floor the module actually enforces' {
        # The two must agree, and #161 is what happens when they do not: the promise said 5.0.0,
        # the code needed 5.2.0, and nothing compared them. Read from the guard rather than
        # repeated, so this fails when either side moves alone.
        $floor = [version](Get-PSMutantPesterFloor -Line (
                Get-Content -LiteralPath (Join-Path $script:repoRoot 'src/PSMutation.Pester.ps1')))
        $versions = @((Get-GatePinValue -Line $script:pinLines -Name 'PESTER_COMPAT_VERSIONS') -split ' ' |
                Where-Object { $_ })
        $lowest = @($versions | ForEach-Object { [version]$_ } | Sort-Object)[0]
        "$($lowest.Major).$($lowest.Minor)" | Should-Be "$($floor.Major).$($floor.Minor)"
    }

    It 'is free of a fault by its own rule' {
        # The rule is unit-tested above against fixtures; this runs it over what actually ships,
        # which is the part a fixture cannot certify.
        $floor = Get-PSMutantPesterFloor -Line (
            Get-Content -LiteralPath (Join-Path $script:repoRoot 'src/PSMutation.Pester.ps1'))
        Should-BeNull -Actual (Get-PSMutantCompatPinFault `
                -EstateVersion (Get-GatePinValue -Line $script:pinLines -Name 'PESTER_VERSION') `
                -CompatVersion @((Get-GatePinValue -Line $script:pinLines -Name 'PESTER_COMPAT_VERSIONS') -split ' ' |
                    Where-Object { $_ }) `
                -FloorVersion $floor)
    }
}

Describe 'the declared PowerShell floor and the legs that execute it' {
    # #157 in one rule. The manifest declared 7.2 and nothing ever ran on it; a floor nothing
    # executes is a claim, not a guarantee. This is what makes the two move together.

    It 'accepts the configuration this repo actually ships' {
        Should-BeNull -Actual (Get-PSMutantHostFloorFault -Declared '7.2' `
                -Leg @('7.2.24', '7.3.12', '7.4.19', '7.5.10'))
    }

    It 'refuses a floor no leg covers' {
        # Lowering the floor without adding its leg recreates the exact defect being closed.
        Get-PSMutantHostFloorFault -Declared '7.0' -Leg @('7.2.24', '7.4.19') |
            Should-MatchString 'no leg on PowerShell 7.0'
    }

    It 'refuses a leg BELOW the declared floor' {
        # The other direction, and it is not symmetric: such a leg either proves something nobody
        # promised, or goes red for a version consumers were told not to use.
        Get-PSMutantHostFloorFault -Declared '7.2' -Leg @('7.0.13', '7.2.24') |
            Should-MatchString 'BELOW the declared floor'
    }

    It 'covers the floor by MINOR, so the patch stays free to advance' {
        # Paired with the refusal above so this pins "the minor is covered" rather than "the patch
        # equals the floor" -- which would freeze the one leg the newest-patch rule says moves.
        Should-BeNull -Actual (Get-PSMutantHostFloorFault -Declared '7.2' -Leg @('7.2.99', '7.4.19'))
    }

    It 'refuses an empty leg list rather than passing over zero hosts' {
        Get-PSMutantHostFloorFault -Declared '7.2' -Leg @() | Should-MatchString 'zero hosts'
    }

    It 'refuses a manifest with no declared floor' {
        Get-PSMutantHostFloorFault -Declared '' -Leg @('7.2.24') | Should-MatchString 'no PowerShellVersion'
    }

    It 'holds for the manifest and pins that actually ship' {
        # The rule is unit-tested above against fixtures; this runs it over what ships, which is
        # the part a fixture cannot certify.
        $root = Split-Path -Parent $PSScriptRoot
        $declared = (Import-PowerShellDataFile (Join-Path $root 'PSMutant.psd1')).PowerShellVersion
        $legs = @((Get-GatePinValue -Line (Get-Content (Join-Path $root '.github/pins.env')) `
                    -Name 'PS_COMPAT_VERSIONS') -split ' ' | Where-Object { $_ })
        Should-BeNull -Actual (Get-PSMutantHostFloorFault -Declared $declared -Leg $legs)
    }

    It 'pins a Pester for those legs, because this module cannot run without one' {
        # PSMutant DRIVES Pester, so a PowerShell leg cannot avoid choosing a version -- and
        # resolving by name takes the newest. Measured: Pester 6.1.0 fails on PowerShell 7.2 with
        # "Unable to find type [PesterConfiguration]" and works on 7.4, while its own manifest
        # claims PowerShellVersion 5.1. Unpinned, the floor leg would fail for a reason that is
        # not about this module. A gate over a module that does NOT drive Pester needs no such
        # pin; this one does, because driving Pester is what it is for.
        $root = Split-Path -Parent $PSScriptRoot
        $pinned = Get-GatePinValue -Line (Get-Content (Join-Path $root '.github/pins.env')) -Name 'PS_COMPAT_PESTER'
        $pinned | Should-NotBeNull -Because 'PS_COMPAT_PESTER must name the Pester the PowerShell legs run under'
        [version]$pinned | Should-BeLessThan ([version]'6.0.0')
    }
}

Describe 'Get-GateExemptHostFault' {
    It 'accepts an exemption that names the host minor, whatever its patch' {
        # Patch is deliberately ignored: the runner image takes 7.6.1 without anyone deciding it,
        # and a check that failed on that would be muted within a week.
        @(Get-GateExemptHostFault -ExemptMinor @('7.6') -HostVersion '7.6.1').Count | Should-Be 0
    }

    It 'reports an exemption the host has moved past, naming both minors and the fix' {
        # The failure #230 is about: the runner moves to 7.7, and 7.6 keeps its exemption while
        # nothing runs it any more.
        $f = @(Get-GateExemptHostFault -ExemptMinor @('7.6') -HostVersion '7.7.0')
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString 'EXEMPTION: PowerShell 7.6 is exempted*this host runs 7.7.0.*'
        $f[0] | Should-BeLikeString '*Move 7.6 into PS_COMPAT_VERSIONS as a downloaded leg, and exempt 7.7 instead.'
    }

    It 'compares the minor, not the major alone' {
        # 7.6 against a 7.60 host would pass a major-only or a prefix comparison.
        @(Get-GateExemptHostFault -ExemptMinor @('7.6') -HostVersion '7.60.0').Count | Should-Be 1
    }

    It 'judges each exemption on its own' {
        $f = @(Get-GateExemptHostFault -ExemptMinor @('7.5', '7.6', '7.4') -HostVersion '7.6.0')
        ($f | ForEach-Object { $_.Split(' ')[2] }) -join ',' | Should-Be '7.5,7.4'
    }

    It 'has nothing to say about an empty exemption list' {
        @(Get-GateExemptHostFault -ExemptMinor @() -HostVersion '7.6.0').Count | Should-Be 0
    }
}

Describe 'Get-GateVersionListFault' {
    BeforeAll {
        # One shape reused: three legs at 5.0/5.1/6.0, and a feed that has more.
        $script:ours = @('5.0.4', '5.1.1', '6.0.1')
        $script:feed = @('4.9.0', '5.0.1', '5.0.4', '5.1.0', '5.1.1', '6.0.0', '6.0.1')
    }

    It 'says nothing when every leg is the newest patch of its minor' {
        # The kept case. Without it every assertion below would pass against a function that
        # returned a fault for everything.
        @(Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available $script:feed).Count | Should-Be 0
    }

    It 'reports a leg that is no longer the newest patch of its minor' {
        (Get-GateVersionListFault -Name 'X' -Ours @('5.0.1', '5.1.1', '6.0.1') -Available $script:feed) -join ' ' |
            Should-BeLikeString '*PATCH: X leg 5.0.1 is superseded by 5.0.4*'
    }

    It 'reports a released minor that no leg covers' {
        (Get-GateVersionListFault -Name 'X' -Ours @('5.0.4', '6.0.1') -Available $script:feed) -join ' ' |
            Should-BeLikeString '*MINOR: X 5.1 has been released*'
    }

    It 'reports a whole major that nothing tests' {
        (Get-GateVersionListFault -Name 'X' -Ours @('5.0.4', '5.1.1') -Available $script:feed) -join ' ' |
            Should-BeLikeString '*MAJOR: X 6.x exists*'
    }

    It 'ignores everything below the lowest leg' {
        # The floor. The feed holds 4.9.0 and the promise starts at 5.0 -- reporting it would be a
        # gap in a range the module never claimed, and the first run of this check did exactly that
        # for two whole Pester majors.
        (Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available $script:feed) -join ' ' |
            Should-NotBeLikeString '*4.9*'
    }

    It 'honours an exemption for a minor nobody covers' {
        @(Get-GateVersionListFault -Name 'X' -Ours @('5.0.4', '6.0.1') -Available $script:feed -ExemptMinor @('5.1')).Count |
            Should-Be 0
    }

    It 'refuses an exemption for a version that was never released' {
        (Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available $script:feed -ExemptMinor @('9.9')) -join ' ' |
            Should-BeLikeString '*EXEMPTION: X 9.9 is exempted but has never been released*'
    }

    It 'refuses an exemption for a minor that IS covered' {
        # Both halves of a contradiction are faults, because either one alone is a lie about the
        # list: an exemption that is also tested has stopped describing anything, exactly like a
        # stale equivalence declaration.
        (Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available $script:feed -ExemptMinor @('5.1')) -join ' ' |
            Should-BeLikeString '*exempted and also covered by a leg*'
    }

    It 'reports an unreachable feed rather than reading silence as good news' {
        (Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available @()) -join ' ' |
            Should-BeLikeString '*could not be checked*'
    }

    It 'reports an empty list rather than passing over nothing' {
        (Get-GateVersionListFault -Name 'X' -Ours @() -Available $script:feed) -join ' ' |
            Should-BeLikeString '*no compatibility versions pinned*'
    }

    It 'survives a prerelease string in the feed' {
        # A gallery feed answers with things like 6.2.0-beta1, which [version] refuses outright. One
        # such entry must not fail the whole check -- and its MINOR still counts as released.
        (Get-GateVersionListFault -Name 'X' -Ours $script:ours -Available ($script:feed + '6.2.0-beta1')) -join ' ' |
            Should-BeLikeString '*MINOR: X 6.2*'
    }
}

Describe 'Get-PSMutantGatePlan' {
    BeforeAll {
        $script:covering = @('tests/Runner.Tests.ps1', 'tests/Config.Tests.ps1')
        $script:subtrees = @('src', 'tests', 'schemas/')
        function script:Plan {
            param([string[]]$Path, [string]$EventName = 'pull_request')
            Get-PSMutantGatePlan -EventName $EventName -ChangedPath $Path -CoveringSuite $script:covering -SandboxSubtree $script:subtrees
        }
    }

    It 'skips both expensive gates for documentation alone' {
        # The case this exists for: a README or CLAUDE.md edit paying a quarter of an hour.
        $p = Plan @('README.md', 'CLAUDE.md', 'docs/notes.md', 'examples/psmutant.config.json')
        Should-BeFalse -Actual $p.SelfMutation
        Should-BeFalse -Actual $p.Compatibility
        ($p.Reason -join ' ') | Should-BeLikeString '*skipped -- none of the 4 changed file(s)*'
    }

    It 'runs both for a change to the module' {
        foreach ($f in 'src/PSMutation.Runner.ps1', 'schemas/v1/config.schema.json', 'PSMutant.psd1', 'PSMutant.psm1') {
            $p = Plan @('README.md', $f)
            Should-BeTrue -Actual $p.SelfMutation -Because "$f is module code"
            Should-BeTrue -Actual $p.Compatibility -Because "$f is module code"
        }
    }

    It 'runs both for a change to the pins or to ci.yml itself' {
        # A workflow change has to run the workflow: the run is the only proof it still works.
        foreach ($f in '.github/pins.env', '.github/workflows/ci.yml') {
            $p = Plan @($f)
            Should-BeTrue -Actual $p.SelfMutation -Because $f
            Should-BeTrue -Actual $p.Compatibility -Because $f
        }
    }

    It 'skips self-mutation, and only it, for a test file that covers nothing' {
        # The two gates read different things, so one plan answers each separately.
        $p = Plan @('tests/GateDecisions.Tests.ps1', 'tools/Test-PSMutantPackage.ps1')
        Should-BeFalse -Actual $p.SelfMutation
        Should-BeFalse -Actual $p.Compatibility
    }

    It 'runs compatibility for a test the other PowerShell versions run, also one that covers nothing' {
        Should-BeTrue -Actual (Plan @('tests/Runner.Tests.ps1')).Compatibility
        $p = Plan @('tests/EndToEnd.Tests.ps1')
        Should-BeTrue -Actual $p.Compatibility
        Should-BeFalse -Actual $p.SelfMutation
    }

    It 'runs compatibility, and only it, for the scripts the compatibility legs execute' {
        foreach ($f in 'tools/Test-PSMutantPesterCompatibility.ps1', 'tools/Test-PSMutantPowerShellCompatibility.ps1') {
            $p = Plan @($f)
            Should-BeFalse -Actual $p.SelfMutation -Because "$f is not run by self-mutation"
            Should-BeTrue -Actual $p.Compatibility -Because "$f is run by the compatibility legs"
        }
    }

    It 'runs self-mutation for the scripts that divide it and judge it' {
        # A mistake in one of them can leave mutants out, and only the run itself would show it.
        foreach ($f in 'tools/MutationParts.ps1', 'tools/Invoke-PSMutantMutationPart.ps1', 'tools/GateDecisions.ps1', 'tools/shared/CiJobs.ps1', 'tools/shared/Versions.ps1') {
            Should-BeTrue -Actual (Plan @($f)).SelfMutation -Because $f
        }
        foreach ($f in 'tools/GateDecisions.ps1', 'tools/shared/CiJobs.ps1', 'tools/shared/Versions.ps1') {
            Should-BeTrue -Actual (Plan @($f)).Compatibility -Because $f
        }
    }

    It 'runs both for the script that decides whether they run' {
        $p = Plan @('tools/Get-PSMutantGatePlan.ps1')
        Should-BeTrue -Actual $p.SelfMutation
        Should-BeTrue -Actual $p.Compatibility
    }

    It 'runs a gate for a path nobody listed' {
        # The allowlist is of SAFE paths. A new file nothing knows about must cost minutes, never a
        # gate -- the failure that matters is a green build over something that was not checked.
        $p = Plan @('build/something-new.ps1')
        Should-BeTrue -Actual $p.SelfMutation
        Should-BeTrue -Actual $p.Compatibility
    }

    It 'treats a Windows-style path like the one git reports' {
        Should-BeFalse -Actual (Plan @('docs\notes.md')).SelfMutation
        Should-BeTrue -Actual (Plan @('src\PSMutation.Runner.ps1')).SelfMutation
    }

    It 'runs everything outside a pull request, whatever changed' {
        # What main is green at stays fully proven, and publish.yml's check means everything ran.
        foreach ($e in 'push', 'workflow_dispatch', '') {
            $p = Plan @('README.md') -EventName $e
            Should-BeTrue -Actual $p.SelfMutation -Because "event '$e'"
            Should-BeTrue -Actual $p.Compatibility -Because "event '$e'"
        }
        ((Plan @('README.md') -EventName 'push').Reason -join ' ') | Should-BeLikeString '*a push run checks everything*'
    }

    It 'runs everything when the change list is empty or missing' {
        # A failed git diff prints nothing and exits 0. Read as "nothing changed" it would skip
        # every gate on exactly the run where the tooling broke.
        foreach ($paths in @(, @()), @(, $null), @(, @('', ''))) {
            $p = Get-PSMutantGatePlan -EventName 'pull_request' -ChangedPath $paths[0] -CoveringSuite $script:covering
            Should-BeTrue -Actual $p.SelfMutation
            Should-BeTrue -Actual $p.Compatibility
        }
        ((Plan @() ).Reason -join ' ') | Should-BeLikeString '*no changed files could be read*'
    }

    It 'names what a gate reads, and says how many more it did not name' {
        $p = Plan @('src/a.ps1', 'src/b.ps1', 'src/c.ps1', 'src/d.ps1', 'src/e.ps1')
        $p.Reason[0] | Should-Be 'SelfMutation: runs -- it reads src/a.ps1, src/b.ps1, src/c.ps1 and 2 more.'
        (Plan @('src/a.ps1')).Reason[0] | Should-Be 'SelfMutation: runs -- it reads src/a.ps1.'
    }

    It 'lets a pull request reuse main''s verdicts when it changes only scripts and files outside the sandbox' {
        $p = Plan @('src/PSMutation.Runner.ps1', 'PSMutant.psm1', 'tests/Runner.Tests.ps1', 'README.md', 'psmutant.self.config.json')
        Should-BeTrue -Actual $p.Reuse
        $p.Reason[-1] | Should-Be "Reuse: yes -- main's verdicts for every file whose key is unchanged."
        Should-BeTrue -Actual (Plan @('src\PSMutation.Glob.psm1')).Reuse
    }

    It 'evaluates every mutant when a pull request changes a file a test may read as data' {
        # A reuse key hashes what a suite RUNS; a schema or a vendored fixture it reads is invisible
        # to it. Each sandbox subtree counts, whether or not the config spells it with a slash.
        foreach ($f in 'schemas/v1/config.schema.json', 'tests/vendor/x/schema.json', 'src/data.txt', 'src\fixture.json') {
            $p = Plan @('src/PSMutation.Runner.ps1', $f)
            Should-BeTrue -Actual $p.SelfMutation -Because $f
            Should-BeFalse -Actual $p.Reuse -Because "$f is data inside the sandbox"
        }
        (Plan @('schemas/v1/config.schema.json')).Reason[-1] |
            Should-Be 'Reuse: no -- schemas/v1/config.schema.json is a file a test may read as data, which a reuse key cannot see.'
        # A name that only BEGINS like a subtree is outside it.
        Should-BeTrue -Actual (Plan @('src/a.ps1', 'srcnotes/x.json', 'testsuite.md')).Reuse
    }

    It 'never reuses outside a pull request, or when self-mutation does not run' {
        foreach ($e in 'push', 'workflow_dispatch') {
            $p = Plan @('src/a.ps1') -EventName $e
            Should-BeFalse -Actual $p.Reuse -Because "event '$e'"
            $p.Reason[-1] | Should-Be 'Reuse: no -- this run evaluates every mutant and records the keys a pull request reuses.'
        }
        Should-BeFalse -Actual (Plan @()).Reuse
        $p = Plan @('README.md')
        Should-BeFalse -Actual $p.Reuse
        $p.Reason[-1] | Should-Be 'Reuse: no -- self-mutation does not run.'
    }
}

Describe 'Get-GateUngatedJobFault' {
    BeforeAll {
        # `on:` holds an indented key before the jobs and a comment sits at column 0 between them:
        # read as a job, the first is a false alarm; read as the end of the jobs, the second hides one.
        function script:JobList {
            param([string]$Needs)
            return @('on:', '  push:', 'jobs:', '  gates:', '    runs-on: x', '# a note', '  mutation:', '    runs-on: x',
                '  test:', "    needs: $Needs", '    runs-on: x')
        }
    }

    It 'accepts an aggregate that waits for every other job' {
        @(Get-GateUngatedJobFault -Line (JobList '[gates, mutation]')) -join ' ' | Should-Be ''
    }

    It 'reads a list over several lines, and still names what is missing from it' {
        $block = @("", '      - gates', '      # why', '      - mutation')
        $flow = @("[", '      gates,', '      mutation # why', '    ]')
        foreach ($n in $block, $flow) {
            $lines = @(foreach ($l in (JobList 'HERE')) { if ($l -eq '    needs: HERE') { "    needs: $($n[0])".TrimEnd(); $n | Select-Object -Skip 1 } else { $l } })
            @(Get-GateUngatedJobFault -Line $lines) -join ' ' | Should-Be ''
            $f = @(Get-GateUngatedJobFault -Line @($lines | Where-Object { $_ -notmatch '^      (- )?mutation' }))
            $f.Count | Should-Be 1
            $f[0] | Should-BeLikeString "*does not wait for the job 'mutation'*"
        }
    }

    It 'names the job that can fail unseen, and only that one' {
        # The single-value spelling too, because that is what a workflow with one job has.
        foreach ($n in 'gates', '[gates]') {
            $f = @(Get-GateUngatedJobFault -Line (JobList $n))
            $f.Count | Should-Be 1
            $f[0] | Should-BeLikeString "*does not wait for the job 'mutation'*"
        }
    }

    It 'refuses a job name it cannot read: <_>' -ForEach '  "lint":', "  'lint':", '  lint :', '  li.nt:', '  ? lint', '  lint: { runs-on: x }', '   lint:' {
        # Unread, the job would be missing from needs without anybody noticing.
        $f = @(Get-GateUngatedJobFault -Line (@(JobList '[gates, mutation]') + $_ + '    runs-on: x'))
        $f.Count | Should-Be 1
        $f[0] | Should-MatchString "^The line '$([regex]::Escape($_.Trim()))' stands where a job's name does"
    }

    It 'refuses a workflow without the aggregate, or with nothing beside it' {
        @(Get-GateUngatedJobFault -Line @('jobs:', '  gates:', '    runs-on: x')) -join ' ' |
            Should-BeLikeString "*No job named 'test'*"
        @(Get-GateUngatedJobFault -Line @('jobs:', '  test:', '    runs-on: x')) -join ' ' |
            Should-BeLikeString '*is the only job*'
    }

    It 'holds for ci.yml as shipped' {
        $ci = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'
        @(Get-GateUngatedJobFault -Line @(Get-Content -LiteralPath $ci)) -join "`n" | Should-Be ''
    }
}

Describe 'Get-PSMutantSwallowedFailureFault' {
    BeforeAll {
        # The real workflow, so each case is one edit away from what ships.
        $script:ciLine = @(Get-Content -LiteralPath (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'))
        function script:EditedFault {
            param([string]$After, [string]$Add, [string]$Drop)
            $out = @(foreach ($l in $script:ciLine) {
                    if (-not $Drop -or $l -ne $Drop) { $l }
                    if ($After -and $l -eq $After) { $Add }
                })
            $out.Count | Should-NotBe $script:ciLine.Count -Because 'the edit must have changed the file'
            return @(Get-PSMutantSwallowedFailureFault -Line $out)
        }
    }

    It 'holds for ci.yml as shipped' {
        @(Get-PSMutantSwallowedFailureFault -Line $script:ciLine) -join "`n" | Should-Be ''
    }

    It 'names a step that may fail once nothing allows it' {
        # Without this the case above could pass because no step was ever read.
        $f = @(Get-PSMutantSwallowedFailureFault -Line $script:ciLine -MayFail @())
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The step 'Main's self-mutation report, for reuse' in the job 'mutation'*"
    }

    It 'catches continue-on-error on the mutation job' {
        $f = @(EditedFault -After '  mutation:' -Add '    continue-on-error: true')
        $f -join ' ' | Should-BeLikeString "The job 'mutation' has continue-on-error*"
    }

    It 'catches continue-on-error on the mutation step, which follows an allowed one' {
        $f = @(EditedFault -After '      - name: Mutation test PSMutant against itself (gated)' -Add '        continue-on-error: true')
        $f -join ' ' | Should-BeLikeString "The step 'Mutation test PSMutant against itself (gated)'*"
    }

    It 'catches an unnamed step, which has no name to allow' {
        $f = @(EditedFault -After '          Write-Output "Reusing verdicts from main''s run $run where a file''s key is unchanged."' -Add '      - continue-on-error: true')
        $f -join ' ' | Should-BeLikeString "The step '' in the job 'mutation'*"
    }

    It 'refuses a spelling of continue-on-error it does not read: <_>' -ForEach @(
        '    "continue-on-error": true', '    continue-on-error : true', "        'continue-on-error': true"
        '        continue-on-error : true', '      - { run: exit 1, continue-on-error: true }'
    ) {
        # Inside the step that may fail, so that its name cannot excuse a spelling nobody read.
        $f = @(EditedFault -After '        continue-on-error: true' -Add $_)
        $f.Count | Should-Be 1
        $f[0] | Should-MatchString "^The line '$([regex]::Escape($_.Trim()))' mentions continue-on-error"
    }

    It 'leaves a comment about continue-on-error alone' {
        @(EditedFault -After '  mutation:' -Add '    # no continue-on-error: here') -join ' ' | Should-Be ''
    }

    It 'catches a matrix leg left out by <_>' -ForEach '        exclude: [{ os: windows-latest }]', '        "exclude" : [{ os: windows-latest }]' {
        # The remaining legs succeed, so the job does too, and Windows was never tested.
        $f = @(EditedFault -After '        os: [ubuntu-latest, windows-latest]' -Add $_)
        $f.Count | Should-Be 2
        $f[0] | Should-BeLikeString "The job 'gates' has 'exclude'*"
        $f[1] | Should-BeLikeString "The job 'suite' has 'exclude'*"
    }

    It 'leaves the word exclude alone in <_>' -ForEach '          Get-ChildItem ./src -Exclude x | exclude', '        shell: pwsh # exclude: nothing' {
        @(EditedFault -After '      - name: Unit tests' -Add $_) -join ' ' | Should-Be ''
    }

    It 'reads if: always() inside an expression too' {
        $lines = @(foreach ($l in $script:ciLine) { if ($l -eq '    if: always()') { '    if: ${{ always() }}' } else { $l } })
        $lines -contains '    if: ${{ always() }}' | Should-BeTrue
        @(Get-PSMutantSwallowedFailureFault -Line $lines) -join ' ' | Should-Be ''
    }

    It 'catches an aggregate that a failed job would skip' {
        $f = @(EditedFault -Drop '    if: always()')
        $f -join ' ' | Should-BeLikeString "'test' has no 'if: always()'*"
    }
}

Describe 'Get-GateStepConditionFault' {
    BeforeAll {
        $script:ciLine = @(Get-Content -LiteralPath (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'))
        function script:ConditionFault {
            # ci.yml with one line, which must occur once, replaced by others.
            param([string]$Find, [string[]]$Replace)
            @($script:ciLine | Where-Object { $_ -eq $Find }).Count | Should-Be 1 -Because "'$Find' must be one line of ci.yml"
            return @(Get-GateStepConditionFault -Line @(foreach ($l in $script:ciLine) { if ($l -eq $Find) { $Replace } else { $l } }) -Allowed $script:PSMutantStepCondition -ListName 'the list')
        }
        $script:suite = @($script:ciLine | Where-Object { $_ -like '      - name: Unit tests*' })[0]
    }

    It 'holds for ci.yml as shipped' {
        @(Get-GateStepConditionFault -Line $script:ciLine -Allowed $script:PSMutantStepCondition -ListName 'the list') -join "`n" | Should-Be ''
    }

    It 'lists only steps ci.yml has, each with its condition' {
        # With nothing allowed every condition is named, which also shows that they are all read.
        $f = @(Get-GateStepConditionFault -Line $script:ciLine -ListName 'the list' -Allowed @{})
        $f.Count | Should-Be $script:PSMutantStepCondition.Count
        foreach ($name in $script:PSMutantStepCondition.Keys) { ($f -join "`n").Contains("'$name'") | Should-BeTrue -Because $name }
    }

    It 'catches a misspelled plan output' {
        # GitHub reads an output that does not exist as empty, so the step is skipped on every run.
        $f = @(ConditionFault -Find "        if: steps.plan.outputs.selfmutation != 'false'" -Replace "        if: steps.plan.outputs.selfmutations != 'false'")
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The step 'Mutation test PSMutant against itself (gated)' has the condition*"
    }

    It 'catches a condition on the unit tests, written as <_>' -ForEach "        if: matrix.os == 'ubuntu-latest'", '        "if" : false' {
        $f = @(ConditionFault -Find $script:suite -Replace $script:suite, $_)
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The step 'Unit tests*"
    }

    It 'reads a listed condition with a comment behind it, and a listed name in quotes' {
        $if = "        if: matrix.os == 'ubuntu-latest'"
        @(ConditionFault -Find $if -Replace "$if # not about the platform") -join ' ' | Should-Be ''
        @(ConditionFault -Find '      - name: Block isolation (every Describe/Context passes alone)' `
                -Replace '      - name: "Block isolation (every Describe/Context passes alone)"') -join ' ' | Should-Be ''
        # The same quotes do not hide a condition that is not the listed one.
        @(ConditionFault -Find $if -Replace "        if: `"matrix.os == 'windows-latest'`"").Count | Should-Be 1
    }

    It 'catches a condition that comes before the name' {
        $f = @(ConditionFault -Find $script:suite -Replace '      - if: false', $script:suite.Replace('- name', '  name'))
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The step '' has the condition 'false'*"
    }
}

Describe 'Get-PSMutantStepCommandFault' {
    BeforeAll {
        $script:ciLine = @(Get-Content -LiteralPath (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'))
        $script:command = '          ./tools/Test-PSMutantOrderIndependence.ps1 -WithCoverage'
    }

    It 'holds for ci.yml as shipped' {
        $script:ciLine -ccontains $script:command | Should-BeTrue
        @(Get-PSMutantStepCommandFault -Line $script:ciLine) -join ' ' | Should-Be ''
    }

    It 'catches the command as <_>' -ForEach @(
        './tools/Test-PSMutantOrderIndependence.ps1', '# ./tools/Test-PSMutantOrderIndependence.ps1 -WithCoverage'
        './tools/Test-PSMutantOrderIndependence.ps1 -WithCoverage:$false', ''
    ) {
        $f = @(Get-PSMutantStepCommandFault -Line @(foreach ($l in $script:ciLine) { if ($l -ceq $script:command) { "          $_" } else { $l } }))
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The step 'Order independence and coverage*' does not run*"
    }

    It 'does not accept the command in another step' {
        $edited = @(foreach ($l in $script:ciLine) { if ($l -cne $script:command) { $l } }) + '      - name: Other', '        run: |', $script:command
        @(Get-PSMutantStepCommandFault -Line $edited).Count | Should-Be 1
    }
}

Describe 'Get-PSMutantMissingCheckFault' {
    BeforeAll {
        $script:ciLine = @(Get-Content -LiteralPath (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'))
        function script:MissingFault {
            # ci.yml with one line, which must be there, replaced by others.
            param([string]$Find, [string[]]$Replace = @())
            $script:ciLine -ccontains $Find | Should-BeTrue -Because "'$Find' must be a line of ci.yml"
            return @(Get-PSMutantMissingCheckFault -Line @(foreach ($l in $script:ciLine) { if ($l -ceq $Find) { $Replace } else { $l } }))
        }
    }

    It 'holds for ci.yml as shipped' {
        @(Get-PSMutantMissingCheckFault -Line $script:ciLine) -join "`n" | Should-Be ''
    }

    It 'catches a plan step whose id is <Case>' -ForEach @{ Case = 'renamed'; To = @('        id: gateplan') }, @{ Case = 'removed'; To = @() } {
        # Three jobs read it, two of them through an alias of the same step.
        $f = @(MissingFault -Find '        id: plan' -Replace $To)
        $f.Count | Should-Be 3
        $f[0] | Should-BeLikeString "The job 'gates' reads steps.plan, but no step before that has 'id: plan'*"
        $f[1] | Should-BeLikeString "The job 'powershell' reads steps.plan, but no step before that has 'id: plan'*"
        $f[2] | Should-BeLikeString "The job 'mutation' reads steps.plan, but no step before that has 'id: plan'*"
    }

    It 'accepts the id written as <_>' -ForEach '        id: "plan"', "        id: 'plan' # read below" {
        @(MissingFault -Find '        id: plan' -Replace $_) -join ' ' | Should-Be ''
    }

    It 'catches an id that only <Case> has' -ForEach @(
        @{ Case = 'another job'; Step = '  a:', '    steps:', '      - name: x', '        id: p', '  b:', '    steps:', '      - run: echo ${{ steps.p.outputs.y }}' }
        @{ Case = 'a later step'; Step = '  b:', '    steps:', '      - run: echo ${{ steps.p.outputs.y }}', '      - name: x', '        id: p' }
        @{ Case = 'the step itself'; Step = '  b:', '    steps:', '      - name: x', '        id: p', '        run: echo ${{ steps.p.outputs.y }}' }
    ) {
        @(Get-PSMutantStepIdFault -Line (@('jobs:') + $Step)) |
            Should-BeCollection @("The job 'b' reads steps.p, but no step before that has 'id: p' in the same job. Its outputs are then empty, without an error.")
    }

    It 'accepts the outputs of a job, written <Where> its steps' -ForEach @(
        @{ Where = 'above'; Job = 'jobs:', '  b:', '    outputs:', '      y: ${{ steps.p.outputs.y }}', '    steps:', '      - name: x', '        id: p' }
        @{ Where = 'below'; Job = 'jobs:', '  b:', '    steps:', '      - name: x', '        id: p', '    outputs:', '      y: ${{ steps.p.outputs.y }}' }
    ) {
        @(Get-PSMutantStepIdFault -Line $job).Count | Should-Be 0
        @(Get-PSMutantStepIdFault -Line ($job -replace 'id: p', 'id: q')).Count | Should-Be 1
    }

    It 'catches both legs of the matrix running on Linux' {
        $f = @(MissingFault -Find '    runs-on: ${{ matrix.os }}' -Replace '    runs-on: ubuntu-latest')
        $f.Count | Should-Be 2
        $f[0] | Should-BeLikeString "The job 'gates' has a matrix over os but runs on 'ubuntu-latest'*"
        $f[1] | Should-BeLikeString "The job 'suite' has a matrix over os but runs on 'ubuntu-latest'*"
    }

    It 'catches the job <_> losing Windows while the other keeps it' -ForEach 'gates', 'suite' {
        # The parity rule reads the workflow as a whole and still finds both systems.
        $job = ''
        $edited = @(foreach ($l in $script:ciLine) {
                if ($l -match '^  ([\w-]+):') { $job = $Matches[1] }
                if ($job -eq $_ -and $l -match '^        os:') { '        os: [ubuntu-latest]' } else { $l }
            })
        $f = @(Get-PSMutantMissingCheckFault -Line $edited)
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The job '$_' must run on both systems, and its matrix says ' ?ubuntu-latest?'*"
    }

    It 'catches a step that is gone from the job <Job>: <Step>' -ForEach @(
        @{ Job = 'gates'; Step = 'Unit tests'; Line = '      - name: Unit tests' }
        @{ Job = 'suite'; Step = 'Order independence and coverage (the suite reversed, 100% of src)'; Line = '      - name: Order independence and coverage (the suite reversed, 100% of src)' }
        @{ Job = 'mutation'; Step = 'Keep the self-mutation report'; Line = '      - name: Keep the self-mutation report' }
        @{ Job = 'test'; Step = 'Every job passed'; Line = '      - name: Every job passed' }
    ) {
        $f = @(MissingFault -Find $Line -Replace "      # $($Line.Trim())")
        $f.Count | Should-Be 1
        $f[0].StartsWith("The job '$Job' has no step '$Step'. If it was renamed or removed on purpose, change PSMutantJobStep") | Should-BeTrue -Because $f[0]
    }

    It 'catches the plan taken out of the jobs that have an alias of it, although gates still has it' {
        $f = @(MissingFault -Find '      - *plan')
        $f.Count | Should-Be 4
        foreach ($job in 'mutation', 'powershell') {
            @($f | Where-Object { $_.StartsWith("The job '$job' has no step '*plan'.") }).Count | Should-Be 1
            @($f | Where-Object { $_.StartsWith("The job '$job' reads steps.plan") }).Count | Should-Be 1
        }
    }

    It 'accepts a listed step whose name is in quotes, with a comment' {
        @(MissingFault -Find '      - name: Unit tests' -Replace '      - name: "Unit tests" # all of them') -join ' ' | Should-Be ''
    }

    It 'asks for a new step to be listed, so that it cannot disappear later: <Case>' -ForEach @(
        @{ Case = 'named'; New = @('      - name: Something new', '        run: x'); Say = "The step 'Something new' in the job 'gates' is not in PSMutantJobStep*" }
        @{ Case = 'without a name'; New = @('      - run: x'); Say = "The job 'gates' has a step without a name*" }
        @{ Case = 'an alias'; New = @('      - *extra'); Say = "The step '*extra' in the job 'gates' is not in PSMutantJobStep*" }
    ) {
        $f = @(MissingFault -Find '      - name: Unit tests' -Replace ($New + '      - name: Unit tests'))
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString $Say.Replace('*extra', '`*extra')
    }

    It 'reads a step whose dash stands alone on its line, so an empty step cannot take the name of a real one' {
        $f = @(MissingFault -Find '      - &checkout' -Replace '      -', '        name: Unit tests', '        run: echo ok', '      - &checkout')
        # The name is there twice now, which hides that the real one is gone.
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The job 'gates' has the step 'Unit tests' 2 times*"
        $f = @(MissingFault -Find '      - &checkout' -Replace '      -', '        run: echo ok', '      - &checkout')
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The job 'gates' has a step without a name*"
    }

    It 'sees the condition of a step whose dash stands alone, and does not lend it the name before it' {
        $line = 'jobs:', '  gates:', '    steps:', '      - name: a', '      -', '        if: false'
        @(Get-GateStepConditionFault -ListName 'the list' -Line $line -Allowed @{ a = 'false' }).Count | Should-Be 1
        @(Get-GateStepConditionFault -ListName 'the list' -Line $line.Where({ $_ -cne '      -' }) -Allowed @{ a = 'false' }).Count | Should-Be 0
    }

    It 'catches a check that runs and proves nothing: <Line>' -ForEach @(
        @{ Line = '        shell: pwsh -Command "try { . {0} } finally { exit 0 }"'; Say = "ci.yml has the shell 'pwsh -Command*" }
        @{ Line = "    defaults: { run: { shell: 'bash' } }"; Say = "ci.yml has the shell '*" }
        @{ Line = '          ref: main'; Say = "ci.yml has 'ref: main'*" }
        @{ Line = '        with: { repository: a/b }'; Say = "ci.yml has 'repository: a/b*" }
        @{ Line = '          PART: runner'; Say = "ci.yml sets PART to 'runner'*" }
        @{ Line = '          Ref: main'; Say = "ci.yml has 'Ref: main'*" }
        @{ Line = '        with: { REPOSITORY: a/b }'; Say = "ci.yml has 'REPOSITORY: a/b*" }
        @{ Line = '        Shell: bash'; Say = "ci.yml has the shell 'bash'*" }
        @{ Line = '          NEEDS: ''{"gates":{"result":"success"}}'''; Say = "ci.yml sets NEEDS to '*" }
        @{ Line = '          PARTS: 5'; Say = "ci.yml sets PARTS to '5'*" }
    ) {
        $f = @(Get-PSMutantStepInputFault -Line (@('        shell: pwsh', '          PART: ${{ matrix.part }}', '          PARTS: ${{ strategy.job-total }}') + $Line))
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString $Say
        # The gate asks this too.
        @(MissingFault -Find '      - &checkout' -Replace '      - &checkout', $Line) -join ' ' | Should-BeLikeString "*$($f[0].Substring(0, 12))*"
    }

    It 'asks once for a new job to be listed, also when its steps are indented in a way nothing here reads' {
        $f = @(MissingFault -Find '  test:' -Replace '  extra:', '    steps:', '    - name: x', '      if: false', '  test:')
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString "The job 'extra' is not in PSMutantJobStep*"
    }
}

Describe 'Get-GateJobResultFault' {
    It 'names a job that was <_>, and only that one' -ForEach 'failure', 'cancelled', 'skipped', '' {
        $f = @(Get-GateJobResultFault -Result @{ gates = 'success'; mutation = $_ })
        $f.Count | Should-Be 1
        $f[0] | Should-Be "The job 'mutation' did not succeed: its result is '$_'."
    }

    It 'refuses an empty list, which has no failure in it either' {
        @(Get-GateJobResultFault -Result @{}) -join ' ' | Should-BeLikeString 'No job results*'
    }
}

Describe 'Get-PSMutantCiTimeNote' {
    BeforeAll {
        # The text GitHub sends, so the dates go through the same reading as in a run.
        $script:ciJob = @('[{"name":"gates (x)","created_at":"2026-12-29T09:59:00Z","started_at":"2026-12-29T10:00:00Z","completed_at":"2026-12-29T10:11:00Z"},
            {"name":"mutation (y)","created_at":"2026-12-29T10:00:00Z","started_at":"2026-12-29T10:07:30Z","completed_at":"2026-12-29T10:19:00Z"},
            {"name":"test","created_at":"2026-12-29T10:19:02Z","started_at":"2026-12-29T10:20:05Z","completed_at":null}]' | ConvertFrom-Json)
    }

    It 'counts from the first job created to the last end, and names the longest job and wait' {
        Get-PSMutantCiTimeNote -Job $script:ciJob |
            Should-Be "The checks took 20.0 minutes. The longest job was 'mutation (y)' with 11.5, and the longest wait for a machine was 7.5."
    }

    It 'warns only above the limit' {
        Get-PSMutantCiTimeNote -Job $script:ciJob -LimitMinutes 19.9 |
            Should-BeLikeString '::warning title=CI time::The checks took 20.0 minutes.*The limit is 19.9.*'
    }

    It 'says so when no job has finished' {
        Get-PSMutantCiTimeNote -Job @($script:ciJob[2]) | Should-BeLikeString '::warning *No finished job*'
        Get-PSMutantCiTimeNote -Job @() | Should-BeLikeString '::warning *No finished job*'
    }
}

Describe 'Measure-PSMutantCiTime.ps1' {
    BeforeAll {
        $script:time = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'tools/Measure-PSMutantCiTime.ps1'
        $script:ask = @{ Repository = 'o/r'; RunId = '7'; Attempt = 1; ApiUrl = 'https://api.invalid' }
        $script:fakeApi = @{ Uri = [System.Collections.Generic.List[string]]::new(); Limit = $null; Total = 0; Fail = $false }
    }

    BeforeEach {
        $script:fakeApi.Uri.Clear()
        $script:fakeApi.Fail = $false
        # No scope on this name: the script under test calls the mock, so script: would be that script's.
        Mock Invoke-RestMethod {
            $fakeApi.Uri.Add($Uri)
            $fakeApi.Limit = "$ConnectionTimeoutSeconds/$OperationTimeoutSeconds"
            if ($fakeApi.Fail) { throw 'The operation has timed out.' }
            $page = $fakeApi.Uri.Count
            $left = [math]::Min(100, $fakeApi.Total - 100 * ($page - 1))
            $jobs = for ($i = 0; $i -lt $left; $i++) {
                [pscustomobject]@{ name = "p$page"; created_at = '2026-12-29T10:00:00Z'; started_at = '2026-12-29T10:00:00Z'; completed_at = "2026-12-29T10:0${page}:00Z" }
            }
            [pscustomobject]@{ total_count = $fakeApi.Total; jobs = @($jobs) }
        }
    }

    It 'reads every page of the jobs, each call with a time limit' {
        $script:fakeApi.Total = 150
        & $script:time @script:ask | Should-BeLikeString "The checks took 2.0 minutes. The longest job was 'p2'*"
        $script:fakeApi.Uri | Should-BeCollection @(1, 2 | ForEach-Object { "https://api.invalid/repos/o/r/actions/runs/7/jobs?per_page=100&page=$_" })
        $script:fakeApi.Limit | Should-Be '30/30'
    }

    It 'warns and does not fail when GitHub does not answer' {
        $script:fakeApi.Fail = $true
        & $script:time @script:ask | Should-Be '::warning title=CI time::The time of this run could not be measured: The operation has timed out.'
    }
}

Describe 'Test-PSMutantJobResult.ps1' {
    BeforeAll {
        $script:tool = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'tools/Test-PSMutantJobResult.ps1'
        $script:good = '{"gates":{"result":"success","outputs":{}},"mutation":{"result":"success","outputs":{}}}'
    }

    It 'passes when every job succeeded' {
        (& $script:tool -NeedsJson $script:good) -join ' ' | Should-BeLikeString '*Every job succeeded.'
    }

    It 'fails when one job did not, or when it is told nothing' {
        { & $script:tool -NeedsJson $script:good.Replace('"mutation":{"result":"success"', '"mutation":{"result":"skipped"') } |
            Should-Throw -ExceptionMessage "The job 'mutation' did not succeed: its result is 'skipped'."
        { & $script:tool -NeedsJson '' } | Should-Throw -ExceptionMessage 'No job results*'
    }

    It 'fails on a workflow that hides a failure, although every job it was told about succeeded' {
        # The tests above run inside `gates`, so they cannot report an edit that hides `gates`.
        $file = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-ci-$([guid]::NewGuid().ToString('N')).yml"
        $lines = @(Get-Content -LiteralPath (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml'))
        try {
            foreach ($e in @(
                    @{ At = '  gates:'; Add = '  gates:', '    continue-on-error: true'; Say = "*'gates' has continue-on-error*" }
                    @{ At = '    needs: [gates, suite, powershell, mutation]'; Add = @('    needs: [mutation]'); Say = "*does not wait for the job 'gates'*" }
                    @{ At = "        if: steps.plan.outputs.selfmutation != 'false'"; Add = @('        if: false'); Say = "*has the condition 'false'*" }
                    @{ At = '        id: plan'; Add = @(); Say = '*reads steps.plan*' }
                    @{ At = '          ./tools/Test-PSMutantOrderIndependence.ps1 -WithCoverage'; Add = '          ./tools/Test-PSMutantOrderIndependence.ps1'; Say = '*checks less than its name says*' })) {
                @(foreach ($l in $lines) { if ($l -eq $e.At) { $e.Add } else { $l } }) | Set-Content -LiteralPath $file
                { & $script:tool -NeedsJson $script:good -WorkflowFile $file } | Should-Throw -ExceptionMessage $e.Say
            }
        }
        finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the README tells a contributor to run the gates CI runs' {
    BeforeAll {
        $script:repoRoot = Split-Path -Parent $PSScriptRoot
        $readme = Get-Content -LiteralPath (Join-Path $script:repoRoot 'README.md') -Raw
        $script:development = $readme.Substring($readme.IndexOf('## Development'))
        # Every gate script a workflow RUNS. Comment lines are dropped, because a workflow may
        # mention a script in prose without running it, and a dot-sourced decision library is not
        # a gate anybody runs by hand.
        $text = @(Get-ChildItem -LiteralPath (Join-Path $script:repoRoot '.github/workflows') -Filter '*.yml' |
                ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $script:runByWorkflows = @([regex]::Matches($text, '(?<!\. )\./tools/(?<s>[\w-]+\.ps1)') |
                ForEach-Object { $_.Groups['s'].Value } | Sort-Object -Unique)
    }

    It 'finds the gate scripts at all' {
        # Two empty lists agree: a pattern broken by a reworded workflow would satisfy the test
        # below while checking nothing.
        $script:runByWorkflows.Count | Should-BeGreaterThan 5
        $script:development | Should-BeLikeString '## Development*'
    }

    It 'names every gate script a workflow runs, by name' {
        # The README used to hand contributors an inline Invoke-ScriptAnalyzer over ./src that
        # exited 0 whatever it found, and named four of the eleven gates. A contributor following it
        # landed work the real gates then failed, and could not have known.
        #
        # The gate plan is the one deliberate omission: it decides which gates CI may skip, and a
        # contributor running them by hand runs them all.
        $missing = @($script:runByWorkflows | Where-Object { $_ -ne 'Get-PSMutantGatePlan.ps1' } |
                Where-Object { $script:development -notmatch [regex]::Escape("./tools/$_") })
        $missing -join ', ' | Should-Be '' -Because 'the README Development section must name every gate script CI runs'
    }

    It 'spells no lint out inline' {
        # The committed analyzer script IS the lint gate; an inline call is the narrower shape it
        # replaced, and the one a contributor would copy.
        $script:development | Should-NotBeLikeString '*Invoke-ScriptAnalyzer*'
    }
}

Describe 'Get-PSMutantUncoveredMutantFault' {
    BeforeAll {
        function Get-UncoveredRow { param($File, $Id) [pscustomobject]@{ File = $File; Id = $Id; Line = 10 + $Id; Description = "d$Id" } }
    }

    It 'allows only the mutants no test could reach' {
        # The same id in another file is another mutant: ids start again in every file.
        $fault = Get-PSMutantUncoveredMutantFault -Unreachable @(Get-UncoveredRow 'a.ps1' 1) `
            -Uncovered @((Get-UncoveredRow 'a.ps1' 1), (Get-UncoveredRow 'a.ps1' 2), (Get-UncoveredRow 'b.ps1' 1))
        $fault | Should-MatchString '^2 mutant\(s\) were left out.*: a\.ps1:12 d2; b\.ps1:11 d1\.'
    }

    It 'says nothing when the run left out only those' {
        $null -eq (Get-PSMutantUncoveredMutantFault -Unreachable @(Get-UncoveredRow 'a.ps1' 1) -Uncovered @(Get-UncoveredRow 'a.ps1' 1)) | Should-BeTrue
        $null -eq (Get-PSMutantUncoveredMutantFault -Unreachable @() -Uncovered @()) | Should-BeTrue
    }
}

Describe 'Get-GateCiRunVerdict' {
    BeforeAll {
        function Get-CiRun {
            param($Id, $Conclusion, $Trigger = 'push', $Sha = 'abc')
            [pscustomobject]@{ id = $Id; head_sha = $Sha; event = $Trigger; status = ($Conclusion ? 'completed' : 'in_progress'); conclusion = $Conclusion }
        }
        function Get-CiVerdict {
            param($Run, $Test = '', $Waited = 0)
            Get-GateCiRunVerdict -Commit 'abc' -Run $Run -TestConclusion ($Test ? @{ test = $Test } : @{}) -Check 'test' -WaitedMinutes $Waited -LimitMinutes 120
        }
    }

    It 'passes only when the run and its test job both succeeded' {
        (Get-CiVerdict @(Get-CiRun 1 'success') 'success').State | Should-Be 'passed'
        (Get-CiVerdict @(Get-CiRun 1 'success') '').State | Should-Be 'refused'
        (Get-CiVerdict @(Get-CiRun 1 'failure') 'success').State | Should-Be 'refused'
    }

    It 'accepts a success that arrives after the limit' {
        (Get-CiVerdict @(Get-CiRun 1 'success') -Test 'success' -Waited 500).State | Should-Be 'passed'
    }

    It 'refuses a run that ended as <_> at once, with or without a test job' -ForEach 'failure', 'cancelled', 'skipped', 'timed_out' {
        (Get-CiVerdict @(Get-CiRun 7 $_) 'failure').Message | Should-Be "CI run 7 did not pass: the run is '$_', test is 'failure'."
        (Get-CiVerdict @(Get-CiRun 7 $_)).State | Should-Be 'refused'
    }

    It 'waits for a run that has not ended, and refuses at the limit' {
        (Get-CiVerdict @(Get-CiRun 1 $null) -Test '' -Waited 119).State | Should-Be 'waiting'
        $late = Get-CiVerdict @(Get-CiRun 1 $null) -Test '' -Waited 120
        $late.State | Should-Be 'refused'
        $late.Message | Should-Be 'CI did not pass within 120 minutes. CI run 1 is in_progress.'
    }

    It 'lets the newest run decide, whatever order GitHub lists them in' {
        # 10 is newer than 9, and would not be if the ids were compared as text.
        $old = Get-CiRun '9' 'success'
        $new = Get-CiRun '10' 'failure'
        (Get-CiVerdict @($old, $new) 'failure').Message | Should-MatchString '^CI run 10 did not pass'
        (Get-CiVerdict @($new, $old) 'failure').Message | Should-MatchString '^CI run 10 did not pass'
    }

    It 'does not let the run of a pull request stand in for one that proves the commit' {
        $pr = Get-CiRun 9 'success' -Trigger 'pull_request'
        (Get-CiVerdict @($pr) -Test 'success' -Waited 5).Message | Should-MatchString '^CI has no run for this commit'
        # The paired half: the same call with a run that does count.
        (Get-CiVerdict @($pr, (Get-CiRun 8 'success' -Trigger 'workflow_dispatch')) -Test 'success' -Waited 5).Message | Should-Be 'CI run 8 passed.'
    }

    It 'does not let the green run of another commit stand in, even when it is newer' {
        $other = Get-CiRun 9 'success' -Sha 'def'
        (Get-CiVerdict @($other) -Test 'success' -Waited 5).State | Should-Be 'refused'
        # The paired half: the same call with a run of the commit itself.
        (Get-CiVerdict @($other, (Get-CiRun 8 'success')) -Test 'success' -Waited 5).Message | Should-Be 'CI run 8 passed.'
    }

    It 'gives a run five minutes to appear, and then refuses' {
        (Get-CiVerdict @() -Test '' -Waited 4.9).State | Should-Be 'waiting'
        (Get-CiVerdict @() -Test '' -Waited 5).State | Should-Be 'refused'
    }

    It 'keeps waiting when GitHub does not answer, and refuses at the limit' {
        # No answer is not the answer "no run", which is refused after five minutes.
        (Get-CiVerdict $null -Test '' -Waited 60).State | Should-Be 'waiting'
        (Get-CiVerdict $null -Test '' -Waited 120).Message | Should-MatchString '^CI did not pass within 120 minutes\. GitHub did not say'
    }
}

Describe 'Wait-PSMutantCiRun.ps1' {
    BeforeAll {
        $script:repo = Split-Path -Parent $PSScriptRoot
        $script:wait = Join-Path -Path $script:repo -ChildPath 'tools/Wait-PSMutantCiRun.ps1'
        # Stands in for the command line tool. It answers from $fake, in turn, and $null fails. Not from
        # $script: variables: called by the script under test, those are that script's.
        $fake = @{ Runs = @(); Jobs = @(); Path = [System.Collections.Generic.List[string]]::new() }
        function gh {
            $list = $args[1] -like '*/jobs?*' ? 'Jobs' : 'Runs'
            $fake.Path.Add($args[1])
            $answer, $fake[$list] = $fake[$list]
            $global:LASTEXITCODE = $answer ? 0 : 1
            $answer
        }
        $script:done = '{"workflow_runs":[{"id":3,"head_sha":"abc","event":"push","status":"completed","conclusion":"success"}]}'
        $script:busy = '{"workflow_runs":[{"id":3,"head_sha":"abc","event":"push","status":"queued","conclusion":null}]}'
    }

    BeforeEach { $fake.Path.Clear() }

    It 'waits through failed calls and a queued run, and passes when CI has' {
        # A failed call may not read as "no run" or "no test job": both refuse a commit that is fine.
        $fake.Runs = $null, $script:busy, $script:done, $script:done
        $fake.Jobs = $null, '{"jobs":[{"name":"gates","conclusion":"success"},{"name":"test","conclusion":"success"}]}'
        $said = @(& $script:wait -Commit abc -Repository o/r -PollSeconds 0)
        $unanswered = 'abc: GitHub did not say which CI runs this commit has.'
        $said | Should-BeCollection @($unanswered, 'abc: CI run 3 is queued.', $unanswered, 'abc: CI run 3 passed.')
    }

    It 'asks for the runs of this commit, and for the latest jobs of the run it found' {
        $fake.Runs = @($script:done)
        $fake.Jobs = @('{"jobs":[{"name":"test","conclusion":"success"}]}')
        $null = & $script:wait -Commit abc -Repository o/r -PollSeconds 0
        $fake.Path | Should-BeCollection @(
            'repos/o/r/actions/workflows/ci.yml/runs?head_sha=abc&per_page=100'
            'repos/o/r/actions/runs/3/jobs?filter=latest&per_page=100')
    }

    It 'throws when the test job is missing, although every other job succeeded' {
        $fake.Runs = @($script:done)
        $fake.Jobs = @('{"jobs":[{"name":"gates","conclusion":"success"}]}')
        { & $script:wait -Commit abc -Repository o/r -PollSeconds 0 } |
            Should-Throw -ExceptionMessage "CI run 3 did not pass: the run is 'success', test is ''. Not publishing abc."
    }

    It 'is given a job that lasts longer than its own limit' {
        # Otherwise the job ends first, with a cancelled run that names no reason.
        $param = (Get-Command $script:wait).ScriptBlock.Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'LimitMinutes' }
        $yml = Get-Content -LiteralPath (Join-Path -Path $script:repo -ChildPath '.github/workflows/publish.yml') -Raw
        $yml | Should-MatchString '(?m)^        run: \./tools/Wait-PSMutantCiRun\.ps1 '
        $job = [int][regex]::Match($yml, '(?ms)^  publish:.*?^    timeout-minutes: (\d+)').Groups[1].Value
        $job | Should-BeGreaterThan ($param.DefaultValue.Value + 15)
    }
}

Describe 'the scheduled checks are on' {
    BeforeAll {
        $script:repo = Split-Path -Parent $PSScriptRoot
        $script:on = [pscustomobject]@{ path = '.github/workflows/a.yml'; state = 'active' }
        $script:off = [pscustomobject]@{ path = '.github/workflows/b.yml'; state = 'disabled_inactivity' }
    }

    It 'names a workflow that is <Case>, and not one that is on' -ForEach @(
        @{ Case = 'switched off'; Listed = $true }
        @{ Case = 'unknown to GitHub'; Listed = $false }
    ) {
        $all = $Listed ? @($script:on, $script:off) : @($script:on)
        Get-PSMutantScheduleFault -Scheduled $script:on.path, $script:off.path -Workflow $all |
            Should-BeLikeString 'These scheduled checks are switched off*: .github/workflows/b.yml. Switch them on *start this job again.'
    }

    It 'says nothing when all are on, whatever another workflow is' {
        Get-PSMutantScheduleFault -Scheduled $script:on.path -Workflow $script:on, $script:off | Should-BeNull
    }

    It 'does not take an empty question or no answer for a good one' {
        Get-PSMutantScheduleFault -Scheduled @() -Workflow $script:on | Should-BeLikeString 'No workflow with a schedule*'
        Get-PSMutantScheduleFault -Scheduled $script:on.path -Workflow $null | Should-BeLikeString 'GitHub did not say*'
    }

    It 'asks about this repository''s own scheduled workflows, before publishing' {
        $fake = @{ Path = ''; Answer = '' }
        function gh { $fake.Path = $args[1]; $global:LASTEXITCODE = 0; $fake.Answer }
        $names = 'code-scanning', 'pin-freshness', 'powershell-weekly'
        $flows = @($names | ForEach-Object { @{ path = ".github/workflows/$_.yml"; state = 'active' } })
        $fake.Answer = @{ workflows = $flows } | ConvertTo-Json -Depth 4
        $script = Join-Path $script:repo 'tools/Test-PSMutantSchedule.ps1'
        & $script -Repository o/r | Should-Be "The scheduled checks are on: $($flows.path -join ', ')."
        $fake.Path | Should-Be 'repos/o/r/actions/workflows?per_page=100'
        $flows[1].state = 'disabled_inactivity'
        $fake.Answer = @{ workflows = $flows } | ConvertTo-Json -Depth 4
        { & $script -Repository o/r } | Should-Throw -ExceptionMessage '*: .github/workflows/pin-freshness.yml.*'
        $yml = Get-Content -LiteralPath (Join-Path $script:repo '.github/workflows/publish.yml') -Raw
        $yml.IndexOf('run: ./tools/Test-PSMutantSchedule.ps1') | Should-BeGreaterThan 0
        $yml.IndexOf('run: ./tools/Test-PSMutantSchedule.ps1') | Should-BeLessThan $yml.IndexOf('name: Publish to PSGallery')
    }
}

Describe 'publishing waits for all tests on every PowerShell' {
    BeforeAll {
        $script:flows = Join-Path (Split-Path -Parent $PSScriptRoot) '.github/workflows'
        function script:ReadFlow { param([string]$Name) Get-Content -LiteralPath (Join-Path $script:flows "$Name.yml") -Raw }
        # One job of a workflow, from its name to the next one.
        function script:FlowJob {
            param([string]$Flow, [string]$Job)
            [regex]::Match((ReadFlow $Flow), "(?ms)^  ${Job}:\r?\n.*?(?=^  [\w-]+:|\z)").Value
        }
        $script:call = '(?m)^    uses: \./\.github/workflows/powershell-every-version\.yml\r?$'
    }

    It 'publishes nothing unless that job passed' {
        FlowJob 'publish' 'every-version' | Should-MatchString $script:call
        FlowJob 'publish' 'every-version' | Should-NotMatchString 'if:|continue-on-error'
        $publish = FlowJob 'publish' 'publish'
        $publish | Should-MatchString '(?m)^    needs: every-version\r?$'
        # A condition of its own can start a job whose needs failed.
        $publish | Should-NotMatchString '(?m)^    if:'
    }

    It 'asks the same of the weekly run' {
        FlowJob 'powershell-weekly' 'every-version' | Should-MatchString $script:call
    }

    It 'runs all tests on the versions of pins.env, and hides no failure' {
        $text = ReadFlow 'powershell-every-version'
        $text | Should-MatchString 'Get-GatePin -Name ''PS_COMPAT_VERSIONS'''
        $text | Should-MatchString 'version: \$\{\{ fromJson\(needs\.versions\.outputs\.list\) \}\}'
        $text | Should-MatchString 'Test-PSMutantPowerShellCompatibility\.ps1 -Full -Version \$env:VERSION'
        $text | Should-NotMatchString 'continue-on-error|exclude:'
    }

    It 'runs them on Windows, Linux and macOS, and on the PowerShell that macOS brings itself' {
        $jobs = FlowJob 'powershell-every-version' 'tests'
        $jobs | Should-MatchString '(?m)^        os: \[windows-latest, ubuntu-latest, macos-latest\]\r?$'
        $jobs | Should-MatchString "(?m)^    runs-on: .*'7\.0\.'.*'7\.1\.'.*'macos-15-intel' \|\| matrix\.os"
        # Otherwise the first failure stops the other legs, and the run names one of them.
        $jobs | Should-MatchString '(?m)^      fail-fast: false\r?$'
        $own = FlowJob 'powershell-every-version' 'macos-own'
        $own | Should-MatchString 'runs-on: macos-latest'
        $own | Should-MatchString 'run: \./tools/Invoke-PSMutantUnitTest\.ps1'
    }

    It 'runs every test file on a version that is alone' {
        # The long files otherwise run on the oldest and the newest version only.
        $plan = Get-PSMutantHostSuitePlan -Version '7.3.12' -File 'Glob.Tests.ps1', 'EndToEnd.Tests.ps1' -Full
        @($plan.File) | Should-BeCollection @('EndToEnd.Tests.ps1', 'Glob.Tests.ps1')
    }
}
