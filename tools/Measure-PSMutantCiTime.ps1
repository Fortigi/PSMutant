# How long this CI run took, with a warning above the limit. The last job of ci.yml runs it.
#
# It never fails. Time says nothing about whether a change is right, and `test` is the check a merge and
# a release wait for: a slow machine or a missing answer from GitHub may not hold those up.
[CmdletBinding()]
param(
    [string]$Repository = $env:GITHUB_REPOSITORY,
    [string]$RunId = $env:GITHUB_RUN_ID,
    [int]$Attempt = $env:GITHUB_RUN_ATTEMPT,
    [string]$ApiUrl = $env:GITHUB_API_URL
)
$ErrorActionPreference = 'Stop'

# A second attempt keeps the times of the jobs it did not repeat, so the hours in between would count.
if ($Attempt -gt 1) { Write-Output 'Not measured: this is a repeat of an earlier run.'; return }
try {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')
    $jobs = [System.Collections.Generic.List[object]]::new()
    do {
        # Not with gh, which has no time limit: one that hangs would run into the job's own and fail it.
        $answer = Invoke-RestMethod -Uri "$ApiUrl/repos/$Repository/actions/runs/$RunId/jobs?per_page=100&page=$([math]::Floor($jobs.Count / 100) + 1)" `
            -Headers @{ Authorization = "Bearer $env:GH_TOKEN" } -ConnectionTimeoutSeconds 30 -OperationTimeoutSeconds 30
        foreach ($job in $answer.jobs) { $jobs.Add($job) }
    } while ($answer.jobs -and $jobs.Count -lt $answer.total_count)
    Write-Output (Get-PSMutantCiTimeNote -Job $jobs)
}
catch { Write-Output "::warning title=CI time::The time of this run could not be measured: $($_.Exception.Message)" }
