# Direct tests for the per-mutant execution: kill/survive classification, the
# isolation/restore guarantee, and -- crucially -- that a runaway (non-terminating)
# mutant is cut off by the timeout and counted Killed instead of hanging the run.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    foreach ($f in 'PSMutation.Operators.ps1', 'PSMutation.Sandbox.ps1', 'PSMutation.Pester.ps1',
        'PSMutation.Output.ps1', 'PSMutation.Coverage.ps1', 'PSMutation.Verdict.ps1',
        'PSMutation.Schedule.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Preparation.ps1') { . (Join-Path $src $f) }

    # A tiny fixture "project": a module function + a covering test that dot-sources it.
    $script:proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-mut-$([System.Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:proj -Force | Out-Null
    $script:modPath = Join-Path $script:proj 'mod.ps1'
    @'
function Get-Double { param($n) return ($n * 2) }
function Get-Count { $i = 0; while ($i -lt 3) { $i = $i + 1 }; return $i }
'@ | Set-Content $script:modPath -Encoding utf8

    $strictTest = Join-Path $script:proj 'strict.Tests.ps1'
    "BeforeAll { . '$($script:modPath -replace '\\','\\')' }; Describe 'd' { It 'doubles' { Get-Double 3 | Should -Be 6 } }" | Set-Content $strictTest -Encoding utf8
    $weakTest = Join-Path $script:proj 'weak.Tests.ps1'
    "BeforeAll { . '$($script:modPath -replace '\\','\\')' }; Describe 'd' { It 'runs' { { Get-Double 3 } | Should -Not -Throw } }" | Set-Content $weakTest -Encoding utf8
    $countTest = Join-Path $script:proj 'count.Tests.ps1'
    "BeforeAll { . '$($script:modPath -replace '\\','\\')' }; Describe 'd' { It 'counts' { Get-Count | Should -Be 3 } }" | Set-Content $countTest -Encoding utf8

    $script:strictTest = $strictTest
    $script:weakTest = $weakTest
    $script:countTest = $countTest
    $script:original = [System.IO.File]::ReadAllText($script:modPath)
    $script:cand = [pscustomobject]@{ File = $script:modPath }

    # The scheduler's start/complete pair, driven synchronously. There is deliberately no such
    # function in src/: a serial run is a pool of ONE worker through the real scheduler, and a
    # second composition there would be a second place a verdict is decided -- two places that
    # would disagree in whichever case nobody tests. Here it exists only so one mutant can be
    # examined on its own.
    function Invoke-TestMutant {
        param($Candidate, $MutatedContent, $OriginalContent, $CoveringTests, $TimeoutSeconds)
        $job = Start-PSMutantEvaluation -Candidate $Candidate -Source $Candidate -Index 0 `
            -MutatedContent $MutatedContent -OriginalContent $OriginalContent `
            -CoveringTests $CoveringTests -WorkerId 0 -SandboxRoot $script:proj
        $expired = -not $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds($TimeoutSeconds))
        return Complete-PSMutantEvaluation -Job $job -Expired:$expired
    }

    function Invoke-LoopForTest {
        param($Candidates, $Code, $Test, $TimeoutSeconds)
        $spare = New-PSMutationSpareSandbox
        try {
            return Invoke-PSMutationLoop -TypeFile ([System.Collections.Generic.HashSet[string]]::new()) -Sink ([System.Collections.Generic.List[object]]::new()) -Candidates $Candidates `
                -TestsByFile @{ $Code = @($Test) } -AllTests @($Test) -TimeoutSeconds $TimeoutSeconds -SandboxRoot $script:proj -Spare $spare -Quiet
        }
        finally { foreach ($d in $spare.Made) { Remove-PSMutationSandbox -SandboxRoot $d } }
    }
}

AfterAll { Remove-Item $script:proj -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'one mutant, evaluated' {
    It 'reports Killed when the mutation breaks a strict test' {
        $mutated = $script:original -replace '\$n \* 2', '$n + 2'
        Invoke-TestMutant -Candidate $script:cand -MutatedContent $mutated -OriginalContent $script:original -CoveringTests @($script:strictTest) -TimeoutSeconds 30 |
            Select-Object -ExpandProperty Status | Should-Be 'Killed'
    }
    It 'reports Survived when a weak test misses the mutation' {
        $mutated = $script:original -replace '\$n \* 2', '$n + 2'
        Invoke-TestMutant -Candidate $script:cand -MutatedContent $mutated -OriginalContent $script:original -CoveringTests @($script:weakTest) -TimeoutSeconds 30 |
            Select-Object -ExpandProperty Status | Should-Be 'Survived'
    }
}

Describe 'a mutant that ends its tests'' discovery (#251)' {
    It 'is a RuntimeError, not a survivor, and the next mutant on the worker still runs' {
        # The tests take their cases from the code AT DISCOVERY. An `exit` reached in a function
        # ends the script that called it -- here the test file, before any test is found -- and
        # Pester calls a run of nothing Passed. (An `exit` at the top of a dot-sourced file ends
        # only that file, so it cannot do this.)
        $code = Join-Path $script:proj 'cases.ps1'
        $original = 'function Get-Case { if ($false) { exit 3 }; 1, 2 }'
        Set-Content $code $original -Encoding utf8
        $disc = Join-Path $script:proj 'cases.Tests.ps1'
        @"
BeforeDiscovery { . '$code'; `$cases = Get-Case }
Describe 'd' { It 'is positive' -ForEach `$cases { `$_ | Should -BeGreaterThan 0 } }
"@ | Set-Content $disc -Encoding utf8
        $cand = [pscustomobject]@{ File = $code }
        Invoke-TestMutant -Candidate $cand -MutatedContent ($original -replace '\$false', '$true') -OriginalContent $original `
            -CoveringTests @($disc) -TimeoutSeconds 30 | Select-Object -ExpandProperty Status | Should-Be 'RuntimeError'
        Invoke-TestMutant -Candidate $cand -MutatedContent ($original -replace '1, 2', '1, -2') -OriginalContent $original `
            -CoveringTests @($disc) -TimeoutSeconds 30 | Select-Object -ExpandProperty Status | Should-Be 'Killed'
    }
}

