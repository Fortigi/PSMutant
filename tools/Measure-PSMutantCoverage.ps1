<#
.SYNOPSIS
    Measure line coverage over src/ and fail when it is below the required figure.

.DESCRIPTION
    The one invocation whose numbers can be trusted here. It is a committed script
    rather than a few lines inside ci.yml precisely so that a developer measuring by
    hand and the gate measuring in CI cannot drift apart -- the previous figures in
    this repo were folklore for exactly that reason.

    UseBreakpoints is the load-bearing setting. Pester 6 switched code coverage to the
    Profiler tracer by default, and a NESTED Pester run -- which tests/EndToEnd.Tests.ps1
    starts for real, because a full Invoke-PSMutation runs the baseline suite -- tears
    that tracer down. Every test file discovered after it then reports almost nothing,
    which looks like a plausible ~20% number for files that are in fact fully covered.
    Breakpoints survive the nested run, so the whole directory measures honestly in one
    pass and no file has to be excluded or exempted.

.PARAMETER Minimum
    Percentage the run must reach. Defaults to 100: this is a testing tool, so its own
    numbers are the product (see CLAUDE.md).

.PARAMETER Configuration
    The Pester run to measure, when it is not the plain one over tests/. Coverage is added to it.
    Invoke-PSMutantUnitTest.ps1 gives a part of the suite here.

.PARAMETER CommandFile
    Write which commands ran to this file and return Pester's result, without a verdict: the run is a
    part of the suite, and its caller judges the tests.

.PARAMETER FromFile
    Run nothing, and judge the coverage of the parts whose files these are, together.

.EXAMPLE
    ./tools/Measure-PSMutantCoverage.ps1
#>
[CmdletBinding()]
param([double]$Minimum = 100, $Configuration, [string]$CommandFile, [string[]]$FromFile)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')
$root = Split-Path -Parent $PSScriptRoot

$failed = 0
if (-not $FromFile) {
    $cfg = $Configuration
    if (-not $cfg) {
        $cfg = New-PesterConfiguration
        $cfg.Run.Path = Join-Path $root 'tests'
    }
    $cfg.Run.PassThru = $true
    $cfg.Output.Verbosity = 'None'
    # The suite is fully on the v6 Should-* commands, so make the classic syntax an error
    # rather than a style note. It cannot reach the fixture test files this repo writes out
    # and runs in child runspaces -- those build their own configuration, and one of them is
    # executed under Pester 5.8.0 by the compatibility guard, where Should-* does not exist.
    $cfg.Should.DisableV5 = $true
    $cfg.CodeCoverage.Enabled = $true
    $cfg.CodeCoverage.UseBreakpoints = $true
    $cfg.CodeCoverage.Path = (Get-ChildItem (Join-Path $root 'src') -Filter *.ps1 -Recurse).FullName
    # Steer the XML out of the working tree -- Pester's default would drop a coverage.xml there on
    # every local run -- and then DELETE IT, which the previous version did not.
    #
    # It used to be "psmutant-coverage-$PID.xml" in shared temp, and nothing removed it. The runner's
    # sweep matches 'psmut-coverage-*.xml', a different prefix, so it could not match this by
    # construction: 56 of them, 4.2 MB, had accumulated on the machine this was found on -- the same
    # shape as the leak that fix was written for, one prefix along.
    #
    # Nothing ever reads the file back: coverage comes from the result object below. So the honest
    # fix is to remove it rather than to teach the sweep a second name, which would leave a file
    # nobody wants living just long enough for somebody else's sweep to find.
    $coverageXml = Join-Path ([System.IO.Path]::GetTempPath()) "psmutant-coverage-$PID-$([System.Guid]::NewGuid().ToString('N')).xml"
    $cfg.CodeCoverage.OutputPath = $coverageXml

    try { $result = Invoke-Pester -Configuration $cfg }
    finally {
        # In a finally, so a failing run cleans up too -- the case that produced the pile, since a
        # coverage gate is most often run when it is about to fail.
        Remove-Item -LiteralPath $coverageXml -Force -ErrorAction SilentlyContinue
    }

    # Pester itself is silent here, so a red log would otherwise only hold a number.
    Get-PSMutantTestFailureLine -Result $result | ForEach-Object { Write-Host "  FAILED $_" -ForegroundColor Red }
    $commands = @(@($result.CodeCoverage.CommandsExecuted) + @($result.CodeCoverage.CommandsMissed) | ForEach-Object {
            [pscustomobject]@{ File = $_.File; Line = $_.Line; Column = $_.StartColumn; EndLine = $_.EndLine; EndColumn = $_.EndColumn; Command = $_.Command; Ran = $_.HitCount -gt 0 }
        })
    if ($CommandFile) {
        ConvertTo-Json -InputObject $commands -Compress | Set-Content -LiteralPath $CommandFile -Encoding utf8
        return $result
    }

    # A file that never RAN is rejected before the percentage is believed, and for a
    # different reason than a red suite: it contributes no failures at all, so the coverage
    # figure is simply measured over less code than the caller asked for.
    $unrun = Get-GateTestRunFault -FailedCount $result.FailedCount `
        -ContainerResult @($result.Containers | ForEach-Object { [string]$_.Result }) `
        -ContainerName @($result.Containers | ForEach-Object { Split-Path $_.Item -Leaf })
    if ($unrun) { throw "$unrun Coverage over a suite that did not fully run means nothing." }
    $failed = $result.FailedCount
}
else { $commands = Join-PSMutantCoverage -Part @($FromFile | ForEach-Object { , @(Get-Content -LiteralPath $_ -Raw | ConvertFrom-Json) }) }

$commands | Group-Object { Split-Path $_.File -Leaf } | Sort-Object Name | ForEach-Object {
    $hit = @($_.Group | Where-Object Ran).Count
    Write-Host ('  {0,-30} {1,4}/{2,-5} {3,6:N1}%' -f $_.Name, $hit, $_.Count, (100 * $hit / $_.Count))
}

$commands | Where-Object { -not $_.Ran } | Sort-Object File, Line | ForEach-Object {
    Write-Host ('  UNCOVERED {0}:{1}  {2}' -f (Split-Path $_.File -Leaf), $_.Line, $_.Command) -ForegroundColor Yellow
}

$percent = Get-PSMutantCoveragePercent -Command $commands
Write-Host ("Coverage: $percent% over $($commands.Count) commands in src/")

# The verdict is a pure function so it can be tested (#27). A red suite is rejected before
# the percentage is believed: lines are still executed on the way to a failure, so a broken
# build could otherwise measure 100%.
$why = Get-PSMutantCoverageFailure -Percent $percent -Minimum $Minimum -FailedTestCount $failed
if ($why) { throw $why }
