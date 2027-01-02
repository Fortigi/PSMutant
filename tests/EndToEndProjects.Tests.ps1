# End-to-end, like EndToEnd.Tests.ps1: whole runs of the public Invoke-PSMutation. Here each Describe has a
# project of its own that shows one thing, where that file asserts what a run and its report say.
#
# Two files, because together they are too long for one: the gate that runs the tests on older versions of
# PowerShell stops a file after 15 minutes, and it runs these two side by side.

BeforeAll {
    # A run under a CI annotates, and these projects are not in the repository. Put back afterwards. The reasons
    # are in EndToEnd.Tests.ps1.
    $script:priorActions = $env:GITHUB_ACTIONS
    $env:GITHUB_ACTIONS = $null
    $script:priorTfBuild = $env:TF_BUILD
    $env:TF_BUILD = $null

    $module = Join-Path (Split-Path -Parent $PSScriptRoot) 'PSMutant.psd1'
    Import-Module $module -Force
}

AfterAll {
    $env:GITHUB_ACTIONS = $script:priorActions
    $env:TF_BUILD = $script:priorTfBuild
}

Describe 'a consumer-shaped repository, which is not this one' {
    # Every other fixture here has PSMutant's own shape: a flat src/ + tests/ where the test
    # dot-sources the source file. Two consumer shapes were never exercised, and they are the two
    # where the sandbox's path handling actually gets tested.

    BeforeAll {
        $script:nested = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-nested-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:nested 'src/Domain') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:nested 'tests/Domain') -Force | Out-Null
        @'
function Get-Sign { param($n) if ($n -gt 0) { return 'pos' } else { return 'neg' } }
'@ | Set-Content (Join-Path $script:nested 'src/Domain/Calc.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'src' 'Domain' 'Calc.ps1') }
Describe 'Get-Sign' {
    It 'is pos' { Get-Sign 5 | Should -Be 'pos' }
    It 'is neg' { Get-Sign (-5) | Should -Be 'neg' }
}
'@ | Set-Content (Join-Path $script:nested 'tests/Domain/Calc.Tests.ps1') -Encoding utf8
        $cfg = [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/Domain/Calc.ps1')
            tests            = @{ 'src/Domain/Calc.ps1' = @('tests/Domain/Calc.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator')
            thresholds       = @{ high = 85; low = 70 }
            reportPath       = 'reports/nested.json'
        }
        $cf = Join-Path $script:nested 'c.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $cf -Encoding utf8
        $script:nestedResult = Invoke-PSMutation -ConfigFile $cf -SourceRoot $script:nested -Quiet
        $script:nestedReport = Get-Content (Join-Path $script:nested 'reports/nested.json') -Raw | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:nested -Recurse -Force -ErrorAction SilentlyContinue }

    It 'mutates a NESTED source tree' {
        # src/Domain/Calc.ps1 rather than src/calc.ps1. This is where the sandbox path mapping is
        # actually exercised: a flat layout maps a single path segment and cannot tell a correct
        # relative mapping from one that happens to work.
        $script:nestedResult.Total | Should-Be 1
        $script:nestedResult.Killed | Should-Be 1
    }

    It 'reports the nested path relative, with forward slashes, on every platform' {
        # The display path is what a consumer matches against -- in a report, in a CI annotation,
        # in an equivalence declaration. A backslash here is a key a Linux run can never match,
        # and this is the assertion a flat fixture cannot make at all because it has no separator
        # in the relative part.
        @($script:nestedReport.mutants)[0].file | Should-Be 'src/Domain/Calc.ps1'
        @($script:nestedReport.sourceHashes.PSObject.Properties.Name) | Should-BeCollection @('src/Domain/Calc.ps1')
    }
}

Describe 'a module-shaped consumer whose manifest is outside sandboxSubtrees' {
    # The documented trap: only sandboxSubtrees are copied, so a test that imports a manifest at
    # the repo root finds nothing in the sandbox. It is recorded in this repo as folklore -- in
    # tests/Recheck.Tests.ps1's header and in CLAUDE.md -- and nothing asserted the behaviour.
    #
    # What the assertion turned out to be is NOT what issue #35 assumed. It expected a silent,
    # vacuous score; measured, Assert-PSMutationBaselineGreen already refuses the run and NAMES
    # the failing test. So this pins a guard that is already right rather than asking for the new
    # feature the issue proposed -- which is the better outcome, and only checkable by running it.

    BeforeAll {
        $script:modProj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-mod-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:modProj 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:modProj 'tests') -Force | Out-Null
        # Manifest and root module at the REPO ROOT -- outside the copied subtrees.
        "@{ RootModule = 'Their.psm1'; ModuleVersion = '1.0.0'; FunctionsToExport = @('Get-Sign') }" |
            Set-Content (Join-Path $script:modProj 'Their.psd1') -Encoding utf8
        @'
. (Join-Path $PSScriptRoot 'src' 'calc.ps1')
Export-ModuleMember -Function Get-Sign
'@ | Set-Content (Join-Path $script:modProj 'Their.psm1') -Encoding utf8
        @'
function Get-Sign { param($n) if ($n -gt 0) { return 'pos' } else { return 'neg' } }
'@ | Set-Content (Join-Path $script:modProj 'src/calc.ps1') -Encoding utf8
        @'
BeforeAll { Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'Their.psd1') -Force }
Describe 'Get-Sign' { It 'is pos' { Get-Sign 5 | Should -Be 'pos' } }
'@ | Set-Content (Join-Path $script:modProj 'tests/calc.Tests.ps1') -Encoding utf8
        $cfg = [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/calc.ps1')
            tests            = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator')
            thresholds       = @{ high = 85; low = 70 }
            reportPath       = 'reports/mod.json'
        }
        $script:modConfig = Join-Path $script:modProj 'c.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:modConfig -Encoding utf8
    }

    AfterAll { Remove-Item $script:modProj -Recurse -Force -ErrorAction SilentlyContinue }

    It 'REFUSES the run rather than scoring it' {
        # The failure this shape must never produce is a score. Every mutant would "die" for the
        # reason the suite was already broken, and the consumer would read a perfect number over
        # tests that never ran.
        { Invoke-PSMutation -ConfigFile $script:modConfig -SourceRoot $script:modProj -Quiet } |
            Should-Throw -ExceptionMessage '*Baseline suite is not green*'
    }

    It 'names the test that failed, so the cause is findable' {
        # A bare "not green" sends the reader to reproduce a failure that by definition is not
        # happening on the machine they are standing on -- their suite passes outside the sandbox.
        # The named test plus its message is what points at the missing manifest.
        $message = $null
        try { Invoke-PSMutation -ConfigFile $script:modConfig -SourceRoot $script:modProj -Quiet }
        catch { $message = $_.Exception.Message }
        $message | Should-BeLikeString '*Get-Sign.is pos*'
        # The test NAME and a non-empty reason -- not Pester's exact wording, which is not ours to
        # guarantee and differs between machines. The first draft asserted the literal
        # "'Get-Sign' is not recognized" and went red on both CI legs, where the message came back
        # "Failed: Get-Sign.is pos -- ." That empty reason was a real defect, now fixed in
        # Invoke-PSMutationBaseline; this asserts the property rather than the prose.
        $message | Should-NotBeLikeString '*is pos -- .*'
    }

    It 'writes no report for a run it refused' {
        # A report from a refused run is an artefact claiming a measurement nobody made.
        Test-Path (Join-Path $script:modProj 'reports/mod.json') | Should-BeFalse
    }
}

Describe 'a parallel run answers exactly what a serial one does' {
    # The requirement #1 states outright: results must be deterministic regardless of scheduling.
    # It is asserted end to end rather than by reasoning about the scheduler, because the ways
    # this could go wrong are all about the ENVIRONMENT -- two workers sharing a file, a worker
    # running the primary sandbox's tests, a row naming the temp directory that happened to run
    # it -- and none of those are visible from inside the loop.
    #
    # Its own fixture, larger than the one above and with a deliberate spread of durations: a
    # killed mutant stops at the first failing test and a survivor runs the whole suite, so
    # workers finish OUT OF ORDER, which is the case an in-order report has to survive.
    BeforeAll {
        $script:pproj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-par-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:pproj 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:pproj 'tests') -Force | Out-Null
        @'
function Get-Band {
    param($n)
    if ($n -gt 100) { return 'high' }
    if ($n -gt 10) { return 'mid' }
    return 'low'
}
function Get-Step {
    param($n)
    if ($n -eq 0) { return 0 }
    return ($n * 2) + 1
}
'@ | Set-Content (Join-Path $script:pproj 'src/band.ps1') -Encoding utf8

        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'band.ps1') }