Describe 'a test that passes only after another is never tried first (#254)' {
    It 'keeps a survivor a survivor, where trusting that test alone would have killed it' {
        # 'needs' reads what 'sets' left behind, so it fails whenever it runs alone. It kills the
        # first mutant in a whole run, is learned, and fails its proof -- so the second mutant, which
        # no test can notice, still runs the whole file and survives. Trusted unproven, 'needs' run
        # alone would have failed on it and scored a kill nothing earned.
        $code = Join-Path $script:proj 'order.ps1'
        $original = "function Get-Twice { param(`$n) return (`$n * 2) }`nfunction Get-Unused { return (1 + 1) }`n"
        Set-Content $code $original -Encoding utf8 -NoNewline
        $test = Join-Path $script:proj 'order.Tests.ps1'
        @"
BeforeAll { . '$code' }
Describe 'd' {
    It 'sets' { `$script:seen = Get-Twice 3 }
    It 'needs' { `$script:seen | Should -Be 6 }
}
"@ | Set-Content $test -Encoding utf8
        $cands = @(
            [pscustomobject]@{ Id = 1; Function = 'Get-Twice'; File = $code; Line = 1; Operator = 'BinaryOperator'; Description = '* -> +'
                StartOffset = $original.IndexOf('*'); EndOffset = $original.IndexOf('*') + 1; Mutated = '+' }
            [pscustomobject]@{ Id = 2; Function = 'Get-Unused'; File = $code; Line = 2; Operator = 'BinaryOperator'; Description = '+ -> -'
                StartOffset = $original.IndexOf('1 + 1') + 2; EndOffset = $original.IndexOf('1 + 1') + 3; Mutated = '-' }
        )
        $r = Invoke-LoopForTest -Candidates $cands -Code $code -Test $test -TimeoutSeconds 30
        @($r | ForEach-Object Status) | Should-BeCollection @('Killed', 'Survived')
        @($r[0].KilledBy) | Should-BeCollection @('needs')
        [System.IO.File]::ReadAllText($code) | Should-Be $original
    }

    It 'gives a cut-off mutant and the next one a sandbox without what its tests left behind' {
        # The first run makes the file and is cut off before it removes it. A second run that still finds
        # the file fails at once, and then it, and every later mutant, counts as killed by this test.
        $code = Join-Path $script:proj 'src/stuck.ps1'
        New-Item -ItemType Directory -Path (Split-Path -Parent $code) -Force | Out-Null
        $original = "function Wait-Done { `$i = 0; while (`$i -lt 1) { `$i = `$i + 1 } }`nfunction Get-Unused { 1 + 1 }`n"
        [System.IO.File]::WriteAllText($code, $original)
        $test = Join-Path $script:proj 'src/stuck.Tests.ps1'
        @'
BeforeAll { . "$PSScriptRoot/stuck.ps1" }
Describe 'd' {
    It 'waits' {
        New-Item "$PSScriptRoot/busy.txt" -ErrorAction Stop
        Wait-Done
        Remove-Item "$PSScriptRoot/busy.txt"
    }
}
'@ | Set-Content $test -Encoding utf8
        $plus = $original.IndexOf('$i + 1') + 3
        $free = $original.IndexOf('1 + 1') + 2
        $cands = @(
            [pscustomobject]@{ Id = 1; Function = 'Wait-Done'; File = $code; Line = 1; Operator = 'BinaryOperator'; Description = '+ -> -'
                StartOffset = $plus; EndOffset = $plus + 1; Mutated = '-' }
            [pscustomobject]@{ Id = 2; Function = 'Get-Unused'; File = $code; Line = 2; Operator = 'BinaryOperator'; Description = '+ -> -'
                StartOffset = $free; EndOffset = $free + 1; Mutated = '-' }
        )
        $r = Invoke-LoopForTest -Candidates $cands -Code $code -Test $test -TimeoutSeconds 4
        @($r | ForEach-Object Status) | Should-BeCollection @('TimedOut', 'Survived')
    }
}

