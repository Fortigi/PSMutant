# The last job of ci.yml: green only when every other job was. The branch ruleset and publish.yml read
# this job's check and no other, so whatever it lets through is merged and shipped.
#
# It reads ci.yml as well as the results. The unit tests hold the same rules, but they run inside
# a job, and an edit that hides that job's failure would hide theirs with it.
[CmdletBinding()]
param(
    # GitHub's `needs` context as JSON: one entry per job, each with its result.
    [AllowEmptyString()] [string]$NeedsJson = $env:NEEDS,
    [string]$WorkflowFile = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows/ci.yml')
)
$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')

$result = @{}
if ($NeedsJson) {
    $needs = $NeedsJson | ConvertFrom-Json -AsHashtable
    foreach ($job in $needs.Keys) { $result[$job] = [string]$needs[$job].result }
}
foreach ($job in $result.Keys | Sort-Object) { Write-Output "${job}: $($result[$job])" }

$line = @(Get-Content -LiteralPath $WorkflowFile)
$faults = @(Get-GateJobResultFault -Result $result) + @(Get-GateUngatedJobFault -Line $line) +
@(Get-PSMutantSwallowedFailureFault -Line $line) + @(Get-GateStepConditionFault -Line $line -Allowed $script:PSMutantStepCondition -ListName '$script:PSMutantStepCondition in tools/GateDecisions.ps1') +
@(Get-PSMutantMissingCheckFault -Line $line) + @(Get-PSMutantStepCommandFault -Line $line)
if ($faults) { throw ($faults -join [Environment]::NewLine) }
Write-Output 'Every job succeeded.'