Describe 'Get-Band' {
    It 'is high above a hundred' { Get-Band 500 | Should -Be 'high' }
    It 'is mid above ten' { Get-Band 50 | Should -Be 'mid' }
    It 'is low otherwise' { Get-Band 1 | Should -Be 'low' }
}
Describe 'Get-Step' {
    It 'is zero at zero' { Get-Step 0 | Should -Be 0 }
    It 'doubles and adds one' { Get-Step 4 | Should -Be 9 }
}
'@ | Set-Content (Join-Path $script:pproj 'tests/band.Tests.ps1') -Encoding utf8

        function WriteParallelConfig {
            param([string]$Name, $Workers)
            $cfg = [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/band.ps1')
                tests           = @{ 'src/band.ps1' = @('tests/band.Tests.ps1') }
                operators       = @('BinaryOperator', 'NumberLiteral', 'ConditionalBoundary')
                reportPath      = "reports/$Name.json"
            }
            if ($null -ne $Workers) { $cfg.workers = $Workers }
            $path = Join-Path $script:pproj "$Name.config.json"
            $cfg | ConvertTo-Json -Depth 6 | Set-Content $path -Encoding utf8
            return $path
        }

        $script:serialResult = Invoke-PSMutation -ConfigFile (WriteParallelConfig -Name 'serial' -Workers $null) `
            -SourceRoot $script:pproj -Quiet
        $script:parallelResult = Invoke-PSMutation -ConfigFile (WriteParallelConfig -Name 'parallel' -Workers 4) `
            -SourceRoot $script:pproj -Quiet
        $script:serialReport = Get-Content (Join-Path $script:pproj 'reports/serial.json') -Raw | ConvertFrom-Json
        $script:parallelReport = Get-Content (Join-Path $script:pproj 'reports/parallel.json') -Raw | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:pproj -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reaches the same score over the same mutants' {
        $script:parallelResult.Total | Should-Be $script:serialResult.Total
        $script:parallelResult.Killed | Should-Be $script:serialResult.Killed
        $script:parallelResult.Survived | Should-Be $script:serialResult.Survived
        $script:parallelResult.Score | Should-Be $script:serialResult.Score
        # Not vacuous: a fixture that produced no mutants would satisfy every equality above.
        $script:serialResult.Total | Should-BeGreaterThan 5
    }

    It 'writes the mutant rows in the SAME ORDER, with the same verdicts' {
        # The in-order retirement, end to end. Workers finish out of order, so a report that
        # recorded completion order would differ between two runs of one config -- and a consumer
        # diffing reports would see churn that means nothing.
        $serial = @($script:serialReport.mutants | ForEach-Object { "$($_.id)|$($_.file)|$($_.line)|$($_.description)|$($_.status)" })
        $parallel = @($script:parallelReport.mutants | ForEach-Object { "$($_.id)|$($_.file)|$($_.line)|$($_.description)|$($_.status)" })
        $parallel | Should-BeCollection $serial
    }

    It 'names no worker sandbox anywhere in the report' {
        # Which worker ran a mutant is scheduling. A row carrying a per-worker temp path would be
        # a field that changes with the machine, and the identity every equivalence declaration
        # and every baseline entry is keyed on would move with it.
        $raw = Get-Content (Join-Path $script:pproj 'reports/parallel.json') -Raw
        $raw | Should-NotMatchString 'psmut-sandbox-'
    }

    It 'leaves the tracked source byte-identical, from every worker' {
        # The headline guarantee, restated for a pool: N sandboxes are N more chances to write
        # somewhere real.
        Get-Content (Join-Path $script:pproj 'src/band.ps1') -Raw |
            Should-MatchString ([regex]::Escape('if ($n -gt 100) { return ''high'' }'))
    }

    It 'removes every worker sandbox it made' {
        # One leaked temp tree per worker per run, otherwise -- and the stale sweep only reclaims
        # a sandbox whose owning process is gone, so a long-lived host would keep all of them.
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Directory -Filter "psmut-sandbox-$PID-*" `
                -ErrorAction SilentlyContinue).Count | Should-Be 0
    }
}

Describe 'a test file or folder with [ ] in its name kills what it catches' {
    # Pester reads a path as a wildcard. A run that escapes it for the baseline and not for the mutants
    # is green, skips the file beside the others, and reports what only that file catches as survived.
    BeforeAll {
        $script:oddRoot = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-odd-$([System.Guid]::NewGuid().ToString('N'))"
        foreach ($d in 'src', 'tests', 'tests/sub [x]') {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $script:oddRoot $d))
        }
        function script:WriteOdd($Name, $Text) { [System.IO.File]::WriteAllText((Join-Path $script:oddRoot $Name), $Text) }
        WriteOdd 'src/a.ps1' 'function Get-A { param($x) if ($x -gt 3) { return $true } return $false }'
        WriteOdd 'tests/plain.Tests.ps1' "Describe 'plain' { It 'says nothing about the code' { 1 | Should -Be 1 } }"
        # The file that a wildcard b[1] matches. It catches nothing, so running it instead shows too.
        WriteOdd 'tests/b1.Tests.ps1' "Describe 'b1' { It 'says nothing about the code' { 1 | Should -Be 1 } }"
        $real = "Describe 'real' { It 'catches all' { . '{0}'; Get-A 4 | Should -Be `$true; Get-A 3 | Should -Be `$false } }"
        WriteOdd 'tests/b[1].Tests.ps1' $real.Replace("'{0}'", '"$PSScriptRoot/../src/a.ps1"')
        WriteOdd 'tests/sub [x]/c.Tests.ps1' $real.Replace("'{0}'", '"$PSScriptRoot/../../src/a.ps1"')
    }

    AfterAll { Remove-Item -LiteralPath $script:oddRoot -Recurse -Force -ErrorAction SilentlyContinue }

    It 'as <Tests>, with <Workers> worker(s)' -ForEach @(
        @{ Tests = @('tests/plain.Tests.ps1', 'tests/b[1].Tests.ps1'); Workers = 1 }
        @{ Tests = @('tests/b[1].Tests.ps1'); Workers = 1 }
        @{ Tests = @('tests/plain.Tests.ps1', 'tests/sub [x]'); Workers = 2 }
    ) {
        $config = Join-Path $script:oddRoot 'c.json'
        @{ mutate = @('src/a.ps1'); tests = @{ 'src/a.ps1' = $Tests }; workers = $Workers; reportPath = 'reports/r.json' } |
            ConvertTo-Json -Depth 5 | Set-Content $config -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:oddRoot -Quiet
        $r.Total | Should-BeGreaterThan 0
        $r.Survived | Should-Be 0
    }

    It 'and a source file with [ ] in its name is mutated, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        # Read as a wildcard, a[1] is a1: every line of the file reads as not run, and its mutants are
        # dropped. a1.ps1 is there, and never run, so coverage that lands in the wrong file shows too.
        $code = 'function Get-A { param($x) if ($x -gt 3) { return $true } return $false }'
        WriteOdd 'src/a[1].ps1' $code
        WriteOdd 'src/a1.ps1' $code
        $tests = "Describe 's' { It 'catches all' { . `"`$PSScriptRoot/../src/a[1].ps1`"; Get-A 4 | Should -Be `$true; Get-A 3 | Should -Be `$false } }"
        WriteOdd 'tests/s.Tests.ps1' $tests
        WriteOdd 'tests/s2.Tests.ps1' "Describe 's2' { It 'says nothing about the code' { 1 | Should -Be 1 } }"
        $config = Join-Path $script:oddRoot 'c.json'
        @{
            mutate = @('src/a[1].ps1', 'src/a1.ps1'); workers = $Workers; reportPath = 'reports/r.json'
            tests = @{ 'src/a[1].ps1' = @('tests/s.Tests.ps1'); 'src/a1.ps1' = @('tests/s2.Tests.ps1') }
        } | ConvertTo-Json -Depth 5 | Set-Content $config -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:oddRoot -Quiet
        $r.Total | Should-BeGreaterThan 0
        $r.Survived | Should-Be 0
        $report = Get-Content -LiteralPath (Join-Path $script:oddRoot 'reports/r.json') -Raw | ConvertFrom-Json
        @($report.filesWithNoMutants) -join ',' | Should-Be 'src/a1.ps1'
    }
}

