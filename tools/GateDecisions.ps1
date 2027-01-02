<#
.SYNOPSIS
    The pass/fail decisions the CI gates make, as pure functions.

.DESCRIPTION
    The scripts in tools/ decide whether this project's own quality claims hold, and they
    were the only code here that nothing examined -- no tests, no coverage, no mutants
    (issue #27). The failure mode is specific and total: an inverted comparison or a default
    quietly lowered, and a gate passes forever while the number it prints becomes fiction.

    The orchestration around these decisions is not worth testing directly -- running Pester,
    staging a package, spawning a child process -- and it is not worth mutating either: those
    scripts are side effects end to end, so every mutant would cost a full gate run. The
    DECISIONS are a different matter. They are arithmetic and string comparison, they are
    where an inversion hides, and they are free to test.

    Each returns a REASON STRING when the gate should fail, or $null when it should pass.
    Returning the reason rather than throwing keeps them pure, lets the caller decide how to
    report, and makes the tests read as a table of inputs to verdicts.

    The decisions that are the same in Fortigi/PSComplexity are in tools/shared, which is the same
    folder in both repositories. Loading this file loads those as well.
#>
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/Versions.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/Release.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/Workflow.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/GatePlan.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/CiJobs.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/ProcessState.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'shared/OlderHost.ps1')

function Join-PSMutantCoverage {
    <#
    .SYNOPSIS
        The coverage of a suite that ran in parts: every command once, and it ran when it ran in one of them. Pure.
    .DESCRIPTION
        Every part measures all of src/, so each has the same commands. One that misses some measured something
        else, and the others can not say for it that they ran.
    #>
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # For each part its commands: File, Line, Column, EndLine, EndColumn, Command and Ran.
        [Parameter(Mandatory)] [object[][]]$Part
    )
    $all = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($p in $Part) {
        foreach ($c in $p) {
            $key = "$($c.File)|$($c.Line)|$($c.Column)|$($c.EndLine)|$($c.EndColumn)|$($c.Command)"
            if (-not $all.Contains($key)) { $all[$key] = [pscustomobject]@{ File = $c.File; Line = $c.Line; Command = $c.Command; Ran = $false; Parts = 0 } }
            $all[$key].Parts++
            if ($c.Ran) { $all[$key].Ran = $true }
        }
    }
    $odd = @($all.Values | Where-Object { $_.Parts -ne $Part.Count })
    if ($odd) { throw "The parts of the suite did not measure the same commands. $($odd[0].File):$($odd[0].Line) is in $($odd[0].Parts) of $($Part.Count)." }
    return @($all.Values)
}

function Get-PSMutantCoveragePercent {
    # How much of these commands ran. Rounded down: 99.999 is not 100. Nothing measured is nothing covered. Pure.
    [OutputType([double])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Command)
    if ($Command.Count -eq 0) { return [double]0 }
    return [math]::Floor(10000 * @($Command | Where-Object Ran).Count / $Command.Count) / 100
}

function Get-PSMutantCoverageFailure {
    <#
    .SYNOPSIS
        Why the coverage gate should fail, or $null if it should pass.
    .DESCRIPTION
        A red suite is checked first and separately. Lines are still executed on the way to a
        failure, so a broken build can still measure 100% -- reporting the percentage in that
        state would be worse than reporting nothing.

        The boundary is inclusive: coverage exactly equal to the minimum passes. A gate that
        rejected its own target would be unmeetable.
    .OUTPUTS
        [string] the reason, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$Percent,
        [Parameter(Mandatory)] [double]$Minimum,
        [int]$FailedTestCount = 0
    )
    if ($FailedTestCount -gt 0) {
        return "$FailedTestCount test(s) failed - the coverage figure would not mean anything"
    }
    if ($Percent -lt $Minimum) {
        return "Coverage $Percent% is below the required $Minimum%"
    }
    return $null
}

function Get-PSMutantMutationFailure {
    <#
    .SYNOPSIS
        Why a gate's own mutation run should be rejected, or $null if it looks sane.
    .DESCRIPTION
        Shared by the package smoke test and the Pester compatibility guard, which were
        making this same three-way judgement in two places.

        Both gates run a fixture whose covering test is deliberately weak, so a working
        module MUST report kills AND survivors:

          * no mutants at all means the fixture produced nothing to test
          * nothing killed means the covering tests never really ran
          * nothing survived is the #16 failure -- a child that cannot run is silence, and
            silence used to be scored as a kill, giving a perfect and entirely fake score

        The third is the one that matters, and it is the reason "everything was killed" must
        read as broken rather than excellent.
    .OUTPUTS
        [string] the reason, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Total,
        [Parameter(Mandatory)] [int]$Killed,
        [Parameter(Mandatory)] [int]$Survived,
        [string]$Subject = 'The run'
    )
    if ($Total -le 0) { return "$Subject evaluated no mutants" }
    if ($Killed -le 0) { return "$Subject killed nothing - the covering tests never really ran" }
    if ($Survived -le 0) {
        return "$Subject reported every mutant killed. The fixture is deliberately under-asserted and MUST leave survivors, so this is broken, not a good score."
    }
    return $null
}

function Get-PSMutantUnloadedFile {
    <#
    .SYNOPSIS
        Shipped source files that the root module never dot-sources.
    .DESCRIPTION
        `Copy-Item ./src -Recurse` ships every file, while PSMutant.psm1 dot-sources an
        explicit list. A file in the first and not the second produces a package that imports
        cleanly and is silently missing its functions -- unfixable once published, because a
        Gallery version cannot be withdrawn.
    .OUTPUTS
        [string[]] the file names that are shipped but never loaded.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$RootModuleText,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ShippedName
    )
    # No comma-wrap: callers wrap in @(), and a comma would hand them one item containing
    # the array (see #38).
    #
    # Typed rather than @()-wrapped, for the same reason as Get-PSMutationCandidate: @(...)
    # infers System.Object[] and trips PSUseOutputTypeCorrectly, an Information rule the lint
    # gate's -Severity filter hides and code scanning reports.
    # The cast is on the EXPRESSION, and @() stays inside it. Both halves matter: without
    # the @() an empty result casts to $null instead of an empty array, and with the cast on
    # the variable rather than the expression the analyzer still infers System.Object[] and
    # reports PSUseOutputTypeCorrectly -- an Information rule the lint gate's -Severity
    # filter hides and code scanning surfaces.
    $unloaded = [string[]]@($ShippedName | Where-Object { $RootModuleText -notmatch [regex]::Escape($_) })
    return $unloaded
}

