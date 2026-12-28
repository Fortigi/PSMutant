# Dividing the self-mutation run over several machines. The failure every test here is about is the
# same one: source that no part mutates, while all of them pass.

BeforeAll {
    $script:repo = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repo 'tools/MutationParts.ps1')
    . (Join-Path $script:repo 'tools/GateDecisions.ps1')
    $script:base = Get-Content -LiteralPath (Join-Path $script:repo 'psmutant.self.config.json') -Raw | ConvertFrom-Json
}

Describe 'Get-PSMutantMutationPart' {
    It 'puts every file of the self config in the parts, once for each slice of it' {
        $parts = @(Get-PSMutantMutationPart -Mutate @($script:base.mutate))
        foreach ($f in $script:base.mutate) {
            $holds = @($parts | Where-Object { $f -in $_.File })
            $holds.Count | Should-Be $holds[0].SliceCount -Because "$f must be whole over the parts that hold it"
            (@($holds.Slice | Sort-Object) -join ',') | Should-Be ((0..($holds.Count - 1)) -join ',') -Because "each slice of $f must be a different one"
        }
    }

    It 'puts a file nobody named in the last part' {
        # What a new source file is until somebody rebalances: it must be mutated without anyone
        # remembering this list.
        $p = @(Get-PSMutantMutationPart -Mutate 'big', 'named', 'new' -SlicedFile 'big' -SliceCount 2 -NamedFile 'named')
        ($p.Name -join ',') | Should-Be 'runner-1,runner-2,report-config-operators,other-files'
        ($p[-1].File -join ',') | Should-Be 'new'
        ($p[2].File -join ',') | Should-Be 'named'
    }

    It 'makes no empty part when every file is named' {
        # A mutation config refuses an empty mutate list, so the part would fail over nothing.
        $p = @(Get-PSMutantMutationPart -Mutate 'big', 'named' -SlicedFile 'big' -SliceCount 1 -NamedFile 'named')
        ($p.Name -join ',') | Should-Be 'runner-1,report-config-operators'
    }

    It 'refuses a name the self config does not mutate' {
        { Get-PSMutantMutationPart -Mutate 'big', 'new' -SlicedFile 'big' -NamedFile 'gone' } |
            Should-Throw -ExceptionMessage "*names 'gone', which the self config does not mutate*"
    }
}

