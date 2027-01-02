# Run the suite in reverse file order, and fail if that changes the answer or if the run leaves
# an environment variable behind.
#
# This project runs its own suite in TWO orders and nothing checked they agree. Invoke-Pester over
# ./tests discovers files alphabetically; the mutation baseline runs the mapped covering suites in
# the order psmutant.self.config.json lists them, which is not alphabetical. Those orders have
# already disagreed here: Output.Tests.ps1 sorts first and its AfterEach cleared an environment
# variable, so Recheck.Tests.ps1 saw the ambient value in config order and the cleared one
# alphabetically. The suite was green locally and red in the gate, and three CI rounds went into
# finding out why. That leak is fixed; nothing would have caught the next one.
#
# Two checks, because they fail on opposite halves of the problem:
#
#   The reversed RUN catches a dependency by its symptom. It is a probe rather than a proof: it
#   exercises one more permutation, not all of them, so a dependency whose two files happen to keep
#   their relative order under reversal survives it.
#
#   The environment COMPARISON catches the cause, and is direction-blind. Anything a file leaves
#   behind is visible to every file after it, so a leak is order-dependence waiting for a reader --
#   and this fires on the file that leaks whether or not anything reads it yet. Reversal alone can
#   miss exactly that, because it moves the reader in front of the leaker as readily as behind it.
#
# It is a committed script rather than a snippet in ci.yml so that running it by hand and running
# it in CI cannot drift, and so a developer can settle "is this mine?" without pushing.
#
# The suite runs in two processes, because in one it takes twice the time. They are divided in another way than the
# unit tests, so that a file which only fails after one from the other process is found there.
#
# Known limit, stated rather than left to be rediscovered: the comparison spans the whole run, so a
# file that leaks and a later file that coincidentally restores cancel out. Per-file granularity
# needs a hook Pester does not offer, and would cost one process per file.
#
# Two other kinds of state were tried and are deliberately NOT compared. Both were measured on this
# suite, and both would have been checks that cannot do their job -- which reads exactly like a
# check that keeps passing:
#
#   The working DIRECTORY. Pester restores it around a run, so a test file that wanders off with
#   Set-Location leaves it back where it started. Verified two ways: a test that changes directory
#   and passes leaves the location unchanged, and a full run of this suite ends where it began. A
#   cwd comparison here could never fire.
#
#   GLOBAL variables. A clean run of this suite already leaves several behind -- d, p, root and
#   LASTEXITCODE, measured. The comparison would fail on a green suite, and the only way to keep it
#   would be an allowlist that grows with the tests it is supposed to be watching. Those three are
#   not read as ambient input by anything today, which is the difference between untidy and broken.
[CmdletBinding()]
param(
    # Measure the coverage of src/ in the same run, and fail below 100%, so that CI needs no run of its own
    # for it. It is the coverage of the reversed order.
    [switch]$WithCoverage
)

$ErrorActionPreference = 'Stop'

# In two processes, as the unit tests. Each throws by its own rules, for its tests, for a file that did not run
# and for an environment that it changed, and the output of both stands above that.
$folder = Join-Path ([System.IO.Path]::GetTempPath()) "psmutant-order-$([System.Guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $folder
try {
    $ask = @{ Reverse = $true }
    if ($WithCoverage) { $ask.CoverageFolder = $folder }
    try { & (Join-Path $PSScriptRoot 'Invoke-PSMutantUnitTest.ps1') @ask }
    catch {
        throw ("$($_.Exception.Message) This is the suite in REVERSE file order. If it passes alphabetically, the " +
            'failure is not in the test that reported it -- it is in what ran before it.')
    }
    Write-Output 'Order independence: the suite passed in reverse, and the environment is unchanged.'
    if ($WithCoverage) {
        & (Join-Path $PSScriptRoot 'Measure-PSMutantCoverage.ps1') -FromFile @(Get-ChildItem -LiteralPath $folder -Filter '*.json' | ForEach-Object FullName)
    }
}
finally { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
