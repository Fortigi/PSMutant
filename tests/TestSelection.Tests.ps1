# Which tests a mutant tries first and which may kill it. Pure: a record is a small table here.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.TestSelection.ps1')

    # One record: what ran before the test, what it found, what it ran, and what it left. A test
    # leaves what it found unless -End says otherwise.
    function script:Rec { param([string]$Key, [hashtable]$Hit = @{}, [hashtable]$Start = @{}, [hashtable]$End = $Start, [hashtable]$Setup = @{})
        [pscustomobject]@{ Key = $Key; Setup = $Setup; Start = $Start; Hit = $Hit; End = $End }
    }
    function script:Test { param([string]$Path, [string]$Key, [double]$Seconds = 1) [pscustomobject]@{ Path = $Path; Key = $Key; Seconds = $Seconds } }
    function script:Run { param([object[]]$Test, [object[]]$Record, [hashtable]$Tail = @{}, [string]$Result = 'Passed', [string[]]$Left = @(), [double]$Seconds = 1)
        [pscustomobject]@{ Test = $Test; Record = $Record; Tail = $Tail; Result = $Result; Left = $Left; Seconds = $Seconds }
    }
}

Describe 'Get-PSMutationRecordedTest' {
    It 'gives each name its records, file and time, in the order of the run' {
        $run = Run @((Test 'd.b' 't:9' 2), (Test 'd.a' 't:3' 1), (Test 'd.a' 't:3' 4)) @((Rec 't:9'), (Rec 't:3'), (Rec 't:3'))
        $got = @(Get-PSMutationRecordedTest -Run $run | Sort-Object Name)
        ($got | ForEach-Object { "$($_.Name) $($_.File -join '+') $($_.Seconds) $(@($_.Record.Place) -join '+')" }) -join '|' | Should-Be 'd.a t 5 1+2|d.b t 2 0'
    }

    It 'joins a name that stands in two files, and tells names apart by case' {
        $run = Run @((Test 'd.a' 'x:1:3'), (Test 'd.a' 'y:3'), (Test 'd.A' 'y:4')) @((Rec 'x:1:3'), (Rec 'y:3'), (Rec 'y:4'))
        $got = @(Get-PSMutationRecordedTest -Run $run)
        ($got | ForEach-Object { "$($_.File -join '+') $(@($_.Record).Count)" } | Sort-Object) -join '|' | Should-Be 'x:1+y 2|y 1'
    }

    It 'has no record for <Why>' -ForEach @(
        @{ Why = 'a test without a hook'; Tests = 1; Records = 0 }
        @{ Why = 'a test recorded more often than it ran'; Tests = 1; Records = 2 }
    ) {
        $run = Run (@(Test 'd.a' 't:1') * $Tests) (@(Rec 't:1') * $Records)
        $got = @(Get-PSMutationRecordedTest -Run $run)
        $got.Count | Should-Be 1
        Should-BeNull -Actual $got[0].Record
    }

    It 'has no record for names that share a line, whose records cannot be told apart' {
        # As many records as tests, so only the shared line says so.
        $got = @(Get-PSMutationRecordedTest -Run (Run @((Test 'd.1' 't:1'), (Test 'd.2' 't:1')) @((Rec 't:1'), (Rec 't:1'))))
        $got.Count | Should-Be 2
        @($got | Where-Object { $null -ne $_.Record }).Count | Should-Be 0
    }
}

Describe 'what a test can read' {
    It 'is what it names, what the functions it called name, and what any test can read' {
        $use = @{ Test = @{ 't:1' = @('own'); 't:2' = @('other') }; Function = @{ 'Get-A' = @('a'); 'Get-B' = @('b') }; Always = @('any')
            Block = @{ 't:1-2' = @('mocked'); 't:4-9' = @('elsewhere') } }
        # Commands 0 and 1; the functions start at 2. A command is not a function, however it counts.
        $got = Get-PSMutationUsedState -Record @((Rec 't:1' @{ 1 = 5; 3 = 1 })) -Use $use -Function @('Get-A', 'Get-B') -FirstFunction 2
        ($got | Sort-Object) -join ' ' | Should-Be '<files> <location> any b mocked own'
        $got = Get-PSMutationUsedState -Record @((Rec 't:3' @{ 2 = 1 })) -Use $use -Function @('Get-A', 'Get-B') -FirstFunction 2
        ($got | Sort-Object) -join ' ' | Should-Be '<files> <location> a any'
    }
}

