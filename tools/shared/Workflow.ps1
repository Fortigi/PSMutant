# What a workflow could hide: a job that nothing waits for, and a step that is skipped without a word.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function ConvertFrom-GateYamlScalar {
    # The value of one key on one line, as YAML reads it: without the comment behind it, and without
    # quotes around it. Text after a closing quote that is no comment is not YAML, and is left as it is.
    # So is an escape in double quotes, which then matches nothing.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Text)
    $value = $Text.Trim()
    if ($value -match "^'((?:[^']|'')*)'(?:\s+#.*)?$") { return $Matches[1].Replace("''", "'") }
    if ($value -match '^"([^"\\]*)"(?:\s+#.*)?$') { return $Matches[1] }
    return ($value -replace '(^|\s+)#.*$', '')
}

function Get-GateUngatedJobFault {
    <#
    .SYNOPSIS
        The jobs in a workflow that its aggregate check does not wait for.
    .DESCRIPTION
        Branch protection and publish.yml read only the aggregate, so a job missing from its `needs`
        can fail while the merge and the release go through: the workflow is valid and the check is
        green.

        A workflow without the aggregate, or without any other job, is a fault as well. Either way
        there was nothing to compare, and an empty comparison passes. So is a job line this cannot
        read, such as a quoted name: a job it does not see is a job it does not miss.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [string]$Aggregate = 'test'
    )
    $needs = @{}
    $unread = [System.Collections.Generic.List[string]]::new()
    $job = $null
    $inJobs = $false
    $inNeeds = $false
    foreach ($l in $Line) {
        if ($l -match '^\s*(#.*)?$') { continue }
        # A list may go on over the next lines: deeper, or with its dashes under the key itself.
        $inNeeds = $inNeeds -and $l -match '^    (- | )'
        if ($l -match '^\S') { $inJobs = $l -match '^jobs:'; $job = $null }
        elseif ($inJobs -and $l -match '^  ([\w-]+):\s*(#.*)?$') { $job = $Matches[1]; $needs[$job] = @() }
        elseif ($inJobs -and $l -match '^ {1,3}\S') {
            $unread.Add("The line '$($l.Trim())' stands where a job's name does and cannot be read as one, so nothing can say whether '$Aggregate' waits for it. Write it as '  name:'.")
        }
        elseif ($job -and $l -match '^    needs:') { $inNeeds = $true }
        if ($inNeeds) {
            $value = $l -replace '^    needs:', '' -replace '\s#.*$', ''
            $needs[$job] += @([regex]::Matches($value, '[A-Za-z_][\w-]*').Value | Where-Object { $_ })
        }
    }
    if (-not $needs.ContainsKey($Aggregate)) {
        return [string[]]@("No job named '$Aggregate' was found. Branch protection and publish.yml wait for that check, so without it nothing merges and nothing ships.")
    }
    if ($unread.Count -gt 0) { return $unread.ToArray() }
    $others = @($needs.Keys | Where-Object { $_ -ne $Aggregate } | Sort-Object)
    if ($others.Count -eq 0) { return [string[]]@("'$Aggregate' is the only job found, so there was nothing for it to wait for.") }
    return [string[]]@(foreach ($o in $others) {
            if ($o -notin $needs[$Aggregate]) {
                "'$Aggregate' does not wait for the job '$o', so '$o' can fail while the merge and the release go through. Add it to needs."
            }
        })
}

function Get-GateStepConditionFault {
    # The steps that carry a condition nobody decided on. A skipped step leaves its job green, so a
    # misspelled plan output, or an `if:` that keeps the tests off one operating system, shows nowhere.
    #
    # A condition on a job needs no rule: skipped, the job is not `success`, and the last job says so.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        # Step name -> the condition it may have, without the ${{ }} around it.
        [Parameter(Mandatory)] [hashtable]$Allowed,
        # Where that list is, for the message.
        [Parameter(Mandatory)] [string]$ListName
    )
    $step = ''
    return [string[]]@(foreach ($l in $Line) {
            # A new step forgets the last one's name, so an unnamed step cannot borrow its condition.
            if ($l -match '^      -(\s|$)') { $step = '' }
            if ($l -match '^      (?:- |  )name:(.*)$') { $step = ConvertFrom-GateYamlScalar -Text $Matches[1] }
            # Any spelling of the key at a step's own depth, or inside `- { ... }`.
            if ($l -notmatch '^      (?:- |  )\s*(?:\{.*)?["'']?\bif\b["'']?\s*:(.*)$') { continue }
            $if = (ConvertFrom-GateYamlScalar -Text $Matches[1]) -replace '^\$\{\{\s*(.*?)\s*\}\}$', '$1'
            if ($step -eq '' -or $Allowed[$step] -cne $if) {
                "The step '$step' has the condition '$if', which is not the one listed for it. A skipped step leaves its job green. If the condition is right, put it in $ListName."
            }
        })
}