Describe 'a project in a folder with [ ] in its name, with a linked source folder' {
    BeforeAll {
        $script:lkBase = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-lk-$([System.Guid]::NewGuid().ToString('N'))"
        $script:lkRoot = Join-Path $script:lkBase 'p[1]'
        $script:lkReal = Join-Path $script:lkBase 'real/b.ps1'
        foreach ($d in 'real', 'p[1]/src', 'p[1]/tests') { [void][System.IO.Directory]::CreateDirectory((Join-Path $script:lkBase $d)) }
        [System.IO.File]::WriteAllText($script:lkReal, 'function Get-B { param($x) if ($x -gt 3) { return $true } return $false }')
        # Made elsewhere and moved: New-Item reads the path of a link as a pattern.
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $script:lkBase 'link') -Target (Join-Path $script:lkBase 'real') | Out-Null
        [System.IO.Directory]::Move((Join-Path $script:lkBase 'link'), (Join-Path $script:lkRoot 'src/lib'))
        # It also reads the real file while the mutants run, because a run puts back what it changed.
        $test = "Describe 'b' {
            It 'catches one side' { . `"`$PSScriptRoot/../src/lib/b.ps1`"; Get-B 4 | Should -Be `$true }
            It 'leaves the source alone' {
                if ([System.IO.File]::ReadAllText('$script:lkReal') -cne 'CODE') { [System.IO.File]::WriteAllText('$script:lkBase/touched', 'x') }
            }
        }"
        [System.IO.File]::WriteAllText((Join-Path $script:lkRoot 'tests/b.Tests.ps1'), $test.Replace('CODE', [System.IO.File]::ReadAllText($script:lkReal)))
        $script:lkConfig = Join-Path $script:lkRoot 'c.json'
    }

    AfterAll { Remove-Item -LiteralPath $script:lkBase -Recurse -Force -ErrorAction SilentlyContinue }

    It 'is mutated and rechecked with <Workers> worker(s), and the files behind the link are never written to' -ForEach @{ Workers = 1 }, @{ Workers = 2 } {
        @{ mutate = @('src/lib/b.ps1'); tests = @{ 'src/lib/b.ps1' = @('tests/b.Tests.ps1') }; workers = $Workers; recordAllKillers = $true; reportPath = 'reports/r.json' } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:lkConfig -Encoding utf8
        $old = [datetime]::new(2020, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        [System.IO.File]::SetLastWriteTimeUtc($script:lkReal, $old)
        $r = Invoke-PSMutation -ConfigFile $script:lkConfig -SourceRoot $script:lkRoot -Quiet
        $r.Killed | Should-BeGreaterThan 0
        $r.Survived | Should-BeGreaterThan 0
        $again = Invoke-PSMutation -ConfigFile $script:lkConfig -SourceRoot $script:lkRoot -RecheckFrom (Join-Path $script:lkRoot 'reports/r.json') -Quiet
        $again.StillSurviving | Should-Be $r.Survived
        [System.IO.File]::GetLastWriteTimeUtc($script:lkReal) | Should-Be $old
        [System.IO.File]::Exists((Join-Path $script:lkBase 'touched')) | Should-BeFalse
    }
}

Describe 'a resumed run answers exactly what an uninterrupted one does' {
    # The promise -ResumeFrom makes. Its own fixture, because this suite is run in both
    # directions and a block that depends on another having run first is green one way and red
    # the other -- and because the interruption has to be deterministic: the covering suite
    # sleeps 900ms and the budget is 1s, and the mutants of the first file are recorded when those of
    # the second are still to do, so the run always stops partway rather than sometimes.
    BeforeAll {
        $script:rProj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-resume-e2e-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:rProj 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:rProj 'tests') -Force | Out-Null
        @'
function Get-Band {
    param($n)
    if ($n -gt 100) { return 'high' }
    if ($n -gt 10) { return 'mid' }
    return 'low'
}
'@ | Set-Content (Join-Path $script:rProj 'src/band.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'band.ps1'); Start-Sleep -Milliseconds 900 }
Describe 'Get-Band' {
    It 'is high above a hundred' { Get-Band 500 | Should -Be 'high' }
    It 'is mid above ten' { Get-Band 50 | Should -Be 'mid' }
    It 'is low otherwise' { Get-Band 1 | Should -Be 'low' }
}
'@ | Set-Content (Join-Path $script:rProj 'tests/band.Tests.ps1') -Encoding utf8
        'function Get-Next { param($n) return $n + 1 }' | Set-Content (Join-Path $script:rProj 'src/next.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'next.ps1') }
Describe 'Get-Next' { It 'adds one' { Get-Next 5 | Should -Be 6 } }
'@ | Set-Content (Join-Path $script:rProj 'tests/next.Tests.ps1') -Encoding utf8

        function script:WriteResumeConfig {
            param([string]$Name, $RunTimeout)
            $cfg = [ordered]@{
                mutate     = @('src/band.ps1', 'src/next.ps1')
                tests      = @{ 'src/band.ps1' = @('tests/band.Tests.ps1'); 'src/next.ps1' = @('tests/next.Tests.ps1') }
                operators  = @('BinaryOperator', 'NumberLiteral', 'ConditionalBoundary')
                reportPath = "reports/$Name.json"
            }
            if ($null -ne $RunTimeout) { $cfg.runTimeoutSeconds = $RunTimeout }
            $p = Join-Path $script:rProj "$Name.config.json"
            $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            return $p
        }

        # 1. A run stopped by its own wall-clock budget, leaving a partial report.
        try { Invoke-PSMutation -ConfigFile (script:WriteResumeConfig -Name 'stop' -RunTimeout 1) -SourceRoot $script:rProj -Quiet | Out-Null }
        catch { Write-Verbose "expected: $($_.Exception.Message)" }
        $script:partial = Get-Content (Join-Path $script:rProj 'reports/stop.json') -Raw | ConvertFrom-Json
        Copy-Item (Join-Path $script:rProj 'reports/stop.json') (Join-Path $script:rProj 'carried.json')

        # 2. The same config, resumed from it.
        $script:resumeResult = Invoke-PSMutation -ConfigFile (script:WriteResumeConfig -Name 'resumed' -RunTimeout $null) `
            -SourceRoot $script:rProj -ResumeFrom (Join-Path $script:rProj 'carried.json') -Quiet
        $script:resumed = Get-Content (Join-Path $script:rProj 'reports/resumed.json') -Raw | ConvertFrom-Json

        # 3. And a clean run of the same config, for comparison.
        $script:freshResult = Invoke-PSMutation -ConfigFile (script:WriteResumeConfig -Name 'fresh' -RunTimeout $null) `
            -SourceRoot $script:rProj -Quiet
        $script:fresh = Get-Content (Join-Path $script:rProj 'reports/fresh.json') -Raw | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:rProj -Recurse -Force -ErrorAction SilentlyContinue }

    It 'stopped partway, which is what makes the rest of this mean anything' {
        # Guarded, not assumed. A fixture that finished would make every assertion below pass
        # against a resume that carried nothing and did all the work itself.
        $script:partial.mode | Should-Be 'Partial'
        $script:partial.evaluated | Should-BeGreaterThan 0
        $script:partial.evaluated | Should-BeLessThan $script:partial.planned
    }

    It 'produces the same rows, in the same order, as a run that was never interrupted' {
        # The whole promise. Same mutants, same verdicts, same order -- the order because
        # finished mutants are retired in candidate order, which is what makes a partial report
        # a genuine prefix rather than whichever mutants happened to land first.
        $a = @($script:resumed.mutants | ForEach-Object { "$($_.Id)|$($_.File)|$($_.Line)|$($_.Description)|$($_.Status)" })
        $b = @($script:fresh.mutants | ForEach-Object { "$($_.Id)|$($_.File)|$($_.Line)|$($_.Description)|$($_.Status)" })
        $a | Should-BeCollection $b
    }

    It 'reaches the same score, and it is a REAL one' {
        # The difference from a recheck, which may not carry a score at all: a resumed run is
        # complete, so every mutant has a verdict and the percentage is over all of them.
        $script:resumeResult.Score | Should-Be $script:freshResult.Score
        $script:resumeResult.Total | Should-Be $script:freshResult.Total
        $script:resumed.mutationScore | Should-Be $script:fresh.mutationScore
    }

    It 'says how much of that score it did not measure itself' {
        # Everything downstream reads this file as a measurement and part of it was measured by
        # an earlier run. A reader has to be able to see which part.
        $script:resumed.resumed | Should-BeTrue
        $script:resumed.carriedOverUnverified | Should-Be $script:partial.evaluated
    }

    It 'leaves an ordinary run saying neither, so presence is the discriminator' {
        $script:fresh.PSObject.Properties.Name | Should-NotContainCollection 'resumed'
        $script:fresh.PSObject.Properties.Name | Should-NotContainCollection 'carriedOverUnverified'
    }

    It 'refuses to resume once the source has moved under the recorded ids' {
        # Mutant ids are AST-walk positions, so an edit renumbers them and the carried-over rows
        # would describe other mutants. Same guard -RecheckFrom uses, asked with the same
        # function.
        $src = Join-Path $script:rProj 'src/band.ps1'
        $before = [System.IO.File]::ReadAllText($src)
        try {
            [System.IO.File]::WriteAllText($src, "function Get-Extra { 1 }`n" + $before)
            { Invoke-PSMutation -ConfigFile (script:WriteResumeConfig -Name 'moved' -RunTimeout $null) `
                    -SourceRoot $script:rProj -ResumeFrom (Join-Path $script:rProj 'carried.json') -Quiet } |
                Should-Throw -ExceptionMessage '*Cannot resume from*changed since the report was written*'
        }
        finally { [System.IO.File]::WriteAllText($src, $before) }
    }

    It 'refuses to resume from a report that is not a partial one' {
        # A completed report has nothing left to evaluate. Pointed at the full report this same
        # fixture just wrote, so the refusal is against a real document rather than a stub.
        { Invoke-PSMutation -ConfigFile (script:WriteResumeConfig -Name 'notpartial' -RunTimeout $null) `
                -SourceRoot $script:rProj -ResumeFrom (Join-Path $script:rProj 'reports/fresh.json') -Quiet } |
            Should-Throw -ExceptionMessage "*not 'Partial'*"
    }
}

