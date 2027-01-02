# The divided self-mutation run against a whole run, over one small project: the parts must find the
# same mutants with the same verdicts, and fail wherever a whole run fails.
#
# The project carries the file names tools/MutationParts.ps1 divides by, so the real division and the
# real script are what runs. Each run is a process of its own, as each CI machine is.

BeforeAll {
    $script:repo = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repo 'tools/MutationParts.ps1')
    $script:partNames = @('pester', 'runner-incremental', 'preparation-recheck', 'config-operators-sandbox', 'other-files')
    $script:work = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-parts-$([guid]::NewGuid().ToString('N'))"

    function Write-PartProject {
        # A project whose every mutant is killed, or excused, by its own covering tests.
        param([string]$Name, [hashtable]$Change = @{})
        $files = @{
            # Get-Size: a condition over three lines. Get-Label: a default no command spans, which
            # every run leaves out. Get-Twin: two mutants with one description.
            'src/PSMutation.Runner.ps1' = @'
function Get-Size {
    param([int]$N)
    if ($N -gt 1 -and
        $N -lt 9 -and
        $N -ne 5) { return 'mid' }
    return 'other'
}
function Get-Label {
    param(
        [int]$Pad = 2
    )
    return 'x'.PadLeft($Pad)
}
function Get-Twin {
    param([bool]$First)
    if ($First) { return $true }
    return $true
}
'@
            'tests/Runner.Tests.ps1'    = @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PSMutation.Runner.ps1') }
Describe 'Runner' {
    It 'sizes <n> as <want>' -ForEach @(
        @{ n = 1; want = 'other' }, @{ n = 2; want = 'mid' }, @{ n = 5; want = 'other' }
        @{ n = 8; want = 'mid' }, @{ n = 9; want = 'other' }
    ) { Get-Size $n | Should -Be $want }
    It 'pads' { Get-Label | Should -Be ' x' }
    It 'is true either way' { Get-Twin $true | Should -Be $true; Get-Twin $false | Should -Be $true }
}
'@
            'src/PSMutation.Incremental.ps1' = "function Get-On { return `$true }`n"
            'src/PSMutation.Preparation.ps1' = "function Get-Yes { return `$true }`n"
            'src/PSMutation.Recheck.ps1'   = "function Get-No { return `$false }`n"
            'src/PSMutation.Sandbox.ps1'   = "function Get-Safe { return `$true }`n"
            'src/PSMutation.Pester.ps1'    = "function Get-Low { return `$false }`n"
            'src/PSMutation.Report.ps1'    = "function Get-Flag { return `$true }`n"
            'src/PSMutation.Config.ps1'    = "function Get-Off { return `$false }`n"
            'src/PSMutation.Operators.ps1' = "function Test-Same { param(`$A, `$B) return `$A -eq `$B }`n"
            'src/Other.ps1'                = "function Test-Big { param(`$N) return `$N -ge 10 }`n"
            # A suite of its own, because the runner's part mutates its file too, and would otherwise
            # load the tests that run Get-Twin in the project Elsewhere.
            'tests/Incremental.Tests.ps1'  = @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/PSMutation.Incremental.ps1') }
Describe 'Incremental' { It 'is on' { Get-On | Should -Be $true } }
'@
            'tests/Rest.Tests.ps1'         = @'
BeforeAll { foreach ($f in 'PSMutation.Runner', 'PSMutation.Preparation', 'PSMutation.Recheck', 'PSMutation.Sandbox', 'PSMutation.Report', 'PSMutation.Pester', 'PSMutation.Config', 'PSMutation.Operators', 'Other') { . (Join-Path (Split-Path -Parent $PSScriptRoot) "src/$f.ps1") } }
Describe 'Rest' {
    It 'answers' { Get-Yes | Should -Be $true; Get-No | Should -Be $false; Get-Safe | Should -Be $true }
    It 'flags' { Get-Off | Should -Be $false; Get-Flag | Should -Be $true; Get-Low | Should -Be $false }
    It 'compares' { Test-Same 1 1 | Should -Be $true; Test-Same 1 2 | Should -Be $false }
    It 'is big from 10' { Test-Big 9 | Should -Be $false; Test-Big 10 | Should -Be $true; Test-Big 11 | Should -Be $true }
}
'@
        }
        $config = [ordered]@{
            sandboxSubtrees  = @('src', 'tests')
            mutate           = @($files.Keys | Where-Object { $_ -like 'src/*' } | Sort-Object)
            tests            = [ordered]@{ 'src/PSMutation.Runner.ps1' = @('tests/Runner.Tests.ps1'); 'src/PSMutation.Incremental.ps1' = @('tests/Incremental.Tests.ps1') }
            equivalents      = [ordered]@{}
            coveredLinesOnly = $true
            operators        = @('BinaryOperator', 'BooleanLiteral', 'NumberLiteral')
            thresholds       = @{ high = 100; low = 100; break = 100 }
            workers          = 1
            reportPath       = 'reports/whole.json'
        }
        foreach ($f in $config.mutate) { if (-not $config.tests.Contains($f)) { $config.tests[$f] = @('tests/Rest.Tests.ps1') } }
        foreach ($k in $Change.Keys) {
            if ($k -eq 'equivalents') { $config.equivalents = $Change[$k] } else { $files[$k] = & $Change[$k] $files[$k] }
        }
        $root = Join-Path $script:work $Name
        foreach ($f in $files.Keys) {
            $path = Join-Path $root $f
            [System.IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
            Set-Content -LiteralPath $path -Value $files[$f] -Encoding utf8
        }
        $config | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $root 'psmutant.self.config.json') -Encoding utf8
        return $root
    }
}