Describe 'what a failed test leaves behind does not kill the mutants after it' {
    BeforeAll {
        # The test of a.ps1 sets something, and removes it in its last line, which a failed test skips.
        # The test of b.ps1 needs it to be gone, and checks nothing else, so every mutant of b survives.
        function Invoke-Leftover([string]$Set, [string]$Remove, [string]$Gone) {
            $root = Join-Path $script:proj "left-$([System.Guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType Directory -Path $root
            $files = foreach ($n in 'a', 'b') { Join-Path $root "$n.ps1" }
            foreach ($f in $files) { Set-Content -LiteralPath $f -Value 'function Get-It { return 1 }' -NoNewline }
            $tests = foreach ($f in $files) { $f -replace '\.ps1$', '.Tests.ps1' }
            $load = 'BeforeAll { . ($PSCommandPath -replace "\.Tests\.ps1$", ".ps1") }'
            Set-Content -LiteralPath $tests[0] -Value "$load; Describe 'a' { It 'a' { $Set; Get-It | Should -Be 1; $Remove } }"
            Set-Content -LiteralPath $tests[1] -Value "$load; Describe 'b' { It 'b' { $Gone | Should -BeFalse; Get-It } }"
            $cands = foreach ($f in $files) {
                foreach ($to in '2', '3') {
                    [pscustomobject]@{ Id = "$f$to"; Function = 'Get-It'; File = $f; Line = 1; Operator = 'NumberLiteral'; Description = "1 -> $to"
                        StartOffset = 25; EndOffset = 26; Mutated = $to }
                }
            }
            $script:leftSink = [System.Collections.Generic.List[object]]::new()
            $spare = New-PSMutationSpareSandbox
            try {
                $null = Invoke-PSMutationLoop -TypeFile ([System.Collections.Generic.HashSet[string]]::new()) -Sink $script:leftSink -Candidates $cands -TestsByFile @{ $files[0] = @($tests[0]); $files[1] = @($tests[1]) } `
                    -AllTests $tests -TimeoutSeconds 60 -SandboxRoot $root -Spare $spare -Quiet
            }
            finally {
                foreach ($d in $spare.Made) { Remove-PSMutationSandbox -SandboxRoot $d }
                Close-PSMutationWarmRunspacePool
            }
        }
        function Get-LeftVerdict { @($script:leftSink | ForEach-Object { "$(Split-Path $_.File -LeafBase) $($_.Status)" }) }
    }

    It '<Name>' -ForEach @(
        # In its runspace.
        @{ Name = 'a global function'; Set = 'function global:Get-PSMutLeft { }'; Remove = 'Remove-Item function:Get-PSMutLeft'; Gone = 'Test-Path function:Get-PSMutLeft' }
        # In its process, which is this one until the worker is replaced.
        @{ Name = 'a value of a .NET class'; Set = "[System.AppContext]::SetData('KEY', 1)"; Remove = "[System.AppContext]::SetData('KEY', `$null)"
            Gone = "(`$null -ne [System.AppContext]::GetData('KEY'))" }
    ) {
        $key = "PSMutLeft$([System.Guid]::NewGuid().ToString('N'))"
        try { Invoke-Leftover -Set $Set.Replace('KEY', $key) -Remove $Remove.Replace('KEY', $key) -Gone $Gone.Replace('KEY', $key) }
        finally { [System.AppContext]::SetData($key, $null) }
        Get-LeftVerdict | Should-BeCollection @('a Killed', 'a Killed', 'b Survived', 'b Survived')
    }

    It 'but stops the run when it is outside the worker and stays there' {
        # No new worker helps, and every mutant of b would count as killed.
        $file = Join-Path $script:proj "outside-$([System.Guid]::NewGuid().ToString('N'))"
        # It is left only when the test fails, or the unmutated tests would clean it up.
        { Invoke-Leftover -Set "if ((Get-It) -ne 1) { Set-Content '$file' 1 }" -Remove '' -Gone "Test-Path '$file'" } |
            Should-Throw -ExceptionMessage 'The unmutated tests b.Tests.ps1 passed before the first mutant and fail now, also in a new worker*'
        # What was recorded is only what was proven.
        Get-LeftVerdict | Should-BeCollection @('a Killed', 'a Killed')
    }
}

