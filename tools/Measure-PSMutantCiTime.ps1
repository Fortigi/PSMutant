# How long this CI run took, with a warning above the limit. The last job of ci.yml runs it.
#
# It never fails. Time says nothing about whether a change is right, and `test` is the check a merge and
# a release wait for: a slow machine or a missing answer from GitHub may not hold those up.
[CmdletBinding()]
param(
    [string]$Repository = $env:GITHUB_REPOSITORY,
    [string]$RunId = $env:GITHUB_RUN_ID,
    [int]$Attempt = $env:GITHUB_RUN_ATTEMPT
)
$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')

# A second attempt keeps the times of the jobs it did not repeat, so the hours in between would count.
if ($Attempt -gt 1) { Write-Output 'Not measured: this is a repeat of an earlier run.'; return }
try {
    $answer = gh api "repos/$Repository/actions/runs/$RunId/jobs?per_page=100"
    if ($LASTEXITCODE -ne 0) { throw "gh api ended with exit code $LASTEXITCODE" }
    Write-Output (Get-PSMutantCiTimeNote -Job @(($answer | ConvertFrom-Json).jobs))
}
catch { Write-Output "::warning title=CI time::The time of this run could not be measured: $($_.Exception.Message)" }
# The exit code of a failed gh is otherwise the step's own.
$global:LASTEXITCODE = 0