AfterAll { Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Invoke-PSMutantMutationPart.ps1 beside a whole run' {
    BeforeAll {
        $script:project = @{
            Good      = Write-PartProject -Name 'good'
            # Both `$true -> $false` of Get-Twin survive, and one declaration speaks for the two.
            Ambiguous = Write-PartProject -Name 'ambiguous' -Change @{
                'tests/Runner.Tests.ps1' = { param($t) $t.Replace('Get-Twin $true | Should -Be $true; Get-Twin $false | Should -Be $true', '$null = Get-Twin $true; $null = Get-Twin $false') }
                equivalents              = [ordered]@{ 'src/PSMutation.Runner.ps1:Get-Twin:$true -> $false' = 'one argument for two mutants' }
            }
            # Get-Twin runs only in the tests of the other files, which its own part does not load.
            Elsewhere = Write-PartProject -Name 'elsewhere' -Change @{
                'tests/Runner.Tests.ps1' = { param($t) $t -replace "(?m)^.*Get-Twin.*\r?\n", '' }
                'tests/Rest.Tests.ps1'   = { param($t) $t -replace "(?m)^    It 'flags'", "    It 'runs the twin' { Get-Twin `$true; Get-Twin `$false }`n    It 'flags'" }
            }
        }
        $script:run = @{}
        # Only the parts a broken project says something about; each one costs a process.
        $wanted = @{ Good = $script:partNames; Ambiguous = @('runner-incremental', 'other-files'); Elsewhere = @('runner-incremental') }
        $jobs = foreach ($p in $script:project.Keys) {
            foreach ($part in @('whole') + $wanted[$p]) { [pscustomobject]@{ Key = "$p/$part"; Root = $script:project[$p]; Part = $part } }
        }
        $tool = Join-Path $script:repo 'tools/Invoke-PSMutantMutationPart.ps1'
        $module = Join-Path $script:repo 'PSMutant.psd1'
        $exe = (Get-Process -Id $PID).Path
        # The CI variables are cleared in the child, because PSMutant annotates the pull request when
        # they are set, about files that are not in the repository.
        $child = {
            $quiet = '$env:GITHUB_ACTIONS = $null; $env:TF_BUILD = $null; '
            $command = $_.Part -eq 'whole' ?
                "Import-Module '$using:module'; exit (Invoke-PSMutation -ConfigFile '$($_.Root)/psmutant.self.config.json' -SourceRoot '$($_.Root)' -Quiet).ExitCode" :
                "& '$using:tool' -Part $($_.Part) -Of 5 -Root '$($_.Root)'"
            $text = & $using:exe -NoProfile -NonInteractive -Command ($quiet + $command) 2>&1 | Out-String
            [pscustomobject]@{ Key = $_.Key; ExitCode = $LASTEXITCODE; Text = $text }
        }
        foreach ($d in ($jobs | ForEach-Object -ThrottleLimit 4 -Parallel $child)) { $script:run[$d.Key] = $d }
        # The same part once more, now that its report exists: a pull request starts from main's.
        $again = [pscustomobject]@{ Key = 'Good/again'; Root = $script:project.Good; Part = 'other-files' }
        $script:first = Get-Content -LiteralPath (Join-Path $again.Root 'reports/ps-mutation-self-other-files.json') -Raw | ConvertFrom-Json
        $script:run['Good/again'] = $again | ForEach-Object -Parallel $child

        function Get-Verdict {
            # One string per mutant, over one report or several. Duplicates stay: a mutant two parts
            # evaluate must show.
            param([string[]]$Report)
            $rows = foreach ($r in $Report) {
                foreach ($m in (Get-Content -LiteralPath $r -Raw | ConvertFrom-Json).mutants) { "$($m.File)|$($m.Id)|$($m.Line)|$($m.Description)|$($m.Status)" }
            }
            ($rows | Sort-Object) -join "`n"
        }
    }

    It 'finds every mutant of the whole run in the parts, with the same verdict' {
        foreach ($part in @('whole') + $script:partNames) {
            $script:run["Good/$part"].ExitCode | Should-Be 0 -Because "$part of a project without gaps passes: $($script:run["Good/$part"].Text)"
        }
        $reports = Join-Path $script:project.Good 'reports'
        $whole = Get-Verdict (Join-Path $reports 'whole.json')
        # Both sides must hold mutants, or two empty lists would agree.
        $whole | Should-MatchString 'Runner\.ps1\|.*\|5\|.*Killed'
        $whole | Should-MatchString 'Other\.ps1\|.*Killed'
        Get-Verdict @(Get-ChildItem -LiteralPath $reports -Filter 'ps-mutation-self-*.json' | ForEach-Object FullName) | Should-Be $whole
    }

    It 'passes over a mutant no test could reach' {
        # The default in Get-Label, or the check on uncovered mutants would fail every real part.
        $left = @((Get-Content -LiteralPath (Join-Path $script:project.Good 'reports/ps-mutation-self-runner-incremental.json') -Raw | ConvertFrom-Json).uncoveredMutants)
        ($left.Description -join ',') | Should-Be '2 -> 3'
    }

    It 'gives the same verdicts when it starts from an earlier report' {
        $script:run['Good/again'].ExitCode | Should-Be 0 -Because $script:run['Good/again'].Text
        $second = Get-Content -LiteralPath (Join-Path $script:project.Good 'reports/ps-mutation-self-other-files.json') -Raw | ConvertFrom-Json
        # Reuse has to have happened, or this is the first run twice.
        @($second.mutants | Where-Object Reused).Count | Should-Be $script:first.total
        ($second.mutants | ForEach-Object { "$($_.Id) $($_.Status)" }) -join ',' | Should-Be (($script:first.mutants | ForEach-Object { "$($_.Id) $($_.Status)" }) -join ',')
    }

    It 'refuses a declaration that matches two mutants, as a whole run does' {
        $script:run['Ambiguous/whole'].ExitCode | Should-Be 1
        $whole = Get-Content -LiteralPath (Join-Path $script:project.Ambiguous 'reports/whole.json') -Raw | ConvertFrom-Json
        ($whole.staleEquivalents -join ',') | Should-MatchString 'matches 2'
        $script:run['Ambiguous/runner-incremental'].ExitCode | Should-Be 1
        $script:run['Ambiguous/runner-incremental'].Text | Should-MatchString 'Get-Twin'
        $script:run['Ambiguous/runner-incremental'].Text | Should-MatchString 'matches 2'
        $script:run['Ambiguous/other-files'].ExitCode | Should-Be 0 -Because $script:run['Ambiguous/other-files'].Text
    }

    It 'refuses a mutant that only the tests of another file run' {
        $script:run['Elsewhere/whole'].ExitCode | Should-Be 1
        $script:run['Elsewhere/runner-incremental'].ExitCode | Should-Be 1
        $script:run['Elsewhere/runner-incremental'].Text | Should-MatchString '2 mutant\(s\) were left out because'
    }
}