Describe 'one mutant, isolated' {
    It 'restores the original file after evaluating a mutant' {
        $mutated = $script:original -replace '\$n \* 2', '$n + 2'
        Invoke-TestMutant -Candidate $script:cand -MutatedContent $mutated -OriginalContent $script:original -CoveringTests @($script:strictTest) -TimeoutSeconds 30 | Out-Null
        [System.IO.File]::ReadAllText($script:modPath) | Should-Be $script:original
    }
    It 'restores the original file even when the mutant times out' {
        $infinite = $script:original -replace '\$i = \$i \+ 1', '$i = $i - 1'
        Invoke-TestMutant -Candidate $script:cand -MutatedContent $infinite -OriginalContent $script:original -CoveringTests @($script:countTest) -TimeoutSeconds 3 | Out-Null
        [System.IO.File]::ReadAllText($script:modPath) | Should-Be $script:original
    }
    It 'never writes the mutant at all when the worker cannot be started' {
        # The reason the shell is obtained BEFORE the file is written. The old shape wrote first
        # and leaned on a `finally` to undo it; this needs no undo, which is the stronger promise
        # -- there is no window in which the mutant is on disk and nothing is scheduled to remove
        # it.
        Close-PSMutationWarmRunspacePool
        Mock Get-PSMutationPesterPath { Join-Path $script:proj 'not-a-real-pester.psd1' }
        $mutated = $script:original -replace '\$n \* 2', '$n + 2'
        { Start-PSMutantEvaluation -Candidate $script:cand -Source $script:cand -Index 0 `
                -MutatedContent $mutated -OriginalContent $script:original `
                -CoveringTests @($script:strictTest) -WorkerId 0 -SandboxRoot $TestDrive } | Should-Throw
        [System.IO.File]::ReadAllText($script:modPath) | Should-Be $script:original
    }
}

