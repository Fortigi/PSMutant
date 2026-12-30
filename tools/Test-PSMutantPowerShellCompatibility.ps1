<#
.SYNOPSIS
    Prove PSMutant mutates identically, and passes its own tests, on every supported PowerShell.

.DESCRIPTION
    The manifest declares a PowerShellVersion floor and CI runs whatever the runners ship, which is
    several minors newer. So the number consumers are told had never been executed (#157), and a
    floor nothing runs on is a claim rather than a guarantee -- the same defect the Pester gate
    beside this one closed, from the other side.

    The legs run on WINDOWS, and that is a hosting fact rather than a preference: measured on a
    current Linux image, PowerShell 7.0 dies before running a line ("No usable version of libssl
    was found" -- .NET Core 3.1 needs libssl 1.1, and Fedora 44 offers no compatibility package),
    and starting 7.2 needs an ICU package the image may not carry. The Windows archives are
    self-contained, so the floor legs can only be proven there.

    UNLIKE THE SIBLING'S EQUIVALENT, THIS GATE MUST BRING A PESTER. PSComplexity can assert
    directly because nothing in its src/ calls a Pester API; PSMutant exists to drive Pester, so a
    PowerShell leg cannot avoid choosing a version. It is pinned rather than resolved, because
    resolving by name takes the NEWEST installed: measured, Pester 6.1.0 fails on PowerShell 7.2
    with "Unable to find type [PesterConfiguration]" and works on 7.4, while its own manifest
    claims PowerShellVersion 5.1. Left unpinned, the floor leg would fail for a reason that has
    nothing to do with this module -- which is the accusation the control in the Pester gate exists
    to prevent, arriving here through the choice of dependency instead.

    Each leg runs in a SEPARATE PROCESS, because that is what a different PowerShell is. The script
    re-invokes ITSELF with -Child under the downloaded host rather than passing a here-string, so
    every line each leg runs is parsed, linted and diffable.

    EQUIVALENCE ACROSS HOSTS, not numbers written here. Each leg must reproduce what THIS host
    measured from the same fixture. Hardcoding an expected score would pin the metric a second time
    and would need editing whenever it legitimately changes -- exactly when a compatibility gate
    should keep working. The fixture is built so that one mutant dies and two survive: a run where
    everything comes back Killed is the failure this project exists to prevent, so a leg that
    observes a real kill AND a real survivor is evidence the child runspace, the Pester invocation
    and the classifier all work on that host.

    THEN THIS PROJECT'S OWN TESTS, because that fixture runs only a small part of src/. The tests of the
    module run on some of the versions, and EndToEnd.Tests.ps1, which takes about as long as all others
    together, on the oldest. With -Full they run on every version, and EndToEnd.Tests.ps1 on the newest
    too. The tests of the scripts in tools/ do not run here: those scripts run
    only on the runner's own PowerShell. Every test this host finds has to pass on the other version, so
    one that is skipped or not found there is a fault too. The exception is a test with the tag
    NeedsPowerShell7.4, whose tool cannot do it on an older version.

    That suite needs the estate's Pester 6, which does not load on PowerShell 7.0 to 7.3: it picks its
    .NET 8 build on every PowerShell 7. Its other build, meant for Windows PowerShell, loads on all
    four, so those versions get a copy of the installed Pester with that build in the place of the
    .NET 8 one. The installed copy is never changed. Pester does not promise that this works. It is used
    because an older Pester has none of the assertions the suite is written in.

.PARAMETER Version
    PowerShell versions to prove. Empty means read PS_COMPAT_VERSIONS from the environment or
    .github/pins.env, so running this by hand and running it in CI are the same run.

.PARAMETER RuntimeRoot
    Where downloaded runtimes are kept. Defaults to a stable directory under TEMP, so a second run
    on the same machine downloads nothing.

.PARAMETER Lanes
    How many test files run at the same time, each in a process of its own.

.PARAMETER Full
    Run the test files on every version, and the end-to-end tests on the newest too. For the weekly run.

.PARAMETER FileMinutes
    How long one test file may take before it is stopped and reported.

.EXAMPLE
    ./tools/Test-PSMutantPowerShellCompatibility.ps1
#>
[CmdletBinding()]
param(
    [string[]]$Version,
    [switch]$Child,
    [string]$FixtureRoot,
    [string]$RuntimeRoot,
    [string]$PesterVersion,
    [string]$Expected,
    [int]$Lanes = 4,
    [double]$FileMinutes = 15,
    [switch]$Full,
    # The Pester manifest for this project's own tests. With -Child it means: run those, not the fixture.
    [string]$SuitePester,
    [string[]]$TestFile,
    # Where that child writes the tests that passed, or with -Discover the tests it found.
    [string]$ResultFile,
    [switch]$Discover
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'GateDecisions.ps1')
$repoRoot = Split-Path -Parent $PSScriptRoot

function Get-PSMutantPinnedList {
    # Environment first so a workflow can override, then the pins file, then nothing. Defaulting
    # to some version here would be the failure this gate exists to find: a compatibility claim
    # proven against a number nobody chose.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name, [Parameter(Mandatory)] [string]$RepoRoot)
    $value = [System.Environment]::GetEnvironmentVariable($Name)
    if (-not $value) {
        $pins = Join-Path -Path $RepoRoot -ChildPath '.github/pins.env'
        $value = Get-GatePinValue -Line (Get-Content -LiteralPath $pins) -Name $Name
    }
    return [string[]]@($value -split ' ' | Where-Object { $_ })
}

function Build-PSMutantHostFixture {
    <#
    .SYNOPSIS
        A consumer project with one well-tested function and one barely-tested one.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Root)

    New-Item -ItemType Directory -Path (Join-Path $Root 'src') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $Root 'tests') -Force | Out-Null

    @'
function Get-Sign { param($n) if ($n -gt 0) { return 'pos' } else { return 'neg' } }
function Test-Flag { param($x) if ($x) { return $true } else { return $false } }
'@ | Set-Content (Join-Path $Root 'src/calc.ps1') -Encoding utf8

    @'
BeforeAll { . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src' 'calc.ps1') }
Describe 'Get-Sign' {
    It 'is pos for positive' { Get-Sign 5 | Should -Be 'pos' }
    It 'is neg for non-positive' { Get-Sign (-5) | Should -Be 'neg' }
}
Describe 'Test-Flag' {
    It 'returns something for a truthy input' { { Test-Flag $true } | Should -Not -Throw }
}
'@ | Set-Content (Join-Path $Root 'tests/calc.Tests.ps1') -Encoding utf8

    $configFile = Join-Path $Root 'psmutant.json'
    [ordered]@{
        sandboxSubtrees  = @('src', 'tests')
        mutate           = @('src/calc.ps1')
        tests            = @{ 'src/calc.ps1' = @('tests/calc.Tests.ps1') }
        coveredLinesOnly = $true
        operators        = @('BinaryOperator', 'BooleanLiteral')
        reportPath       = 'reports/compat.json'
    } | ConvertTo-Json -Depth 6 | Set-Content $configFile -Encoding utf8
    return $configFile
}

function Get-PSMutantHostRow {
    <#
    .SYNOPSIS
        One mutation run reduced to a canonical string, for comparing hosts.
    .DESCRIPTION
        Every mutant, sorted, with its verdict -- not just the score. Two hosts can reach the same
        percentage while disagreeing about WHICH mutants died, and that disagreement is precisely
        what a host difference would look like.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result, [Parameter(Mandatory)] [string]$ReportPath)
    $rows = @(
        "score=$($Result.Score) killed=$($Result.Killed) survived=$($Result.Survived) total=$($Result.Total)"
    )
    $doc = Get-Content -LiteralPath $ReportPath -Raw | ConvertFrom-Json
    $rows += @($doc.mutants | ForEach-Object { "$($_.line)|$($_.description)|$($_.status)" } | Sort-Object)
    return ($rows -join [Environment]::NewLine)
}

