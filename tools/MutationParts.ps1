<#
.SYNOPSIS
    Dividing the self-mutation run over several CI machines, as functions.

.DESCRIPTION
    Unlike a scoped config, the parts TOGETHER are the gate, so the one thing that must never
    happen is a mutant that belongs to no part: every part would pass and nobody would have looked
    at it. Three choices make that impossible rather than unlikely:

      * The files nobody named form a part of their own, so a new source file is always in one.
      * A part mutates its files whole, and a file named twice is refused, so every mutant is
        evaluated exactly once.
      * An equivalence declaration about a file in no part is refused, because no part would judge it.
#>

# How the work is divided. Only the balance depends on this, never what is covered: a file left out
# is in the last part. The files that take the most time come first, each on a machine of its own.
$script:PSMutantMutationNamedPart = [ordered]@{
    'runner'                  = @('src/PSMutation.Runner.ps1')
    'preparation'             = @('src/PSMutation.Preparation.ps1')
    'pester'                  = @('src/PSMutation.Pester.ps1')
    'report-config-operators' = @('src/PSMutation.Report.ps1', 'src/PSMutation.Config.ps1', 'src/PSMutation.Operators.ps1')
}

function Get-PSMutantMutationPart {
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
        [System.Collections.Specialized.OrderedDictionary]$NamedPart = $script:PSMutantMutationNamedPart
    )
    $named = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($name in $NamedPart.Keys) {
        foreach ($f in $NamedPart[$name]) {
            if ($f -notin $Mutate) { throw "tools/MutationParts.ps1 names '$f', which the self config does not mutate. Correct the name, or take it out." }
            if (-not $named.Add($f)) { throw "tools/MutationParts.ps1 names '$f' twice, so its mutants would run twice. Leave it in one part." }
        }
        [pscustomobject]@{ Name = $name; File = [string[]]$NamedPart[$name] }
    }
    $rest = [string[]]@($Mutate | Where-Object { -not $named.Contains($_) })
    # A part with nothing in it has nothing to run, and a mutation config refuses an empty list.
    if ($rest.Count -gt 0) { [pscustomobject]@{ Name = 'other-files'; File = $rest } }
}

function Get-PSMutantMutationPartConfig {
    <#
    .SYNOPSIS
        The self config narrowed to one part's files, with every other setting unchanged.
    .DESCRIPTION
        Everything not narrowed is copied, rather than a list of keys worth copying: a setting
        added to the self config later then applies to the parts too, instead of being dropped
        without a word.
    #>
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        # The self config, parsed from JSON.
        [Parameter(Mandatory)] $BaseConfig,
        # One object from Get-PSMutantMutationPart.
        [Parameter(Mandatory)] $Part,
        [Parameter(Mandatory)] [string]$ReportPath
    )
    $mutate = @($BaseConfig.mutate)
    $equivalents = [ordered]@{}
    foreach ($d in $BaseConfig.equivalents.PSObject.Properties) {
        # The whole "file:" prefix, because the rest of a key may hold colons too.
        $owner = @($mutate | Where-Object { $d.Name.StartsWith("${_}:") })
        if ($owner.Count -eq 0) { throw "The equivalence declaration '$($d.Name)' names no file in mutate, so no part of the run would judge it." }
        if ($owner[0] -in $Part.File) { $equivalents[$d.Name] = $d.Value }
    }
    # Left under `tests` and taken out of `mutate`, a file is in no part. A whole run refuses it too.
    $stray = @($BaseConfig.tests.PSObject.Properties.Name | Where-Object { $_ -notin $mutate })
    if ($stray) { throw "The self config maps tests to files it does not mutate: $($stray -join ', '). No part of the run would mutate them." }
    $tests = [ordered]@{}
    foreach ($f in $Part.File) {
        $entry = $BaseConfig.tests.PSObject.Properties[$f]
        if ($null -ne $entry) { $tests[$f] = [string[]]@($entry.Value) }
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

function Get-PSMutantUnreachableMutant {
    <#
    .SYNOPSIS
        The mutants of a part's files that stay uncovered even when every command has run, such as a
        param() default. No test can change that, so a run may leave them out. PSMutant must be loaded.
    .DESCRIPTION
        PSMutant's own private functions answer it, so a part is judged by the rules a whole run uses
        rather than by a copy of them that could drift.
    .OUTPUTS
        One row for each such mutant, in the shape of the report's uncoveredMutants.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # The part's config, parsed from JSON.
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [string]$Root
    )
    $module = Get-Module -Name PSMutant
    if ($null -eq $module) { throw 'Import PSMutant before asking about its mutants.' }
    # Script block parameters, because a block run in the module's scope does not see these variables.
    return & $module {
        param($Cfg, $Root)
        # Loads Pester when nothing has yet, by the choice a run itself makes.
        Assert-PSMutationPester
        $files = [string[]]@($Cfg.mutate | ForEach-Object { [System.IO.Path]::GetFullPath((Join-Path $Root $_)) })
        # Every command of the files, as if each had run. Pester's own visitor, because its list of
        # commands is what the coverage of a real run is measured in.
        $commands = foreach ($f in $files) {
            $visitor = [Pester.CoverageLocationVisitor]::new()
            [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null).Visit($visitor)
            foreach ($c in $visitor.CoverageLocations) {
                [pscustomobject]@{
                    File = $f; StartLine = $c.Extent.StartLineNumber; StartColumn = $c.Extent.StartColumnNumber
                    EndLine = $c.Extent.EndLineNumber
                }
            }
        }
        $selection = Select-PSMutationCandidate -MutateFiles $files -Operators (Get-PSMutationOperatorList -Cfg $Cfg) `
            -IgnoreCall (Get-PSMutationIgnoreCall -Cfg $Cfg) -CoveredLinesOnly $true `
            -CoveredLines (Get-PSMutationCoveredLine -Executed @($commands) -Missed @())
        # Assigned first: it hands its list back as one object, and the caller wants the rows.
        $rows = ConvertTo-PSMutationUncoveredRow -Candidates $selection.Uncovered -SandboxRoot $Root
        $rows
    } $Config $Root
}