function Get-PSMutantHostFloorFault {
    <#
    .SYNOPSIS
        The fault, if any, between the declared PowerShell floor and the legs that execute it.
    .DESCRIPTION
        #157 in one rule: the manifest declared 7.2 and nothing ever ran on it. A floor nothing
        executes is a claim, not a guarantee, and this is what makes the two move together --
        lower the floor without adding its leg and the gate refuses.

        The floor's MINOR must be covered, not its exact patch: legs are the newest patch of each
        minor and are free to advance, which is the same rule the Pester legs follow.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Declared,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Leg
    )
    $legs = @($Leg | Where-Object { $_ })
    if ([string]::IsNullOrWhiteSpace($Declared)) {
        return 'PSMutant.psd1 declares no PowerShellVersion, so there is no floor for a leg to execute.'
    }
    if ($legs.Count -eq 0) {
        return 'PS_COMPAT_VERSIONS is empty: a compatibility gate over zero hosts passes every time.'
    }
    $floor = [version]$Declared
    $minors = @($legs | ForEach-Object { $v = [version]$_; "$($v.Major).$($v.Minor)" })
    if ($minors -notcontains "$($floor.Major).$($floor.Minor)") {
        return ("PS_COMPAT_VERSIONS has no leg on PowerShell $($floor.Major).$($floor.Minor), which is the floor " +
            "PSMutant.psd1 declares. The number consumers are told has to be one the legs execute -- " +
            'that it was not is exactly what #157 was filed about.')
    }
    foreach ($l in $legs) {
        if ([version]$l -lt $floor) {
            return ("PS_COMPAT_VERSIONS lists PowerShell $l, which is BELOW the declared floor of $Declared. " +
                'A leg under the floor either proves something nobody promised or fails for a version ' +
                'consumers were told not to use; lower the floor deliberately, or drop the leg.')
        }
    }
    return $null
}

function Get-PSMutantPesterFloor {
    <#
    .SYNOPSIS
        The Pester floor the module actually ENFORCES, read from its own guard.
    .DESCRIPTION
        Read rather than repeated. The floor appears in the manifest description, the README and
        this guard, and #161 is what happens when those drift: the promise said 5.0.0, the code
        needed 5.2.0, and nothing compared them. A gate that hard-coded the number here would be
        a fourth copy to keep in step.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line)
    foreach ($l in $Line) {
        if ($l -match "\`$loaded\.Version -lt \[version\]'([0-9]+\.[0-9]+\.[0-9]+)'") { return $Matches[1] }
    }
    return $null
}

function Get-PSMutantCompatPinFault {
    <#
    .SYNOPSIS
        The fault, if any, in the compatibility LEG LIST.
    .DESCRIPTION
        This used to guard a single deliberately-old pin, and its invariant was difference: the
        compat version had to be OLDER than the estate version, or the guard ran under the same
        Pester as the suite and proved nothing while looking more up to date.

        It is a list now (#161), one leg per supported minor, and the invariant moves with it.
        Freshness is still the wrong question -- most of these are meant to be behind -- but
        "differs from the estate pin" no longer describes it either, because the newest leg
        legitimately IS the estate version. What has to stay true is that the list still reaches
        BELOW the estate pin: a list that crept up until every leg matched the suite's own Pester
        would pass every gate and prove nothing about the range the manifest promises.

        The floor is checked here rather than assumed, for the reason #161 exists: the number
        consumers are given must be one the legs actually execute.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$EstateVersion,
        [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] [string[]]$CompatVersion,
        # The floor the manifest promises. A leg must cover its MINOR -- not its exact patch,
        # which is free to advance under the newest-patch-per-minor rule.
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$FloorVersion
    )
    $legs = @($CompatVersion | Where-Object { $_ })
    if ([string]::IsNullOrWhiteSpace($EstateVersion) -or $legs.Count -eq 0) {
        return 'PESTER_VERSION and PESTER_COMPAT_VERSIONS must both be set: a compatibility gate over zero versions passes every time.'
    }
    $seen = @{}
    foreach ($leg in $legs) {
        if ($seen.ContainsKey($leg)) {
            return "PESTER_COMPAT_VERSIONS lists $leg twice. A repeated leg costs a whole run and proves nothing the first did not."
        }
        $seen[$leg] = $true
    }
    if (-not (@($legs | Where-Object { [version]$_ -lt [version]$EstateVersion }).Count)) {
        return ("PESTER_COMPAT_VERSIONS has no leg older than PESTER_VERSION ($EstateVersion). " +
            'Every leg would then run under a Pester at least as new as the suite uses, which ' +
            "proves nothing about the range the manifest promises.")
    }
    if ([string]::IsNullOrWhiteSpace($FloorVersion)) {
        return 'The Pester floor is not set, so nothing can check that a leg covers it.'
    }
    $floor = [version]$FloorVersion
    $minors = @($legs | ForEach-Object { $v = [version]$_; "$($v.Major).$($v.Minor)" })
    if ($minors -notcontains "$($floor.Major).$($floor.Minor)") {
        return ("PESTER_COMPAT_VERSIONS has no leg on Pester $($floor.Major).$($floor.Minor), which is the floor " +
            'the manifest promises. The number consumers are given has to be one the legs execute -- ' +
            'that it was not is exactly what #161 was filed about.')
    }
    return $null
}

function Get-PSMutantTestFailureLine {
    <#
    .SYNOPSIS
        What failed in a Pester run and why, one line each, for a gate that runs Pester without output. Pure.
    .DESCRIPTION
        Pester keeps three lists. A failing AfterAll is only on a block and a file that does not load only
        on the file, so the list of tests alone would leave both out. Those two come first: one setup that
        fails takes every test below it along, and would be cut off behind them.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        # What Invoke-Pester -PassThru gives.
        [Parameter(Mandatory)] $Result,
        [int]$Limit = 20
    )
    $lines = @(
        foreach ($b in $Result.FailedBlocks) {
            "$(Split-Path -Leaf $b.ScriptBlock.File): a setup or clean-up block of '$($b.ExpandedPath)' -- $(Get-PSMutantFirstLine -ErrorRecord $b.ErrorRecord)"
        }
        foreach ($c in $Result.FailedContainers) { "$(Split-Path -Leaf $c.Item): the file itself -- $(Get-PSMutantFirstLine -ErrorRecord $c.ErrorRecord)" }
        foreach ($t in $Result.Failed) {
            # A test whose setup failed has no error of its own; the block above has it.
            $why = $t.ErrorRecord ? (Get-PSMutantFirstLine -ErrorRecord $t.ErrorRecord) : 'it did not run, because its setup failed'
            "$(Split-Path -Leaf $t.ScriptBlock.File): $($t.ExpandedPath) -- $why"
        }
    )
    if ($lines.Count -le $Limit) { return [string[]]$lines }
    return [string[]]@($lines[0..($Limit - 1)]) + "and $($lines.Count - $Limit) more."
}

# The test files that run in a process of their own beside all others, for Get-PSMutantTestPart.
$script:PSMutantFirstTestPart = @('EndToEndProjects.Tests.ps1', 'MutationPartsRun.Tests.ps1')

# The same for the reversed run, on purpose with other files: two files that are apart in one run, so that what one
# leaves behind cannot reach the other, are together in the other run. Only files of both lists never meet.
$script:PSMutantReversedTestPart = @('EndToEnd.Tests.ps1', 'Mutant.Tests.ps1', 'Pester.Tests.ps1', 'Preparation.Tests.ps1', 'Runner.Tests.ps1')