function Get-PSMutantRuntimeArchive {
    <#
    .SYNOPSIS
        The download URL and archive name for one PowerShell version on this platform.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$PSVersion)
    $name = $IsWindows ? "PowerShell-$PSVersion-win-x64.zip" : "powershell-$PSVersion-linux-x64.tar.gz"
    return @{
        Name = $name
        Uri  = "https://github.com/PowerShell/PowerShell/releases/download/v$PSVersion/$name"
    }
}

function Install-PSMutantRuntime {
    <#
    .SYNOPSIS
        The pwsh path for one version, downloading and unpacking it only if it is not there.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$PSVersion,
        [Parameter(Mandatory)] [string]$Root
    )
    $dir = Join-Path $Root $PSVersion
    # A ternary, not `(if ...)`. An if EXPRESSION is fine on the right of an assignment but not as
    # a command ARGUMENT: PowerShell parses `Join-Path $dir (if ...)` as a call to a command named
    # `if`, and the gate then reports every runtime as un-downloadable.
    $exe = Join-Path $dir ($IsWindows ? 'pwsh.exe' : 'pwsh')
    if (Test-Path -LiteralPath $exe) { return $exe }

    $archive = Get-PSMutantRuntimeArchive -PSVersion $PSVersion
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $file = Join-Path $Root $archive.Name
    # No progress written HERE: this function returns a path, and PSAvoidUsingWriteHost is not
    # excluded in this repo. The caller narrates.
    Invoke-WebRequest -Uri $archive.Uri -OutFile $file -UseBasicParsing
    if ($IsWindows) {
        Expand-Archive -LiteralPath $file -DestinationPath $dir -Force
    }
    else {
        tar -xzf $file -C $dir
        chmod +x $exe
    }
    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "PowerShell $PSVersion unpacked without producing $exe."
    }
    return $exe
}

