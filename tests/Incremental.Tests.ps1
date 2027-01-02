# Reusing a previous run's verdicts for the files nothing has touched (#255).
#
# The covering suite for src/PSMutation.Incremental.ps1. Each fixture is a small tree under a
# GUID-named temp directory. One test runs Pester for real, to measure a suite's dependencies; the
# rest are pure or mock that.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    foreach ($f in 'PSMutation.Output.ps1', 'PSMutation.Sandbox.ps1', 'PSMutation.Operators.ps1', 'PSMutation.Pester.ps1',
        'PSMutation.Coverage.ps1', 'PSMutation.Verdict.ps1', 'PSMutation.Schedule.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Preparation.ps1',
        'shared/Link.ps1', 'shared/Document.ps1', 'PSMutation.Report.ps1', 'PSMutation.Config.ps1', 'PSMutation.Recheck.ps1',
        'PSMutation.Incremental.ps1') {
        . (Join-Path $src $f)
    }
    $script:trees = [System.Collections.Generic.List[string]]::new()
    function script:NewTree {
        # A tree of files, path -> text, under a fresh temp directory.
        param([hashtable]$Files)
        $root = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-inc-$([System.Guid]::NewGuid().ToString('N'))"
        foreach ($k in $Files.Keys) {
            $full = Join-Path $root $k
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            [System.IO.File]::WriteAllText($full, $Files[$k])
        }
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $script:trees.Add($root)
        return $root
    }
    function script:WithFiles {
        # The plan as a run completes it before the first test.
        param([hashtable]$Plan)
        $Plan.FilesByTest = Get-PSMutationTestFileMap -Path $Plan.AllTests
        $Plan.TestFiles = [string[]]@(foreach ($files in $Plan.FilesByTest.Values) { $files })
        return $Plan
    }
    function script:HideEntry {
        # A leading dot hides it on Linux and macOS, the attribute on Windows.
        param([string]$Path)
        [System.IO.File]::SetAttributes($Path, [System.IO.File]::GetAttributes($Path) -bor [System.IO.FileAttributes]::Hidden)
    }
    function script:Basis {
        param([string]$Pester = '6.2.0', [double]$Factor = 4)
        New-PSMutationIncrementalBasis -ModuleVersion '0.8.0' -PesterVersion $Pester -PowerShellVersion '7.5' `
            -TimeoutRule ([pscustomobject]@{ Factor = $Factor; Floor = 15 }) -RecordAllKillers $false
    }
    function script:Cand {
        param([string]$File, [int]$Id, [string]$Description = "d$Id", [int]$Line = 1, [string]$Operator = 'BinaryOperator')
        [pscustomobject]@{ File = $File; Id = $Id; Description = $Description; Line = $Line; Operator = $Operator }
    }
    function script:Row {
        param([string]$File, [int]$Id, [string]$Status = 'Killed', [string]$Description = "d$Id", [int]$Line = 1, [string]$Operator = 'BinaryOperator')
        [pscustomobject]@{ Id = $Id; Function = 'F'; File = $File; Line = $Line; Operator = $Operator; Description = $Description; Status = $Status; KilledBy = @('t') }
    }
}

AfterAll { foreach ($t in $script:trees) { Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue } }

Describe 'New-PSMutationIncrementalBasis' {
    It 'records the versions and the settings a verdict depends on, in a fixed order' {
        $b = Basis
        @($b.Keys) | Should-BeCollection @('psmutant', 'pester', 'powershell', 'timeoutFactor', 'timeoutFloorSeconds', 'recordAllKillers')
        $b.psmutant | Should-Be '0.8.0'
        $b.pester | Should-Be '6.2.0'
        $b.powershell | Should-Be '7.5'
        $b.timeoutFactor | Should-Be 4.0
        $b.timeoutFloorSeconds | Should-Be 15.0
        Should-BeFalse -Actual $b.recordAllKillers
    }
}

Describe 'Get-PSMutationIncrementalBasisFault' {
    It 'accepts a basis read back from the report it was written into' {
        $round = (Basis) | ConvertTo-Json | ConvertFrom-Json
        Get-PSMutationIncrementalBasisFault -Prior $round -Current (Basis) | Should-Be ''
    }

    It 'names the FIRST difference, with both values' {
        $round = (Basis -Pester '6.1.0' -Factor 2) | ConvertTo-Json | ConvertFrom-Json
        Get-PSMutationIncrementalBasisFault -Prior $round -Current (Basis) | Should-Be "its pester was '6.1.0' and is '6.2.0' now"
    }

    It 'tells two values apart that differ only in case' {
        # A version string is compared as written: '0.8.0-RC1' and '0.8.0-rc1' are two builds.
        $prior = [pscustomobject]@{ psmutant = '0.8.0-RC1' }
        $current = [ordered]@{ psmutant = '0.8.0-rc1' }
        Get-PSMutationIncrementalBasisFault -Prior $prior -Current $current | Should-Be "its psmutant was '0.8.0-RC1' and is '0.8.0-rc1' now"
    }

    It 'says a report without incremental data has none' {
        Get-PSMutationIncrementalBasisFault -Prior $null -Current (Basis) | Should-Be 'it records no incremental data'
    }
}

Describe 'Get-PSMutationIncrementalKey' {
    BeforeAll {
        $script:kt = NewTree @{ 'src/a.ps1' = 'one'; 'src/b.ps1' = 'two'; 'src/empty.ps1' = '' }
    }

    It 'is the same for the same files, in any order and with repeats' {
        $k = Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'src/b.ps1' -SandboxRoot $script:kt
        $k | Should-MatchString '^[0-9a-f]{64}$'
        Get-PSMutationIncrementalKey -Path 'src/b.ps1', 'src/a.ps1', 'src/a.ps1' -SandboxRoot $script:kt | Should-Be $k
    }

    It 'counts two files whose names differ only in capitals as two' {
        # On Linux they are. With one left out, a change to it would leave an old verdict standing.
        $one = Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'src/gone.ps1' -SandboxRoot $script:kt
        Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'src/gone.ps1', 'src/Gone.ps1' -SandboxRoot $script:kt | Should-NotBe $one
    }

    It 'is the SHA-256 of one path=hash line per file, sorted, joined by newlines' {
        # Pinned to the exact value: a report written by one PSMutant is read by the next, so the
        # recipe is a format, not a detail.
        $text = (@('src/a.ps1', 'src/b.ps1') | ForEach-Object { "$_=$(Get-PSMutationSourceHash -Path (Join-Path $script:kt $_))" }) -join "`n"
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $want = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').ToLowerInvariant()
        $sha.Dispose()
        Get-PSMutationIncrementalKey -Path 'src/b.ps1', 'src/a.ps1' -SandboxRoot $script:kt | Should-Be $want
    }

    It 'changes when a file''s content changes' {
        $root = NewTree @{ 'src/a.ps1' = 'one'; 'src/b.ps1' = 'two' }
        $before = Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'src/b.ps1' -SandboxRoot $root
        [System.IO.File]::WriteAllText((Join-Path $root 'src/b.ps1'), 'two!')
        Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'src/b.ps1' -SandboxRoot $root | Should-NotBe $before
    }

    It 'names each file, so the same bytes under another name are another key' {
        $root = NewTree @{ 'src/x.ps1' = 'one' }
        Get-PSMutationIncrementalKey -Path 'src/x.ps1' -SandboxRoot $root |
            Should-NotBe (Get-PSMutationIncrementalKey -Path 'src/a.ps1' -SandboxRoot $script:kt)
    }

    It 'tells a file that is gone from one that is empty' {
        Get-PSMutationIncrementalKey -Path 'src/empty.ps1' -SandboxRoot $script:kt |
            Should-NotBe (Get-PSMutationIncrementalKey -Path 'src/empty.ps1' -SandboxRoot (NewTree @{ 'other.ps1' = '' }))
    }
}

