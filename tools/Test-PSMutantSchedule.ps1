# Throws when GitHub has switched off a scheduled workflow of this repository. publish.yml runs this, because a
# workflow that is off cannot say so itself.
#
# The decision is Get-PSMutantScheduleFault in GateDecisions.ps1, with tests. It only reads.
[CmdletBinding()]
param([string]$Repository = $env:GITHUB_REPOSITORY)
$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')

$folder = Join-Path (Split-Path -Parent $PSScriptRoot) '.github/workflows'
$scheduled = @(Get-ChildItem -LiteralPath $folder -Filter '*.yml' -File |
        Where-Object { Select-String -LiteralPath $_.FullName -Pattern '^  schedule:' -Quiet } |
        ForEach-Object { ".github/workflows/$($_.Name)" })
$answer = Read-GateGitHubAnswer -Path "repos/$Repository/actions/workflows?per_page=100"
$fault = Get-PSMutantScheduleFault -Scheduled $scheduled -Workflow ($answer ? $answer.workflows : $null)
if ($fault) { throw $fault }
Write-Output "The scheduled checks are on: $($scheduled -join ', ')."
