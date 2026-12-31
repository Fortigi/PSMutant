# End-to-end: run the public Invoke-PSMutation against a tiny throwaway fixture project
# (one function + a covering test + a config) and assert the summary, the JSON report,
# and -- the headline guarantee -- that the tracked source is byte-identical afterwards.

BeforeAll {
    # This file starts REAL mutation runs, and a run under a CI annotates. Its fixtures are
    # throwaway files in a temp directory, so those annotations point at paths that do not
    # exist in this repository -- GitHub resolves them against the checkout and decorates the
    # pull request with warnings a reviewer cannot open, sitting beside the real ones the gate
    # produces. Seventeen of them, before this.
    #
    # Cleared for the file and RESTORED afterwards, never left as $null: $env: is process
    # state, this suite runs inside CI where the variable is genuinely set, and a file that
    # resets it silently decides what every later file sees.
    #
    # The annotation path itself is tested by MOCKING Get-PSMutationAnnotationHost, which is
    # hermetic and does not care which file ran first.
    $script:priorActions = $env:GITHUB_ACTIONS
    $env:GITHUB_ACTIONS = $null
    # TF_BUILD for the same reason: under Azure Pipelines it is the variable that annotates.
    $script:priorTfBuild = $env:TF_BUILD
    $env:TF_BUILD = $null

    $module = Join-Path (Split-Path -Parent $PSScriptRoot) 'PSMutant.psd1'
    Import-Module $module -Force

    $script:proj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-e2e-$([System.Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path (Join-Path $script:proj 'src') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:proj 'tests') -Force | Out-Null

    # Get-Sign is asserted properly, so its mutants die. Test-Flag is deliberately
    # under-asserted -- the test only checks the call does not blow up -- so it
    # leaves survivors. Without at least one survivor the -RecheckFrom tests below
    # would run against an empty set and pass without exercising anything.
    $script:srcFile = Join-Path $script:proj 'src/calc.ps1'
    @'
function Get-Sign { param($n) if ($n -gt 0) { return 'pos' } else { return 'neg' } }
function Test-Flag { param($x) if ($x) { return $true } else { return $false } }
'@ | Set-Content $script:srcFile -Encoding utf8

    @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'calc.ps1') }
Describe 'Get-Sign' {
    It 'is pos for positive' { Get-Sign 5 | Should -Be 'pos' }
    It 'is neg for non-positive' { Get-Sign (-5) | Should -Be 'neg' }
}
Describe 'Test-Flag' {
    It 'returns something for a truthy input' { { Test-Flag $true } | Should -Not -Throw }
}
'@ | Set-Content (Join-Path $script:proj 'tests/calc.Tests.ps1') -Encoding utf8

    $cfg = [ordered]@{
        sandboxSubtrees  = @('src', 'tests')
        mutate           = @('src/calc.ps1')
        tests            = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
        coveredLinesOnly = $true
        operators        = @('BinaryOperator', 'BooleanLiteral')
        thresholds       = @{ high = 85; low = 70; break = $null }
        reportPath       = 'reports/e2e.json'
        mutationTestingReportPath = 'reports/e2e.mte.json'
    }
    $script:configFile = Join-Path $script:proj 'mutation.config.json'
    $cfg | ConvertTo-Json -Depth 6 | Set-Content $script:configFile -Encoding utf8

    $script:originalSrc = [System.IO.File]::ReadAllText($script:srcFile)
    $script:result = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -Quiet
}

AfterAll {
    Remove-Item $script:proj -Recurse -Force -ErrorAction SilentlyContinue
    $env:GITHUB_ACTIONS = $script:priorActions
    $env:TF_BUILD = $script:priorTfBuild
}

Describe 'Invoke-PSMutation end-to-end' {
    It 'evaluates exactly the mutants this fixture determines' {
        # EXACT, not "more than zero". The fixture is fully determined -- two functions, two
        # operators, coveredLinesOnly on -- and produces the same three mutants on every run and
        # on both platforms; the compatibility guard prints the identical figures from an
        # identical fixture on every CI run.
        #
        # As inequalities these could not tell 3 mutants from 30 or from 1, which is the failure
        # class this suite is the last line of defence against: a run producing plausible-looking
        # but wrong counts. Losing the coverage filter, or double-counting a file, moves these
        # numbers and moved nothing before.
        $script:result.Total | Should-Be 3
        $script:result.Killed | Should-Be 1
        $script:result.Survived | Should-Be 2
        $script:result.Score | Should-Be 33.3
    }

    It 'produces exactly the mutant rows the fixture determines' {
        # The counts above can be right while the SET is wrong -- three mutants of the wrong
        # operator, or on the wrong lines, sum to three just as well. This pins what they are.
        $report = Get-Content (Join-Path $script:proj 'reports/e2e.json') -Raw | ConvertFrom-Json
        $rows = @($report.mutants | Sort-Object id | ForEach-Object {
                "{0}:{1}:{2}:{3}:{4}" -f $_.id, $_.line, $_.operator, $_.description, $_.status
            })
        $rows | Should-BeCollection @(
            '1:1:BinaryOperator:-gt -> -le:Killed'
            '2:2:BooleanLiteral:$true -> $false:Survived'
            '3:2:BooleanLiteral:$false -> $true:Survived'
        )
    }
    It 'writes every mutant to the mutation testing report, placed on the text it replaces (#261)' {
        $text = Get-Content (Join-Path $script:proj 'reports/e2e.mte.json') -Raw
        $schema = Get-Content -Raw (Join-Path $PSScriptRoot 'vendor/mutation-testing-elements/mutation-testing-report-schema-3.9.0.json')
        Test-Json -Json $text -Schema $schema | Should-BeTrue
        $file = ($text | ConvertFrom-Json).files.'src/calc.ps1'
        $file.source | Should-Be $script:originalSrc
        @($file.mutants | ForEach-Object {
                '{0} {1}:{2}-{3}:{4} {5} {6}' -f $_.mutatorName, $_.location.start.line, $_.location.start.column,
                $_.location.end.line, $_.location.end.column, $_.replacement, $_.status
            }) | Should-BeCollection @(
            'BinaryOperator 1:38-1:41 -le Killed'
            'BooleanLiteral 2:49-2:54 $false Survived'
            'BooleanLiteral 2:71-2:77 $true Survived'
        )
    }

    It 'returns a consistent summary' {
        ($script:result.Killed + $script:result.Survived) | Should-Be $script:result.Total
        $script:result.ExitCode | Should-Be 0   # thresholds.break is null -> report-only
    }
    It 'writes the JSON report' {
        $report = Join-Path $script:proj 'reports/e2e.json'
        Test-Path $report | Should-BeTrue
        (Get-Content $report -Raw | ConvertFrom-Json).mutationScore | Should-Be $script:result.Score
    }
    It 'leaves the tracked source byte-identical' {
        [System.IO.File]::ReadAllText($script:srcFile) | Should-Be $script:originalSrc
    }
    It 'leaves no sandbox temp directory behind' {
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Directory -Filter "psmut-sandbox-$PID" -ErrorAction SilentlyContinue).Count |
            Should-Be 0
    }

    It 'records source hashes and operators for a later recheck' {
        $json = Get-Content (Join-Path $script:proj 'reports/e2e.json') -Raw | ConvertFrom-Json
        $json.sourceHashes.'src/calc.ps1' | Should-MatchString '^[0-9a-f]{64}$'
        $json.operators | Should-BeCollection @('BinaryOperator', 'BooleanLiteral')
    }
}

Describe 'Invoke-PSMutation -ListOnly end-to-end' {
    BeforeAll {
        # A real run of the real thing: real parse, real operators, real sandbox, real coverage.
        # The Orchestrator suite mocks Select-PSMutationCandidate, so this is the only place the
        # preview and the run are shown to agree about a set neither of them was handed.
        $script:preview = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -ListOnly -Quiet
    }

    It 'previews exactly the set the full run evaluated' {
        # THE contract of the mode. A preview that could disagree with the run is worse than no
        # preview: it would send someone to change a config against a number the run never uses.
        $script:preview.Total | Should-Be $script:result.Total
    }

    It 'measured coverage, because this config filters on it' {
        $script:preview.BaselineMeasured | Should-BeTrue
        # EXACT, like the counts the full run is pinned on. Produced is the PRE-filter number
        # and here it equals Total, because this fixture's tests execute every mutable line --
        # measured, not assumed. Asserted as a figure rather than as `-ge Total`, which would
        # hold for a Produced left at zero on a file nobody parsed.
        $script:preview.Produced | Should-Be 3
        # The distinction the two counts exist for is pinned where it is reachable: Runner's
        # suite drives a selection whose coverage filter genuinely removes candidates.
    }

    It 'wrote no report' {
        # Ran AFTER the full-run Describe, so the file exists and holds a real score. A preview
        # that wrote here would replace a measurement with counts over a set nobody evaluated.
        $doc = Get-Content (Join-Path $script:proj 'reports/e2e.json') -Raw | ConvertFrom-Json
        $doc.mutationScore | Should-Be 33.3
    }

    It 'reports no vacuous file for a fixture that has none' {
        # The negative, so the sets are known to be computed rather than merely present. Both,
        # because either alone certifies whatever the other does.
        $script:preview.FilesWithNoCandidate.Count | Should-Be 0
        $script:preview.FilesEmptiedByCoverage.Count | Should-Be 0
    }

    It 'names a mutate file no operator matched' {
        # The reason the mode exists. This file is real PowerShell, is listed in mutate, is
        # hashed into the report and contributes 0 of 0 -- so it scores a vacuous 100% that a
        # blended number cannot show. Two files in a real repository were in this state.
        $proj2 = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-vac-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            New-Item -ItemType Directory -Path (Join-Path $proj2 'src') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $proj2 'tests') -Force | Out-Null
            Copy-Item $script:srcFile (Join-Path $proj2 'src/calc.ps1')
            Copy-Item (Join-Path $script:proj 'tests/calc.Tests.ps1') (Join-Path $proj2 'tests/calc.Tests.ps1')
            # No operator in the config's list has anything to match here.
            'function Get-Greeting { return ''hello'' }' | Set-Content (Join-Path $proj2 'src/quiet.ps1') -Encoding utf8
            $cfg2 = [ordered]@{
                sandboxSubtrees  = @('src', 'tests')
                mutate           = @('src/calc.ps1', 'src/quiet.ps1')
                tests            = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1'); 'src/quiet.ps1' = @('tests/calc.Tests.ps1') }
                coveredLinesOnly = $true
                operators        = @('BinaryOperator', 'BooleanLiteral')
                thresholds       = @{ high = 85; low = 70; break = $null }
                reportPath       = 'reports/vac.json'
            }
            $cfgFile2 = Join-Path $proj2 'mutation.config.json'
            $cfg2 | ConvertTo-Json -Depth 6 | Set-Content $cfgFile2 -Encoding utf8

            $p = Invoke-PSMutation -ConfigFile $cfgFile2 -SourceRoot $proj2 -ListOnly -Quiet
            # The repo-relative path the config names, not the temp sandbox path the rows carry.
            $p.FilesWithNoCandidate | Should-Be 'src/quiet.ps1'
            # And a full run discloses the same file, in the report, which is where a reader
            # looks. The preview only made it visible sooner.
            Invoke-PSMutation -ConfigFile $cfgFile2 -SourceRoot $proj2 -Quiet | Out-Null
            $doc = Get-Content (Join-Path $proj2 'reports/vac.json') -Raw | ConvertFrom-Json
            $doc.filesWithNoCandidate | Should-Be 'src/quiet.ps1'
        }
        finally { Remove-Item $proj2 -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Invoke-PSMutation -Incremental end-to-end (#255)' {
    BeforeAll {
        # Two files; b's test also runs a helper. Run 1 has nothing to reuse and records keys;
        # run 2 reuses everything; then the HELPER changes, and run 3 re-runs b and reuses a.
        $script:inc = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-inc-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:inc 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:inc 'tests') -Force | Out-Null
        "function Get-Sign { param(`$n) if (`$n -gt 0) { return 'pos' } else { return 'neg' } }" |
            Set-Content (Join-Path $script:inc 'src/a.ps1') -Encoding utf8
        'function Get-Twice { param($x) $x * 2 }' | Set-Content (Join-Path $script:inc 'src/helper.ps1') -Encoding utf8
        "function Get-B { param(`$n) if (`$n -gt 1) { return (Get-Twice `$n) } else { return 0 } }" |
            Set-Content (Join-Path $script:inc 'src/b.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'a.ps1') }
Describe 'a' { It 'pos' { Get-Sign 5 | Should -Be 'pos' }; It 'neg' { Get-Sign (-5) | Should -Be 'neg' } }
'@ | Set-Content (Join-Path $script:inc 'tests/a.Tests.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'helper.ps1'); . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'b.ps1') }
Describe 'b' { It 'doubles' { Get-B 2 | Should -Be 4 }; It 'zero' { Get-B 1 | Should -Be 0 } }
'@ | Set-Content (Join-Path $script:inc 'tests/b.Tests.ps1') -Encoding utf8
        $script:incConfig = Join-Path $script:inc 'c.json'
        [ordered]@{
            sandboxSubtrees = @('src', 'tests'); mutate = @('src/a.ps1', 'src/b.ps1')
            tests           = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            operators       = @('BinaryOperator'); thresholds = @{ high = 85; low = 70; break = $null }
            reportPath      = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:incConfig -Encoding utf8
        $script:incReport = Join-Path $script:inc 'reports/r.json'
        function script:IncRun {
            $r = Invoke-PSMutation -ConfigFile $script:incConfig -SourceRoot $script:inc -Quiet -Incremental 6>$null
            return [pscustomobject]@{ Result = $r; Text = [System.IO.File]::ReadAllText($script:incReport) }
        }
        $script:inc1 = IncRun
        $script:inc2 = IncRun
        'function Get-Twice { param($x) $x + $x }' | Set-Content (Join-Path $script:inc 'src/helper.ps1') -Encoding utf8
        $script:inc3 = IncRun
    }

    AfterAll { Remove-Item $script:inc -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reuses nothing at first, everything when nothing changed, and only the untouched file after a helper changed' {
        $d1 = $script:inc1.Text | ConvertFrom-Json
        $d2 = $script:inc2.Text | ConvertFrom-Json
        $d3 = $script:inc3.Text | ConvertFrom-Json
        $d1.reused | Should-Be 0
        $d2.reused | Should-Be $d2.total
        @($d3.mutants | Where-Object Reused | ForEach-Object { $_.File } | Select-Object -Unique) | Should-BeCollection @('src/a.ps1')
        @($d3.mutants | Where-Object { -not $_.PSObject.Properties['Reused'] } | ForEach-Object { $_.File } | Select-Object -Unique) | Should-BeCollection @('src/b.ps1')
        # And the same verdicts, in the same order, every time.
        @($d3.mutants | ForEach-Object { "$($_.File)|$($_.Id)|$($_.Status)" }) | Should-BeCollection @($d1.mutants | ForEach-Object { "$($_.File)|$($_.Id)|$($_.Status)" })
        $script:inc3.Result.Score | Should-Be $script:inc1.Result.Score
    }

    It 'records the helper as b''s dependency, and nothing for a' {
        $d1 = $script:inc1.Text | ConvertFrom-Json
        @($d1.incremental.files.'src/b.ps1'.dependsOn) | Should-BeCollection @('src/helper.ps1')
        @($d1.incremental.files.'src/a.ps1'.dependsOn | Where-Object { $_ }).Count | Should-Be 0
    }

    It 'writes reports the published schema accepts' {
        $schema = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v3/report.schema.json') -Raw
        function Test-IncSchema { param([string]$Json) return (Test-Json -Json $Json -Schema $schema -ErrorAction SilentlyContinue) }
        Should-BeTrue -Actual (Test-IncSchema -Json $script:inc1.Text)
        Should-BeTrue -Actual (Test-IncSchema -Json $script:inc3.Text)
    }
}

