# Which expensive gates a pull request pays for.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GateRunPlan {
    <#
    .SYNOPSIS
        Which gates run, and why. Pure.
    .DESCRIPTION
        Only a PULL REQUEST is ever planned. A push to main, a tag and a manual run get every gate, so what
        main is green at stays fully proven and publish.yml's "CI passed for this commit" still means that
        everything ran.

        No change list means everything runs. `git diff` that fails prints nothing and exits 0, and read as
        "nothing changed" that would skip every gate on exactly the run where the tooling broke.

        Cheap gates are not planned at all. Only what costs many minutes is worth a decision that can be
        wrong.
    .OUTPUTS
        One object: Planned, Run with a boolean for each gate, and Reason with one line for each, for the log.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$EventName,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedPath,
        # Gate name -> the changed files it reads, in the order of the log.
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$Read
    )
    $count = @($ChangedPath | Where-Object { $_ }).Count
    $planned = $EventName -eq 'pull_request' -and $count -gt 0
    $why = $EventName -ne 'pull_request' ? "a $EventName run checks everything" : 'no changed files could be read'
    $run = @{}
    $reason = foreach ($gate in $Read.Keys) {
        $files = @($Read[$gate])
        $run[$gate] = -not $planned -or $files.Count -gt 0
        if (-not $planned) { "${gate}: runs -- $why." }
        elseif ($run[$gate]) {
            $more = $files.Count -gt 3 ? " and $($files.Count - 3) more" : ''
            "${gate}: runs -- it reads $(@($files | Select-Object -First 3) -join ', ')$more."
        }
        else { "${gate}: skipped -- none of the $count changed file(s) is something it reads." }
    }
    return [pscustomobject]@{ Planned = $planned; Run = $run; Reason = [string[]]@($reason) }
}