function Get-PSMutantTestPart {
    <#
    .SYNOPSIS
        The two parts of the suite that run side by side: the name of each and its test files. Pure.
    .DESCRIPTION
        Only the first part names its files. Every other one, a new one too, is in the second, so none can
        be left out.
    #>
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        # The names of all test files.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Name,
        # Together they take about as long as all the others.
        [string[]]$Named = $script:PSMutantFirstTestPart
    )
    $gone = @($Named | Where-Object { $_ -notin $Name })
    if ($gone) { throw "The suite is divided by the names of its slow test files, and there is no $($gone -join ', '). Correct the lists above Get-PSMutantTestPart." }
    $rest = [string[]]@($Name | Where-Object { $_ -notin $Named })
    # Pester refuses an empty list, and a part that lost its files must not look like one that passed.
    if ($rest.Count -eq 0) { throw 'The suite is divided over two processes, and there is no test file for the second.' }
    return [ordered]@{ 'named-files' = [string[]]$Named; 'other-files' = $rest }
}

function Get-PSMutantHiddenTestFault {
    # Why the divided suite cannot run hidden test files, or $null without one. Pester finds such a file as
    # part of its folder, but the parts name their files, and it does not open a hidden one by its own path. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$File)
    $hidden = @($File | Where-Object { $_.Attributes.HasFlag([System.IO.FileAttributes]::Hidden) } | ForEach-Object { $_.Name })
    if ($hidden.Count -eq 0) { return $null }
    return "These test files are hidden: $($hidden -join ', '). Pester does not open a hidden file by its own path. Make them visible."
}

function Get-PSMutantTestPartMark {
    # The last line of a part that passed. One function writes it and the verdict looks for it.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Part, [Parameter(Mandatory)] [int]$FileCount)
    return "PART PASSED: $Part, $FileCount test file(s)"
}

function Get-PSMutantTestPartFault {
    <#
    .SYNOPSIS
        Why the divided suite is not green, or $null when it is. Pure.
    .DESCRIPTION
        An exit code of 0 is not enough. A test, or the code under it, that ends its process gives 0 too,
        and the test files after it never ran.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # From Get-PSMutantTestPart.
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$Part,
        # One object per process: Part, ExitCode, Output.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Run
    )
    $faults = foreach ($name in $Part.Keys) {
        $mine = $Run | Where-Object { $_.Part -eq $name }
        if (-not $mine) { "$name did not run."; continue }
        if ($mine.ExitCode -ne 0) { "$name failed with exit code $($mine.ExitCode)."; continue }
        if ($mine.Output -cnotcontains (Get-PSMutantTestPartMark -Part $name -FileCount $Part[$name].Count)) {
            "$name ended without saying that all its $($Part[$name].Count) test file(s) ran."
        }
    }
    if ($faults) { return "The suite is not green. $($faults -join ' ') The output of each part is above." }
    return $null
}

function Get-PSMutantTimedOutLine {
    <#
    .SYNOPSIS
        The mutants of a run that ran out of time, one line each, for a gate that runs PSMutant without output. Pure.
    .DESCRIPTION
        Such a mutant counts as killed, so nothing fails. But it costs its whole time limit twice, and the
        mutants that waited in its worker run again: a few of them make a part of the run minutes slower.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        # The run's report.
        [Parameter(Mandatory)] $Report
    )
    # One taken from an earlier report cost this run nothing.
    $slow = @($Report.mutants | Where-Object { $_.Status -eq 'TimedOut' -and -not $_.Reused })
    if ($slow.Count -eq 0) { return [string[]]@() }
    return [string[]]@("$($slow.Count) mutant(s) ran out of time, each twice. A quick test that catches one before that makes this run faster:") +
        @(foreach ($m in $slow) { "  $($m.File):$($m.Line) $($m.Function): $($m.Description)" })
}

function Get-PSMutantFirstLine {
    # The first line of the first error that says something. A parse error opens with the place it is at.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$ErrorRecord)
    $text = @("$(@($ErrorRecord)[0].Exception.Message)" -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # Of a parse error, the place and what is wrong there: its first and last line.
    if ($text.Count -gt 1 -and $text[0] -match '^At .+:\d+ char:\d+$') { return "$($text[0]) $($text[-1])" }
    return [string]($text | Select-Object -First 1)
}

# The test files that say nothing about another PowerShell. Most test the scripts in tools/ or the suite
# itself, which run only on the runner's own; the last two only read the text of src/.
$script:PSMutantToolTestFile = @(
    'GateDecisions.Tests.ps1'
    'MutationParts.Tests.ps1'
    'MutationPartsRun.Tests.ps1'
    'OlderHost.Tests.ps1'
    'Parity.Tests.ps1'
    'Release.Tests.ps1'
    'ReleaseThanks.Tests.ps1'
    'ScopedConfig.Tests.ps1'
    'SuiteHygiene.Tests.ps1'
    'Layering.Tests.ps1'
    'NullPipeline.Tests.ps1'
)

# The test files that run on the oldest PowerShell only. These take about as long as all others together.
$script:PSMutantOldestVersionTestFile = @('EndToEnd.Tests.ps1', 'EndToEndProjects.Tests.ps1')

# The minors that run the test files, beside the newest one of the list. Every one is too much for a job of
# 12 minutes. The oldest differ most from the rest, and 7.4 is the first with a Test-Json that reads a whole
# schema. The others run the small mutation run alone, and all tests once a week.
$script:PSMutantSuiteMinor = @('7.0', '7.1', '7.4')

# The one tag that keeps a test from an older PowerShell, and the first version that runs it. Only for a test
# whose TOOL cannot do it there: before 7.4 Test-Json reads neither `if` nor `const` in a schema. A test of the
# module itself never gets it.
$script:PSMutantNewerHostTag = 'NeedsPowerShell7.4'
$script:PSMutantNewerHostVersion = [version]'7.4'

function Get-PSMutantHostExcludedTag {
    # The tags whose tests one PowerShell leaves out.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [version]$Version)
    return [string[]]@(if ($Version -lt $script:PSMutantNewerHostVersion) { $script:PSMutantNewerHostTag })
}

function Get-PSMutantHostSuitePlan {
    <#
    .SYNOPSIS
        Which test file runs on which PowerShell, in the order to start them. Pure.
    .DESCRIPTION
        A new test file runs on every version of the plan until somebody puts it on one of the lists above.
        The newest version given always runs, so one version by itself runs whichever it is.
    .OUTPUTS
        One object per run: Version and File.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Version,
        # File names, in the order to start them.
        [Parameter(Mandatory)] [string[]]$File,
        [string[]]$ToolFile = $script:PSMutantToolTestFile,
        [string[]]$OldestFile = $script:PSMutantOldestVersionTestFile,
        [string[]]$Minor = $script:PSMutantSuiteMinor,
        # Every version, and the long files on the newest too: more than a pull request can wait for.
        [switch]$Full
    )
    $newest = $Version | Sort-Object { [version]$_ } | Select-Object -Last 1
    $sorted = @($Version | Where-Object { $Full -or $_ -eq $newest -or ([version]$_).ToString(2) -in $Minor } | Sort-Object { [version]$_ })
    # The long ones first: started last, they would run on alone.
    foreach ($f in @($File | Where-Object { $_ -in $OldestFile })) {
        foreach ($v in @(@($sorted | Select-Object -First 1) + @($newest | Where-Object { $Full }) | Select-Object -Unique)) { [pscustomobject]@{ Version = $v; File = $f } }
    }
    foreach ($f in @($File | Where-Object { $_ -notin $OldestFile -and $_ -notin $ToolFile })) {
        foreach ($v in $sorted) { [pscustomobject]@{ Version = $v; File = $f } }
    }
}