Describe 'Invoke-PSMutation -ChangedFile end-to-end' {
    BeforeAll {
        # Its own two-file project, because the scope has to be a real subset of something.
        $script:cf = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-cf-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:cf 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:cf 'tests') -Force | Out-Null
        "function Get-Sign { param(`$n) if (`$n -gt 0) { return 'pos' } else { return 'neg' } }" |
            Set-Content (Join-Path $script:cf 'src/a.ps1') -Encoding utf8
        "function Get-Flag { param(`$n) if (`$n -gt 1) { return `$true } else { return `$false } }" |
            Set-Content (Join-Path $script:cf 'src/b.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'a.ps1') }
Describe 'a' { It 'pos' { Get-Sign 5 | Should -Be 'pos' }; It 'neg' { Get-Sign (-5) | Should -Be 'neg' } }
'@ | Set-Content (Join-Path $script:cf 'tests/a.Tests.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'b.ps1') }
Describe 'b' { It 'runs' { { Get-Flag 2 } | Should -Not -Throw } }
'@ | Set-Content (Join-Path $script:cf 'tests/b.Tests.ps1') -Encoding utf8
        $script:cfConfig = Join-Path $script:cf 'c.json'
        [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/a.ps1', 'src/b.ps1')
            tests            = @{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator')
            thresholds       = @{ high = 85; low = 70; break = 50 }
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:cfConfig -Encoding utf8

        $script:cfFull = Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot $script:cf -Quiet
        $script:cfScoped = Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot $script:cf `
            -ChangedFile @('src/a.ps1', 'tests/a.Tests.ps1', 'README.md') -Quiet
    }

    AfterAll { Remove-Item $script:cf -Recurse -Force -ErrorAction SilentlyContinue }

    It 'refuses a full path through a second drive letter for the same folder, both ways' -Skip:(-not $IsWindows) {
        # Neither name says that the two drives are one, and the run passed over the changed file.
        $used = [System.IO.DriveInfo]::GetDrives().Name.ForEach({ $_[0] })
        $drive = "$([char[]](90..72) | Where-Object { $_ -notin $used } | Select-Object -First 1):"
        subst $drive $script:cf
        try {
            foreach ($case in @{ Root = $script:cf; File = "$drive\src\a.ps1" }, @{ Root = "$drive\"; File = (Join-Path $script:cf 'src\a.ps1') }) {
                { Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot $case.Root -ChangedFile $case.File -ListOnly -Quiet } |
                    Should-Throw -ExceptionMessage "-ChangedFile names '$($case.File)', which starts with another drive*"
            }
            # Through the drive of the source root, and by the name git prints, the file is found.
            foreach ($file in "$drive\src\a.ps1", 'src/a.ps1') {
                (Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot "$drive\" -ChangedFile $file -ListOnly -Quiet).Total | Should-Be 1
            }
        }
        finally { subst $drive /D }
    }

    It 'runs the other tests only for a line that the covering ones do not reach' {
        # Line 3 of far.ps1 is reached only by the tests of near.ps1. The tests of last.ps1 are red, which
        # shows whether they ran.
        $proj = Join-Path $script:cf 'reach'
        foreach ($d in 'src', 'tests') { New-Item -ItemType Directory -Path "$proj/$d" -Force | Out-Null }
        "function Get-Far { param(`$n)`n    if (`$n -gt 100) {`n        return `$n -eq 101`n    }`n    return `$n -gt 1`n}" | Set-Content "$proj/src/far.ps1"
        foreach ($n in 'near', 'last') { "function Get-$n { param(`$n) return `$n -gt 1 }" | Set-Content "$proj/src/$n.ps1" }
        "BeforeAll { . `"`$PSScriptRoot/../src/far.ps1`" }`nDescribe 'f' { It 'w' { Get-Far 2 | Should -BeTrue; Get-Far 1 | Should -BeFalse } }" | Set-Content "$proj/tests/far.Tests.ps1"
        "BeforeAll { . `"`$PSScriptRoot/../src/far.ps1`"; . `"`$PSScriptRoot/../src/near.ps1`" }`nDescribe 'n' { It 'w' { `$null = Get-Far 101; Get-Near 2 | Should -BeTrue; Get-Near 1 | Should -BeFalse } }" |
            Set-Content "$proj/tests/near.Tests.ps1"
        "Describe 'l' { It 'is red' { 1 | Should -Be 2 } }" | Set-Content "$proj/tests/last.Tests.ps1"
        $config = @{ mutate = @('src/far.ps1', 'src/near.ps1'); operators = @('BinaryOperator'); reportPath = 'r.json'
            tests = @{ 'src/far.ps1' = @('tests/far.Tests.ps1'); 'src/near.ps1' = @('tests/near.Tests.ps1') } }
        $config | ConvertTo-Json -Depth 5 | Set-Content "$proj/c.json"
        $run = @{ ConfigFile = "$proj/c.json"; SourceRoot = $proj; Quiet = $true }
        $far = Invoke-PSMutation @run -ChangedFile 'src/far.ps1'
        "$($far.Killed)/$($far.Total)" | Should-Be '2/3'
        $config.mutate += 'src/last.ps1'
        $config.tests['src/last.ps1'] = @('tests/last.Tests.ps1')
        $config | ConvertTo-Json -Depth 5 | Set-Content "$proj/c.json"
        (Invoke-PSMutation @run -ChangedFile 'src/near.ps1').Killed | Should-Be 1
        (Invoke-PSMutation @run -ChangedFile 'README.md').ExitCode | Should-Be 0
        { Invoke-PSMutation @run -ChangedFile 'src/far.ps1' } | Should-Throw -ExceptionMessage 'Baseline suite is not green*l.is red*'
    }

    It 'evaluates a strict subset of what the full run did' {
        # Both numbers. "Fewer" alone would hold for a scoped run that mutated nothing, which is
        # a different outcome with a different meaning.
        $script:cfFull.Total | Should-Be 2
        $script:cfScoped.Total | Should-Be 1
    }

    It 'says it was scoped, and names the scope' {
        $script:cfScoped.Mode | Should-Be 'Changed'
        # The files as GIVEN, including the ones that are not in mutate: this is what the caller
        # asked about, and it is what makes the score readable.
        $script:cfScoped.ChangedFiles | Should-BeCollection @('src/a.ps1', 'tests/a.Tests.ps1', 'README.md')
    }

    It 'leaves ChangedFiles null on a whole-tree run' {
        # $null, not @(). Only absent may be read as a measurement of everything in mutate.
        $script:cfFull.Mode | Should-Be 'Full'
        $null -eq $script:cfFull.ChangedFiles | Should-BeTrue
    }

    It 'writes its own report and leaves the project one untouched' {
        $scoped = Get-Content (Join-Path $script:cf 'reports/r.changed.json') -Raw | ConvertFrom-Json
        $scoped.mode | Should-Be 'Changed'
        $scoped.changedFiles | Should-BeCollection @('src/a.ps1', 'tests/a.Tests.ps1', 'README.md')
        $scoped.total | Should-Be 1
        # The full report still reports the full run. A scoped number landing here is the thing
        # this convention exists to prevent.
        (Get-Content (Join-Path $script:cf 'reports/r.json') -Raw | ConvertFrom-Json).total | Should-Be 2
    }

    It 'writes a scoped report the published schema accepts' -Tag 'NeedsPowerShell7.4' {
        # And the schema requires changedFiles beside the score, so a reader cannot see the
        # number without seeing what it covered.
        $schema = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v3/report.schema.json') -Raw
        $text = [System.IO.File]::ReadAllText((Join-Path $script:cf 'reports/r.changed.json'))
        # The return value is the verdict, never an exception: see Test-AgainstSchema (#281).
        function Test-ScopedSchema { param([string]$Json)
            return (Test-Json -Json $Json -Schema $schema -ErrorAction SilentlyContinue)
        }
        Should-BeTrue -Actual (Test-ScopedSchema -Json $text)

        $doc = $text | ConvertFrom-Json
        $doc.PSObject.Properties.Remove('changedFiles')
        Should-BeFalse -Actual (Test-ScopedSchema -Json ($doc | ConvertTo-Json -Depth 12)) `
            -Because 'a score over part of a tree that does not say which part is the number this module exists to stop people quoting'
    }

    It 'PASSES a pull request that touched no mutable file, despite a break threshold' {
        # An empty run scores 0, and this config breaks below 50. Without an explicit arm, a
        # documentation-only change fails the build for having nothing to say.
        $docs = Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot $script:cf `
            -ChangedFile @('README.md') -Quiet
        $docs.ExitCode | Should-Be 0
        $docs.FailureReason | Should-Be 'None'
        $docs.Total | Should-Be 0
    }

    It 'REFUSES an empty list, which is a broken diff rather than an empty pull request' {
        { Invoke-PSMutation -ConfigFile $script:cfConfig -SourceRoot $script:cf -ChangedFile @() -Quiet } |
            Should-Throw -ExceptionMessage '*empty list*'
    }

    It 'does not call an out-of-scope declaration stale' {
        # THE hazard that would make this mode unusable. A declaration is stale when it matches no
        # mutant -- and every declaration about a file outside the scope matches none, because the
        # run never looked at that file. Reported as stale it fails the gate at any score, for
        # declarations that are perfectly correct.
        $cfg = Get-Content $script:cfConfig -Raw | ConvertFrom-Json
        $full = Get-Content (Join-Path $script:cf 'reports/r.json') -Raw | ConvertFrom-Json
        # A REAL declaration, taken from a mutant the full run actually produced in b.ps1, so the
        # claim is true and the only question is whether the scoped run judges it.
        $bMutant = @($full.mutants | Where-Object { $_.File -like '*b.ps1' })[0]
        # The fixture must produce a mutant in b.ps1, or the declaration below is about nothing
        # and the assertion proves nothing.
        Should-NotBeNull -Actual $bMutant
        $key = "src/b.ps1:$($bMutant.Function):$($bMutant.Description)"
        $cfg | Add-Member -NotePropertyName equivalents -NotePropertyValue ([pscustomobject]@{ $key = 'declared for this test' })
        $withDecl = Join-Path $script:cf 'c2.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $withDecl -Encoding utf8

        $r = Invoke-PSMutation -ConfigFile $withDecl -SourceRoot $script:cf -ChangedFile @('src/a.ps1') -Quiet
        $r.StaleEquivalents | Should-BeCollection @()
        $r.FailureReason | Should-Be 'None'
    }

    It 'judges an accepted survivor only in a file it mutated' {
        # b.ps1 has a real survivor, accepted in the baseline. A pull request that changes only
        # a.ps1 never evaluates it, and must not be told that it no longer survives.
        $full = Get-Content (Join-Path $script:cf 'reports/r.json') -Raw | ConvertFrom-Json
        $b = @($full.mutants | Where-Object { $_.File -eq 'src/b.ps1' -and $_.Status -eq 'Survived' })[0]
        $a = @($full.mutants | Where-Object { $_.File -eq 'src/a.ps1' -and $_.Status -eq 'Killed' })[0]
        # Without both, the assertions below are about mutants that do not exist.
        Should-NotBeNull -Actual $b
        Should-NotBeNull -Actual $a
        $cfg = Get-Content $script:cfConfig -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'accepted.json'
        $withBaseline = Join-Path $script:cf 'c3.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $withBaseline -Encoding utf8
        $accepted = Join-Path $script:cf 'accepted.json'
        $survivors = [ordered]@{ "src/b.ps1:$($b.Function):$($b.Description)" = '' }
        [ordered]@{ schemaVersion = 1; survivors = $survivors } | ConvertTo-Json | Set-Content $accepted -Encoding utf8

        $r = Invoke-PSMutation -ConfigFile $withBaseline -SourceRoot $script:cf -ChangedFile @('src/a.ps1') -Quiet
        $r.FailureReason | Should-Be 'None'
        $r.ExitCode | Should-Be 0

        # The other half: an entry for a mutant this run DID kill still fails it.
        $survivors["src/a.ps1:$($a.Function):$($a.Description)"] = ''
        [ordered]@{ schemaVersion = 1; survivors = $survivors } | ConvertTo-Json | Set-Content $accepted -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $withBaseline -SourceRoot $script:cf -ChangedFile @('src/a.ps1') -Quiet
        $r.FailureReason | Should-Be 'SurvivorBaseline'
    }

    It 'accepts what it recorded, and a declaration in the code, when mutate spells the file <Spelling>' -ForEach @(
        @{ Spelling = './src/b.ps1' }
        @{ Spelling = 'src\b.ps1' }
    ) {
        $cfg = Get-Content $script:cfConfig -Raw | ConvertFrom-Json
        $cfg.mutate = @('src/a.ps1', $Spelling)
        $cfg.reportPath = 'reports/spelled.json'
        $plain = Join-Path $script:cf 'c4.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $plain -Encoding utf8
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'spelled-baseline.json'
        $withBaseline = Join-Path $script:cf 'c5.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $withBaseline -Encoding utf8

        Invoke-PSMutation -ConfigFile $withBaseline -SourceRoot $script:cf -UpdateBaseline -Quiet | Out-Null
        # The survivor has to be recorded, or the run below has nothing to accept.
        $recorded = (Get-Content (Join-Path $script:cf 'spelled-baseline.json') -Raw | ConvertFrom-Json).survivors
        @($recorded.PSObject.Properties.Name) | Should-BeCollection @('src/b.ps1:Get-Flag:-gt -> -le')
        (Invoke-PSMutation -ConfigFile $withBaseline -SourceRoot $script:cf -Quiet).FailureReason | Should-Be 'None'

        # The declaration's key is built from the mutate entry, and has to match the mutant row.
        $b = Join-Path $script:cf 'src/b.ps1'
        $before = [System.IO.File]::ReadAllText($b)
        try {
            [System.IO.File]::WriteAllText($b, "# PSMutant-Equivalent: -gt -> -le: declared for this test`n$before")
            $r = Invoke-PSMutation -ConfigFile $plain -SourceRoot $script:cf -Quiet
        }
        finally { [System.IO.File]::WriteAllText($b, $before) }
        $r.StaleEquivalents | Should-BeCollection @()
        $r.Total | Should-Be 1
    }
}