Describe 'Select-PSMutationUnshownFile' {
    BeforeAll {
        function script:Unshown {
            param([string[]]$Name, [string[]]$Ran = @(), [string[]]$TestFile = @('tests/unit/a.Tests.ps1', 'tests/b.Tests.ps1'))
            $rows = Select-PSMutationUnshownFile -Row @(foreach ($n in $Name) { [pscustomobject]@{ file = $n; hash = 'x' } }) -Ran $Ran -TestFile $TestFile
            return , @($rows | ForEach-Object { $_.file })
        }
    }

    It 'gives every file that is no script, and of the scripts only one among the tests that nothing ran' {
        $names = 'src/d.json', 'src/read.ps1', 'tests/d.json', 'tests/data/fix.ps1', 'tests/helper.psm1', 'tests/other.Tests.ps1', 'tests/ran.ps1', 'tests2/x.ps1'
        $left = Unshown $names -Ran 'tests/ran.ps1', 'src/a.ps1'
        $left | Should-BeCollection @('src/d.json', 'tests/d.json', 'tests/data/fix.ps1', 'tests/helper.psm1')
    }

    It 'knows the folder of the tests when the config spells it with other capitals' {
        $left = Unshown 'tests/fix.ps1', 'src/x.ps1' -TestFile 'Tests/a.Tests.ps1'
        $left | Should-BeCollection @('tests/fix.ps1')
    }

    It 'names a script once when several folders hold tests, and every one when the tests are in the root' {
        $left = Unshown 'tests/unit/fix.ps1', 'src/x.ps1'
        $left | Should-BeCollection @('tests/unit/fix.ps1')
        $left = Unshown 'tests/fix.ps1', 'src/x.ps1' -TestFile 'a.Tests.ps1'
        $left | Should-BeCollection @('tests/fix.ps1', 'src/x.ps1')
    }

    It 'gives nothing for a report without a list' {
        $left = Select-PSMutationUnshownFile -Row $null -Ran $null -TestFile @()
        $left.Count | Should-Be 0
    }
}

Describe 'Get-PSMutationIncrementalSource' {
    It 'gives the mutated files and the other scripts, sorted by the whole path, without one that is gone' {
        $root = NewTree @{ 'src/b.ps1' = ''; 'src/a.psm1' = ''; 'c.ps1' = ''; 'data.json' = '' }
        $scripts = @([pscustomobject]@{ file = 'src/a.psm1' }, [pscustomobject]@{ file = 'gone.ps1' }, [pscustomobject]@{ file = 'c.ps1' }, [pscustomobject]@{ file = 'data.json' })
        Get-PSMutationIncrementalSource -Mutate @((Join-Path $root 'src/b.ps1')) -OtherFiles $scripts -SandboxRoot $root |
            Should-BeCollection @('c.ps1', 'src/a.psm1', 'src/b.ps1')
    }

    It 'gives an empty list for nothing' {
        @(Get-PSMutationIncrementalSource -Mutate @() -OtherFiles @() -SandboxRoot ([System.IO.Path]::GetTempPath())).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationUnseenSource' {
    It 'gives a hidden file and one that defines a class or an enum, and no ordinary one' {
        $root = NewTree @{
            'src/a.ps1' = 'function Get-A { 1 }'; 'src/.h.ps1' = 'function Get-H { 1 }'
            'src/c.ps1' = 'class C { }'; 'src/e.ps1' = '. { enum E { Max = 9 } }'
        }
        HideEntry (Join-Path $root 'src/.h.ps1')
        Get-PSMutationUnseenSource -Source 'src/.h.ps1', 'src/a.ps1', 'src/c.ps1', 'src/e.ps1' -SandboxRoot $root |
            Should-BeCollection @('src/.h.ps1', 'src/c.ps1', 'src/e.ps1')
    }

    It 'gives an empty list when every file is ordinary' {
        $root = NewTree @{ 'src/a.ps1' = 'function Get-A { 1 }' }
        @(Get-PSMutationUnseenSource -Source 'src/a.ps1' -SandboxRoot $root).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationNewSourceFault' {
    It 'is empty when every script was there, also when one is gone' {
        Get-PSMutationNewSourceFault -Prior @('src/a.ps1', 'src/b.ps1') -Source @('src/a.ps1') | Should-Be ''
        Get-PSMutationNewSourceFault -Prior $null -Source @() | Should-Be ''
    }

    It 'names a new one, and no more than ten' {
        Get-PSMutationNewSourceFault -Prior @('src/a.ps1') -Source @('src/a.ps1', 'src/b.ps1') |
            Should-Be 'these scripts are new, and a test can load a file without naming it: src/b.ps1'
        Get-PSMutationNewSourceFault -Prior @('x') -Source @('1', '2', '3') | Should-BeLikeString '*: 1; 2; 3'
        Get-PSMutationNewSourceFault -Prior @('x') -Source ([string[]](1..11)) | Should-BeLikeString '*: 1; 2; 3; 4; 5; 6; 7; 8; 9; 10 (and 1 more)'
    }

    It 'counts a name that differs only in capitals as new, and every one when the report has no names' {
        Get-PSMutationNewSourceFault -Prior @('src/a.ps1') -Source @('src/A.ps1') | Should-BeLikeString '*src/A.ps1'
        Get-PSMutationNewSourceFault -Prior $null -Source @('src/a.ps1') | Should-BeLikeString '*src/a.ps1'
    }
}

Describe 'Read-PSMutationIncrementalPrior' {
    BeforeAll {
        function script:WriteReport {
            param($Doc)
            $root = NewTree @{}
            $p = Join-Path $root 'r.json'
            $Doc | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p
            return $p
        }
    }

    It 'gives nothing, and says why, without a report' {
        $r = Read-PSMutationIncrementalPrior -ReportPath (Join-Path (NewTree @{}) 'none.json') -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()
        $r.Reason | Should-Be 'there is no previous report there'
        $r.Files.Count | Should-Be 0
        $r.Rows.Count | Should-Be 0
    }

    It 'gives nothing from a report that is not a full run''s' {
        $p = WriteReport @{ mode = 'Partial'; mutants = @() }
        (Read-PSMutationIncrementalPrior -ReportPath $p -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()).Reason | Should-Be "that report is a 'Partial' run, not a full one"
    }

    It 'gives nothing from a report decided under another basis' {
        $p = WriteReport @{ incremental = @{ basis = (Basis -Pester '5.7.1'); files = @{} }; mutants = @() }
        (Read-PSMutationIncrementalPrior -ReportPath $p -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()).Reason | Should-Be "its pester was '5.7.1' and is '6.2.0' now"
    }

    It 'gives nothing from a report whose timeouts may have run only once' {
        # A build from before the second run can have the same version, so the basis does not refuse it.
        $doc = @{ incremental = @{ basis = (Basis); files = @{} }; mutants = @((Row 'src/a.ps1' 1 'TimedOut')) }
        (Read-PSMutationIncrementalPrior -ReportPath (WriteReport $doc) -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()).Reason |
            Should-BeLikeString 'that report counts 1 mutant(s) as killed after one run*'
        $doc.unnamedKillsRepeated = $true
        (Read-PSMutationIncrementalPrior -ReportPath (WriteReport $doc) -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()).Reason | Should-Be ''
    }

    It 'gives each file''s record and each row by file and id' {
        $p = WriteReport @{
            incremental = @{ basis = (Basis); files = @{ 'src/a.ps1' = @{ key = 'k'; dependsOn = @('src/h.ps1') } } }
            mutants     = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2 'Survived'))
        }
        $r = Read-PSMutationIncrementalPrior -ReportPath $p -Basis (Basis) -OtherFiles @() -Source @() -TestFile @()
        $r.Reason | Should-Be ''
        $r.Files['src/a.ps1'].key | Should-Be 'k'
        @($r.Files['src/a.ps1'].dependsOn) | Should-BeCollection @('src/h.ps1')
        $r.Rows['src/a.ps1|2'].Status | Should-Be 'Survived'
        $r.Rows.Count | Should-Be 2
    }
}