function Get-PSMutantHostLegFault {
    <#
    .SYNOPSIS
        Why the small mutation run failed on one PowerShell, or $null when it passed. Pure.
    .DESCRIPTION
        The exit codes are the child's own: 3 and 4 are about the machine and the fixture, not this module.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [int]$ExitCode,
        # Everything the child wrote.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Output,
        [Parameter(Mandatory)] [string]$PesterVersion
    )
    $where = "PowerShell ${Version}:"
    $start = Get-GateHostStartFault -Version $Version -ExitCode $ExitCode -Output $Output
    if ($start) { return "$where $start" }
    switch ($ExitCode) {
        0 { return $null }
        3 { return "$where Pester $PesterVersion not visible from that host; the gate could not run." }
        4 { return "$where the FIXTURE does not run there, so nothing was proven about this module." }
    }
    return "$where PSMutant does not behave identically on it (exit code $ExitCode)."
}

function Get-PSMutantHostSuiteFault {
    <#
    .SYNOPSIS
        Why one test file does not count as passed on one PowerShell, or $null when it does. Pure.
    .DESCRIPTION
        The exit codes are the child's own: 1 is a failed test, 2 a Pester that did not load. Only the first
        is about this project.

        A child without a failed test can still have skipped one, never found it, or stopped half way. So
        what passed is compared with what the runner's own PowerShell finds in the same file.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [int]$ExitCode,
        # Everything the child wrote.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Output,
        # The tests this host finds in all files, as "file<tab>name", one entry per test case, with the tag
        # that keeps it from an older PowerShell as a third part when it has one.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Found,
        # The same for the tests that passed there. $null when the child did not come to its end.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [string[]]$Passed,
        # The child ran out of its time and was stopped. Its exit code is then that of the stop.
        [switch]$TimedOut
    )
    $where = "PowerShell $Version, ${File}:"
    if ($TimedOut) { return "$where still running at its time limit, so it was stopped. A test hangs there, or the machine was very slow." }
    $start = Get-GateHostStartFault -Version $Version -ExitCode $ExitCode -Output $Output
    if ($start) { return "$where $start" }
    if ($ExitCode -eq 2) { return "$where Pester did not load there, so nothing was proven about this module." }
    if ($ExitCode -ne 0) { return "$where a test fails there, named above (exit code $ExitCode)." }
    if ($null -eq $Passed) { return "$where the tests stopped before their end, although the exit code is 0. A test may have ended the process." }
    $count = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $excluded = @(Get-PSMutantHostExcludedTag -Version $Version)
    foreach ($test in $Found) {
        $of, $name, $tag = $test -split "`t"
        if ($of -ceq $File -and ($null -eq $tag -or $tag -notin $excluded)) { $count["$of`t$name"]++ }
    }
    if ($count.Count -eq 0) { return "$where this host found no test in it, so there was nothing to compare with." }
    foreach ($name in $Passed) { if ($count.ContainsKey($name)) { $count[$name]-- } }
    $lost = @($count.Keys | Where-Object { $count[$_] -gt 0 } | ForEach-Object { ($_ -split "`t", 2)[1] })
    if ($lost) { return "$where $($lost.Count) test(s) that run on this host were skipped or not found there: $($lost -join '; ')." }
    return $null
}


# ---------------------------------------------------------------------------------------------
# Release consistency. These lived inside tools/Test-PSMutantRelease.ps1, which made this repo
# hold two conventions for one idea: thirteen gate decisions here, nine more inside the script
# that used them. Anyone looking for "where do the tested decisions live" got the right answer
# about half the time, and the sibling repo -- which keeps all of them in one file -- grew a
# gallery-staleness check this one did not, because its decision had an obvious home and this
# one did not.
#
# The script still dot-sources this file and keeps its entry-point guard, so tests reach these
# either way.
# ---------------------------------------------------------------------------------------------

function Get-PSMutantReleaseSection {
    <#
    .SYNOPSIS
        Pure: given a changelog and the version being released, return that section's body.
    .DESCRIPTION
        Throws, naming the fix, when the release would be inconsistent:

          * a heading for the version exists -- without it the published version is one the
            changelog says was never released
          * it is the newest VERSIONED heading -- an Unreleased heading above it is
            conventional and fine, an older version above it means the file is out of order
          * its body is not empty -- a heading with nothing under it looks deliberate on a
            Gallery page that cannot be corrected afterwards
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog,
        [Parameter(Mandatory)] [string]$Version
    )

    $headings = @(Get-GateChangelogHeading -Changelog $Changelog)
    $mine = @($headings | Where-Object { $_.Name -eq $Version })
    if ($mine.Count -eq 0) {
        throw "CHANGELOG.md has no heading for $Version. The manifest says $Version is being released, so rename the Unreleased heading to that version before tagging."
    }
    if ($mine.Count -gt 1) {
        throw "CHANGELOG.md has $($mine.Count) headings for version $Version. There must be exactly one."
    }

    $versioned = @($headings | Where-Object { $_.Name -ne 'Unreleased' })
    if ($versioned[0].Name -ne $Version) {
        throw "CHANGELOG.md lists version $($versioned[0].Name) above $Version. The version being released must be the newest versioned heading."
    }

    $body = Get-GateChangelogBody -Changelog $Changelog -Name $Version
    if ([string]::IsNullOrWhiteSpace($body)) {
        throw "The section for version $Version in CHANGELOG.md is empty. A version with no notes reads as deliberate, and the Gallery page cannot be corrected afterwards."
    }
    return $body
}