Describe 'covered lines against a REAL Pester coverage run' {
    # The covering suite for the rule (Coverage.Tests.ps1) feeds it hand-built command records, which
    # is what makes it cheap enough to pay for once per mutant -- and also what makes it a claim
    # about records Pester never produced. This runs Pester's own tracer over a file holding each
    # shape the rule distinguishes, so the extents it reasons about are the ones Pester reports.
    #
    # Here rather than in a covering suite: a nested Pester run per mutant of the runner would put
    # minutes on the self-mutation gate for a fact that does not change between mutants.
    BeforeAll {
        $srcDir = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src'
        foreach ($f in 'PSMutation.Coverage.ps1', 'PSMutation.Verdict.ps1', 'PSMutation.Preparation.ps1') { . (Join-Path -Path $srcDir -ChildPath $f) }
        # The baseline runs the suite in a worker process, which these start, watch and remove.
        foreach ($f in 'PSMutation.Pester.ps1', 'PSMutation.Schedule.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Sandbox.ps1', 'shared/Link.ps1') { . (Join-Path -Path $srcDir -ChildPath $f) }
        $script:covDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:covDir | Out-Null
        $script:covSrc = Join-Path $script:covDir 'Msg.ps1'
        # Line numbers are the assertions below, so this text is positional: do not reflow it.
        Set-Content -LiteralPath $script:covSrc -Encoding utf8 -Value @'
function Get-Msg {
    param([bool]$Flag = $true)
    if ($Flag) {
        $m = 'a' +
            'b' +
            'c'
    }
    $hits = @(1, 7) | ForEach-Object {
        $_ -gt
            5
    }
    $none = @() | ForEach-Object {
        $_ -gt
            5
    }
    return $m
}
'@
        $tests = Join-Path $script:covDir 'Msg.Tests.ps1'
        Set-Content -LiteralPath $tests -Encoding utf8 -Value @'
BeforeAll { . (Join-Path $PSScriptRoot 'Msg.ps1') }
Describe 'Get-Msg' { It 'joins' { Get-Msg | Should -Be 'abc' } }
'@
        try { $b = Invoke-PSMutationBaseline -TestPath $tests -MutateFiles $script:covSrc -SandboxRoot $script:covDir -Coverage }
        finally { Close-PSMutationWarmRunspacePool }
        $script:lines = $b.CoveredLines[[System.IO.Path]::GetFullPath($script:covSrc)]
    }

    It 'covers the continuation lines of a statement that ran' {
        # Lines 5 and 6 are where `'b' +` and `'c'` sit. By start line alone they were uncovered.
        foreach ($l in 4, 5, 6) { $script:lines.Contains($l) | Should-BeTrue -Because "line $l ran" }
    }

    It 'covers the continuation of a statement inside a block that ran' {
        $script:lines.Contains(10) | Should-BeTrue
    }

    It 'leaves a block that never ran uncovered, though the pipeline holding it ran' {
        # Line 12 ran -- it is the pipeline -- and its body did not. Covering 13 and 14 would hand
        # their mutants to the loop to survive.
        $script:lines.Contains(12) | Should-BeTrue
        $script:lines.Contains(13) | Should-BeFalse
        $script:lines.Contains(14) | Should-BeFalse
    }

    It 'leaves a param() default uncovered, because no command spans it' {
        $script:lines.Contains(2) | Should-BeFalse
    }
}

Describe 'uncovered mutants and parameter attributes, end to end' {
    BeforeAll {
        $script:att = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-att-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:att 'src'), (Join-Path $script:att 'tests') -Force | Out-Null
        # Line numbers are the assertions below, so this text is positional: do not reflow it.
        # Get-Name is called by the test, Get-Unused never is.
        Set-Content -LiteralPath (Join-Path $script:att 'src/n.ps1') -Encoding utf8 -Value @'
function Get-Name {
    param([Parameter(Mandatory = $true)] [string]$Name, [ValidateRange(1, 10)] [int]$Size = 5)
    "hi $Name"
}
function Get-Unused {
    return $false
}
'@
        # Calls Get-Name WITH its parameter and never without it, so the Mandatory mutant is reached
        # and nothing checks it: a survivor, which is the honest answer for that test. -Size is never
        # passed, so its ValidateRange never runs although the body does.
        Set-Content -LiteralPath (Join-Path $script:att 'tests/n.Tests.ps1') -Encoding utf8 -Value @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'n.ps1') }
Describe 'n' { It 'greets' { Get-Name -Name 'x' | Should -Be 'hi x' } }
'@
        $config = Join-Path $script:att 'c.json'
        [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/n.ps1')
            tests            = @{ 'src/n.ps1' = @('tests/n.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BooleanLiteral', 'NumberLiteral')
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $config -Encoding utf8
        $null = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:att -Quiet
        $script:attReport = Join-Path $script:att 'reports/r.json'
        $script:attDoc = Get-Content -LiteralPath $script:attReport -Raw | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:att -Recurse -Force -ErrorAction SilentlyContinue }

    It 'evaluates the Mandatory mutant of a function the suite called' {
        @($script:attDoc.mutants | ForEach-Object { "$($_.Line):$($_.Description):$($_.Status)" }) |
            Should-Be '2:$true -> $false:Survived'
    }

    It 'lists the rest as uncovered: the unbound parameter''s range and default, and the function nothing called' {
        # The range bounds are the case that matters: evaluated, they would be reported as survivors
        # of a check no test ran.
        $script:attDoc.skippedAsUncovered | Should-Be 4
        (@($script:attDoc.uncoveredMutants | ForEach-Object { "$($_.File):$($_.Line):$($_.Function):$($_.Description)" } | Sort-Object) -join '|') |
            Should-Be 'src/n.ps1:2:Get-Name:1 -> 2|src/n.ps1:2:Get-Name:10 -> 11|src/n.ps1:2:Get-Name:5 -> 6|src/n.ps1:6:Get-Unused:$false -> $true'
    }

    It 'writes a report the shipped schema accepts' {
        $schema = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v3/report.schema.json'
        Test-Json -Json ([System.IO.File]::ReadAllText($script:attReport)) -Schema (Get-Content -LiteralPath $schema -Raw) | Should-BeTrue
    }
}