Describe 'Test-PSMutationInBlock' {
    It 'is <Expected> for <Key>' -ForEach @(
        @{ Key = 'C:/a-1.ps1:3'; Expected = $true }
        @{ Key = 'C:/a-1.ps1:12'; Expected = $true }
        @{ Key = 'C:/a-1.ps1:2'; Expected = $false }
        @{ Key = 'C:/a-1.ps1:13'; Expected = $false }
        @{ Key = 'C:/A-1.ps1:3'; Expected = $false }
    ) {
        Test-PSMutationInBlock -Key $Key -Block 'C:/a-1.ps1:3-12' | Should-Be $Expected
    }
}

Describe 'whether a test is trusted' {
    BeforeAll {
        # The reason for the LAST test of a whole run, given its run alone.
        function script:Why { param([object[]]$Whole, [object[]]$Alone, [string]$Result = 'Passed', [hashtable]$Use = @{ Test = @{}; Function = @{}; Always = @('x') })
            $tests = @(for ($i = 0; $i -lt $Whole.Count; $i++) { Test "d.$($Whole[$i].Key)" $Whole[$i].Key })
            $last = "d.$($Whole[-1].Key)"
            $script:selection = @(Get-PSMutationSuiteSelection -Run (Run $tests $Whole) -Alone @{ $last = (Run @() $Alone -Result $Result) } `
                    -Reader @{ Use = $Use; Function = @(); FirstFunction = 100 })
            return ($script:selection | Where-Object Name -EQ $last).Distrust
        }
    }
    It 'is when it finds and runs the same alone' {
        Why @((Rec 't:1'), (Rec 't:2' @{ 1 = 2; 3 = 4 } @{ x = 'v' })) @(Rec 't:2' @{ 3 = 4; 1 = 2 } @{ x = 'v' }) | Should-Be ''
    }
    It 'is not when <Why>' -ForEach @(
        @{ Why = 'it fails alone'; Result = 'Failed'; Hit = @{ 1 = 2 }; Start = @{ x = 'v' }; Expected = 'fails alone' }
        @{ Why = 'it runs a line another number of times'; Result = 'Passed'; Hit = @{ 1 = 3 }; Start = @{ x = 'v' }; Expected = 'runs other code alone' }
        @{ Why = 'it runs another line'; Result = 'Passed'; Hit = @{ 1 = 2; 4 = 1 }; Start = @{ x = 'v' }; Expected = 'runs other code alone' }
        @{ Why = 'a value it reads differs, by case only'; Result = 'Passed'; Hit = @{ 1 = 2 }; Start = @{ x = 'V' }; Expected = 'finds another x alone' }
        @{ Why = 'a value it reads is missing'; Result = 'Passed'; Hit = @{ 1 = 2 }; Start = @{ }; Expected = 'finds another x alone' }
    ) {
        Why @(Rec 't:2' @{ 1 = 2 } @{ x = 'v' }) @(Rec 't:2' $Hit $Start) -Result $Result | Should-Be $Expected
    }
    It 'is when a value that differs is one it does not read' {
        Why @(Rec 't:2' @{} @{ x = 'v'; y = '1' }) @(Rec 't:2' @{} @{ x = 'v'; y = '2' }) | Should-Be ''
    }
    It 'reads what a function it called only ALONE reads' {
        # The record alone has to be asked too, or a first call there would go unseen.
        $use = @{ Test = @{}; Function = @{}; Always = @() }
        Why @(Rec 't:2' @{} @{ '<files>' = '1' }) @(Rec 't:2' @{} @{ '<files>' = '2' }) -Use $use | Should-Be 'finds another <files> alone'
    }
    It 'is not when an EARLIER test left the value other than it finds it' {
        # Put right again in between, which under a mutant may not happen.
        $changes = Rec 't:1' @{} @{ x = 'v' } @{ x = 'w' }
        Why @($changes, (Rec 't:2' @{} @{ x = 'v' })) @(Rec 't:2' @{} @{ x = 'v' }) | Should-Be 'an earlier test changes x'
        $byCase = Rec 't:1' @{} @{ x = 'v' } @{ x = 'V' }
        Why @($byCase, (Rec 't:2' @{} @{ x = 'v' })) @(Rec 't:2' @{} @{ x = 'v' }) | Should-Be 'an earlier test changes x'
    }
    It 'is when setup, and not an earlier test, gave the value it finds' {
        Why @((Rec 't:1' @{} @{ x = 'old' }), (Rec 't:2' @{} @{ x = 'v' })) @(Rec 't:2' @{} @{ x = 'v' }) | Should-Be ''
    }
    It 'is when an earlier test only set the value it finds, or changed another one' {
        $sets = Rec 't:1' @{} @{ x = 'old'; y = '1' } @{ x = 'v'; y = '2' }
        Why @($sets, (Rec 't:2' @{} @{ x = 'v' })) @(Rec 't:2' @{} @{ x = 'v' }) | Should-Be ''
    }
    It 'is when the test itself changes the value, or a LATER one does' {
        $own = Rec 't:2' @{} @{ x = 'v' } @{ x = 'w' }
        Why @($own) @($own) | Should-Be ''
        $tests = @((Test 'd.a' 't:1'), (Test 'd.b' 't:2'))
        $got = Get-PSMutationSuiteSelection -Run (Run $tests @((Rec 't:1' @{} @{ x = 'v' }), $own)) -Alone @{ 'd.a' = (Run @() @(Rec 't:1' @{} @{ x = 'v' })) } `
            -Reader @{ Use = @{ Test = @{}; Function = @{}; Always = @('x') }; Function = @(); FirstFunction = 100 }
        @($got)[0].Distrust | Should-Be ''
    }
    It 'compares every case of a test, each with its own' {
        $one = Rec 't:2' @{ 1 = 1 }; $two = Rec 't:2' @{ 2 = 1 }
        Why @($one, $two) @($one, $two) | Should-Be ''
        Why @($one, $two) @($one, $one) | Should-Be 'runs other code alone'
        $three = Rec 't:2' @{ 3 = 1 }
        Why @($one, $two, $three) @($one, $two, $three) | Should-Be ''
        Why @($one, $two) @($one) | Should-Be 'runs another number of times alone'
    }
    It 'is not when its setup ran something alone that no setup of its file had run yet' -ForEach @(
        @{ Earlier = 't:1'; Setup = @{ 5 = 1 }; Own = @{}; Expected = '' }
        @{ Earlier = 't:1'; Setup = @{}; Own = @{ 5 = 9 }; Expected = '' }
        @{ Earlier = 't:1'; Setup = @{}; Own = @{}; Expected = 'its setup runs other code alone' }
        # Run by the setup of ANOTHER file, whose cached value can be why this one did not.
        @{ Earlier = 'other:1'; Setup = @{ 5 = 1 }; Own = @{}; Expected = 'its setup runs other code alone' }
    ) {
        Why @((Rec $Earlier -Setup $Setup), (Rec 't:2' -Setup $Own)) @(Rec 't:2' -Setup @{ 5 = 1 }) | Should-Be $Expected
    }
    It 'knows the first time that setup ran it' {
        $place = Get-PSMutationSetupPlace -Record @((Rec 't:1' -Setup @{ 5 = 1 }), (Rec 't:2'), (Rec 't:3' -Setup @{ 5 = 1 }))
        $place['t'][5] | Should-Be 0
        $here = Rec 't:2' -Setup @{ 5 = 1 }
        foreach ($c in @{ Place = 1; Differs = $false }, @{ Place = -1; Differs = $true }) {
            Test-PSMutationSetupDifference -There ([pscustomobject]@{ Key = 't:2'; Place = $c.Place }) -Here $here -SetupPlace $place | Should-Be $c.Differs
        }
    }
    It 'is not when the setup that ran it came later' {
        $tests = @((Test 'd.a' 't:1'), (Test 'd.b' 't:2'))
        $got = Get-PSMutationSuiteSelection -Run (Run $tests @((Rec 't:1'), (Rec 't:2' -Setup @{ 5 = 1 }))) -Alone @{ 'd.a' = (Run @() @(Rec 't:1' -Setup @{ 5 = 1 })) } `
            -Reader @{ Use = @{ Test = @{}; Function = @{}; Always = @() }; Function = @(); FirstFunction = 100 }
        ($got.Distrust) -join '|' | Should-Be 'its setup runs other code alone|not run alone'
    }
    It 'is not without a record, or without a run alone' {
        $got = Get-PSMutationSuiteSelection -Run (Run @((Test 'd.a' 't:1'), (Test 'd.b' 't:2')) @(Rec 't:2')) -Alone @{} `
            -Reader @{ Use = @{ Test = @{}; Function = @{}; Always = @() }; Function = @(); FirstFunction = 100 }
        ($got.Distrust) -join '|' | Should-Be 'no record of its own|not run alone'
        ($got.AloneSeconds) -join '|' | Should-Be '0|0'
        # Nothing ran alone, so nothing was seen to stay behind.
        ($got.Leaves) -join '|' | Should-Be 'False|False'
    }
}

Describe 'which commands a test reaches' {
    It 'is what ran in it, before it and after it, in both runs' {
        $whole = Run @((Test 'd.a' 't:1'), (Test 'd.b' 't:2'), (Test 'd.c' 't:3')) `
            @((Rec 't:1' @{ 1 = 1 } -Setup @{ 2 = 1 }), (Rec 't:2' @{ 3 = 1 } -Setup @{ 4 = 1 }), (Rec 't:3' -Setup @{ 8 = 1 })) -Tail @{ 5 = 1 }
        $alone = @{ 'd.b' = (Run @() @(Rec 't:2' @{ 6 = 1 } -Setup @{ 7 = 1 }) -Left @('f') -Seconds 3) }
        $got = @(Get-PSMutationSuiteSelection -Run $whole -Alone $alone -Reader @{ Use = @{ Test = @{}; Function = @{}; Always = @() }; Function = @(); FirstFunction = 100 })
        ($got[0].Reach | Sort-Object) -join ',' | Should-Be '1,2,4'
        ($got[1].Reach | Sort-Object) -join ',' | Should-Be '3,4,6,7,8'
        ($got[2].Reach | Sort-Object) -join ',' | Should-Be '5,8'
        "$($got[1].Leaves) $($got[1].AloneSeconds) $($got[1].Seconds) $($got[1].File)" | Should-Be 'True 3 1 t'
    }
}

Describe 'Get-PSMutationFirstPass' {
    BeforeAll {
        function script:T { param([string]$Name, [int[]]$Reach, [string]$Distrust = '', [bool]$Leaves = $false, [double]$Seconds = 1, [string]$File = 'a')
            [pscustomobject]@{ Name = $Name; File = @($File); Seconds = $Seconds; AloneSeconds = $Seconds * 2; Distrust = $Distrust; Leaves = $Leaves
                Reach = [System.Collections.Generic.HashSet[int]]::new($Reach) }
        }
        # Enough other tests that a first pass is a small part of the whole.
        $script:rest = @(foreach ($i in 1..10) { T "r$i" 99 -File 'z' })
    }
    It 'runs every test that reaches the line, in order, and trusts the ones that are' {
        $got = Get-PSMutationFirstPass -Test (@((T 'b' 1), (T 'a' 2, 3 'why' -File 'c'), (T 'n' 4)) + $script:rest) -Command 1, 3
        "$($got.Name -join ',') $($got.File -join ',') $(@($got.Trusted) -join ',') $($got.Seconds)" | Should-Be 'b,a a,c b 4'
    }
    It 'names a file once' {
        (Get-PSMutationFirstPass -Test (@((T 'b' 1), (T 'a' 1)) + $script:rest) -Command 1).File -join ',' | Should-Be 'a'
    }
    It 'is none when <Why>' -ForEach @(
        @{ Why = 'no test reaches the line'; Own = { T 'b' 2 } }
        @{ Why = 'none that reaches it is trusted'; Own = { (T 'b' 1 'why' -Seconds 0) } }
        @{ Why = 'one that reaches it leaves something behind'; Own = { (T 'b' 1), (T 'c' 1 -Leaves $true) } }
        @{ Why = 'they take more than half the time'; Own = { T 'b' 1 -Seconds 10.5 } }
        # A quarter of 16 seconds, for one of the two.
        @{ Why = 'they take more than their trusted part of half the time'; Own = { (T 'b' 1 -Seconds 3), (T 'c' 1 'why' -Seconds 3) } }
    ) {
        $own = @(. $Own)
        Should-BeNull -Actual (Get-PSMutationFirstPass -Test ($own + $script:rest) -Command 1)
    }
    It 'is one when they take exactly what it is worth' {
        # Half of 16 seconds, and of that the third or the half that is trusted.
        @((Get-PSMutationFirstPass -Test (@((T 'b' 1), (T 'c' 1 'why' -Seconds 0.8), (T 'd' 1 'why' -Seconds 0.8)) + (T 'r' 9 -Seconds 13.4)) -Command 1).Name).Count | Should-Be 3
        @((Get-PSMutationFirstPass -Test (@((T 'b' 1 -Seconds 2), (T 'c' 1 'why' -Seconds 2)) + (T 'r' 9 -Seconds 12)) -Command 1).Name).Count | Should-Be 2
        (Get-PSMutationFirstPass -Test (@(T 'b' 1 -Seconds 10) + $script:rest) -Command 1).Name -join ',' | Should-Be 'b'
    }
    It 'is none for a line without a command' {
        Should-BeNull -Actual (Get-PSMutationFirstPass -Test $script:rest -Command @())
    }
}

Describe 'Test-PSMutationQuickKill' {
    It 'is <Expected> for <Result> with [<Failed>]' -ForEach @(
        @{ Result = 'Failed'; Failed = @('d.a'); Expected = $true }
        @{ Result = 'Failed'; Failed = @('d.a', 'd.b'); Expected = $true }
        @{ Result = 'Failed'; Failed = @('d.a', 'd.x'); Expected = $false }
        # Names are exact: one that differs in case is another test.
        @{ Result = 'Failed'; Failed = @('d.A'); Expected = $false }
        # An AfterAll that failed, or a worker process that died, names no test.
        @{ Result = 'Failed'; Failed = @(); Expected = $false }
        @{ Result = 'Passed'; Failed = @('d.a'); Expected = $false }
    ) {
        $first = [pscustomobject]@{ Trusted = [System.Collections.Generic.HashSet[string]]::new([string[]]@('d.a', 'd.b')) }
        Test-PSMutationQuickKill -Run ([pscustomobject]@{ Result = $Result; FailedPath = $Failed }) -FirstPass $first | Should-Be $Expected
    }
}

Describe 'Get-PSMutationFirstPassTimeout' {
    It 'is <Expected> for <Seconds>s' -ForEach @(
        @{ Seconds = 4.1; Expected = 13 }
        # The floor, and the deadline of the whole files.
        @{ Seconds = 1; Expected = 5 }
        @{ Seconds = 100; Expected = 60 }
    ) {
        Get-PSMutationFirstPassTimeout -Seconds $Seconds -Rule ([pscustomobject]@{ Factor = 3; Floor = 5 }) -Cap 60 | Should-Be $Expected
    }
}
