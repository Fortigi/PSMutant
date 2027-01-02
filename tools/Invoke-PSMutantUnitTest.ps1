<#
.SYNOPSIS
    Run the whole suite, divided over two processes side by side, and throw unless all of it passed.
.DESCRIPTION
    One after another the test files take over ten minutes, and the slow ones mostly wait for processes that
    they start. The division is in Get-PSMutantTestPart, where a test file that nobody named is in the
    second part.

    Side by side the output of the two would mix, so each part is printed in one piece when it has finished.

    The suite runs in one process too, in the reversed order: Test-PSMutantOrderIndependence.ps1.
.PARAMETER Path
    The folder with the test files.
.PARAMETER PesterVersion
    The version to run under. By default the one that .github/pins.env names.
.PARAMETER Part
    Run only this part, in this process. That is how the script starts its two processes.
#>
[CmdletBinding()]
param(
    [string]$Path = (Join-Path (Split-Path -Parent $PSScriptRoot) 'tests'),
    [string]$PesterVersion,
    [string]$Part
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'GateDecisions.ps1')
if (-not $PesterVersion) { $PesterVersion = Get-GatePin -Name 'PESTER_VERSION' -Path (Join-Path (Split-Path -Parent $PSScriptRoot) '.github/pins.env') }

$folder = (Resolve-Path -LiteralPath $Path).ProviderPath
# Also hidden files and subfolders, as Pester does for a folder. What is missed here is left out in silence.
$files = @(Get-ChildItem -LiteralPath $folder -Filter '*.Tests.ps1' -File -Recurse -Force)
$fault = Get-PSMutantHiddenTestFault -File $files
if ($fault) { throw $fault }
$parts = Get-PSMutantTestPart -Name @($files | ForEach-Object { [System.IO.Path]::GetRelativePath($folder, $_.FullName) })

if ($Part) {
    Import-Module Pester -RequiredVersion $PesterVersion -Force
    $cfg = New-PesterConfiguration
    $cfg.Run.Path = @($parts[$Part] | ForEach-Object { Join-Path $folder $_ })
    $cfg.Run.PassThru = $true
    $cfg.Output.Verbosity = 'Detailed'
    # Classic `Should -Be` is an error here: the suite is fully migrated, and this keeps it that way. It
    # does not reach the fixture files the suite writes out.
    $cfg.Should.DisableV5 = $true
    $r = Invoke-Pester -Configuration $cfg
    # FailedCount alone cannot see a test file that does not parse: it adds no tests and no failures.
    $fault = Get-GateTestRunFault -FailedCount $r.FailedCount `
        -ContainerResult @($r.Containers | ForEach-Object { [string]$_.Result }) `
        -ContainerName @($r.Containers | ForEach-Object { Split-Path $_.Item -Leaf })
    if ($fault) { throw $fault }
    Write-Output (Get-PSMutantTestPartMark -Part $Part -FileCount $r.Containers.Count)
    return
}

$script = $PSCommandPath
$pwsh = (Get-Process -Id $PID).Path
$runs = $parts.Keys | ForEach-Object -ThrottleLimit $parts.Count -Parallel {
    $text = & $using:pwsh -NoProfile -NonInteractive -File $using:script -Path $using:folder -PesterVersion $using:PesterVersion -Part $_ 2>&1 |
        ForEach-Object { "$_" }
    [pscustomobject]@{ Part = $_; ExitCode = $LASTEXITCODE; Output = @($text) }
} | ForEach-Object {
    # Printed for the reader, and passed on for the verdict.
    Write-Information "`n===== $($_.Part) =====" -InformationAction Continue
    foreach ($line in $_.Output) { Write-Information $line -InformationAction Continue }
    $_
}
$fault = Get-PSMutantTestPartFault -Part $parts -Run @($runs)
if ($fault) { throw $fault }
Write-Output "The whole suite passed: $(@($parts.Values | ForEach-Object { $_ }).Count) test file(s) in $($parts.Count) processes."
