# One part of PSMutant's self-mutation gate, as one CI machine runs it. Throws when the part does not
# hold. The gate has passed only when EVERY part has; one part alone says nothing about the project.
#
#   ./tools/Invoke-PSMutantMutationPart.ps1 -Part runner-1 -Of 5
#
# To run the whole gate in one go, use the self config itself:
#   Invoke-PSMutation -ConfigFile ./psmutant.self.config.json -SourceRoot .
[CmdletBinding()]
param(
    # A name from Get-PSMutantMutationPart.
    [Parameter(Mandatory)] [string]$Part,
    # How many parts the caller runs. Compared with how many there are, so a workflow that runs
    # fewer fails in every part instead of leaving one out unnoticed.
    [Parameter(Mandatory)] [int]$Of,
    # The project to mutate, holding psmutant.self.config.json. Only the tests name another one:
    # PSMutant itself always comes from beside this script.
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path -LiteralPath $Root).ProviderPath
. (Join-Path -Path $PSScriptRoot -ChildPath 'MutationParts.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')

$base = Get-Content -LiteralPath (Join-Path $repo 'psmutant.self.config.json') -Raw | ConvertFrom-Json
$parts = @(Get-PSMutantMutationPart -Mutate @($base.mutate))
$fault = Get-PSMutantMutationPartFault -Requested $Part -Of $Of -Name @($parts.Name)
if ($fault) { throw $fault }
$mine = $parts | Where-Object { $_.Name -eq $Part }

$config = Get-PSMutantMutationPartConfig -BaseConfig $base -Part $mine -ReportPath "reports/ps-mutation-self-$Part.json"
$configFile = Join-Path ([System.IO.Path]::GetTempPath()) "psmutant-part-$([guid]::NewGuid().ToString('N')).json"
try {
    $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configFile -Encoding utf8
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'PSMutant.psd1') -Force
    # Judged over the files whole, before the run, because a slice cannot see what the other slices
    # hold and what a part's own tests never reach is dropped from its score without a word.
    $whole = Get-PSMutantWholeFileFact -Config (Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json) -Root $repo
    $fault = Get-PSMutantPartDeclarationFault -Fault $whole.DeclarationFault
    if ($fault) { throw $fault }
    $run = @{ ConfigFile = $configFile; SourceRoot = $repo; Quiet = $true }
    if ($mine.SliceCount -gt 1) {
        # A slice is a -ChangedLine run, which refuses -Incremental: its report does not hold every
        # mutant of the file, so nothing may reuse it.
        $lines = @{}
        foreach ($f in $mine.File) {
            $count = @(Get-Content -LiteralPath (Join-Path $repo $f)).Count
            $lines[$f] = Get-PSMutantMutationSliceLine -LineCount $count -Slice $mine.Slice -SliceCount $mine.SliceCount
        }
        $run['ChangedFile'] = $mine.File
        $run['ChangedLine'] = $lines
    }
    # With no earlier report this evaluates every mutant and records what a later run can reuse.
    else { $run['Incremental'] = $true }
    Write-Output "Part $Part, one of ${Of}: $($mine.File -join ', ')"
    $result = Invoke-PSMutation @run
}
finally { Remove-Item -LiteralPath $configFile -Force -ErrorAction SilentlyContinue }

Write-Output "Self mutation score, part ${Part}: $($result.Score)% ($($result.Killed)/$($result.Total))"
$fault = Get-PSMutantSelfMutationFault -Result $result
if ($fault) { throw $fault }
# A run with -ChangedFile writes beside the configured path, under this suffix.
$suffix = $mine.SliceCount -gt 1 ? '.changed' : ''
$report = Get-Content -LiteralPath (Join-Path $repo "reports/ps-mutation-self-$Part$suffix.json") -Raw | ConvertFrom-Json
$fault = Get-PSMutantUncoveredMutantFault -Uncovered @($report.uncoveredMutants) -Unreachable $whole.Unreachable
if ($fault) { throw $fault }