function Get-PSMutantBoundedReleaseNotes {
    <#
    .SYNOPSIS
        Pure: release notes cut to fit the gallery's ReleaseNotes limit, with a pointer to
        the rest.

    .DESCRIPTION
        The gallery enforces TWO different limits, and the smaller one is the one that
        applies here. A generic NuGet package may carry 35000 characters of ReleaseNotes; a
        package whose notes are EXTRACTED FROM A POWERSHELL MANIFEST may carry 10600. Only
        the first is mentioned when you exceed it:

            400 (A package's ReleaseNotes property may not be more than 35000 characters long.)
            400 (The package is invalid. The error encountered was:'A package's ReleaseNotes
                 property extracted from the PowerShell manifest may not be more than 10600
                 characters long.')

        Both were hit publishing 0.3.0, in that order -- the second only after truncating to
        26290 to satisfy the first. So the number below is 10600, and the reason it is not
        35000 is written down here because the larger number is what the first failure tells
        you, and believing it costs a second failed release.

        It rejects at the LAST step either way. The 0.3.0 publish reached Publish-Module
        having passed release consistency, staging, and the package smoke test that loads the
        artifact and runs a real mutation.

        Truncating rather than failing is deliberate. Nothing about the run is weakened by
        shorter notes: they are gallery-page prose, not a gate. Failing the release instead
        would pressure whoever writes the changelog to write less, which is the opposite of
        what this project wants -- and the changelog stays the complete record either way.

        The cut lands on a HEADING boundary, never mid-sentence, so what ships reads as a
        finished document rather than a truncated one. If no heading fits, it falls back to
        a blank-line boundary, then to a hard cut -- each fallback is one step worse for the
        reader and none of them can produce something over the limit.

    .PARAMETER Notes
        The full section body.

    .PARAMETER Version
        The version being released, used to point at the tagged changelog.

    .PARAMETER Limit
        Maximum characters. The gallery's own limit, kept as a parameter so a test can drive
        the boundary without a fixture the size of the real limit.

    .OUTPUTS
        [string] the notes to publish. Never longer than -Limit.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'ReleaseNotes is the name of the manifest field this produces. A singular "ReleaseNote" would name something that does not exist.')]
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Notes,
        [Parameter(Mandatory)] [string]$Version,
        [int]$Limit = 10600
    )
    if ($Notes.Length -le $Limit) { return $Notes }

    $pointer = "`n`n---`n`nThese notes are abridged. The complete entry for $Version is in " +
    "CHANGELOG.md: https://github.com/Fortigi/PSMutant/blob/v$Version/CHANGELOG.md`n"
    $room = $Limit - $pointer.Length
    $head = $Notes.Substring(0, $room)

    # Prefer a heading boundary, then a paragraph break, then give up and cut. Each candidate
    # is searched for in the text that already FITS, so every branch returns something short
    # enough -- there is no arrangement of input that lets an over-long string through.
    $cut = $head.LastIndexOf("`n## ")
    if ($cut -lt 1) { $cut = $head.LastIndexOf("`n### ") }
    if ($cut -lt 1) { $cut = $head.LastIndexOf("`n`n") }
    if ($cut -lt 1) { $cut = $head.Length }

    return $head.Substring(0, $cut).TrimEnd() + $pointer
}

function Get-PSMutantManifestNotesFault {
    # The manifest's ReleaseNotes against what the CHANGELOG produces, as a sentence.
    #
    # Publishing overwrites a STAGED copy, so this field never reaches the gallery -- which is
    # exactly why it drifts: it is a second copy of the same prose that nothing reads and
    # nothing checks. Someone reading the manifest, or publishing by hand, gets the stale one.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Actual,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Expected
    )
    # Compared with line endings normalised, because they are not ours to control. The
    # changelog extractor joins with `n, and git rewrites newlines INSIDE the stored string
    # on checkout: the same commit reads LF on a Linux runner and CRLF on a Windows one. An
    # exact comparison therefore passes in CI and fails on a maintainer's machine, which is
    # a gate that reports on the checkout rather than on the content.
    $left = $Actual -replace "`r`n", "`n"
    $right = $Expected -replace "`r`n", "`n"
    if ($left -eq $right) { return $null }
    return ("PSMutant.psd1 ReleaseNotes do not match the '### For consumers' block in " +
        "CHANGELOG.md. The changelog is the source; run ./tools/Test-PSMutantRelease.ps1 -Apply " +
        "to regenerate the manifest field from it.")
}

# Paths NO expensive gate reads. A pull request made only of these cannot move a self-mutation
# verdict or a compatibility leg, so those gates can be skipped for it.
#
# An ALLOWLIST of what is safe, never a list of each gate's inputs. A forgotten input would then
# skip a gate that should have run -- a green build over something nothing checked -- where a
# forgotten safe path only costs a run nobody needed. Unknown means "runs".
$script:PSMutantSkipSafePattern = @(
    '\.md$'
    '^examples/'
    '^LICENSE$'
    '^\.gitignore$'
    '^\.github/dependabot\.yml$'
    '^\.github/workflows/(code-scanning|pin-freshness|powershell-every-version|powershell-weekly|publish)\.yml$'
)

function Test-PSMutantSkipSafePath {
    <#
    .SYNOPSIS
        Whether a changed path is one the named expensive gate cannot be affected by.
    .DESCRIPTION
        SelfMutation runs the module from its manifest against the covering suites the self config
        maps, so every OTHER test file and all of tools/ but the three files that divide and judge
        the run are outside what it reads. Compatibility runs the
        two compatibility scripts, which dot-source the decisions file, and the tests of the module on
        every PowerShell. So only the tests of the scripts in tools/ are outside it, and only those three
        files under tools/ are inside.

        Neither list mentions src/, schemas/, the manifest, the root module, pins.env or ci.yml,
        which is the point: those are not safe for either gate, so they run it.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [ValidateSet('SelfMutation', 'Compatibility')] [string]$Gate,
        [AllowEmptyCollection()] [string[]]$CoveringSuite = @()
    )
    # Forward slashes, because git reports them on both platforms and a covering suite in the
    # config is written that way; a backslash from a Windows caller would otherwise match nothing.
    $p = $Path -replace '\\', '/'
    foreach ($re in $script:PSMutantSkipSafePattern) { if ($p -match $re) { return $true } }
    if ($Gate -eq 'SelfMutation') {
        if ($p -match '^tools/') { return $p -notmatch '^tools/(shared/|(MutationParts|Invoke-PSMutantMutationPart|GateDecisions|Get-PSMutantGatePlan)\.ps1$)' }
        return ($p -match '^tests/') -and ($p -notin $CoveringSuite)
    }
    if ($p -match '^tests/') { return $p -in ($script:PSMutantToolTestFile -replace '^', 'tests/') }
    return ($p -match '^tools/') -and ($p -notmatch '^tools/(shared/|(Test-PSMutant(PowerShell|Pester)Compatibility|GateDecisions|Get-PSMutantGatePlan)\.ps1$)')
}

function Get-PSMutantReusePlan {
    <#
    .SYNOPSIS
        Whether a pull request's self-mutation may reuse main's verdicts (-Incremental against
        main's report), and why.
    .DESCRIPTION
        A reuse key hashes the files a covering suite RUNS. It cannot see a file a test reads as
        data -- a JSON schema, a vendored fixture -- so a change to one could change a verdict the
        key calls unchanged. Any non-script file inside the sandbox is such a file as far as this
        rule knows, so a pull request that changes one evaluates every mutant. Stated as that one
        shape rather than as a list of today's data files, which the next fixture would outgrow.

        Everything else a key cannot see is refused by PSMutant itself rather than here: a changed
        PSMutant, Pester or PowerShell version, timeout rule, or candidate set evaluates in full.

        Only a pull request reuses. Every other run evaluates every mutant and records the keys
        the next pull request reuses, so what main is green at is never itself a reused verdict.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$Planned,
        [Parameter(Mandatory)] [bool]$SelfMutation,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ChangedPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$SandboxSubtree
    )
    if (-not $Planned) { return [pscustomobject]@{ Reuse = $false; Reason = 'Reuse: no -- this run evaluates every mutant and records the keys a pull request reuses.' } }
    if (-not $SelfMutation) { return [pscustomobject]@{ Reuse = $false; Reason = 'Reuse: no -- self-mutation does not run.' } }
    $data = @(foreach ($c in $ChangedPath) {
            $p = $c -replace '\\', '/'
            $inside = @($SandboxSubtree | Where-Object { $p.StartsWith("$($_.TrimEnd('/'))/") }).Count -gt 0
            if ($inside -and $p -notmatch '\.psm?1$') { $p }
        })
    if ($data.Count -gt 0) {
        return [pscustomobject]@{ Reuse = $false; Reason = "Reuse: no -- $($data[0]) is a file a test may read as data, which a reuse key cannot see." }
    }
    return [pscustomobject]@{ Reuse = $true; Reason = "Reuse: yes -- main's verdicts for every file whose key is unchanged." }
}