Describe 'covered lines of a test file that runs after PowerShell cleared its script cache' {
    # PowerShell keeps one cache of compiled script files for the whole process, and clears it when
    # it holds about 1024 of them. A line breakpoint binds to the first compile of its file. When a
    # suite dot-sources the file again after the clear, the new compile gets no breakpoint, and
    # breakpoint coverage reads its lines as not run. Measured on a consumer's baseline of 34 suites:
    # 314 mutants dropped as uncovered, of lines that their own suite ran.
    #
    # A breakpoint binds when its function first runs. So the first test file runs the source on
    # one branch, then compiles more script files than the cache holds, and the second test file
    # runs the other branch. Only the second one can cover line 4.
    #
    # The baseline runs in a CHILD PROCESS. The cache belongs to the process, not to a runspace, so
    # a fill in this process would clear it here too, and the coverage run of this repository would
    # lose the lines of each test file after this one.
    #
    # Twice: one after another in one worker process of the child, and side by side in two worker processes of the child,
    # each over its own copy of the files. A worker's lines come back named as the first copy names
    # them, or the candidates of that copy would all read as not covered.
    BeforeAll {
        # Get-PSMutationPesterPath: the child imports the Pester that this run uses.
        . (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src' -AdditionalChildPath 'PSMutation.Pester.ps1')
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $dir = Join-Path $root 'primary'
        $other = Join-Path $dir 'other'
        New-Item -ItemType Directory -Path $other | Out-Null
        for ($i = 0; $i -lt 1200; $i++) { [System.IO.File]::WriteAllText((Join-Path $other "o$i.ps1"), "`$null = $i") }
        $script:probeSrc = Join-Path $dir 'Probe.ps1'
        # Line 4 is the assertion below.
        Set-Content -LiteralPath $script:probeSrc -Encoding utf8 -Value @(
            'function Get-Probe {', '    param($Flag)', '    if ($Flag) {', '        return 42', '    }', '    return 0', '}')
        $fill = Join-Path $dir 'Fill.Tests.ps1'
        Set-Content -LiteralPath $fill -Encoding utf8 -Value @'
BeforeAll { . (Join-Path $PSScriptRoot 'Probe.ps1') }
Describe 'fill' {
    It 'runs the source, then compiles more script files than the cache of PowerShell holds' {
        Get-Probe $false | Should -Be 0
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'other')) { . $file.FullName }
    }
}
'@
        $probe = Join-Path $dir 'Probe.Tests.ps1'
        Set-Content -LiteralPath $probe -Encoding utf8 -Value @'
BeforeAll { . (Join-Path $PSScriptRoot 'Probe.ps1') }
Describe 'Get-Probe' { It 'answers' { Get-Probe $true | Should -Be 42 } }
'@
        $copy = Join-Path $root 'copy'
        Copy-Item -LiteralPath $dir -Destination $copy -Recurse
        $driver = Join-Path $root 'Baseline.ps1'
        Set-Content -LiteralPath $driver -Encoding utf8 -Value @'
param($Pester, $Src, $Fill, $Probe, $Code, $Dir, [string[]]$Copy = @())
Import-Module $Pester -Force
foreach ($f in 'PSMutation.Coverage.ps1', 'PSMutation.Verdict.ps1', 'PSMutation.Schedule.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Preparation.ps1', 'PSMutation.Pester.ps1', 'PSMutation.Sandbox.ps1') { . (Join-Path $Src $f) }
$b = Invoke-PSMutationBaseline -TestPath $Fill, $Probe -MutateFiles $Code -SandboxRoot $Dir -WorkerRoot $Copy -Coverage
Close-PSMutationWarmRunspacePool
@{ Passed = $b.Passed; Processes = $b.Processes; Lines = @($b.CoveredLines[[System.IO.Path]::GetFullPath($Code)]) } | ConvertTo-Json -Compress
'@
        $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $common = @('-NoProfile', '-NonInteractive', '-File', $driver, '-Pester', (Get-PSMutationPesterPath),
            '-Src', (Join-Path (Split-Path -Parent $PSScriptRoot) 'src'), '-Fill', $fill, '-Probe', $probe, '-Code', $script:probeSrc, '-Dir', $dir)
        $script:baseline = @(& $pwsh @common)[-1] | ConvertFrom-Json
        $script:parallel = @(& $pwsh @common -Copy $copy)[-1] | ConvertFrom-Json
    }

    It 'covers the lines that the second test file ran' {
        $script:baseline.Passed | Should-BeTrue
        $script:baseline.Processes | Should-Be 1
        $script:baseline.Lines -contains 4 | Should-BeTrue
    }

    It 'covers the lines of both test files when they run side by side in worker processes, each over its own copy' {
        # Line 6 only the first test file runs, over the first copy; line 4 only the second, over
        # the other.
        $script:parallel.Passed | Should-BeTrue
        $script:parallel.Processes | Should-Be 2
        $script:parallel.Lines -contains 4 | Should-BeTrue
        $script:parallel.Lines -contains 6 | Should-BeTrue
    }
}

Describe 'an equivalent mutant declared in the code, end to end (#262)' {
    BeforeAll {
        $script:inl = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-inl-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:inl 'src'), (Join-Path $script:inl 'tests') -Force | Out-Null
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'b.ps1') }
Describe 'b' { It 'runs' { { Get-Flag 2 } | Should -Not -Throw } }
'@ | Set-Content (Join-Path $script:inl 'tests/b.Tests.ps1') -Encoding utf8
        $script:inlConfig = Join-Path $script:inl 'c.json'
        [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/b.ps1')
            tests            = @{ 'src/b.ps1' = @('tests/b.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator')
            thresholds       = @{ high = 85; low = 70; break = 50 }
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:inlConfig -Encoding utf8
        function script:Write-Flag([string]$Above) {
            "$Above`nfunction Get-Flag { param(`$n) if (`$n -gt 1) { return `$true } else { return `$false } }" |
                Set-Content (Join-Path $script:inl 'src/b.ps1') -Encoding utf8
        }
    }

    AfterAll { Remove-Item $script:inl -Recurse -Force -ErrorAction SilentlyContinue }

    It 'excludes the surviving mutant it names, exactly as a config entry would' {
        # The suite only checks that Get-Flag does not throw, so `-gt -> -le` survives.
        Write-Flag '# PSMutant-Equivalent: -gt -> -le: this test fixture says so'
        $r = Invoke-PSMutation -ConfigFile $script:inlConfig -SourceRoot $script:inl -Quiet
        $r.DeclaredEquivalent | Should-Be 1
        $r.Survived | Should-Be 0
        $r.StaleEquivalents | Should-BeCollection @()
        # Not 'None': excluding the fixture's only mutant leaves nothing to score, which is
        # below any threshold. What matters is that the declaration was not called stale.
        $r.FailureReason | Should-NotBe 'StaleEquivalents'
    }

    It 'goes stale like a config entry when it names no mutant' {
        Write-Flag '# PSMutant-Equivalent: -gt -> -ge: there is no such mutation'
        $r = Invoke-PSMutation -ConfigFile $script:inlConfig -SourceRoot $script:inl -Quiet
        $r.StaleEquivalents | Should-BeCollection @('src/b.ps1:2:-gt -> -ge -- declared equivalent but no such mutant exists')
        $r.FailureReason | Should-Be 'StaleEquivalents'
    }

    It 'refuses a declaration that excuses nothing, before mutating anything' {
        Write-Flag "# PSMutant-Equivalent: -gt -> -le: drifted`n"
        { Invoke-PSMutation -ConfigFile $script:inlConfig -SourceRoot $script:inl -Quiet } |
            Should-Throw -ExceptionMessage '*src/b.ps1:1 declares an equivalent mutant, but a blank line separates it*'
    }
}

Describe 'a consumer suite the baseline runs exactly as Pester alone would (#322)' {
    # Three things a consumer's suite does that are ordinary under Invoke-Pester and went red
    # only under PSMutant, because the baseline ran Pester inside this module: a versioned
    # `#Requires -Modules Pester`, a `Mock -ModuleName $null` on a script function's call, and a
    # name that happens to be one of Invoke-PSMutation's own parameters.
    BeforeAll {
        $script:iso = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-iso-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:iso 'src'), (Join-Path $script:iso 'tests') -Force | Out-Null
        @'
function Write-Warnings { param([string[]]$List) if ($List.Count -gt 0) { foreach ($w in $List) { Write-Host "  WARNING: $w" } } }
'@ | Set-Content (Join-Path $script:iso 'src/warn.ps1') -Encoding utf8
        @'
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'warn.ps1') }
Describe 'warn' {
    It 'prints each warning' {
        $script:printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:printed.Add([string]$Object) } -ModuleName $null
        Write-Warnings -List 'a', 'b'
        $script:printed -join '|' | Should-Be '  WARNING: a|  WARNING: b'
    }
    It 'sees no ConfigFile of anyone else' { $ConfigFile | Should-BeNull }
}
'@ | Set-Content (Join-Path $script:iso 'tests/warn.Tests.ps1') -Encoding utf8
        $script:isoConfig = Join-Path $script:iso 'c.json'
        [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/warn.ps1')
            tests            = @{ 'src/warn.ps1' = @('tests/warn.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator')
            thresholds       = @{ high = 85; low = 70; break = 50 }
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:isoConfig -Encoding utf8
        $script:isoRun = Invoke-PSMutation -ConfigFile $script:isoConfig -SourceRoot $script:iso -Quiet
        $script:isoReport = Get-Content (Join-Path $script:iso 'reports/r.json') -Raw | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:iso -Recurse -Force -ErrorAction SilentlyContinue }

    It 'passes the baseline and scores the one mutant' {
        $script:isoRun.Total | Should-Be 1
        $script:isoRun.Killed | Should-Be 1
    }

    It 'names the test that killed it, which a container failure never does' {
        $m = @($script:isoReport.mutants)[0]
        $m.Description | Should-BeLikeString '*-gt -> -le*'
        @($m.KilledBy) | Should-BeCollection @('prints each warning')
    }
}

