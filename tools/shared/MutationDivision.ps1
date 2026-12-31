# Dividing the self-mutation run over several CI machines.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.
#
# The parts together are the gate, so no source file may be in none of them: every part would pass and
# nobody would have looked at it. The files that nobody named are therefore a part of their own. A file is
# never cut in pieces and never in two parts, and a declaration about a file in no part is refused.

function Get-GateMutationPart {
    <#
    .SYNOPSIS
        Every part of the self-mutation run: its name and the files it mutates.
    .PARAMETER Mutate
        The self config's whole mutate list.
    .OUTPUTS
        [pscustomobject] per part: Name, File.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Mutate,
        # Part name -> its files.
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$NamedPart
    )
    $named = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($name in $NamedPart.Keys) {
        foreach ($f in $NamedPart[$name]) {
            if ($f -notin $Mutate) { throw "The division of the self-mutation run names '$f', which the self config does not mutate. Correct the name, or take it out." }
            if (-not $named.Add($f)) { throw "The division of the self-mutation run names '$f' twice, so its mutants would run twice. Leave it in one part." }
        }
        [pscustomobject]@{ Name = $name; File = [string[]]$NamedPart[$name] }
    }
    $rest = [string[]]@($Mutate | Where-Object { -not $named.Contains($_) })
    # A part with nothing in it has nothing to run, and a mutation config refuses an empty list.
    if ($rest.Count -gt 0) { [pscustomobject]@{ Name = 'other-files'; File = $rest } }
}

function Get-GateMutationPartConfig {
    # The self config narrowed to one part's files, with every other setting unchanged. Its comments and
    # its $schema key stay behind.
    #
    # Whether the config may be divided is the caller's question. With coveredLinesOnly on, a part leaves
    # out what only another part's tests reach, so the caller refuses that or looks at what was left out.
    #
    # Everything not narrowed is copied, rather than a list of keys worth copying: a setting added
    # to the self config later then applies to the parts too, instead of being dropped in silence.
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        # The self config, parsed from JSON.
        [Parameter(Mandatory)] $BaseConfig,
        # One object from Get-GateMutationPart.
        [Parameter(Mandatory)] $Part,
        [Parameter(Mandatory)] [string]$ReportPath
    )
    $equivalents = [ordered]@{}
    foreach ($d in $BaseConfig.equivalents.PSObject.Properties) {
        # The whole "file:" prefix, because the rest of a key may hold colons too.
        $owner = @($BaseConfig.mutate | Where-Object { $d.Name.StartsWith("${_}:") })
        if ($owner.Count -eq 0) { throw "The equivalence declaration '$($d.Name)' names no file in mutate, so no part of the run would judge it." }
        if ($owner[0] -in $Part.File) { $equivalents[$d.Name] = $d.Value }
    }
    # Left under `tests` and taken out of `mutate`, a file is in no part. A whole run refuses it too.
    $stray = @($BaseConfig.tests.PSObject.Properties.Name | Where-Object { $_ -notin $BaseConfig.mutate })
    if ($stray) { throw "The self config maps tests to files it does not mutate: $($stray -join ', '). No part of the run would mutate them." }
    $tests = [ordered]@{}
    foreach ($f in $Part.File) {
        $entry = $BaseConfig.tests.PSObject.Properties[$f]
        if ($null -eq $entry) { throw "The self config maps no covering suite to '$f'." }
        $tests[$f] = [string[]]@($entry.Value)
    }
    $out = [ordered]@{}
    foreach ($p in $BaseConfig.PSObject.Properties) {
        # Comments argue about the whole config, and $schema is relative to where that file is.
        if ($p.Name -notmatch '^[_$]') { $out[$p.Name] = $p.Value }
    }
    $out['mutate'] = [string[]]$Part.File
    $out['tests'] = $tests
    $out['equivalents'] = $equivalents
    $out['reportPath'] = $ReportPath
    return $out
}