# The steps of ci.yml whose failure may go unnoticed. Losing main's report only means that every
# mutant is evaluated.
$script:PSMutantStepMayFail = @("Main's self-mutation report, for reuse")

function Get-PSMutantSwallowedFailureFault {
    <#
    .SYNOPSIS
        The places in a workflow where a failure is reported as success, or not at all.
    .DESCRIPTION
        Waiting for a job is not enough when that job cannot report a failure. Three edits do that
        without touching `needs`:

        - `continue-on-error` on a job or a step. The job then counts as success to whatever waits
          for it. A step whose failure only costs time is named in -MayFail.
        - No `if: always()` on the aggregate. A failed job then SKIPS it, and GitHub accepts a
          skipped required check as passed.

        - `exclude` in a matrix. The leg it drops, such as all of Windows, never runs, and the other
          legs still count as success.

        `continue-on-error` in any other spelling or place is a fault too, -MayFail or not. YAML has
        more spellings than a pattern here would know, and one it missed would pass.
    .OUTPUTS
        [string[]] one message per fault, empty when every failure reaches the aggregate.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [string]$Aggregate = 'test',
        [AllowEmptyCollection()] [string[]]$MayFail = $script:PSMutantStepMayFail
    )
    $faults = [System.Collections.Generic.List[string]]::new()
    $job = ''
    $step = ''
    $always = $false
    foreach ($l in $Line) {
        if ($l -match '^  ([\w-]+):') { $job = $Matches[1]; $step = '' }
        # A new step forgets the last one's name, so an unnamed step cannot borrow an allowed one.
        if ($l -match '^      -(\s|$)') { $step = '' }
        if ($l -match '^      (?:- |  )name:(.+)$') { $step = ConvertFrom-GateYamlScalar -Text $Matches[1] }
        if ($job -eq $Aggregate -and $l -match '^    if:\s*(always\(\)|\$\{\{\s*always\(\)\s*\}\})\s*(#.*)?$') { $always = $true }
        if ($l -match '^    continue-on-error:') {
            $faults.Add("The job '$job' has continue-on-error, so it counts as success when it fails.")
        }
        elseif ($l -match '^      (?:- |  )continue-on-error:' -and $step -notin $MayFail) {
            $faults.Add("The step '$step' in the job '$job' has continue-on-error, so the job stays green when it fails.")
        }
        elseif ($l -match 'continue-on-error' -and $l -notmatch '^\s*#' -and $l -notmatch '^      (?:- |  )continue-on-error:') {
            $faults.Add("The line '$($l.Trim())' mentions continue-on-error in a form this check does not read. Write it plain, on a line of its own under the step.")
        }
        # The key in any spelling, and not the word in a command or a comment. A hash after a quote may
        # be text, so there the whole line is read.
        if (($l -replace '^([^"'']*?)(^|\s)#.*$', '$1') -cmatch '(^|[\s{,])["'']?exclude["'']?\s*:|\?\s+["'']?exclude\b') {
            $faults.Add("The job '$job' has 'exclude', so a leg of its matrix can disappear while the job still counts as success. Take the value out of the matrix list instead.")
        }
    }
    if (-not $always) {
        $faults.Add("'$Aggregate' has no 'if: always()'. A failed job then skips it, and GitHub accepts a skipped required check as passed.")
    }
    return $faults.ToArray()
}

# The steps of ci.yml that may be skipped, and the exact condition each may have.
$script:PSMutantStepCondition = @{
    'Block isolation (every Describe/Context passes alone)'                         = "matrix.os == 'ubuntu-latest'"
    'Cache downloaded PowerShell runtimes'                                          = "steps.plan.outputs.compatibility != 'false'"
    'PowerShell compatibility (every supported PowerShell, one leg per minor)'      = "steps.plan.outputs.compatibility != 'false'"
    'Pester compatibility guard (runs under the version the suite does not use)'    = "steps.plan.outputs.compatibility != 'false'"
    "Main's self-mutation report, for reuse"                                        = "steps.plan.outputs.selfmutation != 'false' && steps.plan.outputs.reuse == 'true'"
    'Mutation test PSMutant against itself (gated)'                                 = "steps.plan.outputs.selfmutation != 'false'"
    'Keep the self-mutation report'                                                 = "always() && steps.plan.outputs.selfmutation != 'false'"
    'Time of this run'                                                              = '!cancelled()'
}

# Every step of every job of ci.yml, by name, or by anchor or alias for a step without one. The list is
# complete, because a check nobody listed could be taken out later without anything noticing.
$script:PSMutantJobStep = @{
    gates      = @(
        '&checkout'
        'Gate plan (which expensive gates this change can affect)'
        'Load pinned versions'
        'Cache pinned PowerShell modules'
        'Install pinned modules'
        'Module manifest is valid + imports'
        'CI parity (the capabilities both repos share)'
        'Release consistency (ModuleVersion, CHANGELOG, ReleaseNotes)'
        'Lint (PSScriptAnalyzer)'
        'Unit tests'
        'Block isolation (every Describe/Context passes alone)'
        'Complexity gate (PSComplexity)'
        'Pester compatibility guard (runs under the version the suite does not use)'
    )
    suite      = @('*checkout', '*pins', '*module-cache', '*modules', 'Order independence and coverage (the suite reversed, 100% of src)')
    powershell = @('*checkout', '*plan', '*pins', '*module-cache', '*modules', 'Cache downloaded PowerShell runtimes',
        'PowerShell compatibility (every supported PowerShell, one leg per minor)')
    mutation   = @('*checkout', '*plan', '*pins', '*module-cache', '*modules', "Main's self-mutation report, for reuse",
        'Mutation test PSMutant against itself (gated)', 'Keep the self-mutation report')
    test       = @('*checkout', 'Every job passed', 'Time of this run')
}

# The jobs that must run on both systems. The parity rule looks at the workflow as a whole, so one job
# with both would hide another that lost Windows.
$script:PSMutantJobOnBothSystems = @('gates', 'suite')

# The steps whose name promises more than their script does by itself, and the exact line that must be in them.
$script:PSMutantStepCommand = @{
    'Unit tests'                                                        = './tools/Invoke-PSMutantUnitTest.ps1'
    'Order independence and coverage (the suite reversed, 100% of src)' = './tools/Test-PSMutantOrderIndependence.ps1 -WithCoverage'
}

function Get-PSMutantStepCommandFault {
    # The steps that lost the command they are named for. Without its switch the script still passes, and
    # nothing measures coverage. Only the listed steps are read.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [hashtable]$Required = $script:PSMutantStepCommand
    )
    $step = ''
    $found = @(foreach ($l in $Line) {
            if ($l -match '^      - ') { $step = '' }
            if ($l -match '^      (?:- |  )name:\s*(.+?)\s*$') { $step = $Matches[1] }
            if ($Required.ContainsKey($step) -and $l.Trim() -ceq $Required[$step]) { $step }
        })
    return [string[]]@(foreach ($s in $Required.Keys | Sort-Object) {
            if ($found -cnotcontains $s) { "The step '$s' does not run '$($Required[$s])' on a line of its own, so it checks less than its name says." }
        })
}

