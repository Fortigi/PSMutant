# Whether a gate, a job or a whole CI run may count as passed.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GateLintFault {
    <#
    .SYNOPSIS
        Why the lint gate should fail, or $null if it should pass.
    .DESCRIPTION
        One finding is enough. No -Severity filter reaches the analyzer: rules are excluded by
        NAME in PSScriptAnalyzerSettings.psd1, each with a reason, so anything still reported is
        a rule somebody decided to keep. A gate needing two would let every lone
        Information-severity finding through.

        A count rather than the findings themselves, because the decision is arithmetic and the
        rendering is the caller's business.
    .OUTPUTS
        [string] the reason, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$FindingCount)
    if ($FindingCount -gt 0) {
        return "$FindingCount PSScriptAnalyzer finding(s) - lint gate failed"
    }
    return $null
}

function Get-GateMutationPartFault {
    # Why one part of the self-mutation run may not start, or $null when it may.
    #
    # A workflow that runs fewer parts than there are would pass with source nobody mutated. No part
    # can see that from its own work, so each compares the counts.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Requested,
        [Parameter(Mandatory)] [int]$Of,
        [Parameter(Mandatory)] [string[]]$Name
    )
    if ($Of -ne $Name.Count) {
        return "The workflow runs $Of part(s) of the self-mutation run and there are $($Name.Count): $($Name -join ', '). A part nobody runs is source nobody checked."
    }
    if ($Requested -notin $Name) { return "There is no part '$Requested' of the self-mutation run. The parts are $($Name -join ', ')." }
    return $null
}

function Get-GateJobResultFault {
    # The jobs that did not succeed. Anything but `success` is a fault: skipped and cancelled prove
    # nothing either, and an empty list is a check that waited for nobody.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable]$Result)
    if ($Result.Count -eq 0) { return [string[]]@('No job results were given, so nothing was checked.') }
    return [string[]]@(foreach ($job in $Result.Keys | Sort-Object) {
            if ($Result[$job] -ne 'success') { "The job '$job' did not succeed: its result is '$($Result[$job])'." }
        })
}

function Get-GateNewestCiRun {
    # The newest run that can prove a commit, or $null. Ids only go up, and a re-run keeps its id.
    # The commit is compared here too: a list GitHub did not filter holds other commits' green runs.
    [OutputType([object])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Run,
        [Parameter(Mandatory)] [string]$Commit
    )
    $newest = $null
    foreach ($r in $Run) {
        if ($r.head_sha -eq $Commit -and $r.event -notlike 'pull_request*' -and ($null -eq $newest -or [long]$r.id -gt [long]$newest.id)) { $newest = $r }
    }
    return $newest
}

function Read-GateGitHubAnswer {
    # One API answer as an object, or $null. gh reports through its exit code, and a failed call must
    # not read as "this commit has no run".
    param([string]$Path)
    $json = gh api $Path
    if ($LASTEXITCODE -ne 0) { return $null }
    return $json | ConvertFrom-Json
}

function Read-GateCiState {
    # The commit's runs, $null when GitHub did not answer, and how the newest run's jobs ended, by name.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        # The API path of the repository's actions: repos/<owner>/<name>/actions.
        [Parameter(Mandatory)] [string]$ActionsPath,
        [Parameter(Mandatory)] [string]$Commit
    )
    $answer = Read-GateGitHubAnswer -Path "$ActionsPath/workflows/ci.yml/runs?head_sha=$Commit&per_page=100"
    if (-not $answer) { return @{ Run = $null; Job = @{} } }
    $run = @($answer.workflow_runs)
    $newest = Get-GateNewestCiRun -Run $run -Commit $Commit
    if ($newest.status -ne 'completed') { return @{ Run = $run; Job = @{} } }
    # The latest attempt only, so a re-run that passed is not judged by the attempt before it.
    $answer = Read-GateGitHubAnswer -Path "$ActionsPath/runs/$($newest.id)/jobs?filter=latest&per_page=100"
    if (-not $answer) { return @{ Run = $null; Job = @{} } }
    $jobs = @{}
    foreach ($j in $answer.jobs) { $jobs[$j.name] = [string]$j.conclusion }
    return @{ Run = $run; Job = $jobs }
}