Describe 'Timeout safety (the loop-body hang the loop guard cannot catch)' {
    It 'cuts off a non-terminating mutant and reports TimedOut without hanging' {
        # Mutating the loop BODY increment defeats the guarded `while ($i -lt 3)` loop.
        # This is the ONE place the timeout path is proven against a real runspace rather
        # than a mocked outcome, so it is also where the verdict has to be the honest one:
        # the suite never finished, so it never showed this fault being caught. TimedOut
        # still scores with the kills; it is reported apart from them.
        $infinite = $script:original -replace '\$i = \$i \+ 1', '$i = $i - 1'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $status = (Invoke-TestMutant -Candidate $script:cand -MutatedContent $infinite -OriginalContent $script:original -CoveringTests @($script:countTest) -TimeoutSeconds 3).Status
        $sw.Stop()
        $status | Should-Be 'TimedOut'
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 20   # bounded, not hung
    }
}

Describe 'the child a worker runs' {
    It 'returns Passed for a passing suite' {
        $job = Start-PSMutantEvaluation -Candidate $script:cand -Source $script:cand -Index 0 `
            -MutatedContent $script:original -OriginalContent $script:original `
            -CoveringTests @($script:strictTest) -WorkerId 0 -SandboxRoot $TestDrive
        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        (Receive-PSMutationJob -Job $job).Result | Should-Be 'Passed'
    }

    It 'returns what failed outside the tests, and no killer, for a suite whose AfterAll blocks fail (#329)' {
        # Pester keeps the error of a failed Describe AfterAll on the block, and of a failed AfterAll
        # at the top of the file on the file. Neither fails a test.
        $teardown = Join-Path $script:proj 'teardown.Tests.ps1'
        "AfterAll { throw 'file teardown failed' }; Describe 'd' { It 'passes' { 1 | Should -Be 1 }; AfterAll { throw 'block teardown failed' } }" |
            Set-Content $teardown -Encoding utf8
        $job = Start-PSMutantEvaluation -Candidate $script:cand -Source $script:cand -Index 0 `
            -MutatedContent $script:original -OriginalContent $script:original `
            -CoveringTests @($teardown) -WorkerId 0 -SandboxRoot $TestDrive
        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        $run = Receive-PSMutationJob -Job $job
        "$($run.Result)|$(@($run.Killers).Count)|$($run.Errors -join '|')" |
            Should-Be 'Failed|0|d: block teardown failed|teardown.Tests.ps1: file teardown failed'
    }

    It 'returns each failed test with the first line of its error (#329)' {
        # What the refusal of a suite that fails only in a worker gives. The message crosses from the
        # worker whole, and the line is picked here.
        $failing = Join-Path $script:proj 'failing.Tests.ps1'
        "Describe 'd' { It 'fails' { throw ""``nwhy it failed``nmore"" } }" | Set-Content $failing -Encoding utf8
        $job = Start-PSMutantEvaluation -Candidate $script:cand -Source $script:cand -Index 0 `
            -MutatedContent $script:original -OriginalContent $script:original `
            -CoveringTests @($failing) -WorkerId 0 -SandboxRoot $TestDrive
        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        $run = Receive-PSMutationJob -Job $job
        "$($run.Result)|$($run.Killers -join '|')|$($run.KillerReason -join '|')" | Should-Be 'Failed|fails|d.fails -- why it failed'
        $run.Unexplained | Should-Be 0
    }

    It 'counts the failed tests that carry no error, which is every one when a BeforeAll fails' {
        # Pester keeps that error on the block, and the tests have none.
        $setup = Join-Path $script:proj 'setup.Tests.ps1'
        "Describe 'd' { BeforeAll { throw 'setup failed' }; It 'one' { 1 | Should -Be 1 }; It 'two' { 1 | Should -Be 1 } }" | Set-Content $setup -Encoding utf8
        $job = Start-PSMutantEvaluation -Candidate $script:cand -Source $script:cand -Index 0 `
            -MutatedContent $script:original -OriginalContent $script:original `
            -CoveringTests @($setup) -WorkerId 0 -SandboxRoot $TestDrive -RecordAllKillers
        $null = $job.Async.AsyncWaitHandle.WaitOne([timespan]::FromSeconds(30))
        $run = Receive-PSMutationJob -Job $job
        "$($run.Unexplained)|$($run.KillerReason -join '|')|$($run.Errors -join '|')" | Should-Be '2|d.one|d.two|d: setup failed'
    }

    It 'imports the Pester it is handed, not whatever the runspace resolves' {
        # A fresh runspace resolves "Pester" by NAME and gets the newest installed,
        # which need not be the version this process loaded; assemblies are per-process
        # so the mismatch is fatal. Pointing the pin at a module that does not exist
        # proves the runspace really uses the handed-over path -- if it resolved the name
        # itself instead, the run would sail past this and report Passed.
        #
        # The close FIRST is load-bearing now that the runspace is reused: a warm one left
        # by an earlier test already has Pester in it, so the mock would never be consulted
        # and the test would pass without proving anything.
        Close-PSMutationWarmRunspacePool
        Mock Get-PSMutationPesterPath { Join-Path $script:proj 'not-a-real-pester.psd1' }

        { Invoke-TestMutant -Candidate $script:cand -MutatedContent $script:original `
                -OriginalContent $script:original -CoveringTests @($script:strictTest) -TimeoutSeconds 30 } |
            Should-Throw -ExceptionMessage '*not-a-real-pester*'
    }

    It 'fails loudly when the child returns no verdict at all' {
        # What this replaced: a dead child returned $null, the verdict reader took
        # anything-but-Passed as a kill, and a machine with two Pesters scored every
        # mutant Killed -- a silent, entirely fake 100%. A mutant nobody could evaluate
        # has to stop the run, not quietly count as caught.
        Mock Get-PSMutationWarmPesterScript { 'param($tests)' }

        { Invoke-TestMutant -Candidate $script:cand -MutatedContent $script:original `
                -OriginalContent $script:original -CoveringTests @($script:strictTest) -TimeoutSeconds 30 } |
            Should-Throw -ExceptionMessage '*produced no result*'
    }

    It 'reports TimedOut for a non-terminating suite' {
        $infinite = $script:original -replace '\$i = \$i \+ 1', '$i = $i - 1'
        (Invoke-TestMutant -Candidate $script:cand -MutatedContent $infinite -OriginalContent $script:original `
                -CoveringTests @($script:countTest) -TimeoutSeconds 3).Status | Should-Be 'TimedOut'
    }
}

Describe 'a suite that IMPORTS the code under test, in a reused runspace (#249)' {
    # `Import-Module` without -Force returns a module already loaded. The worker's runspace serves
    # many mutants, so before the child unloaded the sandbox's modules, the second mutant here was
    # judged against the FIRST mutant's code -- the original, which the test passes -- and
    # survived a change the test plainly catches.
    BeforeAll {
        $script:psm = Join-Path $script:proj "triple-$([System.Guid]::NewGuid().ToString('N')).psm1"
        $script:psmOriginal = 'function Get-Triple { param($n) return ($n * 3) }'
        Set-Content -LiteralPath $script:psm -Value $script:psmOriginal -Encoding utf8
        $script:importTest = Join-Path $script:proj "import-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        "BeforeAll { Import-Module '$($script:psm -replace "'", "''")' }; Describe 'i' { It 'triples' { Get-Triple 2 | Should -Be 6 } }" |
            Set-Content -LiteralPath $script:importTest -Encoding utf8
        $script:psmCand = [pscustomobject]@{ File = $script:psm }
    }
    AfterAll { Close-PSMutationWarmRunspacePool }

    It 'judges the second mutant on a warm worker by ITS OWN code' {
        Close-PSMutationWarmRunspacePool
        $first = Invoke-TestMutant -Candidate $script:psmCand -MutatedContent $script:psmOriginal `
            -OriginalContent $script:psmOriginal -CoveringTests @($script:importTest) -TimeoutSeconds 60
        $first.Status | Should-Be 'Survived'
        $second = Invoke-TestMutant -Candidate $script:psmCand -MutatedContent ($script:psmOriginal -replace '\* 3', '* 4') `
            -OriginalContent $script:psmOriginal -CoveringTests @($script:importTest) -TimeoutSeconds 60
        # The same warm runspace both times -- otherwise this proves nothing about reuse.
        $script:PSMutationWarmUses[0] | Should-Be 2
        $second.Status | Should-Be 'Killed'
    }
}