function Copy-PSMutantPesterForOlderHost {
    <#
    .SYNOPSIS
        A copy of an installed Pester that PowerShell 7.0 to 7.3 can load. Returns its manifest's path.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ModuleBase,
        [Parameter(Mandatory)] [string]$Destination
    )
    Copy-Item -LiteralPath $ModuleBase -Destination $Destination -Recurse
    $build = @{}
    foreach ($name in 'net8.0', 'net462') {
        $build[$name] = Join-Path $Destination "bin/$name/Pester.dll"
        if (-not (Test-Path -LiteralPath $build[$name])) {
            throw "Pester at $ModuleBase has no $name build, so the tests cannot run on PowerShell 7.0 to 7.3 in this way. Look at which builds that version ships."
        }
    }
    Copy-Item -LiteralPath $build['net462'] -Destination $build['net8.0'] -Force
    return (Join-Path $Destination 'Pester.psd1')
}

if ($Child -and $SuitePester) {
    # Test files of this project on one host. Exit 2 says that Pester did not work, exit 1 that a test failed.
    Write-Output "STARTED $($PSVersionTable.PSVersion)"
    try {
        Import-Module $SuitePester -Force
        $cfg = New-PesterConfiguration
    }
    catch {
        Write-Output "Pester did not load: $($_.Exception.Message)"
        exit 2
    }
    $cfg.Run.Path = $TestFile
    $cfg.Run.PassThru = $true
    $cfg.Run.SkipRun = [bool]$Discover
    if (-not $Discover) { $cfg.Filter.ExcludeTag = @(Get-PSMutantHostExcludedTag -Version $PSVersionTable.PSVersion) }
    $cfg.Output.Verbosity = 'None'
    $cfg.Should.DisableV5 = $true
    $result = Invoke-Pester -Configuration $cfg
    $fault = Get-PSMutantTestRunFault -FailedCount $result.FailedCount `
        -ContainerResult @($result.Containers | ForEach-Object { $Discover -and $_.Result -eq 'NotRun' ? 'Skipped' : [string]$_.Result }) `
        -ContainerName @($result.Containers | ForEach-Object { Split-Path $_.Item -Leaf })
    if ($fault) {
        Get-PSMutantTestFailureLine -Result $result
        Write-Output $fault
        exit 1
    }
    $tests = $Discover ? @($result.Tests | Where-Object { -not $_.Skip }) : @($result.Passed)
    # Last, so that the file is there only when the run came to its end. A name can hold a line break.
    Set-Content -LiteralPath $ResultFile -Encoding utf8 -Value @($tests | ForEach-Object {
            $tag = $Discover -and $_.Tag -contains $PSMutantNewerHostTag ? "`t$PSMutantNewerHostTag" : ''
            "$(Split-Path -Leaf $_.ScriptBlock.File)`t$($_.Path -join '.' -replace '\s+', ' ')$tag" })
    exit 0
}