function Get-GateCiRunVerdict {
    <#
    .SYNOPSIS
        Whether CI proved this commit, so that it may be published. Pure.
    .DESCRIPTION
        Only a run of ci.yml that was not started by a pull request counts. Such a run also reports
        its `test` checks on the branch's own commit, but it tests the merge with main and skips the
        gates the change cannot reach, so it does not prove the commit.

        The newest run decides, because an older one can say something else about the same commit.

        A run cancelled while it waited to start has no `test` jobs at all. It is refused as soon as it
        has ended, and so is a commit without any run: waiting cannot change either.
    .OUTPUTS
        One object: State is 'passed', 'waiting' or 'refused', and Message says why.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # The full id of the commit to publish.
        [Parameter(Mandatory)] [string]$Commit,
        # The runs as GitHub's API returns them: id, head_sha, event, status and conclusion. $null when
        # GitHub did not answer, which says nothing about the commit.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Run,
        # The conclusions of the newest run's `test` jobs, by name. Empty while there are none.
        [hashtable]$TestConclusion = @{},
        [Parameter(Mandatory)] [double]$WaitedMinutes,
        [Parameter(Mandatory)] [double]$LimitMinutes,
        # A run appears seconds after the push that starts it. This leaves room for a slow GitHub.
        [double]$StartMinutes = 5,
        # The checks a merge needs, by name. One missing proves as little as one that failed.
        [Parameter(Mandatory)] [string[]]$Check
    )
    $state = 'waiting'
    $failed = @($Check | Where-Object { $TestConclusion[$_] -ne 'success' } | ForEach-Object { "$_ is '$($TestConclusion[$_])'" })
    $newest = Get-GateNewestCiRun -Run $Run -Commit $Commit
    if ($null -eq $Run) { $message = 'GitHub did not say which CI runs this commit has.' }
    elseif ($null -eq $newest) {
        $message = 'CI has no run for this commit. A pull request''s run does not count.'
        if ($WaitedMinutes -ge $StartMinutes) { $state = 'refused' }
    }
    elseif ($newest.status -ne 'completed') { $message = "CI run $($newest.id) is $($newest.status)." }
    elseif ($newest.conclusion -eq 'success' -and -not $failed) {
        return [pscustomobject]@{ State = 'passed'; Message = "CI run $($newest.id) passed." }
    }
    else {
        $state = 'refused'
        $message = "CI run $($newest.id) did not pass: $((@("the run is '$($newest.conclusion)'") + $failed) -join ', ')."
    }
    if ($state -eq 'waiting' -and $WaitedMinutes -ge $LimitMinutes) {
        $state = 'refused'
        $message = "CI did not pass within $LimitMinutes minutes. $message"
    }
    return [pscustomobject]@{ State = $state; Message = $message }
}

function Get-GateTestRunFault {
    # Why a Pester run must not be treated as green, or $null when it may be. Pure.
    #
    # FailedCount alone is not enough. A test file that fails to parse gives no tests and no failures, so
    # the run says "passed=87 failed=0" while a whole file never ran.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$FailedCount,
        # Container results, one string each: 'Passed', 'Failed', 'Skipped'...
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ContainerResult,
        # Names for the message, aligned with $ContainerResult.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ContainerName
    )
    # Failures first: when a test genuinely fails its container is 'Failed' too, and
    # "3 tests failed" is a better answer than "a file did not run".
    if ($FailedCount -gt 0) { return "$FailedCount test(s) failed." }

    $unrun = @()
    for ($i = 0; $i -lt $ContainerResult.Count; $i++) {
        # Skipped is legitimate -- a container can be filtered out deliberately. Anything
        # else with no failures behind it means the file did not run at all.
        if ($ContainerResult[$i] -ne 'Passed' -and $ContainerResult[$i] -ne 'Skipped') {
            $unrun += $(if ($i -lt $ContainerName.Count) { $ContainerName[$i] } else { "container $i" })
        }
    }
    if ($unrun.Count -gt 0) {
        return ("$($unrun.Count) test file(s) failed without a failing test: " + ($unrun -join ', ') +
            '. Either the file did not load, for example because of a parse error, or something outside its tests failed, such as an AfterAll.')
    }
    return $null
}

function Get-GateSelfMutationFault {
    # Why a self-mutation run fails the gate, or $null when it holds. Pure.
    #
    # Exit code 1 has more than one cause, so the message comes from the reason the run gives. A run
    # without a mutant is a fault here although PSMutant passes a run whose named lines hold none: for a
    # part of the gate it means that the work was divided wrongly, and it would pass every time.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    if ($Result.FailureReason -eq 'StaleEquivalents') {
        return "Equivalence declarations no longer describe this run: $($Result.StaleEquivalents -join '; '). A declaration that stopped matching is inflating the score; delete it or fix the key."
    }
    if ($Result.ExitCode -ne 0) { return "Mutation score $($Result.Score)% does not pass ($($Result.FailureReason))." }
    if ($Result.Total -le 0) { return 'The run evaluated no mutants, so it proved nothing.' }
    return $null
}