Describe 'Invoke-PSMutation -ChangedLine end-to-end' {
    BeforeAll {
        # Three files: one limited to line 5, one with no key and so mutated whole, and one whose
        # changed lines are an empty list. Line 5 is the SECOND line of a two-line condition, so the
        # condition's own mutants start on line 4 and must still be kept.
        $script:cl = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-cl-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:cl 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:cl 'tests') -Force | Out-Null
        @(
            'function Get-Band {'
            '    param($n)'
            '    if ($n -gt 10) { return ''high'' }'
            '    if ($n -gt 5 -and'
            '        $n -lt 9) { return ''mid'' }'
            '    return ''low'''
            '}'
        ) | Set-Content (Join-Path $script:cl 'src/c.ps1') -Encoding utf8
        'function Get-Pos { param($n) return $n -gt 0 }' | Set-Content (Join-Path $script:cl 'src/d.ps1') -Encoding utf8
        'function Get-Neg { param($n) return $n -lt 0 }' | Set-Content (Join-Path $script:cl 'src/e.ps1') -Encoding utf8
        @'
BeforeAll { foreach ($f in 'c.ps1', 'd.ps1', 'e.ps1') { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' $f) } }
Describe 'all' {
    It 'bands' { Get-Band 12 | Should -Be 'high'; Get-Band 10 | Should -Be 'low'; Get-Band 7 | Should -Be 'mid'; Get-Band 9 | Should -Be 'low'; Get-Band 5 | Should -Be 'low'; Get-Band 3 | Should -Be 'low' }
    It 'signs' { Get-Pos 1 | Should -BeTrue; Get-Pos 0 | Should -BeFalse; Get-Neg (-1) | Should -BeTrue; Get-Neg 0 | Should -BeFalse }
}
'@ | Set-Content (Join-Path $script:cl 'tests/all.Tests.ps1') -Encoding utf8
        $script:clConfig = Join-Path $script:cl 'c.json'
        [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @('src/c.ps1', 'src/d.ps1', 'src/e.ps1')
            tests            = @{ 'src/c.ps1' = @('tests/all.Tests.ps1'); 'src/d.ps1' = @('tests/all.Tests.ps1'); 'src/e.ps1' = @('tests/all.Tests.ps1') }
            coveredLinesOnly = $true
            operators        = @('BinaryOperator', 'ConditionForcing')
            thresholds       = @{ high = 85; low = 70; break = $null }
            reportPath       = 'reports/r.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $script:clConfig -Encoding utf8

        $script:clChanged = @('src/c.ps1', 'src/d.ps1', 'src/e.ps1')
        $script:clLines = @{ 'src/c.ps1' = @(5); 'src/e.ps1' = @() }
        $null = Invoke-PSMutation -ConfigFile $script:clConfig -SourceRoot $script:cl -Quiet
        $script:clFull = Get-Content (Join-Path $script:cl 'reports/r.json') -Raw | ConvertFrom-Json
        $script:clResult = Invoke-PSMutation -ConfigFile $script:clConfig -SourceRoot $script:cl -Quiet `
            -ChangedFile $script:clChanged -ChangedLine $script:clLines
        $script:clText = [System.IO.File]::ReadAllText((Join-Path $script:cl 'reports/r.changed.json'))
        $script:clScoped = $script:clText | ConvertFrom-Json
        function script:Keys { param($Rows) @($Rows | ForEach-Object { "$($_.File)#$($_.Id)" }) -join ',' }
    }

    AfterAll { Remove-Item $script:cl -Recurse -Force -ErrorAction SilentlyContinue }

    It 'mutates only the mutants that touch a named line, under the ids a full run gives them' {
        $fullC = @($script:clFull.mutants | Where-Object File -EQ 'src/c.ps1')
        # The condition's mutants start on line 4 and end on line 5; the -lt on line 5 is the other.
        $expected = @($fullC | Where-Object { $_.Line -eq 5 -or ($_.Operator -eq 'ConditionForcing' -and $_.Line -eq 4) })
        $expected.Count | Should-BeGreaterThan 0
        $expected.Count | Should-BeLessThan $fullC.Count
        @($expected | Where-Object Line -EQ 4).Count | Should-BeGreaterThan 0
        Keys @($script:clScoped.mutants | Where-Object File -EQ 'src/c.ps1') | Should-Be (Keys $expected)
    }

    It 'mutates a changed file with no key whole, and one with an empty list not at all' {
        $fullD = @($script:clFull.mutants | Where-Object File -EQ 'src/d.ps1')
        $fullD.Count | Should-BeGreaterThan 0
        Keys @($script:clScoped.mutants | Where-Object File -EQ 'src/d.ps1') | Should-Be (Keys $fullD)
        @($script:clFull.mutants | Where-Object File -EQ 'src/e.ps1').Count | Should-BeGreaterThan 0
        @($script:clScoped.mutants | Where-Object File -EQ 'src/e.ps1').Count | Should-Be 0
    }

    It 'records the lines and how many mutants they left out' {
        @($script:clScoped.changedLines.PSObject.Properties.Name) | Should-BeCollection @('src/c.ps1', 'src/e.ps1')
        @($script:clScoped.changedLines.'src/c.ps1') | Should-BeCollection @(5)
        $script:clText | Should-MatchString '"src/e.ps1": \[\]'
        $script:clScoped.skippedAsUnchanged | Should-Be ($script:clFull.total - $script:clScoped.total)
        $script:clResult.Total | Should-Be $script:clScoped.total
        $script:clResult.Mode | Should-Be 'Changed'
    }

    It 'writes a report the published schema accepts, and refuses a line number below 1' {
        $schema = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v3/report.schema.json') -Raw
        function Test-LineSchema { param([string]$Json) return (Test-Json -Json $Json -Schema $schema -ErrorAction SilentlyContinue) }
        Should-BeTrue -Actual (Test-LineSchema -Json $script:clText)
        $bad = $script:clText -replace '(?m)^([ \t]*"src/c\.ps1": \[)[^\]]*\]', '${1}0]'
        $bad | Should-NotBe $script:clText -Because 'the fixture must actually differ, or this asserts nothing'
        Should-BeFalse -Actual (Test-LineSchema -Json $bad)
    }

    It 'previews the same set with -ListOnly' {
        $p = Invoke-PSMutation -ConfigFile $script:clConfig -SourceRoot $script:cl -Quiet -ListOnly `
            -ChangedFile $script:clChanged -ChangedLine $script:clLines
        $p.Total | Should-Be $script:clScoped.total
        $p.Unchanged | Should-Be $script:clScoped.skippedAsUnchanged
    }

    It 'does not call a declared equivalent stale when its mutant is on a line it was not given' {
        # Line 3 is not a changed line, so its mutants are not evaluated, and a declaration about
        # one of them matched nothing because nothing looked.
        $m = @($script:clFull.mutants | Where-Object { $_.File -eq 'src/c.ps1' -and $_.Line -eq 3 })[0]
        $null -eq $m | Should-BeFalse -Because 'the declaration must name a mutant that exists'
        $cfg = Get-Content $script:clConfig -Raw | ConvertFrom-Json
        $cfg | Add-Member -NotePropertyName equivalents -NotePropertyValue ([pscustomobject]@{
                "src/c.ps1:3:$($m.Description)" = 'argued about a mutant on an unchanged line'
            })
        $withDecl = Join-Path $script:cl 'c-eq.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $withDecl -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $withDecl -SourceRoot $script:cl -Quiet `
            -ChangedFile $script:clChanged -ChangedLine $script:clLines
        $r.StaleEquivalents | Should-BeCollection @()
        $r.FailureReason | Should-NotBe 'StaleEquivalents'
        $r.Total | Should-Be $script:clScoped.total
    }

    It 'passes a break threshold when no mutant is on a named line, and keeps an accepted survivor' {
        # Line 2 of c.ps1 is the param block and e.ps1 lost lines only. The baseline records a mutant
        # on line 3, which this run does not evaluate and so must not call fixed.
        $m = @($script:clFull.mutants | Where-Object { $_.File -eq 'src/c.ps1' -and $_.Line -eq 3 })[0]
        $null -eq $m | Should-BeFalse -Because 'the baseline must name a mutant that exists'
        [ordered]@{ schemaVersion = 1; survivors = @{ "src/c.ps1:$($m.Function):$($m.Description)" = '' } } |
            ConvertTo-Json | Set-Content (Join-Path $script:cl 'accepted.json') -Encoding utf8
        $cfg = Get-Content $script:clConfig -Raw | ConvertFrom-Json
        $cfg.thresholds.break = 100
        $cfg | Add-Member -NotePropertyName survivorBaseline -NotePropertyValue 'accepted.json'
        $strict = Join-Path $script:cl 'c-strict.json'
        $cfg | ConvertTo-Json -Depth 8 | Set-Content $strict -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $strict -SourceRoot $script:cl -Quiet `
            -ChangedFile 'src/c.ps1', 'src/e.ps1' -ChangedLine @{ 'src/c.ps1' = 2; 'src/e.ps1' = @() }
        $r.Total | Should-Be 0
        $r.FailureReason | Should-Be 'None'
        $r.ExitCode | Should-Be 0
        $doc = Get-Content (Join-Path $script:cl 'reports/r.changed.json') -Raw | ConvertFrom-Json
        @($doc.filesWithNoCandidate).Count | Should-Be 0
        $doc.skippedAsUnchanged | Should-BeGreaterThan 0
    }

    It 'refuses -ChangedLine with -RecheckFrom, as -ChangedFile is refused' {
        { Invoke-PSMutation -ConfigFile $script:clConfig -SourceRoot $script:cl -Quiet -ChangedFile $script:clChanged `
                -ChangedLine $script:clLines -RecheckFrom (Join-Path $script:cl 'reports/r.json') } |
            Should-Throw -ExceptionMessage '-ChangedFile scopes the run*-RecheckFrom*'
    }
}

Describe 'Invoke-PSMutation -RecheckFrom end-to-end' {
    BeforeAll {
        $script:fullReport = Join-Path $script:proj 'reports/e2e.json'
        $script:priorSurvivors = @((Get-Content $script:fullReport -Raw | ConvertFrom-Json).survivors).Count
        $script:fullBytes = [System.IO.File]::ReadAllText($script:fullReport)
        $script:recheck = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -RecheckFrom $script:fullReport -Quiet
    }

    It 'evaluates only the mutants the full run left surviving' {
        # The point of the feature: fewer mutants than the full run, and exactly the
        # ones that were still alive. The survivor count must be non-zero, or this
        # assertion would hold vacuously against an empty set.
        $script:priorSurvivors    | Should-BeGreaterThan 0
        $script:recheck.Mode      | Should-Be 'Recheck'
        $script:recheck.Rechecked | Should-Be $script:priorSurvivors
        $script:recheck.Rechecked | Should-BeLessThan $script:result.Total
    }

    It 'reports counts and no score' {
        # A filtered run has no denominator worth quoting, so the object must not
        # carry one -- otherwise it gets read as the file's score.
        ($script:recheck.NowKilled + $script:recheck.StillSurviving) | Should-Be $script:recheck.Rechecked
        $script:recheck.PSObject.Properties.Name | Should-NotContainCollection 'Score'
    }

    It 'writes its own report and leaves the full one untouched' {
        # A partial run overwriting the baseline would destroy the survivor list it
        # was derived from, and hand CI a truncated number.
        Test-Path (Join-Path $script:proj 'reports/e2e.recheck.json') | Should-BeTrue
        [System.IO.File]::ReadAllText($script:fullReport) | Should-Be $script:fullBytes
    }

    It 'refuses when the source changed since the report' {
        # Ids are AST-walk positions. Editing the file makes them point at other
        # mutants, so the honest answer is to refuse, not to recheck something else.
        $backup = [System.IO.File]::ReadAllText($script:srcFile)
        try {
            Add-Content -Path $script:srcFile -Value 'function Get-Extra { param($n) if ($n -gt 1) { 1 } else { 2 } }'
            { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -RecheckFrom $script:fullReport -Quiet } |
                Should-Throw -ExceptionMessage '*changed since the report*'
        }
        finally { [System.IO.File]::WriteAllText($script:srcFile, $backup) }
    }

    It 'refuses when the operator set changed since the report' {
        $cfg = Get-Content $script:configFile -Raw | ConvertFrom-Json
        $cfg.operators = @('BinaryOperator')          # narrower than the report's two
        $alt = Join-Path $script:proj 'mutation.altops.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $alt -Encoding utf8
        { Invoke-PSMutation -ConfigFile $alt -SourceRoot $script:proj -RecheckFrom $script:fullReport -Quiet } |
            Should-Throw -ExceptionMessage '*operator set changed*'
    }

    It 'refuses a report that predates source-hash recording' {
        # Old reports carry no hashes, so nothing can be verified. Rechecking them
        # "optimistically" is exactly the confident-wrong-answer case.
        $legacy = Get-Content $script:fullReport -Raw | ConvertFrom-Json
        $legacy.PSObject.Properties.Remove('sourceHashes')
        $legacyPath = Join-Path $script:proj 'reports/legacy.json'
        $legacy | ConvertTo-Json -Depth 6 | Set-Content $legacyPath -Encoding utf8
        { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -RecheckFrom $legacyPath -Quiet } |
            Should-Throw -ExceptionMessage '*no source hashes*'
    }
}

Describe 'the recheck loop narrows' {
    # THE test for #20, and the reason it is end-to-end rather than a unit: the failure it
    # guards is a recheck report the gate ACCEPTS and selection then finds nothing in. That
    # prints "0 of 0 previous survivor(s) now killed" -- a confident "you are done" -- while
    # every unit in isolation looks correct.
    BeforeAll {
        $script:chainTests = Join-Path $script:proj 'tests/calc.Tests.ps1'
        $script:chainBackup = [System.IO.File]::ReadAllText($script:chainTests)

        # An ADDED assertion, which is the only change a recheck is sound for. It kills the
        # $true -> $false mutant in Test-Flag, which the deliberately under-asserted fixture
        # leaves alive. Without a round that actually kills something, "the next round runs
        # fewer" is untestable.
        Add-Content -Path $script:chainTests -Value @'
Describe 'Test-Flag (added mid-loop)' {
    It 'is true for a truthy input' { Test-Flag $true | Should -Be $true }
}
'@
        $script:chainFirst = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj `
            -RecheckFrom (Join-Path $script:proj 'reports/e2e.json') -Quiet
        $script:chainPath = Join-Path $script:proj 'reports/e2e.recheck.json'
        $script:chainSecond = Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj `
            -RecheckFrom $script:chainPath -Quiet
    }

    AfterAll { [System.IO.File]::WriteAllText($script:chainTests, $script:chainBackup) }

    It 'kills something in the first round, or the rest of this block proves nothing' {
        $script:chainFirst.NowKilled | Should-BeGreaterThan 0
    }

    It 'lets a recheck report seed another recheck' {
        $script:chainSecond.Mode | Should-Be 'Recheck'
    }

    It 'evaluates only what the previous round left alive' {
        # The narrowing property: five survivors, kill two, next round runs three. Without
        # it the second round re-runs what the first already killed, and the waste compounds
        # exactly as you approach done.
        $script:chainSecond.Rechecked | Should-Be $script:chainFirst.StillSurviving
        $script:chainSecond.Rechecked | Should-BeLessThan $script:chainFirst.Rechecked
    }

    It 'carries the provenance a further round needs to validate against' {
        # The gate checks sourceHashes and operators. A recheck report that dropped them
        # could never seed anything, which is what made the loop one step long.
        $first = Get-Content $script:chainPath -Raw | ConvertFrom-Json
        $first.sourceHashes | Should-NotBeNull
        @($first.operators).Count | Should-BeGreaterThan 0
    }

    It 'stamps a recheck report with the same provenance block as a full report' {
        # Both shapes carry it, so a consumer reads provenance one way rather than learning
        # two conventions (#34). Asserted on a REAL recheck report, because the block is
        # threaded through a different call path than the full report's and wiring it in one
        # place and not the other is invisible until someone reads the artifact.
        $first = Get-Content $script:chainPath -Raw | ConvertFrom-Json
        $first.schemaVersion          | Should-Be 3
        $first.producedBy.module      | Should-Be 'PSMutant'
        $first.producedBy.version     | Should-NotBeEmptyString
        $first.durations.totalSeconds | Should-BeGreaterThan 0
    }

    It 'overwrites its own report rather than growing a suffix each round' {
        # Chaining used to imply report.recheck.recheck.json, then another. The full report
        # is the one that must never be clobbered, and that is asserted above.
        Test-Path (Join-Path $script:proj 'reports/e2e.recheck.recheck.json') | Should-BeFalse
    }

    It 'still refuses a chained report when the source has changed' {
        # The guarantee has to survive chaining: a second-round report is validated exactly
        # as a first-round one, against the hashes it carried forward.
        $backup = [System.IO.File]::ReadAllText($script:srcFile)
        try {
            Add-Content -Path $script:srcFile -Value 'function Get-Later { param($n) if ($n -gt 3) { 4 } else { 5 } }'
            { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj -RecheckFrom $script:chainPath -Quiet } |
                Should-Throw -ExceptionMessage '*changed since the report*'
        }
        finally { [System.IO.File]::WriteAllText($script:srcFile, $backup) }
    }
}

Describe 'Invoke-PSMutation - config defaults and failure modes' {
    It 'falls back to the default operators and timeouts when the config omits them' {
        $cfg = [ordered]@{
            sandboxSubtrees = @('src', 'tests')
            mutate          = @('src/calc.ps1')
            tests           = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
            reportPath      = 'reports/defaults.json'
        }
        $p = Join-Path $script:proj 'mutation.defaults.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
        $r = Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet
        $r.Total | Should-BeGreaterThan 0
        # The default set excludes StringLiteral; if that changed, a mutate run on a
        # string-heavy file would silently start scoring something else.
        (Get-Content (Join-Path $script:proj 'reports/defaults.json') -Raw | ConvertFrom-Json).operators |
            Should-NotContainCollection 'StringLiteral'
    }

    It 'refuses to mutate when the baseline suite is already failing' {
        # Mutation scores are meaningless against a red suite: every mutant would be
        # "killed" by the pre-existing failure.
        $bad = Join-Path $script:proj 'tests/failing.Tests.ps1'
        @'
Describe 'already broken' { It 'fails' { $true | Should -BeFalse } }
'@ | Set-Content $bad -Encoding utf8
        try {
            $cfg = [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/calc.ps1')
                tests           = @{ 'src/calc.ps1' = @('tests/failing.Tests.ps1') }
                reportPath      = 'reports/red.json'
            }
            $p = Join-Path $script:proj 'mutation.red.json'
            $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            { Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet } |
                Should-Throw -ExceptionMessage '*Baseline suite is not green*'
        }
        finally { Remove-Item $bad -Force -ErrorAction SilentlyContinue }
    }

    It 'refuses a suite that is green only because of the calling session, before any mutant runs (#248)' {
        # A mutant runs in a runspace with only Pester. A test that leans on a function this session
        # defines would fail there, so every mutant would be scored Killed by the missing function --
        # a 100% nothing flags. The baseline runs in a fresh runspace too (#322), so it is the
        # baseline that refuses, naming the test; the per-worker check stays for what differs
        # between the primary sandbox and a worker's copy.
        $leaning = Join-Path $script:proj 'tests/session.Tests.ps1'
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'calc.ps1') }
Describe 'leans on the session' { It 'pos' { Get-PSMutE2ESessionOnly | Should -Be 'here'; Get-Sign 5 | Should -Be 'pos' } }
'@ | Set-Content $leaning -Encoding utf8
        function global:Get-PSMutE2ESessionOnly { 'here' }
        try {
            $cfg = [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/calc.ps1')
                tests           = @{ 'src/calc.ps1' = @('tests/session.Tests.ps1') }
                reportPath      = 'reports/session.json'
            }
            $p = Join-Path $script:proj 'mutation.session.json'
            $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            { Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet } |
                Should-Throw -ExceptionMessage '*Baseline suite is not green*Failed: leans on the session.pos*'
            # Refused, not interrupted: no report of any kind, partial or otherwise.
            Test-Path (Join-Path $script:proj 'reports/session.json') | Should-BeFalse
        }
        finally {
            Remove-Item function:global:Get-PSMutE2ESessionOnly -ErrorAction SilentlyContinue
            Remove-Item $leaning, $p -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a suite that loads the code under test with `using module`, which no runspace can reload (#249)' {
        # Measured: after `using module` loads a file, the process keeps that version -- through
        # Remove-Module, a fresh runspace, and a touched test file. Each worker would judge its
        # mutants against whichever version it loaded first.
        $psm = Join-Path $script:proj 'src/klass.psm1'
        'class Klass { [int] V([int]$n) { if ($n -gt 0) { return 1 } return 0 } }' | Set-Content $psm -Encoding utf8
        $usingTest = Join-Path $script:proj 'tests/klass.Tests.ps1'
        @'
using module ../src/klass.psm1
Describe 'klass' { It 'v' { [Klass]::new().V(5) | Should -Be 1 } }
'@ | Set-Content $usingTest -Encoding utf8
        $p = Join-Path $script:proj 'mutation.using.json'
        try {
            [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/klass.psm1')
                tests           = @{ 'src/klass.psm1' = @('tests/klass.Tests.ps1') }
                reportPath      = 'reports/using.json'
            } | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            # From the folder of the test: PowerShell 7.0 looks for the module from where it stands, not from the file.
            Push-Location -LiteralPath (Join-Path $script:proj 'tests')
            { Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet } |
                Should-Throw -ExceptionMessage '*tests/klass.Tests.ps1:1 loads the code under test with*using module ../src/klass.psm1*'
            Test-Path (Join-Path $script:proj 'reports/using.json') | Should-BeFalse
        }
        finally {
            Pop-Location
            Remove-Item $psm, $usingTest, $p -Force -ErrorAction SilentlyContinue
        }
    }

    It 'baselines a mutate file that defines a class, and judges each mutant on its own class (#270)' {
        # Pester 6's default coverage tracer failed any test touching a class, so this baseline was
        # refused as "not green" and the tests were blamed. Dot-sourced, as the README advises.
        $kls = Join-Path $script:proj 'src/kls.ps1'
        'class Kls { [int] V([int]$n) { if ($n -gt 0) { return 1 } return 0 } }' | Set-Content $kls -Encoding utf8
        $klsTest = Join-Path $script:proj 'tests/kls.Tests.ps1'
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'kls.ps1') }
Describe 'kls' { It 'v' { [Kls]::new().V(5) | Should -Be 1; [Kls]::new().V(-5) | Should -Be 0 } }
'@ | Set-Content $klsTest -Encoding utf8
        $p = Join-Path $script:proj 'mutation.kls.json'
        try {
            [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/kls.ps1')
                tests           = @{ 'src/kls.ps1' = @('tests/kls.Tests.ps1') }
                reportPath      = 'reports/kls.json'
            } | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            $r = Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet
            # 4 mutants, 3 killed. The fourth, -gt 0 -> -gt 1, survives honestly: 5 and -5 are on
            # the same side of both. In a process that has seen the original class, PowerShell
            # binds [Kls] in the unchanged test file to that one and all four survive.
            $r.Total | Should-Be 4
            $r.Killed | Should-Be 3
        }
        finally { Remove-Item $kls, $klsTest, $p -Force -ErrorAction SilentlyContinue }
    }

    It 'judges a class reached through other scripts on the mutated class, in both directions' {
        # Two runs in one session, so the second also has to find the class of its own sandbox covered.
        # PowerShell bound the unchanged scripts to the original class. The first suite then missed
        # every mutant it catches. In the second, an object of the new class was no [Reach] to
        # Show-Reach, so it failed for mutants that no test checks.
        $dir = Join-Path $script:proj 'src/reach'
        New-Item -ItemType Directory -Path $dir | Out-Null
        'class Reach { [int] Twice([int]$n) { return $n * 2 } }' | Set-Content "$dir/reach.ps1" -Encoding utf8
        # The kind of line under which PowerShell remembers type names by themselves.
        "using namespace System.Text`nclass Holder : Reach { }" | Set-Content "$dir/holder.ps1" -Encoding utf8
        "function Get-Twice([int]`$n) { [Holder]::new().Twice(`$n) }`nfunction Show-Reach([Reach]`$r) { 'shown' }" |
            Set-Content "$dir/use.ps1" -Encoding utf8
        $load = "BeforeAll { foreach (`$n in 'reach', 'holder', 'use') { . `"`$PSScriptRoot/../src/reach/`$n.ps1`" } }`n"
        $test = Join-Path $script:proj 'tests/reach.Tests.ps1'
        $p = Join-Path $script:proj 'mutation.reach.json'
        try {
            [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/reach/reach.ps1')
                tests           = @{ 'src/reach/reach.ps1' = @('tests/reach.Tests.ps1') }
                reportPath      = 'reports/reach.json'
            } | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            $load + "Describe 'r' { It 'twice' { Get-Twice 4 | Should -Be 8 } }" | Set-Content $test -Encoding utf8
            $good = Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet
            $good.Total | Should-BeGreaterThan 0
            $good.Killed | Should-Be $good.Total
            $load + "Describe 'r' { It 'shows' { `$r = [Reach]::new(); `$null = `$r.Twice(4); Show-Reach `$r | Should -Be 'shown' } }" |
                Set-Content $test -Encoding utf8
            $weak = Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet
            $weak.Total | Should-Be $good.Total
            $weak.Killed | Should-Be 0
        }
        finally { Remove-Item $dir, $test, $p -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'prints its progress and summary when not run with -Quiet' {
        # -Quiet is what every other test here uses, so without this the entire
        # console layer -- per-mutant progress and the closing summary -- ships
        # unexercised, and it is the only output a human actually sees.
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj } 6>&1 |
            Out-String
        $out | Should-BeLikeString '*PSMutant*'
        $out | Should-BeLikeString '*Baseline green*'
        $out | Should-BeLikeString '*Mutants to evaluate*'
        $out | Should-BeLikeString '*Mutation score*'
    }

    It 'prints the recheck summary when not run with -Quiet' {
        $out = & { Invoke-PSMutation -ConfigFile $script:configFile -SourceRoot $script:proj `
                    -RecheckFrom (Join-Path $script:proj 'reports/e2e.json') } 6>&1 | Out-String
        $out | Should-BeLikeString '*Rechecking*previous survivor*'
        $out | Should-BeLikeString '*Not a mutation score*'
    }

    It 'defaults SourceRoot to the current directory' {
        Push-Location $script:proj
        try {
            $r = Invoke-PSMutation -ConfigFile $script:configFile -Quiet
            $r.Total | Should-BeGreaterThan 0
        }
        finally { Pop-Location }
    }

    It 'honours an explicit timeoutFactor and timeoutFloorSeconds' {
        $cfg = [ordered]@{
            sandboxSubtrees     = @('src', 'tests')
            mutate              = @('src/calc.ps1')
            tests               = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
            operators           = @('BinaryOperator')
            timeoutFactor       = 6
            timeoutFloorSeconds = 30
            reportPath          = 'reports/timeouts.json'
        }
        $p = Join-Path $script:proj 'mutation.timeouts.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
        (Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet).Total | Should-BeGreaterThan 0
    }

    It 'uses the default sandbox subtrees when the config omits them' {
        # The documented default is src + tests. A project laid out that way must
        # work with no sandboxSubtrees key at all, or the default is decoration.
        $cfg = [ordered]@{
            mutate     = @('src/calc.ps1')
            tests      = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
            operators  = @('BinaryOperator')
            reportPath = 'reports/defaultsubtrees.json'
        }
        $p = Join-Path $script:proj 'mutation.subtrees.json'
        $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
        (Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet).Total | Should-BeGreaterThan 0
    }

    It 'fails the run when the score is below thresholds.break' {
        # A test that asserts nothing about the function leaves every mutant alive,
        # which is the case the gate exists for.
        $lax = Join-Path $script:proj 'tests/lax.Tests.ps1'
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'calc.ps1') }
Describe 'Get-Sign (asserts nothing useful)' {
    It 'returns something' { Get-Sign 5 | Should -Not -BeNullOrEmpty }
}
'@ | Set-Content $lax -Encoding utf8
        try {
            $cfg = [ordered]@{
                sandboxSubtrees = @('src', 'tests')
                mutate          = @('src/calc.ps1')
                tests           = @{ 'src/calc.ps1' = @('tests/lax.Tests.ps1') }
                operators       = @('BinaryOperator')
                thresholds      = @{ high = 85; low = 70; break = 50 }
                reportPath      = 'reports/break.json'
            }
            $p = Join-Path $script:proj 'mutation.break.json'
            $cfg | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
            $r = Invoke-PSMutation -ConfigFile $p -SourceRoot $script:proj -Quiet
            $r.Score    | Should-BeLessThan 50
            $r.ExitCode | Should-Be 1
        }
        finally { Remove-Item $lax -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the config files this repo ships' {
    # Lives here, not in Config.Tests.ps1: this reads files from the repo ROOT, and the
    # self-mutation sandbox copies only src/ and tests/. A covering suite that reaches
    # outside them fails in the sandbox and takes the whole baseline red -- which is
    # exactly what happened when this check was written there first.
    BeforeAll {
        # Dot-sourced, not taken from the imported module: the validator is internal and
        # FunctionsToExport does not list it.
        $srcDir = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src'
        . (Join-Path -Path $srcDir -ChildPath 'PSMutation.Operators.ps1')
        . (Join-Path -Path $srcDir -ChildPath 'PSMutation.Config.ps1')
    }

    It 'validates <Name>' -ForEach @(
        @{ Name = 'psmutant.self.config.json' }
        @{ Name = 'examples/psmutant.config.json' }
    ) {
        # A shipped config that the validator rejects would be a broken example and a
        # broken gate on the same day #24 landed.
        $path = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath $Name
        Assert-PSMutationConfig -Cfg (Get-Content $path -Raw | ConvertFrom-Json)
    }
}

Describe 'the manifest does not choose a Pester' {
    BeforeAll {
        $script:manifestPath = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'PSMutant.psd1'
    }

    It 'declares no Pester dependency in RequiredModules' {
        # ModuleVersion in RequiredModules is a MINIMUM, and PowerShell satisfies it by
        # importing the NEWEST installed version -- at import time, before
        # Assert-PSMutationPester or Get-PSMutationPesterPath can have a say. Pester is a
        # run-time dependency here, and the guard is the single place that enforces it.
        $required = @((Import-PowerShellDataFile $script:manifestPath).RequiredModules)
        @($required | Where-Object { $_ }) | Should-BeCollection -Count 0
    }

    It 'still names the requirement in its description, so removing it did not hide it' {
        # Pairs with the assertion above. Dropping the declaration is only correct if the
        # dependency stays discoverable -- otherwise this trades a wrong import for a
        # silent one.
        (Import-PowerShellDataFile $script:manifestPath).Description |
            Should-BeLikeString '*Pester 5.2.0 or later*'
    }

    It 'loads no Pester at all when imported into a clean session' {
        # THE behavioural proof, and the reason this runs in a child process: Pester is
        # running this suite, so in-process the module always looks innocent. Before the
        # fix a clean session went from no Pester to 6.1.0 purely by importing PSMutant.
        $loaded = pwsh -NoProfile -Command "
            Import-Module '$script:manifestPath' -Force
            @(Get-Module Pester).Count"
        [int]($loaded | Select-Object -Last 1) | Should-Be 0
    }
}

Describe 'the module public surface' {
    BeforeAll {
        $script:root = Split-Path -Parent $PSScriptRoot
        $script:manifest = Join-Path -Path $script:root -ChildPath 'PSMutant.psd1'
    }

    It 'exports exactly one function' {
        # Get-PSMutationCandidate and Set-PSMutationText used to be exported, and between
        # them trafficked a nine-field object nothing declared, tested or versioned (#48).
        # Neither appeared in the README. This is the assertion that makes re-exporting
        # something a decision rather than a reflex.
        (Import-PowerShellDataFile $script:manifest).FunctionsToExport |
            Should-BeCollection @('Invoke-PSMutation')
    }

    It 'exports nothing the manifest does not declare' {
        # The manifest filters Export-ModuleMember, so a name in one and not the other is
        # exported by neither -- which reads as a bug in whichever file you happen to open.
        # Checked against a real import rather than by parsing psm1.
        Import-Module $script:manifest -Force
        try {
            (Get-Command -Module PSMutant).Name |
                Should-BeCollection (Import-PowerShellDataFile $script:manifest).FunctionsToExport
        }
        finally { Remove-Module PSMutant -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the help a user actually gets' {
    # These read Get-Help rather than the source, because the source being correct is not
    # the same as the help resolving to it. A file-level <# #> block sitting immediately
    # before the `function` keyword is treated as that function's comment-based help and
    # SHADOWS the block inside the body -- so Get-Help served this module's internal
    # architecture notes, with no examples, while the real documentation sat unreachable a
    # few lines below. Nothing in the source looked wrong.
    BeforeAll {
        Import-Module (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'PSMutant.psd1') -Force
        # Get-Help draws a progress bar, which PowerShell 7.0 and 7.1 cannot do on a console without a width.
        $ProgressPreference = 'SilentlyContinue'
        $script:help = Get-Help Invoke-PSMutation -Full
    }

    It 'describes what the command does, not what the file is' {
        # The shadowed synopsis was "Public entry point for PSMutant", which tells a user
        # nothing they can act on.
        $script:help.Synopsis | Should-BeLikeString '*mutation testing*'
        $script:help.Synopsis | Should-NotBeLikeString '*entry point*'
    }

    It 'documents every parameter it accepts' {
        # Get-Help synthesises an entry for every parameter whether or not it is written
        # up, so this compares against the real signature: a parameter with no prose is
        # indistinguishable here from one with prose, which is why the description check
        # below exists too.
        $documented = @($script:help.parameters.parameter).Name
        $actual = @((Get-Command Invoke-PSMutation).Parameters.Keys |
            Where-Object { $_ -notin [System.Management.Automation.PSCmdlet]::CommonParameters })
        $documented | Should-BeCollection $actual
    }

    It 'gives every parameter a description rather than just a name' {
        # -Quiet had none: it appeared in Get-Help because PowerShell lists parameters
        # automatically, so its absence from the written help was invisible.
        foreach ($p in @($script:help.parameters.parameter)) {
            ($p.description.Text -join '') | Should-NotBeEmptyString -Because "-$($p.name) needs prose"
        }
    }

    It 'points only at help topics that actually ship' {
        # The help said "see about_PSMutant / the README" and there is no about_PSMutant: no
        # en-US directory, no *.help.txt anywhere. A consumer installing from the gallery and
        # running Get-Help Invoke-PSMutation -Full was sent to a topic that does not resolve.
        #
        # Checked against the FILES rather than against a list of known-good names, so writing a
        # real topic satisfies this by existing rather than by being added here too. The module
        # root is where PowerShell looks: <module>/<culture>/about_<name>.help.txt.
        $root = Split-Path -Parent $PSScriptRoot
        $text = @($script:help.parameters.parameter.description.Text) +
                @($script:help.description.Text) + @($script:help.Synopsis)
        $named = @([regex]::Matches(($text -join "`n"), 'about_[A-Za-z0-9_]+') |
                ForEach-Object { $_.Value } | Sort-Object -Unique)
        foreach ($topic in $named) {
            $shipped = @(Get-ChildItem -Path $root -Recurse -Filter "$topic.help.txt" -ErrorAction SilentlyContinue)
            $shipped.Count | Should-BeGreaterThan 0 -Because "the help points at $topic, which no *.help.txt provides"
        }
    }

    It 'would notice a topic that does not exist' {
        # The paired half, and it is not optional here: the assertion above iterates a list that
        # is EMPTY today, so it passes over zero topics and would pass just as well if the regex
        # matched nothing at all. This runs the same rule against a name known to be absent.
        $root = Split-Path -Parent $PSScriptRoot
        @(Get-ChildItem -Path $root -Recurse -Filter 'about_NoSuchTopic.help.txt' -ErrorAction SilentlyContinue).Count |
            Should-Be 0
        # And against one known to be present, so the search itself is proven to find things.
        @(Get-ChildItem -Path $root -Recurse -Filter 'PSMutant.psd1' -ErrorAction SilentlyContinue).Count |
            Should-BeGreaterThan 0
    }

    It 'carries examples with runnable code' {
        # The shadowed help reported one example whose title and code were both empty.
        # Counting examples is not enough -- an empty one still counts.
        $examples = @($script:help.examples.example)
        $examples.Count | Should-BeGreaterThan 3
        foreach ($e in $examples) {
            ($e.code -join '') | Should-BeLikeString '*Invoke-PSMutation*'
        }
    }

    It 'shows the recheck loop, which is the least obvious thing to discover' {
        # A recheck report seeding another recheck is the feature nobody guesses at.
        (@($script:help.examples.example).code -join "`n") | Should-BeLikeString '*.recheck.json*'
    }
}


