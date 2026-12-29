# Waits until CI has passed for one commit, and throws when it did not. publish.yml runs this before
# anything leaves the machine: a gallery version cannot be withdrawn.
#
# The decision is Get-PSMutantCiRunVerdict in GateDecisions.ps1, with tests. This script asks GitHub and
# waits. It only reads, so it is safe to run by hand for any commit.
[CmdletBinding()]
param(
    # The full id: GitHub finds no run for a shortened one.
    [Parameter(Mandatory)] [string]$Commit,
    [string]$Repository = $env:GITHUB_REPOSITORY,
    # Tagging straight after a merge is the normal flow, so CI may still have to start. A run takes 15
    # to 90 minutes, most of the difference being the wait for a machine. The job's timeout-minutes in
    # publish.yml has to be longer, or it ends the wait without saying why.
    [double]$LimitMinutes = 120,
    [double]$PollSeconds = 30
)
$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')

function Read-GitHubAnswer {
    # One API answer as an object, or $null. gh reports through its exit code, and a failed call must
    # not read as "this commit has no run".
    param([string]$Path)
    $json = gh api $Path
    if ($LASTEXITCODE -ne 0) { return $null }
    return $json | ConvertFrom-Json
}

function Read-CiState {
    # The commit's runs, $null when GitHub did not answer, and how the newest run's `test` job ended.
    param([string]$ActionsPath, [string]$Commit)
    $answer = Read-GitHubAnswer -Path "$ActionsPath/workflows/ci.yml/runs?head_sha=$Commit&per_page=100"
    if (-not $answer) { return @{ Run = $null; Test = '' } }
    $run = @($answer.workflow_runs)
    $newest = Get-PSMutantNewestCiRun -Run $run -Commit $Commit
    if ($newest.status -ne 'completed') { return @{ Run = $run; Test = '' } }
    # The latest attempt only, so a re-run that passed is not judged by the attempt before it.
    $answer = Read-GitHubAnswer -Path "$ActionsPath/runs/$($newest.id)/jobs?filter=latest&per_page=100"
    if (-not $answer) { return @{ Run = $null; Test = '' } }
    return @{ Run = $run; Test = [string]($answer.jobs | Where-Object name -EQ 'test').conclusion }
}

$clock = [System.Diagnostics.Stopwatch]::StartNew()
while ($true) {
    $ci = Read-CiState -ActionsPath "repos/$Repository/actions" -Commit $Commit
    $verdict = Get-PSMutantCiRunVerdict -Commit $Commit -Run $ci.Run -TestConclusion $ci.Test -WaitedMinutes $clock.Elapsed.TotalMinutes -LimitMinutes $LimitMinutes
    if ($verdict.State -eq 'refused') { throw "$($verdict.Message) Not publishing $Commit." }
    Write-Output "${Commit}: $($verdict.Message)"
    if ($verdict.State -eq 'passed') { return }
    Start-Sleep -Seconds $PollSeconds
}