function Get-PSMutantMissingCheckFault {
    <#
    .SYNOPSIS
        The checks in a workflow that no longer run, or not where they seem to, with every job green.
    .DESCRIPTION
        - A step on the list that its job does not have, and a step or a job that is not on the list.
        - `steps.<id>` for an id no earlier step of the same job has. GitHub reads its outputs as empty and
          reports nothing.
        - A matrix over `os` whose job does not run on `matrix.os`: every leg is then the same system.
        - A job that must run on both systems and lists only one.
        - A step that runs, but not on this change, or in a way that hides its failure.

        A step whose `run` is emptied is NOT seen, except for the few in Get-PSMutantStepCommandFault.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [hashtable]$Required = $script:PSMutantJobStep,
        [string[]]$OnBothSystems = $script:PSMutantJobOnBothSystems
    )
    $runsOn = @{}
    $overOs = [ordered]@{}
    $job = ''
    foreach ($l in $Line) {
        if ($l -match '^  ([\w-]+):') { $job = $Matches[1] }
        elseif ($l -match '^    runs-on:(.*)$') { $runsOn[$job] = ConvertFrom-GateYamlScalar -Text $Matches[1] }
        elseif ($l -match '^        os:(.*)') { $overOs[$job] = $Matches[1] }
    }
    return [string[]]@(
        Get-PSMutantStepListFault -Step @(Get-PSMutantWorkflowStep -Line $Line) -Required $Required
        Get-PSMutantStepIdFault -Line $Line
        Get-PSMutantStepInputFault -Line $Line
        foreach ($j in $OnBothSystems) {
            if ($overOs[$j] -cnotmatch '^\s*\[ubuntu-latest, windows-latest\]\s*(#.*)?$') { "The job '$j' must run on both systems, and its matrix says '$($overOs[$j])'. Write os: [ubuntu-latest, windows-latest]." }
        }
        foreach ($j in $overOs.Keys) {
            if ($runsOn[$j] -notmatch '^\$\{\{\s*matrix\.os\s*\}\}$') { "The job '$j' has a matrix over os but runs on '$($runsOn[$j])', so every leg runs on the same system. Use runs-on: `${{ matrix.os }}." }
        }
    )
}

function Get-PSMutantWorkflowStep {
    # Every step of a workflow, with its job and what the list calls it: its name, or else its anchor or
    # alias. A job without a step gives one entry without a name, so that the job itself is seen.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line)
    $steps = [System.Collections.Generic.List[object]]::new()
    $inJobs = $false
    $job = ''
    foreach ($l in $Line) {
        if ($l -match '^[\w-]+:') { $inJobs = $l -match '^jobs:' }
        if (-not $inJobs) { continue }
        if ($l -match '^  ([\w-]+):') { $job = $Matches[1]; $steps.Add([pscustomobject]@{ Job = $job; Name = $null }) }
        # The dash may stand alone, with the step on the next lines. A name written deeper than the usual two
        # columns is then not read, and a step without a name is a fault.
        if ($l -match '^      -(?:\s+(.*))?$') {
            $steps.Add([pscustomobject]@{ Job = $job; Name = "$($Matches[1])" -match '^([&*][\w-]+)\s*(#.*)?$' ? $Matches[1] : '' })
        }
        if ($l -match '^      (?:- |  )name:(.+)$') { $steps[-1].Name = ConvertFrom-GateYamlScalar -Text $Matches[1] }
    }
    return $steps.ToArray()
}

function Get-PSMutantStepInputFault {
    # The lines that leave every check in place and still make one of them prove nothing.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line)
    # With a fixed part every machine does the same one; with a fixed result a red job reads as green.
    $fixed = @{ PART = '${{ matrix.part }}'; PARTS = '${{ strategy.job-total }}'; NEEDS = '${{ toJSON(needs) }}' }
    foreach ($l in $Line) {
        # An action reads its inputs without regard to case, so `Ref` is `ref`. PART is not the `part` of the matrix.
        if ($l -match '^\s*#' -or $l -cnotmatch '(?:^|[\s{,])["'']?((?i:shell|ref|repository)|PARTS?|NEEDS)["'']?\s*:(.*)$') { continue }
        $key = $Matches[1]
        $value = ConvertFrom-GateYamlScalar -Text $Matches[2]
        if ($key -eq 'shell') {
            # One with a command line of its own can end with exit code 0 after a failure.
            if ($value -cne 'pwsh') { "ci.yml has the shell '$value', which can end well after a command failed. Write shell: pwsh." }
        }
        elseif ($fixed.ContainsKey($key)) {
            if ($value -cne $fixed[$key]) { "ci.yml sets $key to '$value', so a check no longer looks at what it should. Write ${key}: $($fixed[$key])." }
        }
        else { "ci.yml has '${key}: $value', so its jobs can check out something other than this change. Take it out." }
    }
}

function Get-PSMutantStepListFault {
    # Where the steps of a workflow and the list of them differ, in either direction.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # From Get-PSMutantWorkflowStep.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Step,
        [Parameter(Mandatory)] [hashtable]$Required
    )
    $where = 'PSMutantJobStep in tools/GateDecisions.ps1'
    foreach ($j in $Required.Keys | Sort-Object) {
        $has = @($Step | Where-Object Job -CEQ $j | ForEach-Object Name)
        foreach ($n in $Required[$j]) {
            if ($has -cnotcontains $n) { "The job '$j' has no step '$n'. If it was renamed or removed on purpose, change $where too." }
            # Two of one name hide it when the real one goes.
            $times = @($has -ceq $n).Count
            if ($times -gt 1) { "The job '$j' has the step '$n' $times times, so one of them can be taken out without anyone noticing. Give each its own name." }
        }
    }
    foreach ($s in $Step) {
        if ($s.Job -cnotin $Required.Keys) {
            # Once for the job, not again for each of its steps.
            if ($null -eq $s.Name) { "The job '$($s.Job)' is not in $where, so nobody would notice when one of its checks is taken out. Add it there with its steps." }
        }
        elseif ('' -ceq $s.Name) { "The job '$($s.Job)' has a step without a name. Give it one, and add it to $where." }
        elseif ($null -ne $s.Name -and $s.Name -cnotin $Required[$s.Job]) {
            "The step '$($s.Name)' in the job '$($s.Job)' is not in $where, so nobody would notice when it is taken out. Add it there."
        }
    }
}