if ($Child) {
    # FIRST, and load-bearing: it is how the caller tells a host that NEVER STARTED from a module
    # that misbehaved. PowerShell 7.0 and 7.1 are built on .NET Core 3.1 and .NET 5 and need
    # libssl 1.1, which a current Linux distribution no longer ships -- they die with "No usable
    # version of libssl was found" before executing a single line of this file, and the process
    # exit code alone is indistinguishable from a real difference. This gate did not have the
    # marker until a leg failed and the report named the wrong culprit.
    Write-Output "STARTED $($PSVersionTable.PSVersion)"

    # ABSENT is a distinct answer from broken, exactly as in the Pester gate.
    if (-not (Get-Module Pester -ListAvailable | Where-Object { $_.Version -eq [version]$PesterVersion })) {
        Write-Output "MISSING: Pester $PesterVersion is not installed where PowerShell $($PSVersionTable.PSVersion) can see it."
        exit 3
    }
    Import-Module Pester -RequiredVersion $PesterVersion -Force
    Import-Module (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'PSMutant.psd1') -Force

    # THE CONTROL, and CI proved it was missing. Before any mutation, run the fixture's OWN suite
    # on this host. Without it, a fixture that does not pass here is indistinguishable from the
    # module misbehaving: the 7.0 leg failed with "Baseline suite is not green" and the gate
    # reported "PSMutant does not behave identically on it", which blamed the wrong code.
    #
    # This is the same control the Pester gate carries, and it was left out here on the assumption
    # that a fixture this small is portable. Observed, on 7.0 only -- 7.1 through 7.5 were
    # identical: `Get-Sign -5` did not return what every other host returns. The exact parsing
    # reason is not established here and the fixture no longer depends on it, since the call is
    # parenthesised; what matters is that a fixture difference now REPORTS as one.
    $control = Invoke-Pester -Path (Join-Path $FixtureRoot 'tests') -PassThru 6>$null
    if ($control.FailedCount -gt 0 -or $control.PassedCount -eq 0) {
        Write-Output "FIXTURE: the compatibility fixture's own suite does not pass on PowerShell $($PSVersionTable.PSVersion)."
        Write-Output 'This is not a PSMutant failure -- nothing was mutated. The fixture is not portable to this host.'
        foreach ($f in $control.Failed) { Write-Output "  FAILED: $($f.Name)" }
        exit 4
    }

    $config = Join-Path $FixtureRoot 'psmutant.json'
    $result = Invoke-PSMutation -ConfigFile $config -SourceRoot $FixtureRoot -Quiet
    $row = Get-PSMutantHostRow -Result $result -ReportPath (Join-Path $FixtureRoot 'reports/compat.json')
    if ($row -ne $Expected) {
        Write-Output "PowerShell $($PSVersionTable.PSVersion) measured something different from the host that launched it."
        Write-Output "--- expected ---"; Write-Output $Expected
        Write-Output "--- actual ---";   Write-Output $row
        exit 1
    }
    Write-Output "PowerShell $($PSVersionTable.PSVersion): identical to the launching host."
    exit 0
}