Describe 'Select-PSMutationReusedRow' {
    BeforeAll {
        $script:rows = @{ 'src/a.ps1|1' = (Row 'src/a.ps1' 1); 'src/a.ps1|2' = (Row 'src/a.ps1' 2 'Survived') }
    }

    It 'gives each candidate''s previous row, marked Reused, and leaves the previous row alone' {
        $out = Select-PSMutationReusedRow -Candidates @((Cand 'x' 1), (Cand 'x' 2)) -File 'src/a.ps1' -Rows $script:rows
        @($out | ForEach-Object { $_.Status }) | Should-BeCollection @('Killed', 'Survived')
        @($out | ForEach-Object { $_.Reused }) | Should-BeCollection @($true, $true)
        $script:rows['src/a.ps1|1'].PSObject.Properties['Reused'] | Should-BeNull
    }

    It 'takes over a row that the previous run had reused itself, without an error' {
        $row = Row 'src/a.ps1' 1
        $row | Add-Member -NotePropertyName Reused -NotePropertyValue $true
        $out = Select-PSMutationReusedRow -Candidates @(Cand 'x' 1) -File 'src/a.ps1' -Rows @{ 'src/a.ps1|1' = $row } -ErrorAction Stop
        $out[0].Reused | Should-BeTrue
    }

    It 'gives nothing when any candidate has no previous row, or one describing another mutant' -ForEach @(
        @{ Why = 'no row'; C = @{ Id = 3 } }
        @{ Why = 'another description'; C = @{ Id = 1; Description = 'other' } }
        @{ Why = 'a description differing in case'; C = @{ Id = 1; Description = 'D1' } }
        @{ Why = 'another line'; C = @{ Id = 1; Line = 2 } }
        @{ Why = 'another operator'; C = @{ Id = 1; Operator = 'NumberLiteral' } }
        @{ Why = 'an operator differing in case'; C = @{ Id = 1; Operator = 'binaryoperator' } }
    ) {
        $odd = Cand 'x' @C
        Should-BeNull -Actual (Select-PSMutationReusedRow -Candidates @((Cand 'x' 2), $odd) -File 'src/a.ps1' -Rows $script:rows)
    }

    It 'gives an empty set, not nothing, for a file with no candidates' {
        $out = Select-PSMutationReusedRow -Candidates @() -File 'src/a.ps1' -Rows $script:rows
        Should-NotBeNull -Actual $out
        $out.Count | Should-Be 0
    }
}

Describe 'Get-PSMutationCoveringSuitePath' {
    It 'keeps each of several mapped test files a path of its own, absolute and relative' {
        # Two files: one alone reads the same whether or not the list was joined into one string.
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'tests/a.Tests.ps1' = 't'; 'tests/a2.Tests.ps1' = 't2' }
        $a = Join-Path $root 'src/a.ps1'; $t1 = Join-Path $root 'tests/a.Tests.ps1'; $t2 = Join-Path $root 'tests/a2.Tests.ps1'
        $s = Get-PSMutationCoveringSuitePath -File $a -Plan (WithFiles @{ TestsByFile = @{ $a = @($t1, $t2) }; AllTests = @($t1, $t2) }) -SandboxRoot $root
        @($s.Suite) | Should-BeCollection @($t1, $t2)
        @($s.Relative) | Should-BeCollection @('tests/a.Tests.ps1', 'tests/a2.Tests.ps1')
    }

    It 'falls back to the whole suite for an unmapped file' {
        $root = NewTree @{ 'src/b.ps1' = 'b'; 'tests/x.Tests.ps1' = 'x'; 'tests/y.Tests.ps1' = 'y' }
        $b = Join-Path $root 'src/b.ps1'; $x = Join-Path $root 'tests/x.Tests.ps1'; $y = Join-Path $root 'tests/y.Tests.ps1'
        @((Get-PSMutationCoveringSuitePath -File $b -Plan (WithFiles @{ TestsByFile = @{}; AllTests = @($x, $y) }) -SandboxRoot $root).Relative) |
            Should-BeCollection @('tests/x.Tests.ps1', 'tests/y.Tests.ps1')
    }
}