function Get-PSMutantStepIdFault {
    # The `steps.<id>` a job reads for an id that no step before it has.
    #
    # Per job, because GitHub knows the steps of one job only. An alias brings the id of the step it
    # repeats. What a job reads outside its steps, as in `outputs`, is compared with all of its steps.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line)
    $ofAnchor = @{}
    # The ids of the steps before this one, and those of every step, per job.
    $before = @{}
    $every = @{}
    $used = [System.Collections.Generic.List[object]]::new()
    $job = $anchor = ''
    $inStep = $false
    foreach ($l in $Line) {
        if ($l -match '^\s*#') { continue }
        if ($l -match '^  ([\w-]+):') { $job = $Matches[1]; $before[$job] = @(); $every[$job] = @(); $inStep = $false }
        # A key of the job itself, which may also come after the steps.
        if ($l -match '^    [\w-]+:') { $inStep = $false }
        if ($l -match '^      -(?:\s+(?:([&*])([\w-]+))?|$)') {
            # The id counts from the next step on: a step cannot read its own outputs.
            $before[$job] = $every[$job]
            $inStep = $true
            $anchor = $Matches[1] -eq '&' ? $Matches[2] : ''
            if ($Matches[1] -eq '*') { $every[$job] += $ofAnchor[$Matches[2]] }
        }
        if ($l -match '^      (?:- |  )id:(.+)$') {
            $id = ConvertFrom-GateYamlScalar -Text $Matches[1]
            $every[$job] += $id
            if ($anchor) { $ofAnchor[$anchor] = $id }
        }
        foreach ($m in [regex]::Matches($l, '\bsteps\.([\w-]+)\.')) {
            $used.Add([pscustomobject]@{ Job = $job; Id = $m.Groups[1].Value; InStep = $inStep; Before = $before[$job] })
        }
    }
    $fault = foreach ($u in $used) {
        if (($u.InStep ? $u.Before : $every[$u.Job]) -cnotcontains $u.Id) {
            "The job '$($u.Job)' reads steps.$($u.Id), but no step before that has 'id: $($u.Id)' in the same job. Its outputs are then empty, without an error."
        }
    }
    return $fault | Select-Object -Unique
}

function Get-PSMutantCiTimeNote {
    <#
    .SYNOPSIS
        How long a CI run took, as one line for its log: a GitHub warning when it is over the limit. Pure.
    .DESCRIPTION
        From the first job GitHub created to the last that finished. So waiting for a machine counts,
        because a pull request waits for that too. Waiting for an earlier run on the same branch does
        not: GitHub creates no job before that run has ended.

        The longest job and the longest wait are both named, because they need different answers: a
        shorter job, or fewer runs at once.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The jobs as GitHub's API gives them. The one asking has not finished and is left out.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Job,
        [double]$LimitMinutes = 20
    )
    $done = @(foreach ($j in $Job) {
            if ($j.created_at -and $j.started_at -and $j.completed_at) {
                [pscustomobject]@{
                    Name    = $j.name
                    Created = [datetime]$j.created_at
                    End     = [datetime]$j.completed_at
                    Wait    = ([datetime]$j.started_at - [datetime]$j.created_at).TotalMinutes
                    Minutes = ([datetime]$j.completed_at - [datetime]$j.started_at).TotalMinutes
                }
            }
        })
    if ($done.Count -eq 0) { return '::warning title=CI time::No finished job was found, so the time of this run is unknown.' }
    $total = (($done.End | Measure-Object -Maximum).Maximum - ($done.Created | Measure-Object -Minimum).Minimum).TotalMinutes
    $longest = $done | Sort-Object -Property Minutes -Descending | Select-Object -First 1
    $text = [string]::Format([cultureinfo]::InvariantCulture, "The checks took {0:0.0} minutes. The longest job was '{1}' with {2:0.0}, and the longest wait for a machine was {3:0.0}.", $total, $longest.Name, $longest.Minutes, ($done.Wait | Measure-Object -Maximum).Maximum)
    if ($total -le $LimitMinutes) { return $text }
    return "::warning title=CI time::$text The limit is $LimitMinutes. If the wait is short, the longest job has to become shorter."
}

function Get-PSMutantUncoveredMutantFault {
    <#
    .SYNOPSIS
        The mutants a part left out although a test could reach them, or $null. Pure.
    .DESCRIPTION
        A part measures coverage with the covering tests of its own files. Code that only another
        file's tests run is covered in a whole run, where its mutants survive and fail the gate. In
        a part it is uncovered, and its mutants would disappear from a score that still says 100%.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The report's uncoveredMutants.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Uncovered,
        # The ones no test could reach, from Get-PSMutantUnreachableMutant.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Unreachable
    )
    $allowed = [string[]]@(foreach ($u in $Unreachable) { "$($u.File):$($u.Id)" })
    $lost = @(foreach ($u in $Uncovered) { if ("$($u.File):$($u.Id)" -notin $allowed) { "$($u.File):$($u.Line) $($u.Description)" } })
    if ($lost.Count -eq 0) { return $null }
    return "$($lost.Count) mutant(s) were left out because the covering tests of their own file never run them: $($lost -join '; '). Test them in a suite that psmutant.self.config.json maps to the file."
}

function Get-PSMutantScheduleFault {
    <#
    .SYNOPSIS
        Why the scheduled checks can not be trusted to have run, or $null when all of them are on. Pure.
    .DESCRIPTION
        GitHub switches a scheduled workflow off in a public repository after 60 days without activity. The
        weekly tests and the pin check then stop, and the silence looks the same as nothing being wrong.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The workflow files of this repository that have a schedule, as .github/workflows/<name>.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Scheduled,
        # The workflows as GitHub's API returns them: path and state. $null when GitHub did not answer.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Workflow
    )
    if ($Scheduled.Count -eq 0) { return 'No workflow with a schedule was found, so nothing was checked.' }
    if ($null -eq $Workflow) { return 'GitHub did not say which workflows are on.' }
    $active = @($Workflow | Where-Object { $_.state -eq 'active' } | ForEach-Object { $_.path })
    $off = @($Scheduled | Where-Object { $_ -notin $active })
    if ($off.Count -eq 0) { return $null }
    return "These scheduled checks are switched off, so what they watch was not looked at: $($off -join ', '). " +
        'Switch them on under Actions, or with `gh workflow enable`, run each once, and start this job again.'
}

function Get-PSMutantGatePlan {
    # Which expensive gates a change can affect, and why, so that a pull request with only documentation
    # does not pay for a self-mutation run it cannot move. Get-GateRunPlan decides from the files each reads.
    #
    # Out: SelfMutation, Compatibility and Reuse booleans, and Reason: one line per decision, for the log.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$EventName,
        [AllowNull()] [AllowEmptyCollection()] [string[]]$ChangedPath,
        [AllowEmptyCollection()] [string[]]$CoveringSuite = @(),
        # The self config's sandboxSubtrees: what a mutant's tests can read, as data or as code.
        [AllowEmptyCollection()] [string[]]$SandboxSubtree = @()
    )
    $paths = @($ChangedPath | Where-Object { $_ })
    $read = [ordered]@{}
    foreach ($g in 'SelfMutation', 'Compatibility') {
        $read[$g] = @($paths | Where-Object { -not (Test-PSMutantSkipSafePath -Path $_ -Gate $g -CoveringSuite $CoveringSuite) })
    }
    $plan = Get-GateRunPlan -EventName $EventName -ChangedPath $paths -Read $read
    $reuse = Get-PSMutantReusePlan -Planned $plan.Planned -SelfMutation $plan.Run.SelfMutation -ChangedPath $paths -SandboxSubtree $SandboxSubtree
    return [pscustomobject]@{
        SelfMutation = $plan.Run.SelfMutation; Compatibility = $plan.Run.Compatibility; Reuse = $reuse.Reuse
        Reason = $plan.Reason + $reuse.Reason
    }
}
