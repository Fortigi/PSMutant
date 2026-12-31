# Dividing the self-mutation run over several machines. The failure every test here is about is the
# same one: source that no part mutates, while all of them pass.

BeforeAll {
    $script:repo = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repo 'tools/MutationParts.ps1')
    . (Join-Path $script:repo 'tools/GateDecisions.ps1')
    $script:base = Get-Content -LiteralPath (Join-Path $script:repo 'psmutant.self.config.json') -Raw | ConvertFrom-Json
}

Describe 'Get-GateMutationPart' {
    It 'puts every file of the self config in exactly one part' {
        # In none, its mutants never run; in two, they run twice.
        $files = @(Get-GateMutationPart -Mutate @($script:base.mutate) -NamedPart $script:PSMutantMutationNamedPart | ForEach-Object { $_.File })
        (@($files | Sort-Object) -join "`n") | Should-Be (@($script:base.mutate | Sort-Object) -join "`n")
    }

    It 'puts a file nobody named in the last part' {
        # What a new source file is until somebody rebalances: it must be mutated without anyone
        # remembering this list.
        $p = @(Get-GateMutationPart -Mutate 'big', 'one', 'two', 'new' -NamedPart ([ordered]@{ alone = @('big'); pair = @('one', 'two') }))
        ($p.Name -join ',') | Should-Be 'alone,pair,other-files'
        ($p[0].File -join ',') | Should-Be 'big'
        ($p[1].File -join ',') | Should-Be 'one,two'
        ($p[2].File -join ',') | Should-Be 'new'
    }

    It 'makes no empty part when every file is named' {
        # A mutation config refuses an empty mutate list, so the part would fail over nothing.
        $p = @(Get-GateMutationPart -Mutate 'big' -NamedPart ([ordered]@{ alone = @('big') }))
        ($p.Name -join ',') | Should-Be 'alone'
    }

    It 'refuses a name the self config does not mutate' {
        { Get-GateMutationPart -Mutate 'big', 'new' -NamedPart ([ordered]@{ alone = @('gone') }) } |
            Should-Throw -ExceptionMessage "*names 'gone', which the self config does not mutate*"
    }

    It 'refuses a file named in two parts' {
        { Get-GateMutationPart -Mutate 'big', 'new' -NamedPart ([ordered]@{ alone = @('big'); again = @('big') }) } |
            Should-Throw -ExceptionMessage "*names 'big' twice*"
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

Describe 'Get-GateMutationPartConfig' {
    It 'keeps every declaration of the self config, each in the part that holds its file' {
        # A declaration carried into the wrong part is stale there; one carried nowhere is never judged.
        $kept = foreach ($p in Get-GateMutationPart -Mutate @($script:base.mutate) -NamedPart $script:PSMutantMutationNamedPart) {
            $c = Get-GateMutationPartConfig -BaseConfig $script:base -Part $p -ReportPath 'r.json'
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
        $c = Get-GateMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'part.json'
        ($c.Keys -join ',') | Should-Be 'workers,mutate,reportPath,tests,equivalents'
        $c['workers'] | Should-Be 3
        ($c['mutate'] -join ',') | Should-Be 'a'
        ($c['tests'].Keys -join ',') | Should-Be 'a'
        ($c['tests']['a'] -join ',') | Should-Be 'ta,tb'
        ($c['equivalents'].Keys -join ',') | Should-Be 'a:F:d'
        $c['reportPath'] | Should-Be 'part.json'
    }

    It 'refuses a declaration about a file no part mutates' {
        $b = [pscustomobject]@{ mutate = @('a'); tests = [pscustomobject]@{ a = @('ta') }; equivalents = [pscustomobject]@{ 'gone:F:d' = 'why' } }
        { Get-GateMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'r' } |
            Should-Throw -ExceptionMessage "*'gone:F:d' names no file in mutate*"
    }

    It 'refuses a file without a covering suite' {
        $b = [pscustomobject]@{ mutate = @('a'); tests = [pscustomobject]@{}; equivalents = [pscustomobject]@{} }
        { Get-GateMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'r' } |
            Should-Throw -ExceptionMessage "*maps no covering suite to 'a'*"
    }

    It 'refuses tests for a file no part mutates, as a whole run does' {
        $b = [pscustomobject]@{ mutate = @('a'); tests = [pscustomobject]@{ a = @('ta'); b = @('tb') }; equivalents = [pscustomobject]@{} }
        { Get-GateMutationPartConfig -BaseConfig $b -Part ([pscustomobject]@{ File = @('a') }) -ReportPath 'r' } |
            Should-Throw -ExceptionMessage '*maps tests to files it does not mutate: b.*'
    }
}

Describe 'Get-GateMutationPartFault' {
    It 'accepts a part of a complete run' {
        Should-BeNull -Actual (Get-GateMutationPartFault -Requested 'b' -Of 2 -Name 'a', 'b')
    }

    It 'refuses a run with too few parts or too many, whichever part asks' {
        foreach ($of in 1, 3) {
            Get-GateMutationPartFault -Requested 'b' -Of $of -Name 'a', 'b' | Should-BeLikeString "The workflow runs $of part(s)*there are 2*"
        }
    }

    It 'refuses a part that does not exist' {
        Get-GateMutationPartFault -Requested 'c' -Of 2 -Name 'a', 'b' | Should-BeLikeString "There is no part 'c'*"
    }
}

Describe 'Get-GateSelfMutationFault' {
    BeforeAll {
        function script:RunResult {
            param([int]$ExitCode, [string]$Reason, [int]$Total = 10, [string[]]$Stale = @())
            [pscustomobject]@{ ExitCode = $ExitCode; FailureReason = $Reason; Score = 90.0; Total = $Total; StaleEquivalents = $Stale }
        }
    }

    It 'accepts a run that passed' {
        Should-BeNull -Actual (Get-GateSelfMutationFault -Result (RunResult 0 'None'))
    }

    It 'names the stale declarations rather than blaming the score' {
        Get-GateSelfMutationFault -Result (RunResult 1 'StaleEquivalents' -Stale 'a:F:d') | Should-BeLikeString '*no longer describe this run: a:F:d.*'
    }

    It 'fails a score that does not pass, with its reason' {
        Get-GateSelfMutationFault -Result (RunResult 1 'BelowThreshold') | Should-Be 'Mutation score 90% does not pass (BelowThreshold).'
    }

    It 'fails a run without a mutant, which PSMutant itself passes' {
        Get-GateSelfMutationFault -Result (RunResult 0 'None' -Total 0) | Should-BeLikeString 'The run evaluated no mutants*'
    }
}

Describe 'the parts ci.yml runs' {
    It 'are the parts there are, each once' {
        # Each part compares the counts, which a name written twice in place of another one passes.
        $line = @(Get-Content -LiteralPath (Join-Path $script:repo '.github/workflows/ci.yml') | Where-Object { $_ -match '^\s+part: \[' })
        $line.Count | Should-Be 1
        $names = (($line[0] -replace '^\s+part: \[', '') -replace '\]\s*$', '') -split ',\s*'
        ($names -join ',') | Should-Be (@(Get-GateMutationPart -Mutate @($script:base.mutate) -NamedPart $script:PSMutantMutationNamedPart).Name -join ',')
    }
}