Describe 'The files the self config mutates' {
    It 'are all of src, each with its own covering tests' {
        # A new source file nobody adds is accepted by a whole run and by the parts, and never mutated.
        $src = @(Get-ChildItem -LiteralPath (Join-Path $script:repo 'src') -Recurse -File -Include '*.ps1', '*.psm1' |
                ForEach-Object { [System.IO.Path]::GetRelativePath($script:repo, $_.FullName).Replace('\', '/') } | Sort-Object)
        $src.Count | Should-BeGreaterThan 0
        (@($script:base.mutate | Sort-Object) -join "`n") | Should-Be ($src -join "`n")
        (@($script:base.tests.PSObject.Properties.Name | Sort-Object) -join "`n") | Should-Be ($src -join "`n")
    }
}

Describe 'Get-PSMutantMutationSliceLine' {
    It 'gives every line to exactly one slice' {
        # Eight lines over three slices, so the slices cannot all be the same length.
        $all = @(foreach ($i in 0..2) { Get-PSMutantMutationSliceLine -LineCount 8 -Slice $i -SliceCount 3 })
        (@($all | Sort-Object) -join ',') | Should-Be '1,2,3,4,5,6,7,8'
        ((Get-PSMutantMutationSliceLine -LineCount 8 -Slice 0 -SliceCount 3) -join ',') | Should-Be '3,6'
    }
}

Describe 'Get-PSMutantMutationPartConfig' {
    It 'keeps every declaration of the self config, each in the part that holds its file' {
        # A declaration carried into the wrong part is stale there; one carried nowhere is never judged.
        $kept = foreach ($p in Get-PSMutantMutationPart -Mutate @($script:base.mutate)) {
            $c = Get-PSMutantMutationPartConfig -BaseConfig $script:base -Part $p -ReportPath 'r.json'
            foreach ($k in $c['equivalents'].Keys) {
                @($p.File | Where-Object { $k.StartsWith("${_}:") }).Count | Should-Be 1 -Because "$k belongs to a file of $($p.Name)"
                $k
            }
        }
        (@($kept | Sort-Object -Unique) -join "`n") | Should-Be (@($script:base.equivalents.PSObject.Properties.Name | Sort-Object) -join "`n")
    }

    It 'narrows the files and their tests, and copies every other setting' {
        $b = [pscustomobject]@{
            '$schema' = './s.json'; _comment = 'x'; workers = 3; mutate = @('a', 'b'); reportPath = 'all.json'
            tests = [pscustomobject]@{ a = @('ta', 'tb'); b = @('tb') }; equivalents = [pscustomobject]@{ 'a:F:d' = 'why'; 'b:F:d' = 'why' }
        }
        $c = Get-PSMutantMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'part.json'
        ($c.Keys -join ',') | Should-Be 'workers,mutate,reportPath,tests,equivalents'
        $c['workers'] | Should-Be 3
        ($c['mutate'] -join ',') | Should-Be 'a'
        ($c['tests'].Keys -join ',') | Should-Be 'a'
        ($c['tests']['a'] -join ',') | Should-Be 'ta,tb'
        ($c['equivalents'].Keys -join ',') | Should-Be 'a:F:d'
        $c['reportPath'] | Should-Be 'part.json'
    }

    It 'refuses a declaration about a file no part mutates' {
        $b = [pscustomobject]@{ mutate = @('a'); tests = [pscustomobject]@{}; equivalents = [pscustomobject]@{ 'gone:F:d' = 'why' } }
        { Get-PSMutantMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'r' } |
            Should-Throw -ExceptionMessage "*'gone:F:d' names no file in mutate*"
    }

    It 'refuses tests for a file no part mutates, as a whole run does' {
        $b = [pscustomobject]@{ mutate = @('a'); tests = [pscustomobject]@{ a = @('ta'); b = @('tb') }; equivalents = [pscustomobject]@{} }
        { Get-PSMutantMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'r' } |
            Should-Throw -ExceptionMessage '*maps tests to files it does not mutate: b.*'
    }
}

Describe 'Get-PSMutantMutationPartFault' {
    It 'accepts a part of a complete run' {
        Should-BeNull -Actual (Get-PSMutantMutationPartFault -Requested 'b' -Of 2 -Name 'a', 'b')
    }

    It 'refuses a run with too few parts or too many, whichever part asks' {
        foreach ($of in 1, 3) {
            Get-PSMutantMutationPartFault -Requested 'b' -Of $of -Name 'a', 'b' | Should-BeLikeString "The workflow runs $of part(s)*there are 2*"
        }
    }

    It 'refuses a part that does not exist' {
        Get-PSMutantMutationPartFault -Requested 'c' -Of 2 -Name 'a', 'b' | Should-BeLikeString "There is no part 'c'*"
    }
}

Describe 'Get-PSMutantSelfMutationFault' {
    BeforeAll {
        function script:RunResult {
            param([int]$ExitCode, [string]$Reason, [int]$Total = 10, [string[]]$Stale = @())
            [pscustomobject]@{ ExitCode = $ExitCode; FailureReason = $Reason; Score = 90.0; Total = $Total; StaleEquivalents = $Stale }
        }
    }

    It 'accepts a run that passed' {
        Should-BeNull -Actual (Get-PSMutantSelfMutationFault -Result (RunResult 0 'None'))
    }

    It 'names the stale declarations rather than blaming the score' {
        Get-PSMutantSelfMutationFault -Result (RunResult 1 'StaleEquivalents' -Stale 'a:F:d') | Should-BeLikeString '*no longer describe this run: a:F:d.*'
    }

    It 'fails a score that does not pass, with its reason' {
        Get-PSMutantSelfMutationFault -Result (RunResult 1 'BelowThreshold') | Should-Be 'Mutation score 90% does not pass (BelowThreshold).'
    }

    It 'fails a run without a mutant, which PSMutant itself passes' {
        Get-PSMutantSelfMutationFault -Result (RunResult 0 'None' -Total 0) | Should-BeLikeString 'The run evaluated no mutants*'
    }
}

Describe 'the parts ci.yml runs' {
    It 'are the parts there are, each once' {
        # Each part compares the counts, which a name written twice in place of another one passes.
        $line = @(Get-Content -LiteralPath (Join-Path $script:repo '.github/workflows/ci.yml') | Where-Object { $_ -match '^\s+part: \[' })
        $line.Count | Should-Be 1
        $names = (($line[0] -replace '^\s+part: \[', '') -replace '\]\s*$', '') -split ',\s*'
        ($names -join ',') | Should-Be (@(Get-PSMutantMutationPart -Mutate @($script:base.mutate)).Name -join ',')
    }
}