# Whether the list came from the shipped pins or from the caller, because the floor check below
# applies to one and not the other.
$fromPins = -not $Version
if ($fromPins) { $Version = Get-PSMutantPinnedList -Name 'PS_COMPAT_VERSIONS' -RepoRoot $repoRoot }
if (-not $Version) {
    throw 'PS_COMPAT_VERSIONS is set neither in the environment nor in .github/pins.env. Refusing to run: a compatibility gate over zero versions passes every time.'
}
if (-not $PesterVersion) {
    $PesterVersion = @(Get-PSMutantPinnedList -Name 'PS_COMPAT_PESTER' -RepoRoot $repoRoot)[0]
}
if (-not $PesterVersion) {
    throw 'PS_COMPAT_PESTER is set neither in the environment nor in .github/pins.env. This gate drives Pester, so it cannot pick one by accident: resolving by name takes the newest, which does not load on the oldest supported host.'
}
# Only for the SHIPPED list. An explicit -Version is how a single failing leg gets reproduced, and
# refusing that because one run does not cover the floor would make the gate hardest to use exactly
# when it has just found something. The shipped configuration is asserted by the suite as well,
# which is where the guarantee actually lives.
if ($fromPins) {
    $floorFault = Get-PSMutantHostFloorFault `
        -Declared (Import-PowerShellDataFile (Join-Path $repoRoot 'PSMutant.psd1')).PowerShellVersion -Leg $Version
    if ($floorFault) { throw $floorFault }
}
else {
    Write-Output "Running an explicit subset ($($Version -join ', ')); the floor check applies to the shipped list, which the suite asserts."
}

$estate = @(Get-PSMutantPinnedList -Name 'PESTER_VERSION' -RepoRoot $repoRoot)[0]
$installed = @(Get-Module Pester -ListAvailable | Where-Object { $_.Version -eq $estate })[0]
if (-not $installed) { throw "Pester $estate is not installed, and this project's own tests run on it." }

if (-not $RuntimeRoot) { $RuntimeRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-pwsh' }
New-Item -ItemType Directory -Path $RuntimeRoot -Force | Out-Null
# The runs below mutate the gate's own fixture, whose survivors are there by design. Under a CI,
# PSMutant annotates every survivor, and the pull request would carry them as findings in a file
# that is not in this repository. Hidden from this script and the child processes it starts,
# which inherit the environment, and restored afterwards.
$ciFlags = @{ GITHUB_ACTIONS = $env:GITHUB_ACTIONS; TF_BUILD = $env:TF_BUILD }
$env:GITHUB_ACTIONS = $null
$env:TF_BUILD = $null
$root = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-host-$([System.Guid]::NewGuid().ToString('N'))"
try {
    # Built ONCE and measured ONCE, on the host running this script. That measurement is the
    # expectation every leg is held to.
    $null = Build-PSMutantHostFixture -Root $root
    Import-Module Pester -RequiredVersion $PesterVersion -Force
    Import-Module (Join-Path $repoRoot 'PSMutant.psd1') -Force
    $baseline = Invoke-PSMutation -ConfigFile (Join-Path $root 'psmutant.json') -SourceRoot $root -Quiet
    $expected = Get-PSMutantHostRow -Result $baseline -ReportPath (Join-Path $root 'reports/compat.json')
    Write-Output "This host ($($PSVersionTable.PSVersion), Pester $PesterVersion) measured:"
    Write-Output $expected

    # A fixture that only ever passes cannot tell a working gate from one that returns success
    # unconditionally. Refusing here rather than in each leg means the failure names the fixture.
    if ($baseline.Killed -lt 1 -or $baseline.Survived -lt 1) {
        throw "The fixture must produce BOTH a kill and a survivor, or a leg proves nothing; this host saw killed=$($baseline.Killed) survived=$($baseline.Survived)."
    }

    $faults = [System.Collections.Generic.List[string]]::new()
    # The pwsh of each version whose fixture ran as it should. On any other the tests would only repeat the fault.
    $exeOf = @{}
    foreach ($v in $Version) {
        Write-Output "Proving PowerShell $v (downloading if absent)."
        try { $exe = Install-PSMutantRuntime -PSVersion $v -Root $RuntimeRoot }
        catch {
            # A runtime that cannot be OBTAINED is reported as that, never as the module failing.
            $faults.Add("PowerShell ${v}: could not be downloaded or unpacked -- $($_.Exception.Message)")
            continue
        }
        # Captured rather than streamed, so the STARTED line can be looked for. Written out
        # afterwards either way: a leg that fails is exactly when its output is wanted.
        $out = & $exe -NoProfile -File $PSCommandPath -Version $v -FixtureRoot $root `
            -PesterVersion $PesterVersion -Expected $expected -Child 2>&1
        $code = $LASTEXITCODE
        $out | ForEach-Object { Write-Output "  $_" }
        $fault = Get-PSMutantHostLegFault -Version $v -ExitCode $code -Output $out -PesterVersion $PesterVersion
        if ($fault) { $faults.Add($fault) } else { $exeOf[$v] = $exe }
    }
    if ($exeOf.Count -gt 0) {
        # Older than 7.4 is .NET 7 or lower, where the installed Pester does not load.
        $olderPester = Copy-PSMutantPesterForOlderHost -ModuleBase $installed.ModuleBase -Destination (Join-Path $root 'pester')
        $suitePester = Join-Path $installed.ModuleBase 'Pester.psd1'
        # The largest first, so that no long one is left for the end.
        $files = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'tests') -Filter '*.Tests.ps1' -File | Sort-Object Length -Descending)
        $plan = Get-PSMutantHostSuitePlan -Version @($Version | Where-Object { $exeOf[$_] }) -File $files.Name -Full:$Full
        $foundFile = Join-Path $root 'found.txt'
        # As a command and not with -File, which cannot pass a list.
        $names = @($plan.File | Select-Object -Unique | ForEach-Object { Join-Path $repoRoot "tests/$_" })
        $out = & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -Command {
            param($Script, $Pester, $File, $Result) & $Script -Child -SuitePester $Pester -TestFile $File -ResultFile $Result -Discover; exit $LASTEXITCODE
        } -args $PSCommandPath, $suitePester, $names, $foundFile 2>&1
        if (-not (Test-Path -LiteralPath $foundFile)) { throw "The tests could not be listed on this host: $($out -join [Environment]::NewLine)" }
        $found = Get-Content -LiteralPath $foundFile
        Write-Output "Running $($plan.Count) test files on the other versions, $Lanes at a time."

        $script = $PSCommandPath
        $plan | ForEach-Object -ThrottleLimit $Lanes -Parallel {
            $passedFile = Join-Path $using:root "passed-$($_.Version)-$($_.File).txt"
            $pester = [version]$_.Version -lt [version]'7.4' ? $using:olderPester : $using:suitePester
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $ended = $true
            try {
                $start = [System.Diagnostics.ProcessStartInfo]::new(($using:exeOf)[$_.Version])
                $start.RedirectStandardOutput = $start.RedirectStandardError = $true
                # A temp folder of its own. Every run of the module first removes abandoned sandboxes from temp,
                # and a test makes one to see that happen. Another process in the same folder can be first.
                $temp = (New-Item -ItemType Directory -Path (Join-Path $using:root "t-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))")).FullName
                foreach ($name in 'TEMP', 'TMP', 'TMPDIR') { $start.Environment[$name] = $temp }
                foreach ($argument in '-NoProfile', '-File', $using:script, '-Child', '-SuitePester', $pester,
                    '-TestFile', (Join-Path $using:repoRoot "tests/$($_.File)"), '-ResultFile', $passedFile) { $start.ArgumentList.Add($argument) }
                $process = [System.Diagnostics.Process]::Start($start)
                # Both read while it runs: a process whose output nobody reads stops when the pipe is full. Each on a
                # thread of its own. On Windows ReadToEndAsync holds a pool thread, the pool grows by about one a second
                # and slower under load, so with several lanes a read can still wait for its turn after the process ended.
                $text = @(foreach ($stream in $process.StandardOutput, $process.StandardError) {
                        [System.Threading.Tasks.Task]::Factory.StartNew([System.Func[string]]$stream.ReadToEnd, [System.Threading.CancellationToken]::None,
                            [System.Threading.Tasks.TaskCreationOptions]::LongRunning, [System.Threading.Tasks.TaskScheduler]::Default)
                    })
                $ended = $process.WaitForExit([int]($using:FileMinutes * 60000))
                # With the workers it started, which would hold the output open.
                if (-not $ended) { $process.Kill($true); $process.WaitForExit() }
                $code = $process.ExitCode
                $out = @($text | ForEach-Object { if ($_.Wait(10000)) { $_.Result -split '\r?\n' } else { 'The rest of the output did not come: a process the tests started still holds it open.' } })
            }
            catch {
                $out = @("could not launch: $($_.Exception.Message)")
                $code = 1
            }
            [pscustomobject]@{
                Version = $_.Version; File = $_.File; ExitCode = $code; Output = $out; Seconds = [int]$clock.Elapsed.TotalSeconds; TimedOut = -not $ended
                Passed  = (Test-Path -LiteralPath $passedFile) ? [string[]]@(Get-Content -LiteralPath $passedFile) : $null
            }
        } | ForEach-Object {
            $fault = Get-PSMutantHostSuiteFault -Version $_.Version -File $_.File -ExitCode $_.ExitCode -Output $_.Output -Found $found -Passed $_.Passed -TimedOut:$_.TimedOut
            Write-Output "  PowerShell $($_.Version) $($_.File): $($fault ? 'FAILED' : "$(@($_.Passed).Count) passed"), $($_.Seconds) s"
            # The warnings the tests cause on purpose only matter beside a failure.
            if ($fault) {
                $_.Output | ForEach-Object { Write-Output "    $_" }
                $faults.Add($fault)
            }
        }
    }

    if ($faults.Count -gt 0) {
        throw ("PowerShell compatibility gate found $($faults.Count) fault(s) over $(@($Version).Count) version(s):" +
            [Environment]::NewLine + (($faults | ForEach-Object { "  - $_" }) -join [Environment]::NewLine))
    }
    Write-Output "PowerShell compatibility gate passed for $(@($Version).Count) version(s): $($Version -join ', ')."
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    $env:GITHUB_ACTIONS = $ciFlags.GITHUB_ACTIONS
    $env:TF_BUILD = $ciFlags.TF_BUILD
}