Describe 'Get-PSMutationUnmeasuredLine' {
    It 'warns once per failed suite, sorted, and not for a suite that was measured' {
        $m = @{ s1 = @{ Fault = 'b failed' }; s2 = @{ Files = @('src/x.ps1') }; s3 = @{ Fault = 'a failed' }; s4 = @{ Fault = 'b failed' } }
        @(Get-PSMutationUnmeasuredLine -Measured $m | ForEach-Object Text) | Should-BeCollection @(
            '  INCREMENTAL: a failed. The files it covers get no key, so the next run evaluates them in full.'
            '  INCREMENTAL: b failed. The files it covers get no key, so the next run evaluates them in full.')
        (@(Get-PSMutationUnmeasuredLine -Measured $m | ForEach-Object Text) -join '|') | Should-BeLikeString '*a failed*|*b failed*'
        @(Get-PSMutationUnmeasuredLine -Measured @{ s = @{ Files = @() } }).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationIncrementalEntry' {
    It 'measures a two-file suite as two paths, and keys it the same way twice' {
        # The key must not depend on the run: before the fix it held the sandbox's random name.
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'tests/a.Tests.ps1' = 't'; 'tests/a2.Tests.ps1' = 't2' }
        $a = Join-Path $root 'src/a.ps1'; $t1 = Join-Path $root 'tests/a.Tests.ps1'; $t2 = Join-Path $root 'tests/a2.Tests.ps1'
        $script:measured = $null
        Mock Get-PSMutationSuiteDependency { $script:measured = @($Suite); [string[]]@() }
        $plan = (WithFiles @{ Mutate = @($a); TestsByFile = @{ $a = @($t1, $t2) }; AllTests = @($t1, $t2) })
        $e = Get-PSMutationIncrementalEntry -File $a -Plan $plan -SandboxRoot $root -Source @('src/a.ps1') -Unseen @() -Measured @{}
        @($script:measured) | Should-BeCollection @($t1, $t2)
        $e.key | Should-Be (Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'tests/a.Tests.ps1', 'tests/a2.Tests.ps1' -SandboxRoot $root)
    }

    It 'names a dependency once, and two files whose names differ only in case both' {
        # On Linux those are two files, and a change in the one left out would go unseen.
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'src/h.ps1' = 'h'; 'tests/a.Tests.ps1' = 't' }
        [System.IO.File]::WriteAllText((Join-Path $root 'src/H.ps1'), 'h')
        $a = Join-Path $root 'src/a.ps1'; $t = Join-Path $root 'tests/a.Tests.ps1'
        Mock Get-PSMutationSuiteDependency { [string[]]@('src/h.ps1', 'src/H.ps1') }
        $e = Get-PSMutationIncrementalEntry -File $a -Plan (WithFiles @{ Mutate = @($a); TestsByFile = @{ $a = @($t) }; AllTests = @($t) }) `
            -SandboxRoot $root -Source @('src/a.ps1') -Unseen @('src/h.ps1') -Measured @{}
        $e.dependsOn.Count | Should-Be 2
        @($e.dependsOn | Where-Object { $_ -ceq 'src/H.ps1' }).Count | Should-Be 1
    }

    It 'records no key for a file whose suite could not be measured, and measures that suite once (#305)' {
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'src/b.ps1' = 'b'; 'tests/ab.Tests.ps1' = 't' }
        $a = Join-Path $root 'src/a.ps1'; $b = Join-Path $root 'src/b.ps1'; $t = Join-Path $root 'tests/ab.Tests.ps1'
        $script:measures = 0
        Mock Get-PSMutationSuiteDependency { $script:measures++; throw 'could not measure what tests/ab.Tests.ps1 runs: boom' }
        $plan = (WithFiles @{ Mutate = @($a, $b); TestsByFile = @{ $a = @($t); $b = @($t) }; AllTests = @($t) })
        $measured = @{}
        Should-BeNull -Actual (Get-PSMutationIncrementalEntry -File $a -Plan $plan -SandboxRoot $root -Source @('src/a.ps1') -Unseen @() -Measured $measured)
        Should-BeNull -Actual (Get-PSMutationIncrementalEntry -File $b -Plan $plan -SandboxRoot $root -Source @('src/a.ps1') -Unseen @() -Measured $measured)
        $script:measures | Should-Be 1
        @($measured.Values)[0].Fault | Should-Be 'could not measure what tests/ab.Tests.ps1 runs: boom'
    }

    It 'drops the file itself from its dependencies, but not a file whose name differs only in case' {
        # Two files on a case-sensitive file system, and each changes the key on its own. Only the
        # mutate file is written: the filter reads names, and Windows could not hold both.
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'tests/a.Tests.ps1' = 't' }
        $a = Join-Path $root 'src/a.ps1'; $t = Join-Path $root 'tests/a.Tests.ps1'
        Mock Get-PSMutationSuiteDependency { [string[]]@('src/A.ps1', 'src/a.ps1') }
        $e = Get-PSMutationIncrementalEntry -File $a -Plan (WithFiles @{ Mutate = @($a); TestsByFile = @{ $a = @($t) }; AllTests = @($t) }) `
            -SandboxRoot $root -Source @('src/a.ps1', 'src/A.ps1') -Unseen @() -Measured @{}
        @($e.dependsOn) | Should-BeCollection @('src/A.ps1')
    }
}

