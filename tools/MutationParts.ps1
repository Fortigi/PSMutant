# How the self-mutation run is divided over the CI machines, for shared/MutationDivision.ps1, and which
# mutants a part may leave out.
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/MutationDivision.ps1')

# How the work is divided. Only the balance depends on this, never what is covered: a file left out
# is in the last part.
$script:PSMutantMutationNamedPart = [ordered]@{
    'pester'                   = @('src/PSMutation.Pester.ps1')
    'runner-incremental'       = @('src/PSMutation.Runner.ps1', 'src/PSMutation.Incremental.ps1')
    'preparation-recheck'      = @('src/PSMutation.Preparation.ps1', 'src/PSMutation.Recheck.ps1')
    'config-operators-sandbox' = @('src/PSMutation.Config.ps1', 'src/PSMutation.Operators.ps1', 'src/PSMutation.Sandbox.ps1')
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