Describe 'testsWithoutKills names the test files that killed nothing, and no other' {
    # The whole path, because each half was right on its own while the run named every mapped file:
    # the list compared sandbox paths with the names of tests.
    BeforeAll {
        $script:wk = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-e2e-wk-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:wk 'src'), (Join-Path $script:wk 'tests') -Force | Out-Null
        'function Get-Size($n) { if ($n -gt 5) { ''big'' } else { ''small'' } }' |
            Set-Content (Join-Path $script:wk 'src/size.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path $PSScriptRoot '../src/size.ps1') }
Describe 'Get-Size' { It 'tells big from small' { "$(Get-Size 5) $(Get-Size 6)" | Should -Be 'small big' } }
'@ | Set-Content (Join-Path $script:wk 'tests/size.Tests.ps1') -Encoding utf8
        "Describe 'idle' { It 'asserts nothing about the code' { 1 | Should -Be 1 } }" |
            Set-Content (Join-Path $script:wk 'tests/idle.Tests.ps1') -Encoding utf8
        $config = Join-Path $script:wk 'c.json'
        [ordered]@{
            mutate           = @('src/size.ps1')
            tests            = @{ 'src/size.ps1' = @('tests/size.Tests.ps1', 'tests/idle.Tests.ps1') }
            operators        = @('BinaryOperator', 'NumberLiteral')
            recordAllKillers = $true
            # Two, so one mutant runs in a sandbox that is not the one the plan's paths are in.
            workers          = 2
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $config -Encoding utf8
        $script:wkRun = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:wk -Quiet
        $script:wkText = Get-Content (Join-Path $script:wk 'reports/r.json') -Raw
        $script:wkReport = $script:wkText | ConvertFrom-Json
    }

    AfterAll { Remove-Item $script:wk -Recurse -Force -ErrorAction SilentlyContinue }

    It 'leaves out the file that killed every mutant and names the idle one' {
        "$($script:wkRun.Killed)/$($script:wkRun.Total)" | Should-Be '2/2'
        $script:wkReport.testsWithoutKills -join '|' | Should-Be 'tests/idle.Tests.ps1'
        @($script:wkReport.mutants | ForEach-Object { $_.KilledByFile -join '|' }) -join ',' |
            Should-Be 'tests/size.Tests.ps1,tests/size.Tests.ps1'
    }

    It 'writes a report its schema accepts' {
        $schema = Get-Content (Join-Path $PSScriptRoot '../schemas/v3/report.schema.json') -Raw
        Test-Json -Json $script:wkText -Schema $schema | Should-BeTrue
    }

    It 'writes a report its schema accepts when a mutant ends its worker process' {
        # Such a kill has no test file to name.
        'function Get-Size($n) { if ($false) { [Environment]::Exit(3) }; if ($n -gt 5) { ''big'' } else { ''small'' } }' |
            Set-Content (Join-Path $script:wk 'src/size.ps1') -Encoding utf8
        $cfg = Get-Content (Join-Path $script:wk 'c.json') -Raw | ConvertFrom-Json
        $cfg.operators = @('BooleanLiteral', 'BinaryOperator'); $cfg.reportPath = 'reports/crash.json'
        $config = Join-Path $script:wk 'crash.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $config -Encoding utf8
        $null = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:wk -Quiet
        $text = Get-Content (Join-Path $script:wk 'reports/crash.json') -Raw
        $schema = Get-Content (Join-Path $PSScriptRoot '../schemas/v3/report.schema.json') -Raw
        Test-Json -Json $text -Schema $schema | Should-BeTrue
        $doc = $text | ConvertFrom-Json
        $crash = @($doc.mutants | Where-Object Operator -eq 'BooleanLiteral')[0]
        $crash.Status | Should-Be 'Killed'
        $crash.PSObject.Properties.Name | Should-NotContainCollection 'KilledByFile'
        # Either file may have run into it, so neither is called useless.
        @($doc.testsWithoutKills).Count | Should-Be 0
    }
}

Describe 'a mutant that an earlier test hides from the test that would catch it' {
    # 'seeds' leaves a cached value, so in the whole file 'reads' never runs the line that fills the
    # cache and the mutants there survive. Alone, 'reads' passes on unmutated source and fails on each
    # of them. Only the whole file gives the right verdict.
    BeforeAll {
        $script:hd = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-hidden-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:hd 'src'), (Join-Path $script:hd 'tests') -Force | Out-Null
        @'
function Get-V {
    $base = 10 + 1
    if ($null -eq $script:cache) { $script:cache = 5 + 1 }
    return $base + $script:cache
}
'@ | Set-Content (Join-Path $script:hd 'src/v.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'v.ps1') }
Describe 'V' {
    It 'seeds' { $script:cache = 6; $script:cache | Should -Be 6 }
    It 'reads' { Get-V | Should -Be 17 }
}
'@ | Set-Content (Join-Path $script:hd 'tests/v.Tests.ps1') -Encoding utf8
        function script:Invoke-Hidden { param([string]$Name, [hashtable]$Extra)
            $config = Join-Path $script:hd "$Name.json"
            (@{ mutate = @('src/v.ps1'); tests = @{ 'src/v.ps1' = @('tests/v.Tests.ps1') }; operators = @('BinaryOperator')
                    reportPath = "reports/$Name.json" } + $Extra) | ConvertTo-Json -Depth 6 | Set-Content $config -Encoding utf8
            $null = Invoke-PSMutation -ConfigFile $config -SourceRoot $script:hd -Quiet
            $doc = Get-Content (Join-Path $script:hd "reports/$Name.json") -Raw | ConvertFrom-Json
            return @($doc.mutants | ForEach-Object { "$($_.Line) $($_.Description) $($_.Status)" }) -join '|'
        }
    }

    AfterAll { Remove-Item $script:hd -Recurse -Force -ErrorAction SilentlyContinue }

    It 'survives, whatever <Workers> worker(s) finished before it' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        # Line 2 and 4 are killed, so there IS an earlier killer that could have been tried first.
        Invoke-Hidden -Name "w$Workers" -Extra @{ workers = $Workers } |
            Should-Be '2 + -> - Killed|3 -eq -> -ne Survived|3 + -> - Survived|4 + -> - Killed'
    }

    It 'has no kill of a report made with killersFirst on carried over, by merging, resuming or -Incremental' {
        # What 0.11.0 no longer writes and an older version did: the report of the same run, with both
        # survivors killed and the setting recorded.
        $null = Invoke-Hidden -Name 'plain' -Extra @{}
        $plain = Join-Path $script:hd 'reports/plain.json'
        $shortcut = Join-Path $script:hd 'reports/shortcut.json'
        $doc = Get-Content $plain -Raw | ConvertFrom-Json
        $doc.killersFirst = $true
        foreach ($m in $doc.mutants) { $m.Status = 'Killed' }
        $doc | ConvertTo-Json -Depth 8 | Set-Content $shortcut -Encoding utf8
        $before = Get-Content $shortcut -Raw
        $run = @{ ConfigFile = Join-Path $script:hd 'plain.json'; SourceRoot = $script:hd; Quiet = $true }
        # The untouched report merges, so it is the setting that refuses the other one.
        (Invoke-PSMutation @run -RecheckFrom $plain -MergeIntoBaseline).Rechecked | Should-Be 2
        { Invoke-PSMutation @run -RecheckFrom $shortcut -MergeIntoBaseline } |
            Should-Throw -ExceptionMessage 'Cannot merge into*made with killersFirst on*'
        Get-Content $shortcut -Raw | Should-Be $before
        $doc | Add-Member -NotePropertyName mode -NotePropertyValue 'Partial'
        $partial = Join-Path $script:hd 'reports/partial.json'
        $doc | ConvertTo-Json -Depth 8 | Set-Content $partial -Encoding utf8
        { Invoke-PSMutation @run -ResumeFrom $partial } | Should-Throw -ExceptionMessage 'Cannot resume from*made with killersFirst on*'
    }
}