Describe 'Get-PSMutationIncrementalState' {
    BeforeAll {
        function script:StateTree {
            # a.ps1 and b.ps1 share one suite; c.ps1 has its own. helper.ps1 is what the shared
            # suite runs besides its two files.
            $root = NewTree @{
                'src/a.ps1' = 'a'; 'src/b.ps1' = 'b'; 'src/c.ps1' = 'c'; 'src/helper.ps1' = 'h'
                'tests/ab.Tests.ps1' = 'ab'; 'tests/c.Tests.ps1' = 'c'
            }
            $a = Join-Path $root 'src/a.ps1'; $b = Join-Path $root 'src/b.ps1'; $c = Join-Path $root 'src/c.ps1'
            $ab = Join-Path $root 'tests/ab.Tests.ps1'; $ct = Join-Path $root 'tests/c.Tests.ps1'
            return [pscustomobject]@{
                Root  = $root
                Plan  = (WithFiles @{ Mutate = @($a, $b, $c); TestsByFile = @{ $a = @($ab); $b = @($ab); $c = @($ct) }; AllTests = @($ab, $ct) })
                Cands = @((Cand $a 1), (Cand $a 2), (Cand $b 1), (Cand $c 1))
            }
        }
        function script:Recorded {
            # The report a previous run over this tree would have written: every file keyed as it
            # is now, every candidate with a row.
            param($Tree, [string]$ReportPath)
            $files = @{}
            foreach ($f in 'a', 'b') {
                $files["src/$f.ps1"] = @{ dependsOn = @('src/helper.ps1')
                    key = (Get-PSMutationIncrementalKey -Path "src/$f.ps1", 'tests/ab.Tests.ps1', 'src/helper.ps1' -SandboxRoot $Tree.Root) }
            }
            $files['src/c.ps1'] = @{ dependsOn = @(); key = (Get-PSMutationIncrementalKey -Path 'src/c.ps1', 'tests/c.Tests.ps1' -SandboxRoot $Tree.Root) }
            @{
                incremental = @{ basis = (Basis); files = $files }
                otherFiles     = @(@{ file = 'src/helper.ps1' }); sourceHashes = @{ 'src/a.ps1' = ''; 'src/b.ps1' = ''; 'src/c.ps1' = '' }
                mutants     = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2 'Survived'), (Row 'src/b.ps1' 1), (Row 'src/c.ps1' 1))
            } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath
        }
        function script:OtherFilesOf($Tree) {
            # Without the report, as a run leaves it out.
            return , (Get-PSMutationOtherFileHash -SandboxRoot $Tree.Root -Exclude (@($Tree.Plan.Mutate) + $Tree.Plan.TestFiles + @(Join-Path $Tree.Root 'r.json')))
        }
        function script:State {
            param($Tree, [string]$ReportPath, [bool]$On = $true, $OtherFiles = (OtherFilesOf $Tree))
            Get-PSMutationIncrementalState -Incremental $On -Candidates $Tree.Cands -Plan $Tree.Plan -SandboxRoot $Tree.Root `
                -OtherFiles $OtherFiles -ReportPath $ReportPath -Basis (Basis)
        }
    }

    It 'evaluates a file whose suite could not be measured, records no key for it, and says why (#305)' {
        $t = StateTree
        Mock Get-PSMutationSuiteDependency {
            if (@($Suite)[0] -like '*ab.Tests.ps1') { throw 'could not measure what tests/ab.Tests.ps1 runs: boom' }
            [string[]]@()
        }
        $s = State $t (Join-Path $t.Root 'none.json')
        @($s.Candidates).Count | Should-Be 4
        @($s.Record.files.Keys) | Should-BeCollection @('src/c.ps1')
        $warn = @($s.Lines | Where-Object Role -eq 'Warn')
        @($warn.Text) | Should-BeCollection @('  INCREMENTAL: could not measure what tests/ab.Tests.ps1 runs: boom. The files it covers get no key, so the next run evaluates them in full.')
    }

    It 'hands an ordinary run its candidates back, reuses nothing, records nothing and says nothing' {
        Mock Get-PSMutationSuiteDependency { throw 'must not measure' }
        $t = StateTree
        $s = State $t (Join-Path $t.Root 'r.json') -On $false
        @($s.Candidates).Count | Should-Be 4
        @($s.Reused).Count | Should-Be 0
        Should-BeNull -Actual $s.Record
        @($s.Lines).Count | Should-Be 0
    }

    It 'reuses every file nothing touched, measures nothing, and records what it reused' {
        Mock Get-PSMutationSuiteDependency { throw 'must not measure' }
        $t = StateTree
        $r = Join-Path $t.Root 'r.json'
        Recorded $t $r
        $s = State $t $r
        @($s.Candidates).Count | Should-Be 0
        @($s.Reused | ForEach-Object { "$($_.File)|$($_.Id)|$($_.Status)" }) | Should-BeCollection @('src/a.ps1|1|Killed', 'src/a.ps1|2|Survived', 'src/b.ps1|1|Killed', 'src/c.ps1|1|Killed')
        $prior = Get-Content $r -Raw | ConvertFrom-Json
        $s.Record.files['src/a.ps1'].key | Should-Be $prior.incremental.files.'src/a.ps1'.key
        @($s.Record.files['src/a.ps1'].dependsOn) | Should-BeCollection @('src/helper.ps1')
        $s.Record.basis.pester | Should-Be '6.2.0'
        $s.Lines[0].Text | Should-Be '  INCREMENTAL from r.json: 4 verdict(s) reused from 3 unchanged file(s), not re-run; 0 mutant(s) to evaluate.'
    }

    It 're-runs every file a changed dependency reaches, measuring a shared suite ONCE, and keys it anew' {
        $script:measured = @()
        Mock Get-PSMutationSuiteDependency { $script:measured += , @($Suite); [string[]]@('src/a.ps1', 'src/b.ps1', 'src/helper.ps1') }
        $t = StateTree
        $r = Join-Path $t.Root 'r.json'
        Recorded $t $r
        [System.IO.File]::WriteAllText((Join-Path $t.Root 'src/helper.ps1'), 'h, changed')
        Mock Close-PSMutationWarmRunspace { }
        $s = State $t $r
        # The mutants do not get the process that measured.
        Should-Invoke Close-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 0 }
        @($s.Candidates | ForEach-Object { "$(Split-Path $_.File -Leaf)|$($_.Id)" }) | Should-BeCollection @('a.ps1|1', 'a.ps1|2', 'b.ps1|1')
        @($s.Reused | ForEach-Object { $_.File }) | Should-BeCollection @('src/c.ps1')
        $script:measured.Count | Should-Be 1
        # A file is not its own dependency: its key names it once, as the file.
        @($s.Record.files['src/a.ps1'].dependsOn) | Should-BeCollection @('src/b.ps1', 'src/helper.ps1')
        $s.Record.files['src/a.ps1'].key | Should-Be (Get-PSMutationIncrementalKey -Path 'src/a.ps1', 'tests/ab.Tests.ps1', 'src/b.ps1', 'src/helper.ps1' -SandboxRoot $t.Root)
        $s.Lines[0].Text | Should-Be '  INCREMENTAL from r.json: 1 verdict(s) reused from 1 unchanged file(s), not re-run; 3 mutant(s) to evaluate.'
    }

    It 'keys every file on a source whose use Pester does not show, and measures it as before' {
        Mock Get-PSMutationSuiteDependency { [string[]]@('src/helper.ps1') }
        $t = StateTree
        [System.IO.File]::WriteAllText((Join-Path $t.Root 'src/c.ps1'), 'class C { }')
        $s = State $t (Join-Path $t.Root 'none.json')
        @($s.Record.files['src/a.ps1'].dependsOn) | Should-BeCollection @('src/c.ps1', 'src/helper.ps1')
        # Not on itself: its key names it already.
        @($s.Record.files['src/c.ps1'].dependsOn) | Should-BeCollection @('src/helper.ps1')
    }

    It 'reuses nothing in a second run after a change in a hidden script, and everything without one' {
        Mock Get-PSMutationSuiteDependency { [string[]]@() }
        $t = StateTree
        $hidden = Join-Path $t.Root 'tests/.helper.ps1'
        [System.IO.File]::WriteAllText($hidden, 'function Get-H { 1 }')
        HideEntry $hidden
        $r = Join-Path $t.Root 'r.json'
        $first = State $t $r
        @{ incremental = $first.Record; otherFiles = (OtherFilesOf $t); sourceHashes = @{ 'src/a.ps1' = ''; 'src/b.ps1' = ''; 'src/c.ps1' = '' }
            mutants = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2), (Row 'src/b.ps1' 1), (Row 'src/c.ps1' 1)) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $r
        @((State $t $r).Reused).Count | Should-Be 4
        [System.IO.File]::AppendAllText($hidden, '# changed')
        $after = State $t $r
        @($after.Reused).Count | Should-Be 0
        @($after.Candidates).Count | Should-Be 4
    }

    It 'reuses nothing in the first run after a script was added, and everything in the one after that' {
        # No list names it, and a suite that loads every file of a folder runs it.
        Mock Get-PSMutationSuiteDependency { [string[]]@('src/helper.ps1') }
        $t = StateTree
        $r = Join-Path $t.Root 'r.json'
        Recorded $t $r
        [System.IO.File]::WriteAllText((Join-Path $t.Root 'src/new.ps1'), 'function Get-A { 2 }')
        $s = State $t $r
        @($s.Reused).Count | Should-Be 0
        @($s.Candidates).Count | Should-Be 4
        $s.Lines[0].Text | Should-Be ('  INCREMENTAL: nothing reused from r.json, because these scripts are new, and a test can load a file without naming it: src/new.ps1. ' +
            'Evaluating all 4 mutant(s), and recording what the next run needs.')
        @{ incremental = $s.Record; otherFiles = (OtherFilesOf $t); sourceHashes = @{ 'src/a.ps1' = ''; 'src/b.ps1' = ''; 'src/c.ps1' = '' }
            mutants = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2), (Row 'src/b.ps1' 1), (Row 'src/c.ps1' 1)) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $r
        @((State $t $r).Reused).Count | Should-Be 4
    }

    It 'evaluates everything after a data file was <What>, and says which' -ForEach @(
        @{ What = 'changed'; Change = { param($File) Set-Content -LiteralPath $File -Value '2' } }
        @{ What = 'gone'; Change = { param($File) Remove-Item -LiteralPath $File } }
        @{ What = 'new'; Change = { param($File) Set-Content -LiteralPath (Join-Path (Split-Path $File) 'more.psd1') -Value '@{}' } }
    ) {
        Mock Get-PSMutationSuiteDependency { [string[]]@() }
        $t = StateTree
        $file = Join-Path $t.Root 'tests/data.json'
        Set-Content -LiteralPath $file -Value '1'
        $r = Join-Path $t.Root 'r.json'
        $first = State $t $r
        @{ incremental = $first.Record; otherFiles = (OtherFilesOf $t); sourceHashes = @{ 'src/a.ps1' = ''; 'src/b.ps1' = ''; 'src/c.ps1' = '' }
            mutants = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2), (Row 'src/b.ps1' 1), (Row 'src/c.ps1' 1)) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $r
        @((State $t $r).Reused).Count | Should-Be 4
        & $Change $file
        $after = State $t $r
        @($after.Candidates).Count | Should-Be 4
        $name = $What -eq 'new' ? 'tests/more.psd1' : 'tests/data.json'
        $after.Lines[0].Text | Should-BeLikeString "*because since that report was written, these files that a test can run or read are ${What}: $name. Evaluating*"
    }

    It 'evaluates everything after an edit in a script that a test only reads, and not for one that a suite ran' {
        # fix.ps1 runs in no suite, run.ps1 in the one of a.ps1 and b.ps1.
        Mock Get-PSMutationSuiteDependency { [string[]]@(if (@($Suite)[0] -like '*ab.Tests.ps1') { 'tests/run.ps1' }) }
        $t = StateTree
        $fix = Join-Path $t.Root 'tests/fix.ps1'; $run = Join-Path $t.Root 'tests/run.ps1'
        foreach ($f in $fix, $run) { Set-Content -LiteralPath $f -Value '1' }
        $r = Join-Path $t.Root 'r.json'
        $first = State $t $r
        @{ incremental = $first.Record; otherFiles = (OtherFilesOf $t); sourceHashes = @{ 'src/a.ps1' = ''; 'src/b.ps1' = ''; 'src/c.ps1' = '' }
            mutants = @((Row 'src/a.ps1' 1), (Row 'src/a.ps1' 2), (Row 'src/b.ps1' 1), (Row 'src/c.ps1' 1)) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $r
        Set-Content -LiteralPath $run -Value '2'
        @((State $t $r).Reused | ForEach-Object { $_.File }) | Should-BeCollection @('src/c.ps1')
        Set-Content -LiteralPath $run -Value '1'
        Set-Content -LiteralPath $fix -Value '2'
        $after = State $t $r
        @($after.Reused).Count | Should-Be 0
        $after.Lines[0].Text | Should-BeLikeString '*are changed: tests/fix.ps1. Evaluating*'
    }

    It 'goes on when the tests removed a script from the sandbox' {
        Mock Get-PSMutationSuiteDependency { $script:askedFor = $Source; [string[]]@() }
        $t = StateTree
        $before = OtherFilesOf $t
        Remove-Item -LiteralPath (Join-Path $t.Root 'src/helper.ps1')
        @((State $t (Join-Path $t.Root 'none.json') -OtherFiles $before).Candidates).Count | Should-Be 4
        $script:askedFor | Should-BeCollection @('src/a.ps1', 'src/b.ps1', 'src/c.ps1')
    }

    It 'evaluates again when a test file in a folder that tests names was <What>' -ForEach @(
        @{ What = 'edited'; Change = { param($Folder) Set-Content -LiteralPath (Join-Path $Folder 'deep/a.Tests.ps1') -Value 'no assertion left' } }
        @{ What = 'added'; Change = { param($Folder) Set-Content -LiteralPath (Join-Path $Folder 'new.Tests.ps1') -Value 'x' } }
        @{ What = 'removed'; Change = { param($Folder) Remove-Item -LiteralPath (Join-Path $Folder 'b.Tests.ps1') } }
    ) {
        # A folder has no content of its own, so as one file its part of the key is always the same.
        Mock Get-PSMutationSuiteDependency { [string[]]@() }
        $root = NewTree @{ 'src/a.ps1' = 'a'; 'tests/deep/a.Tests.ps1' = 'a'; 'tests/b.Tests.ps1' = 'b' }
        $a = Join-Path $root 'src/a.ps1'; $folder = Join-Path $root 'tests'
        $tree = [pscustomobject]@{ Root = $root; Cands = @((Cand $a 1)); Plan = $null }
        $plan = { WithFiles @{ Mutate = @($a); TestsByFile = @{ $a = @($folder) }; AllTests = @($folder) } }
        $tree.Plan = & $plan
        $r = Join-Path $root 'r.json'
        @{ incremental = (State $tree $r).Record; otherFiles = (OtherFilesOf $tree); sourceHashes = @{ 'src/a.ps1' = '' }; mutants = @((Row 'src/a.ps1' 1)) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $r
        @((State $tree $r).Reused).Count | Should-Be 1
        & $Change $folder
        $tree.Plan = & $plan
        @((State $tree $r).Candidates).Count | Should-Be 1
    }

    It 're-runs a file whose key matches but whose candidates no longer match its rows' {
        Mock Get-PSMutationSuiteDependency { [string[]]@() }
        $t = StateTree
        $r = Join-Path $t.Root 'r.json'
        Recorded $t $r
        $t.Cands[3].Description = 'another mutant now'
        $s = State $t $r
        @($s.Candidates | ForEach-Object { Split-Path $_.File -Leaf }) | Should-BeCollection @('c.ps1')
        @($s.Reused).Count | Should-Be 3
    }

    It 'evaluates and records everything when there is nothing to reuse, and says why' {
        Mock Get-PSMutationSuiteDependency { [string[]]@() }
        $t = StateTree
        $s = State $t (Join-Path $t.Root 'none.json')
        @($s.Candidates).Count | Should-Be 4
        @($s.Record.files.Keys) | Should-BeCollection @('src/a.ps1', 'src/b.ps1', 'src/c.ps1')
        $s.Lines[0].Text | Should-Be '  INCREMENTAL: nothing reused from none.json, because there is no previous report there. Evaluating all 4 mutant(s), and recording what the next run needs.'
    }
}

Describe 'Join-PSMutationIncrementalRow' {
    It 'gives this run''s rows unchanged when nothing was reused' {
        $rows = @((Row 'src/a.ps1' 2), (Row 'src/a.ps1' 1))
        $out = Join-PSMutationIncrementalRow -Candidates @() -Reused @() -Results $rows -SandboxRoot '/s'
        [object]::ReferenceEquals($out[0], $rows[0]) | Should-BeTrue
        $out.Count | Should-Be 2
    }

    It 'puts reused and evaluated rows back in candidate order' {
        $root = [System.IO.Path]::GetTempPath()
        $cands = @((Cand (Join-Path $root 'src/a.ps1') 1), (Cand (Join-Path $root 'src/b.ps1') 1), (Cand (Join-Path $root 'src/a.ps1') 2))
        $out = Join-PSMutationIncrementalRow -Candidates $cands -Reused @((Row 'src/b.ps1' 1)) `
            -Results @((Row 'src/a.ps1' 2), (Row 'src/a.ps1' 1)) -SandboxRoot $root
        @($out | ForEach-Object { "$($_.File)|$($_.Id)" }) | Should-BeCollection @('src/a.ps1|1', 'src/b.ps1|1', 'src/a.ps1|2')
    }
}

