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