Describe 'a mutant whose tests run out of time only once' {
    # What a busy machine does, made certain: against the mutant, the test waits far past its limit the
    # first time and passes at once the second time. It checks nothing, so the mutant survives.
    It 'survives, with <Workers> worker(s), and one that never ends is still killed' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-slow-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $root 'src'), (Join-Path $root 'tests') -Force | Out-Null
        try {
            'function Get-Slow { return 1 + 1 }' | Set-Content (Join-Path $root 'src/slow.ps1') -Encoding utf8
            'function Get-Stuck { return 1 + 1 }' | Set-Content (Join-Path $root 'src/stuck.ps1') -Encoding utf8
            # Outside the sandbox, so it does not depend on which copy of it the second run is in.
            $mark = Join-Path $root 'ran-once'
            @"
BeforeAll { . "`$PSScriptRoot/../src/slow.ps1" }
Describe 'slow' {
    It 'is slow once' {
        if ((Get-Slow) -ne 2 -and -not (Test-Path '$mark')) { New-Item '$mark' | Out-Null; Start-Sleep -Seconds 60 }
    }
}
"@ | Set-Content (Join-Path $root 'tests/slow.Tests.ps1') -Encoding utf8
            @'
BeforeAll { . "$PSScriptRoot/../src/stuck.ps1" }
Describe 'stuck' { It 'waits for the right answer' { while ((Get-Stuck) -ne 2) { Start-Sleep -Milliseconds 50 } } }
'@ | Set-Content (Join-Path $root 'tests/stuck.Tests.ps1') -Encoding utf8
            @{ mutate = @('src/slow.ps1', 'src/stuck.ps1'); operators = @('BinaryOperator'); workers = $Workers
                timeoutFloorSeconds = 5; timeoutFactor = 1; reportPath = 'r.json'
                tests = @{ 'src/slow.ps1' = @('tests/slow.Tests.ps1'); 'src/stuck.ps1' = @('tests/stuck.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $root 'c.json') -Encoding utf8
            $null = Invoke-PSMutation -ConfigFile (Join-Path $root 'c.json') -SourceRoot $root -Quiet
            $text = Get-Content (Join-Path $root 'r.json') -Raw
            $doc = $text | ConvertFrom-Json
            @($doc.mutants | ForEach-Object { "$($_.File) $($_.Status)" }) |
                Should-BeCollection @('src/slow.ps1 Survived', 'src/stuck.ps1 TimedOut')
            Test-Json -Json $text -Schema (Get-Content (Join-Path $PSScriptRoot '../schemas/v3/report.schema.json') -Raw) | Should-BeTrue
        }
        finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the session a run is started from' {
    It 'lives on, with a report, when the code under test ends its process, and gives its culture and its folder to the tests' {
        $proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-exit-$([System.Guid]::NewGuid().ToString('N'))"
        $was = [cultureinfo]::CurrentCulture
        try {
            foreach ($d in 'src', 'tests') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
            'function Get-A($x) { if ($x -gt 5) { [Environment]::Exit(3) }; return "$(($x / 2).ToString())" }' | Set-Content -LiteralPath "$proj/src/a.ps1"
            "BeforeAll { . `"`$PSScriptRoot/../src/a.ps1`" }`nDescribe 'a' { It 'halves' { Get-A 5 | Should -Be (Get-Content ./want.txt) } }" |
                Set-Content -LiteralPath "$proj/tests/a.Tests.ps1"
            '2,5' | Set-Content -LiteralPath "$proj/want.txt"
            # One worker, the default.
            @{ mutate = @('src/a.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'; tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
            [cultureinfo]::CurrentCulture = 'nl-NL'
            # As after a `cd`, which does not change the folder of the process.
            Push-Location -LiteralPath $proj
            try { $r = Invoke-PSMutation -ConfigFile c.json -Quiet }
            finally { Pop-Location }
            $rows = (Get-Content -LiteralPath "$proj/r.json" -Raw | ConvertFrom-Json).mutants
        }
        finally {
            [cultureinfo]::CurrentCulture = $was
            Remove-Item -LiteralPath $proj -Recurse -Force -ErrorAction Ignore
        }
        $r.Total | Should-BeGreaterThan 1
        # The mutant that lets 5 reach the exit is killed without a test to name.
        @($rows | Where-Object { $_.Status -eq 'Killed' -and -not $_.KilledBy }).Count | Should-BeGreaterThan 0
    }
}

Describe 'a test file listed last that leaves state behind for an earlier one' {
    # The leaking file runs AFTER the one it breaks, so one pass over the suites is green, and every
    # mutant of the broken one would then be Killed although its tests catch nothing. A global function,
    # because files and variables are put back after every run.
    BeforeAll {
        $script:lproj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-leak-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:lproj 'src'), (Join-Path $script:lproj 'tests') -Force | Out-Null
        'function Get-First { param($n) return ($n -gt 5) }' | Set-Content (Join-Path $script:lproj 'src/first.ps1') -Encoding utf8
        'function Get-Last { param($n) return ($n -gt 5) }' | Set-Content (Join-Path $script:lproj 'src/last.ps1') -Encoding utf8
        @'
BeforeAll { . "$PSScriptRoot/../src/first.ps1" }
Describe 'first' { It 'needs a clean session' { $null = Get-First 9; Get-Command PSMutE2ELeak -ErrorAction Ignore | Should -BeNullOrEmpty } }
'@ | Set-Content (Join-Path $script:lproj 'tests/first.Tests.ps1') -Encoding utf8
        @{
            mutate = @('src/first.ps1', 'src/last.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'
            tests = @{ 'src/first.ps1' = @('tests/first.Tests.ps1'); 'src/last.ps1' = @('tests/last.Tests.ps1') }
        } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $script:lproj 'c.json') -Encoding utf8
        function WriteLastSuite {
            param([string]$Teardown)
            @"
BeforeAll { . "`$PSScriptRoot/../src/last.ps1"; function global:PSMutE2ELeak { 1 } }
AfterAll { $Teardown }
Describe 'last' { It 'runs' { `$null = Get-Last 9 } }
"@ | Set-Content (Join-Path $script:lproj 'tests/last.Tests.ps1') -Encoding utf8
        }
    }

    AfterAll { Remove-Item -LiteralPath $script:lproj -Recurse -Force -ErrorAction SilentlyContinue }

    It 'refuses the run and names the test it broke' {
        WriteLastSuite -Teardown ''
        { Invoke-PSMutation -ConfigFile (Join-Path $script:lproj 'c.json') -SourceRoot $script:lproj -Quiet } |
            Should-Throw -ExceptionMessage 'The covering suite passed in a worker but fails when it runs again*tests/first.Tests.ps1 in worker 0. Failed: first.needs a clean session*'
    }

    It 'runs, and counts no kill, once that file cleans up after itself' {
        WriteLastSuite -Teardown 'Remove-Item function:PSMutE2ELeak'
        $r = Invoke-PSMutation -ConfigFile (Join-Path $script:lproj 'c.json') -SourceRoot $script:lproj -Quiet
        $r.Total | Should-Be 2
        $r.Killed | Should-Be 0
    }
}

Describe 'a test that fails before it cleans up' {
    It 'leaves no file or variable for the next mutant, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        $proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-left-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            foreach ($d in 'src', 'tests') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
            'function Get-A { return 1 + 1 }' | Set-Content -LiteralPath "$proj/src/a.ps1"
            'function Get-B($x) { if ($x -gt 1) { return 5 + 1 } return 7 + 2 }' | Set-Content -LiteralPath "$proj/src/b.ps1"
            @'
BeforeAll { . "$PSScriptRoot/../src/a.ps1" }
Describe 'a' { It 'counts' {
    'x' > "$PSScriptRoot/left.txt"; [Environment]::SetEnvironmentVariable('PSMutE2ELeft', '1'); $global:PSMutE2ELeft = 1
    Get-A | Should -Be 2
    Remove-Item "$PSScriptRoot/left.txt"; [Environment]::SetEnvironmentVariable('PSMutE2ELeft', [NullString]::Value); Remove-Variable PSMutE2ELeft -Scope Global
} }
'@ | Set-Content -LiteralPath "$proj/tests/a.Tests.ps1"
            @'
BeforeAll { . "$PSScriptRoot/../src/b.ps1" }
Describe 'b' {
    It 'finds no file' { $null = Get-B 3; "$PSScriptRoot/left.txt" | Should -Not -Exist }
    It 'finds no environment variable' { [Environment]::GetEnvironmentVariable('PSMutE2ELeft') | Should -BeNullOrEmpty }
    It 'finds no global variable' { Test-Path variable:global:PSMutE2ELeft | Should -BeFalse }
}
'@ | Set-Content -LiteralPath "$proj/tests/b.Tests.ps1"
            @{ mutate = @('src/a.ps1', 'src/b.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'; workers = $Workers
                tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
            $r = Invoke-PSMutation -ConfigFile "$proj/c.json" -SourceRoot $proj -Quiet
            "$($r.Killed) killed, $($r.Survived) survived" | Should-Be '1 killed, 3 survived'
        }
        finally { Remove-Item -LiteralPath $proj -Recurse -Force -ErrorAction Ignore }
    }
}

Describe 'tests that use the same file name in the temp folder' {
    BeforeAll {
        function script:Invoke-SharedName {
            # Source files a and b with one test each, and the counts of a run over them. In a test, $file is
            # the same path for both.
            param([string]$SourceA, [string]$TestA, [string]$SourceB, [string]$TestB, [int]$Workers)
            $id = [System.Guid]::NewGuid().ToString('N')
            $proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-shared-$id"
            $fixed = "`$file = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-fixed-$id'"
            try {
                foreach ($d in 'src', 'tests') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
                foreach ($f in @{ N = 'a'; Source = $SourceA; Test = $TestA }, @{ N = 'b'; Source = $SourceB; Test = $TestB }) {
                    "function Get-$($f.N) $($f.Source)" | Set-Content -LiteralPath "$proj/src/$($f.N).ps1"
                    "BeforeAll { . `"`$PSScriptRoot/../src/$($f.N).ps1`" }`nDescribe '$($f.N)' { It 'works' { $fixed; $($f.Test) } }" |
                        Set-Content -LiteralPath "$proj/tests/$($f.N).Tests.ps1"
                }
                @{ mutate = @('src/a.ps1', 'src/b.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'; workers = $Workers
                    tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
                } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
                $r = Invoke-PSMutation -ConfigFile "$proj/c.json" -SourceRoot $proj -Quiet
                "$($r.Killed) killed, $($r.Survived) survived"
            }
            finally {
                Remove-Item -LiteralPath $proj -Recurse -Force -ErrorAction Ignore
                Remove-Item -LiteralPath (Join-Path ([System.IO.Path]::GetTempPath()) "psmut-fixed-$id") -ErrorAction Ignore
            }
        }
    }

    It 'do not meet each other, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        # Every mutant survives its own tests, so a kill here is one that the file made.
        $source = '($x) { if ($x -gt 1) { return 5 + 1 } return 7 + 2 }'
        $test = '$file | Should -Not -Exist; "x" > $file; $null = Get-{0} 3; Start-Sleep -Milliseconds 300; Remove-Item $file'
        Invoke-SharedName -SourceA $source -TestA $test.Replace('{0}', 'a') -SourceB $source -TestB $test.Replace('{0}', 'b') -Workers $Workers |
            Should-Be '0 killed, 6 survived'
    }

    It 'do not fail on the file that a failed test left, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        # Not those of other test files in this process: they end a worker without the end of a run, which is
        # what waits for Windows to let go of its folder.
        $older = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter "psmut-worker-$PID-*").Name
        Invoke-SharedName -SourceA '{ return 1 + 1 }' -TestA '"x" > $file; Get-A | Should -Be 2; Remove-Item $file' `
            -SourceB '($x) { if ($x -gt 1) { return 5 + 1 } return 7 + 2 }' -TestB '$null = Get-B 3; $file | Should -Not -Exist' `
            -Workers $Workers | Should-Be '1 killed, 3 survived'
        @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter "psmut-worker-$PID-*" | Where-Object Name -NotIn $older).Count | Should-Be 0
    }
}

Describe 'a test that leaves a link in place of a folder of the sandbox' {
    # Everything behind the link is the user's own. The mutant makes the test fail before it takes the link
    # away, and what PSMutant then puts back or removes must stay inside the sandbox.
    It 'leaves every file behind it alone, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        $base = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-link-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            $proj = Join-Path $base 'project'; $mine = Join-Path $base 'mine'
            foreach ($d in "$proj/src", "$proj/tests/data", "$mine/sub") { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            foreach ($f in 'own.txt', 'keep.txt', 'a.ps1', 'sub/deep.txt') { Set-Content -LiteralPath (Join-Path $mine $f) -Value 'mine' }
            'fixture' | Set-Content -LiteralPath "$proj/tests/data/own.txt"
            'function Get-A { return 1 + 1 }' | Set-Content -LiteralPath "$proj/src/a.ps1"
            'function Get-B { return 2 + 2 }' | Set-Content -LiteralPath "$proj/src/b.ps1"
            $kind = $IsWindows ? 'Junction' : 'SymbolicLink'
            @"
BeforeAll { . "`$PSScriptRoot/../src/a.ps1" }
Describe 'a' { It 'counts' {
    foreach (`$d in "`$PSScriptRoot/data", "`$PSScriptRoot/../src") {
        Rename-Item `$d "`$(Split-Path `$d -Leaf)-old"
        New-Item -ItemType $kind -Path `$d -Target '$mine' | Out-Null
    }
    Get-A | Should -Be 2
    foreach (`$d in "`$PSScriptRoot/data", "`$PSScriptRoot/../src") {
        (Get-Item `$d).Delete()
        Rename-Item "`$d-old" (Split-Path `$d -Leaf)
    }
} }
"@ | Set-Content -LiteralPath "$proj/tests/a.Tests.ps1"
            'Describe ''b'' { BeforeAll { . "$PSScriptRoot/../src/b.ps1" }; It ''reads its fixture'' { $null = Get-B; Get-Content "$PSScriptRoot/data/own.txt" | Should -Be ''fixture'' } }' |
                Set-Content -LiteralPath "$proj/tests/b.Tests.ps1"
            @{ mutate = @('src/a.ps1', 'src/b.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'; workers = $Workers
                tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
            $r = Invoke-PSMutation -ConfigFile "$proj/c.json" -SourceRoot $proj -Quiet
            # The second one runs in a whole copy again, so nothing but its own tests decides.
            "$($r.Killed) killed, $($r.Survived) survived" | Should-Be '1 killed, 1 survived'
            @(Get-ChildItem -LiteralPath $mine -Recurse -File | ForEach-Object Name | Sort-Object) | Should-BeCollection @('a.ps1', 'deep.txt', 'keep.txt', 'own.txt')
            @(Get-ChildItem -LiteralPath $mine -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Sort-Object -Unique) | Should-BeCollection @('mine')
        }
        finally { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction Ignore }
    }
}

Describe 'a test that leaves a hard link to the original in place of a file of the sandbox' {
    # The same length and time as the file it replaces, so no comparison of the sandbox sees it. A mutant
    # written to it lands in the user's own source, and a marker in the user's own tests.
    It 'leaves the originals as they are, with <Workers> worker(s)' -ForEach @(@{ Workers = 1 }, @{ Workers = 2 }) {
        $proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-hard-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            foreach ($d in 'src', 'tests') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
            'function Get-A { return 1 + 1 }' | Set-Content -LiteralPath "$proj/src/a.ps1"
            # A class, whose mutants each get a new process.
            'class PSMutHardB { [int] Get($x) { if ($x -gt 1) { return 5 + 1 } return 7 + 2 } }' | Set-Content -LiteralPath "$proj/src/b.ps1"
            @"
BeforeAll { . "`$PSScriptRoot/../src/a.ps1" }
Describe 'a' { It 'counts' {
    foreach (`$f in 'src/b.ps1', 'tests/b.Tests.ps1') {
        Remove-Item "`$PSScriptRoot/../`$f"
        New-Item -ItemType HardLink -Path "`$PSScriptRoot/../`$f" -Target "$proj/`$f" | Out-Null
    }
    Get-A | Should -Be 2
} }
"@ | Set-Content -LiteralPath "$proj/tests/a.Tests.ps1"
            'Describe ''b'' { BeforeAll { . "$PSScriptRoot/../src/b.ps1" }; It ''runs'' { $null = [PSMutHardB]::new().Get(3) } }' |
                Set-Content -LiteralPath "$proj/tests/b.Tests.ps1"
            @{ mutate = @('src/a.ps1', 'src/b.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'; workers = $Workers
                tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
            $before = foreach ($f in 'src/b.ps1', 'tests/b.Tests.ps1') { [System.IO.File]::ReadAllText("$proj/$f") }
            $r = Invoke-PSMutation -ConfigFile "$proj/c.json" -SourceRoot $proj -Quiet
            "$($r.Killed) killed, $($r.Survived) survived" | Should-Be '1 killed, 3 survived'
            $after = foreach ($f in 'src/b.ps1', 'tests/b.Tests.ps1') { [System.IO.File]::ReadAllText("$proj/$f") }
            $after | Should-BeCollection $before
        }
        finally { Remove-Item -LiteralPath $proj -Recurse -Force -ErrorAction Ignore }
    }
}

Describe 'a mutant that removes the Pester its tests run under' {
    It 'gets no verdict when another installed version takes its place' {
        # In a process of its own, because the other version has to be found before the real one, by a
        # variable of the whole process. The mutant of $false removes every module; no test notices.
        $proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-swap-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            foreach ($d in 'src', 'tests', 'modules/Pester/99.0.0') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
            'function Should { throw "the other Pester" }; function Invoke-Pester { }' | Set-Content -LiteralPath "$proj/modules/Pester/99.0.0/Pester.psm1"
            New-ModuleManifest -Path "$proj/modules/Pester/99.0.0/Pester.psd1" -RootModule 'Pester.psm1' -ModuleVersion '99.0.0' -FunctionsToExport 'Should', 'Invoke-Pester'
            'function Get-A { if ($false) { Get-Module | Remove-Module -Force }; return 1 + 1 }' | Set-Content -LiteralPath "$proj/src/a.ps1"
            @'
BeforeAll { . "$PSScriptRoot/../src/a.ps1" }
Describe 'a' { It 'runs' { $null = Get-A; 1 | Should -Be 1 } }
'@ | Set-Content -LiteralPath "$proj/tests/a.Tests.ps1"
            @{ mutate = @('src/a.ps1'); operators = @('BooleanLiteral', 'BinaryOperator'); reportPath = 'r.json'; tests = @{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$proj/c.json"
            @'
param($Pester, $Module, $Root)
# On Linux, PowerShell 7.0 and 7.1 write the progress bar into the output that is read here.
$ProgressPreference = 'SilentlyContinue'
Import-Module $Pester
$env:PSModulePath = "$Root/modules$([System.IO.Path]::PathSeparator)$env:PSModulePath"
Import-Module $Module
$r = Invoke-PSMutation -ConfigFile "$Root/c.json" -SourceRoot $Root -Quiet
"$($r.Killed) killed, $($r.Survived) survived, $((Get-Content "$Root/r.json" -Raw | ConvertFrom-Json).runtimeErrors) without a verdict"
'@ | Set-Content -LiteralPath "$proj/run.ps1"
            $pester = (Get-Module Pester | Sort-Object Version -Descending | Select-Object -First 1).ModuleBase
            $said = & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File "$proj/run.ps1" (Join-Path $pester 'Pester.psd1') $module $proj 2>&1
            "$said" | Should-Be '0 killed, 1 survived, 1 without a verdict'
        }
        finally { Remove-Item -LiteralPath $proj -Recurse -Force -ErrorAction Ignore }
    }
}