Describe 'the published report schema' {
    # schemas/v3/report.schema.json is shipped with the module so a consumer can validate a
    # report without reading this repo's tests. That only means anything if the reports we
    # actually emit satisfy it, which is what this Describe is for -- a schema that has
    # drifted from the writer is worse than none, because it invites a consumer to code
    # against a shape they will not receive.
    #
    # Validated as TEXT, not as a parsed object. ConvertFrom-Json recognises the ISO-8601
    # generatedAt and hands back a [datetime], so a round-tripped object no longer has the
    # string the schema describes. The file is the contract.
    BeforeAll {
        $script:schema = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v3/report.schema.json') -Raw
        $script:fullText = [System.IO.File]::ReadAllText((Join-Path $script:proj 'reports/e2e.json'))
        $script:recheckText = [System.IO.File]::ReadAllText((Join-Path $script:proj 'reports/e2e.recheck.json'))

        # A REAL partial report, from a run stopped by its own wall-clock budget. Its own fixture
        # rather than a value another Describe left behind: this suite is run in both directions
        # -- tools/Test-PSMutantOrderIndependence.ps1 reverses it -- so a block that depends on
        # another having run first is green one way and red the other.
        #
        # Deterministic rather than lucky: the covering suite sleeps 1500ms and the budget is 1s, and
        # the mutants of the first file are recorded when those of the second are still to do.
        $script:pProj = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-partial-e2e-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:pProj 'src') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:pProj 'tests') -Force | Out-Null
        'function Get-Sign { param($n) if ($n -gt 0) { return 1 } else { return 2 } }' |
            Set-Content (Join-Path $script:pProj 'src/p.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'p.ps1'); Start-Sleep -Milliseconds 1500 }
Describe 'Get-Sign' {
    It 'is 1 for positive' { Get-Sign 5 | Should -Be 1 }
    It 'is 2 otherwise' { Get-Sign (-5) | Should -Be 2 }
}
'@ | Set-Content (Join-Path $script:pProj 'tests/p.Tests.ps1') -Encoding utf8
        'function Get-Next { param($n) return $n + 1 }' | Set-Content (Join-Path $script:pProj 'src/q.ps1') -Encoding utf8
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'q.ps1') }
Describe 'Get-Next' { It 'adds one' { Get-Next 5 | Should -Be 6 } }
'@ | Set-Content (Join-Path $script:pProj 'tests/q.Tests.ps1') -Encoding utf8
        [ordered]@{
            mutate            = @('src/p.ps1', 'src/q.ps1')
            tests             = @{ 'src/p.ps1' = @('tests/p.Tests.ps1'); 'src/q.ps1' = @('tests/q.Tests.ps1') }
            operators         = @('BinaryOperator', 'NumberLiteral', 'ConditionalBoundary')
            runTimeoutSeconds = 1
            reportPath        = 'reports/partial.json'
        } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $script:pProj 'p.config.json') -Encoding utf8
        try { Invoke-PSMutation -ConfigFile (Join-Path $script:pProj 'p.config.json') -SourceRoot $script:pProj -Quiet | Out-Null }
        catch { Write-Verbose "expected: $($_.Exception.Message)" }
        $script:partialText = [System.IO.File]::ReadAllText((Join-Path $script:pProj 'reports/partial.json'))

        # The RETURN VALUE is the verdict, never an exception (#281). PowerShell 7.6.7 returns
        # False for a document failing an if/then inside allOf but writes no error record, so a
        # helper waiting for -ErrorAction Stop to throw called it valid -- a v3 report missing
        # timedOut among them. Malformed JSON returns False too, so nothing is lost by not catching.
        function Test-AgainstSchema { param([string]$Json)
            return (Test-Json -Json $Json -Schema $script:schema -ErrorAction SilentlyContinue)
        }
    }

    AfterAll { Remove-Item $script:pProj -Recurse -Force -ErrorAction SilentlyContinue }

    It 'accepts the full report a real run just wrote' {
        Should-BeTrue -Actual (Test-AgainstSchema -Json $script:fullText)
    }

    It 'accepts the PARTIAL report a real interrupted run just wrote' {
        # The third shape, and the one a resume reads. All three travel different call paths, and
        # wiring a field into one writer and not the others is invisible until somebody opens the
        # file.
        Should-BeTrue -Actual (Test-AgainstSchema -Json $script:partialText)
    }

    It 'accepts the recheck report a real run just wrote' {
        # Both shapes, because the recheck report travels a different call path -- wiring a
        # field into one writer and not the other is invisible until someone opens the file.
        Should-BeTrue -Actual (Test-AgainstSchema -Json $script:recheckText)
    }

    It 'refuses a PARTIAL report that records nothing about its test files' {
        # A partial report exists to be read back, and -ResumeFrom carries over every verdict in
        # it -- which is only sound while no mapped test file has shrunk. Without this field a
        # resume is refused at run time, so the document is one nobody can ever use. The schema
        # makes that shape unrepresentable rather than leaving it to the writer.
        #
        # REQUIRED rather than optional, and that is only affordable because schemas/v2 has never
        # shipped: v0.4.0 carried v1 alone. "Becomes required" moves schemaVersion when documents
        # exist that would stop validating; none do.
        $bad = $script:partialText -replace '(?m)^[ \t]*"testFiles":.*\r?$', ''
        $bad | Should-NotBe $script:partialText -Because 'the fixture must actually differ, or this asserts nothing'
        Should-BeFalse -Actual (Test-AgainstSchema -Json $bad)
        Should-BeTrue -Actual (Test-AgainstSchema -Json $script:partialText)
    }

    It 'refuses a count of carried-over mutants with nothing saying where they came from' -Tag 'NeedsPowerShell7.4' {
        # A document nobody can read: carriedOverUnverified says how much of the score this run
        # did not measure, and without `resumed` or `mergedFrom` a reader cannot tell that from an ordinary
        # report with a stray field. Costs no previously-valid report, because neither field
        # existed before -- which is why it is a widening rather than a schemaVersion move.
        #
        # Asserted as INVALID rather than on the message, and that is a fact about Test-Json
        # rather than a weaker test. Measured: the whole message for this document is
        # 'Required properties ["mode"] are not present' -- the first UNSATISFIED `if` among the
        # branches above, which every full report leaves unsatisfied and which has nothing to do
        # with the fault. It is the "reports the arm it did NOT take" trap already recorded here,
        # one layer deeper: with several conditional branches it reports the first one, not the
        # one that actually rejected. The pairing below is what keeps this from being vacuous.
        $bad = $script:fullText -replace '"generatedFrom"', '"carriedOverUnverified": 3, "generatedFrom"'
        $bad | Should-NotBe $script:fullText -Because 'the fixture must actually differ, or this asserts nothing'
        Should-BeFalse -Actual (Test-AgainstSchema -Json $bad)
    }

    It 'accepts the pair together, so the rule above is not simply refusing the field' {
        # The pairing this repo requires of every refusal. Without it the rule would pass just as
        # well if carriedOverUnverified were forbidden outright, which would reject every resumed
        # report the module writes.
        $good = $script:fullText -replace '"generatedFrom"', '"resumed": true, "carriedOverUnverified": 3, "generatedFrom"'
        Should-BeTrue -Actual (Test-AgainstSchema -Json $good)
    }

    It 'accepts a full report a real recheck was merged into' {
        # The merge is the one writer that starts from a document already on disk, so a field it adds
        # reaches a consumer without passing the writers the tests above cover. Its own project: a
        # merge rewrites its baseline, and the shared one is read by other blocks.
        $proj = Join-Path $TestDrive 'merge'
        New-Item -ItemType Directory -Path (Join-Path $proj 'src'), (Join-Path $proj 'tests') -Force | Out-Null
        'function Test-Flag { param($x) if ($x) { return $true } else { return $false } }' |
            Set-Content (Join-Path $proj 'src/m.ps1') -Encoding utf8
        $testFile = Join-Path $proj 'tests/m.Tests.ps1'
        @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'm.ps1') }
