# Waits until CI has passed for one commit, and throws when it did not. publish.yml runs this before
# anything leaves the machine: a gallery version cannot be withdrawn.
#
# The decision is Get-GateCiRunVerdict in shared/CiJobs.ps1, with tests. This script asks GitHub and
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

# The checks a merge needs.
$check = 'test'
$clock = [System.Diagnostics.Stopwatch]::StartNew()
while ($true) {
    $ci = Read-GateCiState -ActionsPath "repos/$Repository/actions" -Commit $Commit
    $verdict = Get-GateCiRunVerdict -Commit $Commit -Run $ci.Run -TestConclusion $ci.Job -Check $check -WaitedMinutes $clock.Elapsed.TotalMinutes -LimitMinutes $LimitMinutes
    if ($verdict.State -eq 'refused') { throw "$($verdict.Message) Not publishing $Commit." }
    Write-Output "${Commit}: $($verdict.Message)"
    if ($verdict.State -eq 'passed') { return }
    Start-Sleep -Seconds $PollSeconds
}