Describe 'Get-PSMutationSuiteDependency' {
    AfterAll { Close-PSMutationWarmRunspacePool }

    It 'names the source files the suite ran, and none it only loaded or never touched, and not its own tests' {
        # unused.ps1 is dot-sourced, which only DEFINES its function: Pester counts no command for a
        # definition, so a file nothing from runs is not a dependency. Nor is one nothing loads.
        $root = NewTree @{
            'src/a.ps1'         = 'function Get-A { Get-H }'
            'src/helper.ps1'    = 'function Get-H { 1 }'
            'src/unused.ps1'    = 'function Get-U { 2 }'
            'src/never.ps1'     = 'function Get-N { 3 }'
            'tests/a.Tests.ps1' = 'BeforeAll { . "$PSScriptRoot/../src/helper.ps1"; . "$PSScriptRoot/../src/a.ps1"; . "$PSScriptRoot/../src/unused.ps1" }; Describe ''a'' { It ''runs'' { Get-A | Should-Be 1 } }'
        }
        $suite = @((Join-Path $root 'tests/a.Tests.ps1'))
        $source = [string[]](Get-PSMutationOtherFileHash -SandboxRoot $root -Exclude $suite).file
        Get-PSMutationSuiteDependency -Suite $suite -Source $source -SandboxRoot $root | Should-BeCollection @('src/a.ps1', 'src/helper.ps1')
    }

    It 'measures a test file with [ ] in its name, and not the one its wildcard would match' {
        # Read as a wildcard, a[1] is a1: the wrong file is measured, or none.
        $root = NewTree @{
            'src/a.ps1'            = 'function Get-A { 1 }'
            'src/b.ps1'            = 'function Get-B { 2 }'
            'tests/a[1].Tests.ps1' = 'BeforeAll { . "$PSScriptRoot/../src/a.ps1" }; Describe ''a'' { It ''runs'' { Get-A | Should-Be 1 } }'
            'tests/a1.Tests.ps1'   = 'BeforeAll { . "$PSScriptRoot/../src/b.ps1" }; Describe ''b'' { It ''runs'' { Get-B | Should-Be 2 } }'
        }
        Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/a[1].Tests.ps1')) -Source @('src/a.ps1', 'src/b.ps1') -SandboxRoot $root |
            Should-BeCollection @('src/a.ps1')
    }

    It 'measures a source file with [ ] in its name too' {
        # Read as a wildcard its breakpoints are never hit, and a change to it would reuse an old verdict.
        $root = NewTree @{
            'src/h[1].ps1'      = 'function Get-H { 1 }'
            'src/n[1].ps1'      = 'function Get-N { 3 }'
            'src/a.ps1'         = 'function Get-A { Get-H }'
            'tests/a.Tests.ps1' = 'BeforeAll { foreach ($f in ''h[1]'', ''n[1]'', ''a'') { . "$PSScriptRoot/../src/$f.ps1" } }; Describe ''a'' { It ''runs'' { Get-A | Should-Be 1 } }'
        }
        Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/a.Tests.ps1')) -Source @('src/a.ps1', 'src/h[1].ps1', 'src/n[1].ps1') -SandboxRoot $root |
            Should-BeCollection @('src/a.ps1', 'src/h[1].ps1')
    }

    It 'measures the suite where it cannot see a variable of this module' {
        # A mutant's run finds no $Source and calls the helper. Measured where one is set, the suite takes the
        # other branch, the helper is not in the key, and a changed helper leaves an old verdict standing.
        $root = NewTree @{
            'src/a.ps1'         = 'function Get-A { if ($Source) { 1 } else { Get-H } }'
            'src/helper.ps1'    = 'function Get-H { 1 }'
            'tests/a.Tests.ps1' = 'BeforeAll { . "$PSScriptRoot/../src/helper.ps1"; . "$PSScriptRoot/../src/a.ps1" }; Describe ''a'' { It ''runs'' { Get-A | Should-Be 1 } }'
        }
        Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/a.Tests.ps1')) -Source @('src/a.ps1', 'src/helper.ps1') -SandboxRoot $root |
            Should-BeCollection @('src/a.ps1', 'src/helper.ps1')
    }

    It 'gives each file once, sorted, whatever order they ran in' {
        $root = [System.IO.Path]::GetTempPath()
        Mock Get-PSMutationExecutedFile { foreach ($n in 'c', 'a', 'c', 'b') { Join-Path $SandboxRoot "src/$n.ps1" } }
        Get-PSMutationSuiteDependency -Suite @((Join-Path $root 't.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root |
            Should-BeCollection @('src/a.ps1', 'src/b.ps1', 'src/c.ps1')
        # Two files on Linux.
        Mock Get-PSMutationExecutedFile { foreach ($n in 'a', 'A') { Join-Path $SandboxRoot "src/$n.ps1" } }
        @(Get-PSMutationSuiteDependency -Suite @((Join-Path $root 't.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root).Count | Should-Be 2
    }

    It 'runs nothing when there is no source to measure' {
        Mock Get-PSMutationExecutedFile { throw 'must not run' }
        @(Get-PSMutationSuiteDependency -Suite @('t.Tests.ps1') -Source @() -SandboxRoot ([System.IO.Path]::GetTempPath())).Count | Should-Be 0
    }

    It 'throws, naming the suite, when the suite does not pass -- and leaves the caller''s exit code alone (#305)' {
        # A suite that failed part-way may have run fewer files than it does, so its list is not a
        # key anyone may trust. And Pester sets the GLOBAL exit code, which a CI step exits with.
        $root = NewTree @{ 'src/a.ps1' = 'function Get-A { 1 }'; 'tests/f.Tests.ps1' = 'Describe ''f'' { It ''fails'' { 1 | Should-Be 2 } }' }
        $suite = @((Join-Path $root 'tests/f.Tests.ps1'))
        $global:LASTEXITCODE = 7
        try {
            { Get-PSMutationSuiteDependency -Suite $suite -Source @('src/a.ps1') -SandboxRoot $root } |
                Should-Throw -ExceptionMessage 'could not measure what tests/f.Tests.ps1 runs: *'
            # Every file of a two-file suite, comma-separated.
            $two = @($suite[0], (Join-Path $root 'tests/g.Tests.ps1'))
            Set-Content -LiteralPath $two[1] -Value 'Describe ''g'' { It ''ok'' { 1 | Should-Be 1 } }'
            { Get-PSMutationSuiteDependency -Suite $two -Source @('src/a.ps1') -SandboxRoot $root } |
                Should-Throw -ExceptionMessage 'could not measure what tests/f.Tests.ps1, tests/g.Tests.ps1 runs: *'
            $global:LASTEXITCODE | Should-Be 7
        }
        finally { $global:LASTEXITCODE = 0 }
    }

    It 'throws, naming the path, for a suite Pester cannot find -- the shape #304 hit' {
        # Under -ErrorAction Stop, so an error Pester wrote rather than captured would surface here
        # as itself instead of as the measurement's own message.
        $root = NewTree @{ 'src/a.ps1' = 'function Get-A { 1 }' }
        $global:LASTEXITCODE = 3
        try {
            { Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/gone.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root -ErrorAction Stop } |
                Should-Throw -ExceptionMessage 'could not measure what tests/gone.Tests.ps1 runs: *'
            # And the suite after it is measured, though a worker gives nothing for its next call after a fault.
            Set-Content -LiteralPath (Join-Path $root 'ok.Tests.ps1') -Value 'BeforeAll { . "$PSScriptRoot/src/a.ps1" }; Describe ''a'' { It ''ok'' { Get-A | Should-Be 1 } }'
            Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'ok.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root | Should-Be 'src/a.ps1'
            $global:LASTEXITCODE | Should-Be 3
        }
        finally { $global:LASTEXITCODE = 0 }
    }

    It 'measures a passing suite whose tests provoke errors on purpose' {
        # The regression #306's first CI run found: a Should-Throw writes an error, and treating
        # that as a failed measurement left every real suite unmeasured.
        $root = NewTree @{
            'src/a.ps1'         = 'function Get-A { param($x) if (-not $x) { throw ''no x'' }; $x }'
            'tests/a.Tests.ps1' = 'BeforeAll { . "$PSScriptRoot/../src/a.ps1" }; Describe ''a'' { It ''throws'' { { Get-A } | Should-Throw -ExceptionMessage ''no x'' }; It ''ok'' { Get-A 1 | Should-Be 1 } }'
        }
        Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/a.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root |
            Should-Be 'src/a.ps1'
    }

    It 'leaves the caller''s exit code alone after a measurement that passed' {
        $root = NewTree @{ 'src/a.ps1' = 'function Get-A { 1 }'; 'tests/a.Tests.ps1' = 'BeforeAll { . "$PSScriptRoot/../src/a.ps1" }; Describe ''a'' { It ''ok'' { Get-A | Should-Be 1 } }' }
        $global:LASTEXITCODE = 5
        try {
            Get-PSMutationSuiteDependency -Suite @((Join-Path $root 'tests/a.Tests.ps1')) -Source @('src/a.ps1') -SandboxRoot $root |
                Should-Be 'src/a.ps1'
            $global:LASTEXITCODE | Should-Be 5
        }
        finally { $global:LASTEXITCODE = 0 }
    }
}