Describe 'Test-Flag' { It 'runs' { { Test-Flag $true; Test-Flag $false } | Should -Not -Throw } }
'@ | Set-Content $testFile -Encoding utf8
        $config = Join-Path $proj 'm.config.json'
        [ordered]@{
            mutate     = @('src/m.ps1')
            tests      = @{ 'src/m.ps1' = @('tests/m.Tests.ps1') }
            operators  = @('BooleanLiteral')
            recordAllKillers = $true
            reportPath = 'reports/m.json'
        } | ConvertTo-Json -Depth 6 | Set-Content $config -Encoding utf8
        $report = Join-Path $proj 'reports/m.json'
        # Incremental, with every killer recorded, so the merge has each optional field to correct.
        Invoke-PSMutation -ConfigFile $config -SourceRoot $proj -Incremental -Quiet | Out-Null
        $before = (Get-Content $report -Raw | ConvertFrom-Json).testFiles.'tests/m.Tests.ps1'
        Add-Content -Path $testFile -Value "Describe 'added' { It 'is true' { Test-Flag `$true | Should -Be `$true } }"

        Invoke-PSMutation -ConfigFile $config -SourceRoot $proj -RecheckFrom $report -MergeIntoBaseline -Quiet | Out-Null

        $text = [System.IO.File]::ReadAllText($report)
        # That the merge HAPPENED, or this validates the full report a second time.
        $merged = $text | ConvertFrom-Json
        $merged.mergedFrom | Should-Be 2
        $text | Should-MatchString '"mergedAt": *"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"'
        $merged.mutationScore | Should-Be 50
        # Every number beside it is about the same rows.
        $merged.totalMutationScore | Should-Be 50
        $merged.perFile[0].score | Should-Be 50
        Should-BeFalse -Actual $merged.killersComplete
        Should-BeTrue -Actual ($merged.testFiles.'tests/m.Tests.ps1' -gt $before)
        @($merged.incremental.files.PSObject.Properties).Count | Should-Be 0
        Should-BeTrue -Actual (Test-AgainstSchema -Json $text)
    }

    It 'refuses <Field> on a <Mode> report, which nothing is ever merged into' -Tag 'NeedsPowerShell7.4' -ForEach @(
        @{ Mode = 'Recheck'; Field = 'mergedFrom'; Value = '1' }
        @{ Mode = 'Recheck'; Field = 'mergedAt'; Value = '"2026-12-29T10:00:00Z"' }
        @{ Mode = 'Partial'; Field = 'mergedFrom'; Value = '1' }
        @{ Mode = 'Partial'; Field = 'mergedAt'; Value = '"2026-12-29T10:00:00Z"' }
    ) {
        $text = $Mode -eq 'Recheck' ? $script:recheckText : $script:partialText
        $bad = $text -replace '"producedBy"', "`"$Field`": $Value, `"producedBy`""
        $bad | Should-NotBe $text -Because 'the fixture must actually differ, or this asserts nothing'
        Should-BeFalse -Actual (Test-AgainstSchema -Json $bad)
        # The same field where it belongs.
        Should-BeTrue -Actual (Test-AgainstSchema -Json ($script:fullText -replace '"producedBy"', "`"$Field`": $Value, `"producedBy`""))
    }

    It 'refuses to merge a recheck into the partial report, and leaves it as it was' {
        # A partial report never carries a score and a merge writes one, so the result would be a
        # document this schema refuses.
        $path = Join-Path $script:pProj 'reports/partial.json'
        { Invoke-PSMutation -ConfigFile (Join-Path $script:pProj 'p.config.json') -SourceRoot $script:pProj `
                -RecheckFrom $path -MergeIntoBaseline -Quiet } |
            Should-Throw -ExceptionMessage "Cannot merge into*'Partial'*"
        [System.IO.File]::ReadAllText($path) | Should-Be $script:partialText
    }

    It 'refuses a scored report that omits filesWithNoCandidate' -Tag 'NeedsPowerShell7.4' {
        # The reason version 2 exists. A file no operator matched contributes 0 of 0 and is
        # invisible in a blended score, so a document carrying mutationScore must say whether
        # there were any -- and "the writer always sets it" is the assurance every other
        # disclosure here declined to rely on.
        #
        # Built by REMOVING the field from a report that is otherwise valid, so the required
        # rule is the only thing left that can refuse it.
        $doc = $script:fullText | ConvertFrom-Json
        $doc.PSObject.Properties.Remove('filesWithNoCandidate')
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12)) `
            -Because 'a score that cannot say whether a file contributed nothing is a score with a hole in it'
    }

    It 'refuses a scored report that omits filesMutated' -Tag 'NeedsPowerShell7.4' {
        # Left optional in v1 for one reason only -- requiring it would have failed every report
        # 0.4.0 produced, and the version could not move for an added field. The version has
        # moved, so the deferral is spent: 100% across eight files and 100% across nine are the
        # same number, and only one of them covers the ninth.
        $doc = $script:fullText | ConvertFrom-Json
        $doc.PSObject.Properties.Remove('filesMutated')
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12))
    }

    It 'refuses an older document, naming the version rather than the field' {
        # schemaVersion is minimum 3 here, not a const. An older report then fails on the version
        # -- the true reason -- instead of on a field, while a later version still validates as
        # long as it keeps these fields.
        $doc = $script:fullText | ConvertFrom-Json
        $doc.schemaVersion = 2
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12))

        $doc.schemaVersion = 4
        Should-BeTrue -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12)) `
            -Because 'a reader validating against v3 must keep working when a later version records more'
    }

    It 'accepts a mutant that timed out, which version 2 rejected (#252)' {
        # Why version 3 exists. A timed-out mutant has always been written with Status TimedOut,
        # and v2's Status allowed Killed and Survived only -- so every report with a timeout in it
        # failed the schema this module shipped. Edited as TEXT, because a parsed and re-written
        # document no longer carries generatedAt as the string the schema describes.
        $timed = ([regex]'"Status":\s*"Killed"').Replace($script:fullText, '"Status": "TimedOut"', 1)
        $timed | Should-NotBe $script:fullText -Because 'the fixture must actually differ, or this asserts nothing'
        Should-BeTrue -Actual (Test-AgainstSchema -Json $timed)
        $v2 = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v2/report.schema.json') -Raw
        $asV2 = $timed -replace '"schemaVersion":\s*3', '"schemaVersion": 2'
        $refused = -not (Test-Json -Json $asV2 -Schema $v2 -ErrorAction SilentlyContinue)
        Should-BeTrue -Actual $refused -Because 'the v2 schema is what could not describe a timeout'
    }

    It 'accepts <Status>, and refuses a status it does not define' -ForEach @(
        @{ Status = 'CompileError' }
        @{ Status = 'RuntimeError' }
    ) {
        $row = ([regex]'"Status":\s*"Killed"').Replace($script:fullText, "`"Status`": `"$Status`"", 1)
        Should-BeTrue -Actual (Test-AgainstSchema -Json $row)
        $unknown = ([regex]'"Status":\s*"Killed"').Replace($script:fullText, '"Status": "Exploded"', 1)
        Should-BeFalse -Actual (Test-AgainstSchema -Json $unknown)
    }

    It 'refuses a scored report that omits <Field>' -Tag 'NeedsPowerShell7.4' -ForEach @(
        @{ Field = 'timedOut' }
        @{ Field = 'compileErrors' }
        @{ Field = 'runtimeErrors' }
    ) {
        # Required beside the score in version 3, for the reason every disclosure here is: a number
        # cannot be read without what it left out. Removed from a report that is otherwise valid,
        # so the required rule is the only thing that can refuse it.
        $doc = $script:fullText | ConvertFrom-Json
        $doc.PSObject.Properties.Remove($Field)
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12))
    }

    It 'requires the total score beside the score, and refuses it on a recheck (#264)' -Tag 'NeedsPowerShell7.4' {
        $doc = $script:fullText | ConvertFrom-Json
        $doc.PSObject.Properties.Remove('totalMutationScore')
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($doc | ConvertTo-Json -Depth 12))
        # A recheck measures a subset, so a total over it is as partial as a score would be.
        $tampered = $script:recheckText -replace '("mode"\s*:\s*"Recheck")', '$1, "totalMutationScore": 100'
        $tampered | Should-NotBe $script:recheckText
        Should-BeFalse -Actual (Test-AgainstSchema -Json $tampered)
    }

    It 'still ships the v2 schema, which is the only thing that can validate a 0.5 or 0.6 report' {
        $v2 = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v2/report.schema.json'
        $parsed = Get-Content $v2 -Raw | ConvertFrom-Json
        $parsed.properties.schemaVersion.minimum | Should-Be 2
        # Its $id named the v1 file until version 3 was cut; a schema that claims another's
        # identity is resolved to the wrong document by anything that caches by $id.
        $parsed.'$id' | Should-BeLikeString '*/schemas/v2/report.schema.json'
    }

    It 'still ships the v1 schema, which is the only thing that can validate an archived report' {
        # Nothing writes v1 any more. An archived report still says schemaVersion 1, and a
        # consumer who upgraded has only the schemas shipped beside the new module.
        $v1 = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/v1/report.schema.json'
        Test-Path $v1 | Should-BeTrue
        # Parsed, and asserted to still describe version 1 -- present-and-unreadable is the
        # failure a Test-Path alone cannot see, and a v1 file quietly edited to v2's floor
        # would validate nothing it exists for.
        (Get-Content $v1 -Raw | ConvertFrom-Json).properties.schemaVersion.minimum | Should-Be 1
    }

    It 'refuses a PARTIAL report carrying a score' -Tag 'NeedsPowerShell7.4' {
        # Same promise as a recheck -- counts, never a score -- so the schema forbids the number
        # rather than trusting a writer never to add it.
        #
        # The accepting half used to live here, built by editing the recheck report into the
        # shape of a partial one. It now sits above against the document a real interrupted run
        # wrote, which is strictly better and is what caught this: the hand-built fixture had no
        # testFiles, and once that became required the doctored document stopped being a valid
        # partial report -- while a real one still was.
        #
        # The score fixture is built from the FULL report rather than from the partial one, and
        # that is what makes the assertion mean anything. A partial document simply lacks the
        # full-run disclosures, so a score added to it is already refused for missing those --
        # measured: delete the Partial rule entirely and the naive version of this test still
        # passes. Starting from a document that IS otherwise a valid full report leaves the
        # Partial rule as the only thing that can refuse it.
        $scored = $script:fullText | ConvertFrom-Json
        $scored | Add-Member -NotePropertyName mode -NotePropertyValue 'Partial'
        $scored | Add-Member -NotePropertyName evaluated -NotePropertyValue 2
        $scored | Add-Member -NotePropertyName planned -NotePropertyValue 7
        Should-BeFalse -Actual (Test-AgainstSchema -Json ($scored | ConvertTo-Json -Depth 12)) `
            -Because 'a percentage over whichever mutants happened to run first is not a score'
    }

    It 'names the field that is actually missing, not the one that would change the shape' -Tag 'NeedsPowerShell7.4' {
        # The discriminator is keyed on mutationScore rather than on the presence of `mode`,
        # and this is why. Keyed the other way, a full report missing any one disclosure failed
        # the else-arm while the implementation reported the if-arm's requirement -- so the
        # message read 'Required properties ["mode"] are not present', naming the one field
        # whose presence would turn the document into a recheck. Following it made things
        # worse, and it cost real time here.
        # The line is blanked rather than removed, and the pattern carries NO line ending.
        # Spelled with a \r?\n it matched on Linux and nothing on Windows, where the report is
        # CRLF -- so the fixture came back identical to the original, and the assertion below is
        # the only reason that surfaced as a failure instead of as a vacuous pass.
        $bad = $script:fullText -replace '(?m)^[ \t]*"skippedAsUncovered":[ \t]*\d+,[ \t]*\r?$', ''
        $bad | Should-NotBe $script:fullText -Because 'the fixture must actually differ, or this asserts nothing'
        # Invalid by the RETURN VALUE first, which every PowerShell agrees on. The message is
        # asserted only where one is written: 7.6.7 rejects a document failing an if/then inside
        # allOf without writing any error record (#281), so there it has no message to be wrong
        # about. Where one is written, it must name the right field.
        $schemaErrors = $null
        $valid = Test-Json -Json $bad -Schema $script:schema -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
        Should-BeFalse -Actual $valid
        if ($schemaErrors) {
            # The FIRST record, which is what -ErrorAction Stop throws and a reader sees. The rest
            # are the unsatisfied `if` arms, which name mode and carriedOverUnverified by design.
            $message = $schemaErrors[0].Exception.Message
            $message | Should-MatchString 'skippedAsUncovered'
            $message | Should-NotMatchString 'mode'
        }
    }

    It 'refuses a recheck report that carries a mutation score' -Tag 'NeedsPowerShell7.4' {
        # The safety property, and the reason this schema is worth shipping rather than
        # merely writing down. A recheck measures a subset, so a score in one is a partial
        # number wearing a real one's name -- the failure this whole project exists to
        # prevent. Making it unrepresentable in the format is stronger than a caveat.
        $tampered = $script:recheckText -replace '("mode"\s*:\s*"Recheck")', '$1, "mutationScore": 100'
        # Asserted first, because a -replace that silently matched nothing would leave the
        # document untouched and this test would pass while proving nothing about the schema.
        $tampered | Should-NotBe $script:recheckText
        Should-BeFalse -Actual (Test-AgainstSchema -Json $tampered)
    }

    It 'refuses a report whose filesWithoutTestMapping holds a null' {
        # The #158 shape, made unrepresentable rather than merely fixed. `@($null)` is an array
        # of ONE element whose value is $null, and the report published exactly that on the
        # DEFAULT path for two releases. Nothing caught it because the field was not in this
        # schema at all, and additionalProperties is true by design -- so an unknown field with
        # a wrong value validated cleanly. Declaring `items` is what turns it into a violation.
        $tampered = $script:fullText -replace '("filesWithoutTestMapping"\s*:\s*)\[\s*\]', '$1[ null ]'
        # Asserted first: a -replace that matched nothing would leave the document untouched and
        # this test would pass while proving nothing, which is the trap the test above names too.
        $tampered | Should-NotBe $script:fullText
        Should-BeFalse -Actual (Test-AgainstSchema -Json $tampered)
    }

    It 'refuses a full report that omits what the score excluded' -Tag 'NeedsPowerShell7.4' {
        # skippedAsUncovered, filesWithNoMutants and filesWithoutTestMapping are REQUIRED on a
        # full run for the same reason declaredEquivalent is: a number cannot be read without
        # what was left out of it. They were absent from this schema until #158.
        $stripped = $script:fullText -replace '\s*"skippedAsUncovered"\s*:\s*\d+,', ''
        $stripped | Should-NotBe $script:fullText
        Should-BeFalse -Actual (Test-AgainstSchema -Json $stripped)
    }

    It 'still accepts a report carrying a field it has never seen' {
        # The additive promise, in the other direction: schemaVersion changes when a field
        # changes meaning or disappears, NEVER when one is added. So the schema must permit
        # extra properties, or every consumer validating against it breaks on the next
        # release that records one more thing.
        $widened = $script:fullText -replace '("generatedFrom"\s*:\s*"PSMutant")', '$1, "somethingAddedLater": 42'
        $widened | Should-NotBe $script:fullText
        Should-BeTrue -Actual (Test-AgainstSchema -Json $widened)
    }
}


Describe 'the published config schema' {
    # schemas/v1/config.schema.json is the definition of the config format -- the document
    # every consumer configures PSMutant against. Assert-PSMutationConfig enforces the same
    # format at run time.
    #
    # Two enforcements of one format is a standing invitation to drift, and a schema that
    # disagrees with the code is worse than no schema: it green-lights a config the module
    # will refuse, or flags one it would have accepted. So the agreement is asserted rather
    # than maintained by hand -- the keys, the threshold keys, the operator vocabulary and
    # the types all come from the code, never from a list written out again here.
    BeforeAll {
        $root = Split-Path -Parent $PSScriptRoot
        . (Join-Path $root 'src/PSMutation.Operators.ps1')
        . (Join-Path $root 'src/PSMutation.Config.ps1')
        $script:cfgSchemaText = Get-Content (Join-Path $root 'schemas/v1/config.schema.json') -Raw
        $script:cfgSchema = $script:cfgSchemaText | ConvertFrom-Json
        $script:repoRoot = $root
    }

    It 'is where the validator gets its key list, rather than a second copy of it' {
        # Not a comparison of two lists -- there is only one. Get-PSMutationConfigKey reads
        # the schema, so this asserts the derivation happens at all: a hard-coded list that
        # happened to match would pass a comparison and then rot the moment a key is added.
        $fromCode = @(Get-PSMutationConfigKey | Sort-Object)
        $fromSchema = @($script:cfgSchema.properties.PSObject.Properties.Name | Sort-Object)
        ($fromCode -join ',') | Should-Be ($fromSchema -join ',')
        # And it is not empty, which a broken path would silently produce -- an empty known
        # list makes EVERY key unknown, or every key fine, depending which way it fails.
        $fromCode.Count | Should-BeGreaterThan 5
    }

    It 'is where the threshold key list comes from too' {
        $fromCode = @(Get-PSMutationConfigKey -Section 'thresholds' | Sort-Object)
        ($fromCode -join ',') | Should-Be 'break,high,low'
    }

    It 'offers exactly the operators the module implements' {
        # The drift that would hurt most: the schema blessing an operator name the module
        # then refuses, or omitting one that works. The operator map is the single source,
        # so the enum is checked against it rather than against a written list.
        $inSchema = @($script:cfgSchema.properties.operators.items.enum | Sort-Object)
        ($inSchema -join ',') | Should-Be ((Get-PSMutationKnownOperator) -join ',')
    }

    It 'requires what the validator requires and nothing more' {
        # mutate and tests are the two the validator refuses a config for lacking.
        (@($script:cfgSchema.required | Sort-Object) -join ',') | Should-Be 'mutate,tests'
    }

    It 'accepts the configs this repo actually ships' -ForEach @(
        @{ Path = 'psmutant.self.config.json' }
        @{ Path = 'examples/psmutant.config.json' }
    ) {
        # Both carry _-prefixed prose keys, so this also pins that the comment convention
        # survives additionalProperties:false.
        $json = Get-Content (Join-Path $script:repoRoot $Path) -Raw
        # Called directly rather than wrapped in a "does not throw" assertion: there is no
        # Should-NotThrow in Pester 6, because an unhandled exception fails the test by
        # itself. Assert what it actually returned.
        Should-BeTrue -Actual (Test-Json -Json $json -Schema $script:cfgSchemaText -ErrorAction Stop)
    }

    It 'refuses a misspelled key, the way the validator does' {
        # additionalProperties:false is what makes a typo visible before the run starts.
        # The message is worse than the module's -- no "did you mean" -- which is exactly
        # why the code check stays.
        $bad = '{ "mutate": ["a"], "tests": { "a": ["t"] }, "mutat": ["b"] }'
        { Test-Json -Json $bad -Schema $script:cfgSchemaText -ErrorAction Stop } | Should-Throw
    }

    It 'refuses a wrong type when applied to raw JSON, as a consumer would apply it' {
        # ONE case, not a table of them. Assert-PSMutationConfig now validates against this
        # same schema, so Config.Tests.ps1 already covers the type cases through the real
        # entry point -- which is the coverage that counts, and repeating them here would be
        # the same assertion wearing a second hat.
        #
        # What this adds is the other application: a consumer validating a config FILE, text
        # in hand, rather than the object the module re-serialises. Same schema, different
        # caller, and only one of the two is exercised anywhere else.
        $json = '{ "mutate": ["a"], "tests": { "a": ["t"] }, "timeoutFactor": "four" }'
        { Test-Json -Json $json -Schema $script:cfgSchemaText -ErrorAction Stop } | Should-Throw
    }

    It 'accepts a $schema key naming the format the config is written against' {
        # A config that cannot name its own schema cannot be checked before the run, so the
        # key has to pass both here and in Assert-PSMutationConfig. Failing either one makes
        # the shipped schema unusable in the one place it matters most.
        $json = '{ "$schema": "./schemas/v1/config.schema.json", "mutate": ["a"], "tests": { "a": ["t"] } }'
        Should-BeTrue -Actual (Test-Json -Json $json -Schema $script:cfgSchemaText -ErrorAction Stop)
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg ($json | ConvertFrom-Json))
    }
}
