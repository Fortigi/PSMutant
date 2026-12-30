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
#>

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

function Get-PSMutantLintFault {
    <#
    .SYNOPSIS
        Why the lint gate should fail, or $null if it should pass.
    .DESCRIPTION
        One finding is enough. Severity plays no part here and no -Severity filter reaches the
        analyzer either: rules are excluded by NAME in PSScriptAnalyzerSettings.psd1, each with
        a reason, so anything still reported is a rule somebody decided to keep.

        A count rather than the findings themselves, because the decision is arithmetic and the
        rendering is the caller's business.
    .OUTPUTS
        [string] the reason, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$FindingCount)
    if ($FindingCount -gt 0) {
        return "$FindingCount PSScriptAnalyzer finding(s) - lint gate failed"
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

function Get-PSMutantVersionMinor {
    # 'MAJOR.MINOR' for a version string, or $null when it is not one.
    #
    # Its own function because every tier below groups by it, and because a gallery feed answers
    # with prerelease strings like '6.2.0-beta1' that [version] refuses outright -- taking the part
    # before the dash keeps one bad entry from failing the whole check.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Version)
    if ($Version.Split('-')[0] -match '^(\d+)\.(\d+)') { return "$($Matches[1]).$($Matches[2])" }
    return $null
}

function Get-PSMutantVersionListFault {
    <#
    .SYNOPSIS
        Every way a per-minor compatibility list has fallen behind what has been released.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Ours,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Available,
        # Minors deliberately not covered, each of which must still exist and still be uncovered.
        [AllowEmptyCollection()] [string[]]$ExemptMinor = @()
    )
    # A single pin is stale when something newer exists. A LIST is stale in three ways, and they are
    # three different decisions -- bumping a patch is mechanical, adding a minor is a small choice,
    # and a whole new major may not run at all. Flattening them into "something is newer" would put
    # the same weight on all three, and the one that matters would be read as noise.
    $faults = [System.Collections.Generic.List[string]]::new()
    if (-not $Ours) { return [string[]]@("$Name has no compatibility versions pinned.") }
    # "Could not look" is not "nothing newer", for the same reason it is not in Get-PSMutantStalePinFault:
    # a checker that reads an unreachable feed as good news stops being able to fail.
    if (-not $Available) {
        return [string[]]@("$Name compatibility versions could not be checked; the feed did not answer, so freshness is unknown.")
    }

    $ourMinors = @($Ours | ForEach-Object { Get-PSMutantVersionMinor -Version $_ } | Where-Object { $_ })

    # The promise is open-ended UPWARD and bounded downward, so everything below the floor is out of
    # scope rather than uncovered. Without this the first run reported Pester 3.0 through 4.10 and
    # two whole majors as gaps -- versions the module never claimed and which predate the assertion
    # style the suite is written in.
    #
    # The floor is the lowest leg rather than a separate pin, because the list IS the compatibility
    # claim everywhere else in this repo, and a second source for the same number is a second thing
    # to keep in step. It cannot drift silently: tests/Release.Tests.ps1 asserts the floor's minor is
    # present, and for PowerShell ties it to the manifest's own PowerShellVersion.
    $floor = @($ourMinors | Sort-Object { [version]$_ })[0]
    $availMinors = @($Available | ForEach-Object { Get-PSMutantVersionMinor -Version $_ } |
            Where-Object { $_ -and [version]$_ -ge [version]$floor } | Sort-Object -Unique)

    # Tier 1 -- a leg that is no longer the newest patch of its own minor. The rule for these lists
    # is the newest patch of every minor, with no exception, so this needs no judgement to act on.
    foreach ($leg in $Ours) {
        $minor = Get-PSMutantVersionMinor -Version $leg
        $newest = @($Available | Where-Object { (Get-PSMutantVersionMinor -Version $_) -eq $minor } |
                Sort-Object { [version]($_.Split('-')[0]) })[-1]
        if ($newest -and [version]($newest.Split('-')[0]) -gt [version]($leg.Split('-')[0])) {
            $faults.Add("PATCH: $Name leg $leg is superseded by $newest.")
        }
    }
    # Tier 2 -- a released minor no leg covers. The promise has no upper bound, so this is a version
    # already claimed and not proven.
    foreach ($m in $availMinors) {
        if ($m -in $ourMinors -or $m -in $ExemptMinor) { continue }
        $faults.Add("MINOR: $Name $m has been released and no leg covers it.")
    }
    # Tier 3 -- a whole major nobody covers. Stated separately because it is the one that may not be
    # a bump at all: a major is where a construct disappears rather than appears.
    $ourMajors = @($ourMinors | ForEach-Object { $_.Split('.')[0] } | Sort-Object -Unique)
    foreach ($maj in @($availMinors | ForEach-Object { $_.Split('.')[0] } | Sort-Object -Unique)) {
        if ($maj -in $ourMajors) { continue }
        $faults.Add("MAJOR: $Name $maj.x exists and nothing tests it. Decide whether the supported range still means what it says.")
    }
    # An exemption is a claim, and a claim that stopped describing anything is how a list quietly
    # widens. Same rule as a stale equivalence declaration: it fails rather than being ignored.
    foreach ($ex in $ExemptMinor) {
        if ($ex -notin $availMinors) { $faults.Add("EXEMPTION: $Name $ex is exempted but has never been released.") }
        elseif ($ex -in $ourMinors) { $faults.Add("EXEMPTION: $Name $ex is exempted and also covered by a leg; one of the two is wrong.") }
    }
    return $faults.ToArray()
}

function Get-PSMutantExemptHostFault {
    <#
    .SYNOPSIS
        The faults, if any, when an exempted PowerShell minor is not the one this host runs.
    .DESCRIPTION
        PS_COMPAT_EXEMPT_MINORS gives a minor no downloaded compatibility leg, on the argument
        that it is the runners' own PowerShell and the ordinary suite already runs under it. The
        freshness watcher checks that an exemption was released and is not also a leg; neither
        check sees the runner image move on. When it does, the new minor is reported as uncovered
        -- and the OLD one silently loses all coverage, with its exemption keeping everything quiet.

        So the reason itself is checked, against the host the suite is running on. A pure function
        of the two values so both arms are pinned by tests; the live comparison is one call.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ExemptMinor,
        [Parameter(Mandatory)] [version]$HostVersion
    )
    $hostMinor = "$($HostVersion.Major).$($HostVersion.Minor)"
    $faults = [System.Collections.Generic.List[string]]::new()
    foreach ($ex in $ExemptMinor) {
        if ($ex -eq $hostMinor) { continue }
        $faults.Add("EXEMPTION: PowerShell $ex is exempted as the runner's own PowerShell, but this host runs $HostVersion. " +
            "Move $ex into PS_COMPAT_VERSIONS as a downloaded leg, and exempt $hostMinor instead.")
    }
    return $faults.ToArray()
}

function Get-PSMutantStalePinFault {
    <#
    .SYNOPSIS
        The fault, if any, when a pinned module has a newer release available.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Pinned,
        [Parameter(Mandatory)] [AllowEmptyString()] [AllowNull()] [string]$Latest
    )
    # A pin is a decision that was correct on the day it was made. Without a watcher it decays
    # into a decision nobody is making, and the failure is asymmetric: a stale pin never breaks
    # the build, it just quietly stops protecting you. Observed: a consumer's pin on a gating
    # module sat at 0.1.0 across two majors -- one of which fixed a bug that scored every mutant
    # killed -- and its CI was green throughout.
    if ([string]::IsNullOrWhiteSpace($Pinned)) { return "$Name has no pinned version in .github/pins.env." }
    # "Could not look" is not "nothing newer". Reported as its own fault, because a checker
    # that reads an unreachable gallery as good news has stopped being able to fail at all.
    if ([string]::IsNullOrWhiteSpace($Latest)) {
        return "$Name is pinned at $Pinned and the gallery did not answer, so freshness is unknown."
    }
    # Compared as versions, not strings: 6.1.0 sorts after 10.0.0 as text, so a pin AHEAD of
    # the gallery -- which a prerelease or a yanked version leaves behind -- would read stale.
    if ([version]$Latest -le [version]$Pinned) { return $null }
    return "$Name is pinned at $Pinned; $Latest is available."
}

function Get-PSMutantPinValue {
    <#
    .SYNOPSIS
        The value of one key in .github/pins.env, or $null when it is not there.
    .DESCRIPTION
        A decision rather than plumbing, and the reason it lives here: the analyzer gate
        derives the paths it scans from PSSA_PATHS. A parser that quietly returns nothing
        makes that gate scan NOTHING and pass -- green, fast, and blind. The caller turns
        $null into an error, but only because this reports it faithfully.

        Split on the FIRST '=' only. Values legitimately contain both '=' and spaces:
        PSSA_PATHS is a space-separated list. Comment and blank lines are ignored, and the
        key must match in full, so PSSA_VERSION does not answer for PSSA_VERSION_EXTRA.
    .OUTPUTS
        [string] the value, or $null.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # AllowEmptyString as well as AllowEmptyCollection: pins.env has blank lines, and a
        # Mandatory [string[]] otherwise refuses the whole file over one of them.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [Parameter(Mandatory)] [string]$Name
    )
    foreach ($l in $Line) {
        $trimmed = $l.Trim()
        if ($trimmed.StartsWith('#')) { continue }
        $split = $trimmed.IndexOf('=')
        if ($split -lt 1) { continue }
        if ($trimmed.Substring(0, $split) -ne $Name) { continue }
        return $trimmed.Substring($split + 1).Trim()
    }
    return $null
}

function Get-PSMutantTestRunFault {
    <#
    .SYNOPSIS
        Pure: why a Pester run must not be treated as green, or $null when it may be.

    .DESCRIPTION
        FailedCount alone is not enough, and that is the whole reason this exists. A test
        file that fails to PARSE contributes zero tests and zero failures, so the run reports

            total=429  passed=429  failed=0      <- every gate says green
            Report.Tests.ps1  result=Failed      <- the covering suite never ran

        and each gate that asks only about the failure count agrees. Observed here, not
        theorised: appending an unclosed Describe to tests/Report.Tests.ps1 produced exactly
        that, and the unit-test gate passed.

        Only the coverage gate noticed, and for the wrong reason -- an unrun file stops
        exercising its source, so the percentage drops and the build fails talking about
        COVERAGE. That is two gates agreeing by accident, and it holds only while the
        coverage bar is 100.

    .PARAMETER FailedCount
        Failing tests in the run.

    .PARAMETER ContainerResult
        One result string per container: 'Passed', 'Failed', 'Skipped'...

    .PARAMETER ContainerName
        Names for the message, aligned with ContainerResult.

    .OUTPUTS
        [string] the fault, or $null when the run may be trusted.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$FailedCount,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ContainerResult,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ContainerName
    )
    # Failures first: when a test genuinely fails its container is 'Failed' too, and
    # "3 tests failed" points the reader somewhere better than "a file did not run".
    if ($FailedCount -gt 0) { return "$FailedCount test(s) failed." }

    $unrun = @()
    for ($i = 0; $i -lt $ContainerResult.Count; $i++) {
        # Skipped is legitimate -- a container can be filtered out deliberately. Anything
        # else, with no failures behind it, means the file did not run at all.
        if ($ContainerResult[$i] -ne 'Passed' -and $ContainerResult[$i] -ne 'Skipped') {
            $unrun += $(if ($i -lt $ContainerName.Count) { $ContainerName[$i] } else { "container $i" })
        }
    }
    if ($unrun.Count -gt 0) {
        return ("$($unrun.Count) test file(s) failed without a failing test: " + ($unrun -join ', ') +
            '. The file did not load, or a setup or clean-up block in it failed, and the number of failed tests shows neither.')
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

function Get-PSMutantPesterLegFault {
    <#
    .SYNOPSIS
        Why one leg of the Pester compatibility gate failed, or $null when it passed. Pure.
    .DESCRIPTION
        Only one answer is about this module. A child PowerShell that crashes before it runs a line ends
        with an exit code of its own, and only the missing STARTED line tells it from a real failure.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [int]$ExitCode,
        # Everything the child wrote.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Output
    )
    if (-not (@($Output) -match '^STARTED ')) {
        return "Pester ${Version}: the child PowerShell never started (exit code $ExitCode), so nothing was proven about this module."
    }
    switch ($ExitCode) {
        0 { return $null }
        2 { return "Pester ${Version}: unusable on this PowerShell; the gate could not run." }
        3 { return "Pester ${Version}: not installed; the gate could not run." }
    }
    return "Pester ${Version}: PSMutant does not drive it correctly (exit code $ExitCode)."
}

# The test files that say nothing about another PowerShell. Most test the scripts in tools/ or the suite
# itself, which run only on the runner's own; the last two only read the text of src/.
$script:PSMutantToolTestFile = @(
    'GateDecisions.Tests.ps1'
    'MutationParts.Tests.ps1'
    'MutationPartsRun.Tests.ps1'
    'Parity.Tests.ps1'
    'Release.Tests.ps1'
    'ReleaseThanks.Tests.ps1'
    'ScopedConfig.Tests.ps1'
    'SuiteHygiene.Tests.ps1'
    'Layering.Tests.ps1'
    'NullPipeline.Tests.ps1'
)

# The test files that run on the oldest PowerShell only. This one takes about as long as all others together.
$script:PSMutantOldestVersionTestFile = @('EndToEnd.Tests.ps1')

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

function Get-PSMutantHostStartFault {
    # Why a child proved nothing about the version it was meant to be, or $null when it ran as that version.
    # The folder a runtime is in says which version it should be, not which one it is.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [int]$ExitCode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Output
    )
    $started = @(@($Output) -match '^STARTED ')
    if (-not $started) {
        return "that PowerShell never started (exit code $ExitCode), so nothing was proven about this module. On Linux this is usually a missing system library the old runtime needs."
    }
    if ("$($started[0])" -cne "STARTED $Version") {
        return "another version ran ($($started[0])), so nothing was proven. Delete the downloaded runtimes and run again."
    }
    return $null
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
    $start = Get-PSMutantHostStartFault -Version $Version -ExitCode $ExitCode -Output $Output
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
    $start = Get-PSMutantHostStartFault -Version $Version -ExitCode $ExitCode -Output $Output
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

function Get-PSMutantProcessStateFault {
    # Why a suite run must be treated as having leaked, or $null when it has not.
    #
    # A test file can only change how a LATER file behaves if what it changed outlives it. So
    # comparing the process before against after asks the question that matters: did the suite
    # leave anything behind. That is the precondition for order-dependence, and it is
    # direction-blind -- it fires on the file that leaks rather than on the file that happens to
    # read, which is the half a reversed run can miss. The leak this repo actually shipped was an
    # AfterEach that cleared a variable and never put it back.
    #
    # Keys are named and values are NEVER printed. An environment variable holds tokens as often
    # as it holds flags, and a gate that quotes one into a public build log has turned a tidiness
    # check into a disclosure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # Process state as key -> value, keyed by the path you would type: environment variables
        # arrive as 'env:NAME'. One map rather than a parameter per kind of state, so a new kind
        # is a new key at the call site and not a new comparison here to keep in step.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [hashtable]$Before,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [hashtable]$After
    )
    $added = @($After.Keys | Where-Object { -not $Before.ContainsKey($_) } | Sort-Object)
    $removed = @($Before.Keys | Where-Object { -not $After.ContainsKey($_) } | Sort-Object)
    # Compare with -cne: on Linux two variables differing only in case are two variables, and a
    # case-insensitive compare would call a genuine change no change at all.
    $changed = @($Before.Keys |
            Where-Object { $After.ContainsKey($_) -and [string]$Before[$_] -cne [string]$After[$_] } |
            Sort-Object)

    $parts = @()
    foreach ($set in @(@{ N = 'added'; V = $added }, @{ N = 'removed'; V = $removed },
            @{ N = 'changed'; V = $changed })) {
        if ($set.V.Count -gt 0) { $parts += "$($set.N): $($set.V -join ', ')" }
    }
    if ($parts.Count -eq 0) { return $null }

    return ('The suite changed process state it did not create -- ' + ($parts -join '; ') +
        '. A test file that leaves the process different from how it found it decides what every ' +
        'file after it sees, so the answer starts depending on the order. Restore it where you ' +
        'change it. (Values are withheld: an environment variable can hold a token.)')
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

function Get-PSMutantChangelogHeading {
    # Pure: every "## [Name]" heading with its line index, in file order.
    [OutputType([object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog)
    $out = [System.Collections.Generic.List[object]]::new()
    $lines = $Changelog -split "`r?`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^##\s+\[([^\]]+)\]') {
            $out.Add([pscustomobject]@{ Name = $Matches[1]; Index = $i })
        }
    }
    # NO comma-wrap: every caller wraps this in @(), and `, $array` would arrive as a
    # single item -- so @() would produce a one-element array containing the array, and
    # $mine[0].Index would be an array of indexes. This repo runs both conventions (#38);
    # this one is the enumerating half.
    return $out.ToArray()
}

function Get-PSMutantChangelogBody {
    # Pure: the body under one heading, or $null when that heading is absent.
    #
    # Deliberately carries NO ordering rules. Those belong to the release check, and
    # [Unreleased] can never satisfy them -- reusing the checked version here reported every
    # changelog as having nothing stranded, which is the opposite of the truth.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog,
        [Parameter(Mandatory)] [string]$Name
    )
    $lines = $Changelog -split "`r?`n"
    $headings = @(Get-PSMutantChangelogHeading -Changelog $Changelog)
    $mine = @($headings | Where-Object { $_.Name -eq $Name })
    if ($mine.Count -eq 0) { return $null }
    $start = $mine[0].Index + 1
    $next = @($headings | Where-Object { $_.Index -gt $mine[0].Index })
    # No following heading means this section runs to the end of the file.
    $end = if ($next.Count -gt 0) { $next[0].Index - 1 } else { $lines.Count - 1 }
    if ($end -lt $start) { return '' }
    return ($lines[$start..$end] -join "`n").Trim()
}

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

    $headings = @(Get-PSMutantChangelogHeading -Changelog $Changelog)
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

    $body = Get-PSMutantChangelogBody -Changelog $Changelog -Name $Version
    if ([string]::IsNullOrWhiteSpace($body)) {
        throw "The section for version $Version in CHANGELOG.md is empty. A version with no notes reads as deliberate, and the Gallery page cannot be corrected afterwards."
    }
    return $body
}

function Get-PSMutantConsumerNotes {
    <#
    .SYNOPSIS
        Pure: the "### For consumers" block out of a changelog section, or $null when the
        section does not have one.

    .DESCRIPTION
        CHANGELOG.md is written for a MAINTAINER. That is deliberate and worth keeping: its
        entries carry issue numbers, the argument for a decision, and what a stated reason
        used to claim. None of that survives the trip to a gallery page. A consumer has no
        access to this repo's issue tracker, so `([#48])` renders as literal text pointing
        nowhere, and "un-exporting them did not dissolve that contract, it relocated it" is
        an argument addressed to someone who is not reading.

        0.3.0 shipped exactly that: 9646 characters of maintainer prose, opening mid-document
        at "### Changed", carrying ten unresolvable issue links. A gallery version cannot be
        edited or withdrawn, so it is permanent.

        So each version section carries a "### For consumers" block, written for the person
        deciding whether to upgrade: what changed for them, what breaks, what to do about it.
        The rest of the section stays as it is.

    .PARAMETER Section
        The body of one version's changelog section.

    .OUTPUTS
        [string] the block, without its heading, or $null when there is none.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Notes is a mass noun and names the manifest field these become. A singular "ConsumerNote" would name something that does not exist.')]
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Section)

    $lines = $Section -split "`r?`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^###\s+For consumers\s*$') { $start = $i; break }
    }
    if ($start -lt 0) { return $null }

    $body = [System.Collections.Generic.List[string]]::new()
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        # Any following heading of the same level or higher ends the block. Without this the
        # block would swallow the maintainer sections beneath it, which is the failure this
        # whole separation exists to prevent.
        if ($lines[$i] -match '^#{1,3}\s') { break }
        $body.Add($lines[$i])
    }
    return ($body -join "`n").Trim()
}

function Get-PSMutantReleaseHeadline {
    <#
    .SYNOPSIS
        Pure: the bold opening sentence of each entry in a consumer block, as plain text.

    .DESCRIPTION
        The gallery prints ReleaseNotes as text -- it keeps line breaks and renders no
        Markdown -- so the whole consumer block arrived there as literal ** and backticks,
        broken mid-sentence where the changelog wraps. Every entry opens with one bold sentence
        saying what changed, which is the list a reader deciding whether to upgrade wants; the
        rest is on the GitHub release.

        An entry is a paragraph that OPENS bold. A paragraph that does not is the previous
        entry continuing, and bold text later in a paragraph is emphasis, not a headline.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Notes)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($paragraph in (($Notes -replace "`r`n", "`n") -split '\n[ \t]*\n')) {
        $flat = ($paragraph -replace '\s+', ' ').Trim()
        if ($flat -notmatch '^\*\*(.+?)\*\*') { continue }
        # Plain text: a link keeps its words, code loses its backticks.
        $out.Add(($Matches[1] -replace '\[([^\]]+)\]\([^)]*\)', '$1' -replace '`', '').Trim())
    }
    return $out.ToArray()
}

function Get-PSMutantGalleryNotes {
    <#
    .SYNOPSIS
        Pure: the gallery's ReleaseNotes for a version -- the module and version, one line per
        consumer entry, and a link to the GitHub release.

    .DESCRIPTION
        Throws when the block does not open with a bold sentence: its first entry would be
        missing from the list, on a page that cannot be corrected afterwards.

        The link is there because this field is read where a browser may not be --
        `Find-Module | Select ReleaseNotes` in a console -- and the list has to stand alone
        there while still leading somewhere complete. publish.yml creates that release from the
        same CHANGELOG section once the gallery has accepted the version.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'ReleaseNotes is the name of the manifest field this produces. A singular "GalleryNote" would name something that does not exist.')]
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Notes,
        [Parameter(Mandatory)] [string]$Version,
        [AllowEmptyString()] [string]$ReleaseUrl
    )
    if (-not $Notes.TrimStart().StartsWith('**')) {
        throw ("The '### For consumers' block under $Version does not open with a bold sentence. " +
            'Each entry opens with one, saying what changed: the gallery lists those sentences and nothing else.')
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.AddRange([string[]]@("PSMutant $Version", ''))
    foreach ($headline in (Get-PSMutantReleaseHeadline -Notes $Notes)) { $lines.Add("- $headline") }
    if (-not [string]::IsNullOrWhiteSpace($ReleaseUrl)) { $lines.AddRange([string[]]@('', "Full release notes: $ReleaseUrl")) }
    return $lines -join "`n"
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

function Test-PSMutantUnreleasedEmpty {
    # True when Unreleased holds nothing, or does not exist. Not a failure -- a maintainer
    # may be staging a later change -- but at release time it usually means entries that
    # belong to this version were left under the wrong heading, which is what happened
    # for 0.2.2.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog)
    $body = Get-PSMutantChangelogBody -Changelog $Changelog -Name 'Unreleased'
    return [string]::IsNullOrWhiteSpace($body)
}

function Get-PSMutantStaleVersionFault {
    <#
    .SYNOPSIS
        The fault, if any, when main claims a version that has already shipped.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ModuleVersion,
        [Parameter(Mandatory)] [bool]$IsPublished,
        [Parameter(Mandatory)] [bool]$HasUnreleasedContent
    )
    # The question left open after ModuleVersion, the newest heading and ReleaseNotes all agree:
    # has the version they agree on already shipped? It once had -- main carried two merged bug
    # fixes at 0.3.1 while 0.3.1 was on the gallery, and every gate passed. The three answer
    # "are these internally consistent", never "does this version already exist somewhere the
    # world can install it".
    #
    # BOTH conditions, because either alone is a normal state. Sitting on a published version
    # with nothing unreleased is exactly where a repo rests between releases; unreleased work
    # under a version not yet shipped is a release being prepared. Only the pair is wrong, and a
    # rule that fired on either would fail on every ordinary day and be muted within a week.
    if (-not $IsPublished) { return $null }
    if (-not $HasUnreleasedContent) { return $null }
    return ("ModuleVersion $ModuleVersion is already on the gallery, and CHANGELOG.md has " +
        "unreleased entries above it. Anyone installing $ModuleVersion gets different code " +
        "depending on whether they took it from the gallery or from this repository. Bump " +
        "ModuleVersion and give the entries their own heading.")
}

function Get-PSMutantRewrittenManifest {
    <#
    .SYNOPSIS
        Pure: the manifest TEXT with only its ReleaseNotes value replaced. Writes nothing.

    .DESCRIPTION
        Not Update-ModuleManifest. That does not update a manifest, it REGENERATES one from
        the data it parsed: the hand-written layout goes, a "Generated on <today>" header
        arrives that churns on every run, and every comment justifying a setting is dropped.
        This manifest's most load-bearing line is a comment -- the one saying Pester is
        deliberately absent from RequiredModules, without which someone re-adds it and
        recreates the collision that shipped a fake 100%.

        A release note is one string, so changing it touches one string.

    .PARAMETER ManifestText
        The manifest source.

    .PARAMETER Notes
        The value to place in ReleaseNotes.

    .OUTPUTS
        [string] the manifest text, with that one value replaced.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ManifestText,
        [Parameter(Mandatory)] [string]$Notes
    )
    # A literal quote inside a single-quoted PowerShell string is escaped by doubling it.
    # Without this an apostrophe closes the string and the manifest stops parsing at all --
    # discovered at publish, on the one step that cannot be undone.
    $literal = "'" + ($Notes -replace "'", "''") + "'"

    # The pattern must understand that escaping too, and for a long time it did not (#171).
    # It was `'.*?'` guarded by a lookahead for a newline or a closing brace, which reads
    # correctly until the value being REPLACED already contains a doubled quote. Then the
    # second quote of an escaped pair, followed by ` }` or a line break, satisfies the
    # lookahead: the match ends INSIDE the old value, the new one is spliced in there, and
    # the remainder is left behind as bare tokens. The manifest stops parsing, and the error
    # names a stray word rather than the cause. Any quoted phrase at the end of a line is
    # enough -- it took two -Apply runs and no other change to produce it.
    #
    # This is the unrolled-loop spelling of a single-quoted PowerShell string: an opening
    # quote, then runs of non-quotes separated by DOUBLED quotes, then the close. It consumes
    # an escaped quote as content, so the match can only end at the real terminator, and it
    # backtracks linearly rather than exponentially on a long value. Being exact, it needs no
    # lookahead -- the old one was doing the work the body should have done.
    $pattern = "(ReleaseNotes\s*=\s*)'[^']*(?:''[^']*)*'"
    if ($ManifestText -notmatch $pattern) {
        throw 'Manifest has no single-quoted ReleaseNotes value to replace.'
    }
    return [regex]::Replace($ManifestText, $pattern, { param($m) $m.Groups[1].Value + $literal }, 1)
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
    '^\.github/workflows/(code-scanning|pin-freshness|powershell-weekly|publish)\.yml$'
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
        if ($p -match '^tools/') { return $p -notmatch '^tools/(MutationParts|Invoke-PSMutantMutationPart|GateDecisions|Get-PSMutantGatePlan)\.ps1$' }
        return ($p -match '^tests/') -and ($p -notin $CoveringSuite)
    }
    if ($p -match '^tests/') { return $p -in ($script:PSMutantToolTestFile -replace '^', 'tests/') }
    return ($p -match '^tools/') -and ($p -notmatch '^tools/(Test-PSMutant(PowerShell|Pester)Compatibility|GateDecisions|Get-PSMutantGatePlan)\.ps1$')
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

function Get-PSMutantGatePlan {
    <#
    .SYNOPSIS
        Which expensive gates a change can affect, and why -- so a pull request touching only
        documentation does not pay a quarter of an hour for a self-mutation run it cannot move.
    .DESCRIPTION
        Only a PULL REQUEST is ever planned. A push to main, a tag and a manual run get every gate,
        so what main is green at stays fully proven and publish.yml's "CI passed for this commit"
        still means everything ran.

        No change list means everything runs. `git diff` that fails prints nothing and exits 0, and
        read as "nothing changed" that would skip every gate on exactly the run where the tooling
        broke.

        Cheap gates are not planned at all: the unit tests read the README and the pins, coverage
        reads every test file, and both cost a minute. Only what costs many minutes is worth a
        decision that can be wrong.
    .OUTPUTS
        SelfMutation, Compatibility and Reuse booleans, and Reason: one line per decision, for the log.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$EventName,
        [AllowNull()] [AllowEmptyCollection()] [string[]]$ChangedPath,
        [AllowEmptyCollection()] [string[]]$CoveringSuite = @(),
        # The self config's sandboxSubtrees: what a mutant's tests can read, as data or as code.
        [AllowEmptyCollection()] [string[]]$SandboxSubtree = @()
    )
    $gates = 'SelfMutation', 'Compatibility'
    $paths = @($ChangedPath | Where-Object { $_ })
    $plan = [ordered]@{}
    $reason = [System.Collections.Generic.List[string]]::new()
    if ($EventName -ne 'pull_request' -or $paths.Count -eq 0) {
        $why = $EventName -ne 'pull_request' ? "a $EventName run checks everything" : 'no changed files could be read'
        foreach ($g in $gates) { $plan[$g] = $true; $reason.Add("${g}: runs -- $why.") }
        $reuse = Get-PSMutantReusePlan -Planned $false -SelfMutation $true -ChangedPath @() -SandboxSubtree $SandboxSubtree
        $reason.Add($reuse.Reason)
        return [pscustomobject]@{ SelfMutation = $true; Compatibility = $true; Reuse = $false; Reason = $reason.ToArray() }
    }
    foreach ($g in $gates) {
        $reads = @($paths | Where-Object { -not (Test-PSMutantSkipSafePath -Path $_ -Gate $g -CoveringSuite $CoveringSuite) })
        $plan[$g] = $reads.Count -gt 0
        if ($plan[$g]) {
            $more = $reads.Count -gt 3 ? " and $($reads.Count - 3) more" : ''
            $reason.Add("${g}: runs -- it reads $(@($reads | Select-Object -First 3) -join ', ')$more.")
        }
        else {
            $reason.Add("${g}: skipped -- none of the $($paths.Count) changed file(s) is something it reads.")
        }
    }
    $reuse = Get-PSMutantReusePlan -Planned $true -SelfMutation $plan.SelfMutation -ChangedPath $paths -SandboxSubtree $SandboxSubtree
    $reason.Add($reuse.Reason)
    return [pscustomobject]@{ SelfMutation = $plan.SelfMutation; Compatibility = $plan.Compatibility; Reuse = $reuse.Reuse; Reason = $reason.ToArray() }
}

function Get-PSMutantNeedName {
    # The job names in one line of a `needs` value, whichever way the list is written.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Text)
    return [string[]]@([regex]::Matches(($Text -replace '#.*$', ''), '[\w-]+').Value | Where-Object { $_ })
}

function Get-PSMutantUngatedJobFault {
    <#
    .SYNOPSIS
        The jobs in a workflow that its aggregate check does not wait for.
    .DESCRIPTION
        The branch ruleset and publish.yml both read ONE check, so a job the aggregate does not
        name in `needs` can go red while the merge and the release go through. Nothing else would
        notice: the workflow is valid and the check is green.

        A workflow without the aggregate, or without any other job, is a fault as well. Either
        way there was nothing to compare, and an empty comparison passes.

        YAML has many spellings for a job name, and this reads one. A line where a job name belongs
        that is spelled otherwise is a fault, because a job nobody read is a job nobody waits for.
    .OUTPUTS
        [string[]] one message per fault, empty when the aggregate waits for every other job.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [string]$Aggregate = 'test'
    )
    $faults = [System.Collections.Generic.List[string]]::new()
    $needs = @{}
    $job = $null
    $inJobs = $false
    $inNeeds = $false
    foreach ($l in $Line) {
        if ($l -match '^\S' -and $l -notmatch '^#') { $inJobs = $l -match '^jobs:'; $job = $null }
        elseif ($inJobs -and $l -match '^  ([\w-]+):\s*(#.*)?$') { $job = $Matches[1]; $needs[$job] = @(); $inNeeds = $false }
        elseif ($inJobs -and $l -match '^ {1,3}[^\s#]') {
            $faults.Add("The line '$($l.Trim())' stands where a job name does and cannot be read as one, so nothing checks that '$Aggregate' waits for that job. Write the name plain: 'lint:'.")
            $job = $null
        }
        # A list may go on over the next lines, as `- gates` or inside the brackets.
        elseif ($job -and $l -match '^    needs:(.*)$') { $needs[$job] = @(Get-PSMutantNeedName -Text $Matches[1]); $inNeeds = $true }
        elseif ($inNeeds -and $l -match '^ {4,}[-\]\s]\s*(.*)$') { $needs[$job] += @(Get-PSMutantNeedName -Text $Matches[1]) }
        elseif ($l -match '^    [^\s#]') { $inNeeds = $false }
    }
    if (-not $needs.ContainsKey($Aggregate)) {
        $faults.Add("No job named '$Aggregate' was found. The branch ruleset and publish.yml wait for that check, so without it nothing merges and nothing ships.")
        return $faults.ToArray()
    }
    $others = @($needs.Keys | Where-Object { $_ -ne $Aggregate } | Sort-Object)
    if ($others.Count -eq 0) { $faults.Add("'$Aggregate' is the only job found, so there was nothing for it to wait for.") }
    foreach ($o in $others) {
        if ($o -notin $needs[$Aggregate]) {
            $faults.Add("'$Aggregate' does not wait for the job '$o', so '$o' can fail while the merge and the release go through. Add it to needs.")
        }
    }
    return $faults.ToArray()
}

function Get-PSMutantYamlText {
    # A plain or quoted YAML value on one line, without its quotes and without a comment behind it. A
    # value with an escape in double quotes is left as written, so it matches nothing.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Text)
    if ($Text -match "^\s*'((?:[^']|'')*)'\s*(?:\s#.*)?$") { return $Matches[1].Replace("''", "'") }
    if ($Text -match '^\s*"([^"\\]*)"\s*(?:\s#.*)?$') { return $Matches[1] }
    return ($Text -replace '(^|\s)#.*$', '').Trim()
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
        if ($l -match '^      (?:- |  )name:(.+)$') { $step = Get-PSMutantYamlText -Text $Matches[1] }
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
    'Time of this run'                                                              = '${{ !cancelled() }}'
}

function Get-PSMutantStepConditionFault {
    # The steps that carry a condition nobody decided on. A skipped step leaves its job green, so a
    # misspelled plan output, or an `if:` that keeps the tests off one operating system, shows nowhere.
    #
    # A condition on a JOB needs no rule: skipped, the job is not `success`, and `test` says so.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Line,
        [hashtable]$Allowed = $script:PSMutantStepCondition
    )
    $step = ''
    return [string[]]@(foreach ($l in $Line) {
            # A new step forgets the last one's name, so an unnamed step cannot borrow its condition.
            if ($l -match '^      -(\s|$)') { $step = '' }
            if ($l -match '^      (?:- |  )name:(.+)$') { $step = Get-PSMutantYamlText -Text $Matches[1] }
            # Any spelling of the key at a step's own depth, or inside `- { ... }`.
            if ($l -notmatch '^      (?:- |  )\s*(?:\{.*)?["'']?\bif\b["'']?\s*:(.*)$') { continue }
            $if = Get-PSMutantYamlText -Text $Matches[1]
            if ($step -eq '' -or $Allowed[$step] -cne $if) {
                "The step '$step' has the condition '$if', which is not the one listed for it. A skipped step leaves its job green. If the condition is right, put it in PSMutantStepCondition in tools/GateDecisions.ps1."
            }
        })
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
    suite      = @('*checkout', '*pins', '*module-cache', '*modules', 'Order independence (the suite, reversed)', 'Coverage gate (100%)')
    powershell = @('*checkout', '*plan', '*pins', '*module-cache', '*modules', 'Cache downloaded PowerShell runtimes',
        'PowerShell compatibility (every supported PowerShell, one leg per minor)')
    mutation   = @('*checkout', '*plan', '*pins', '*module-cache', '*modules', "Main's self-mutation report, for reuse",
        'Mutation test PSMutant against itself (gated)', 'Keep the self-mutation report')
    test       = @('*checkout', 'Every job passed', 'Time of this run')
}

# The jobs that must run on both systems. The parity rule looks at the workflow as a whole, so one job
# with both would hide another that lost Windows.
$script:PSMutantJobOnBothSystems = @('gates', 'suite')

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

        A step whose `run` is emptied is NOT seen. That takes reading what each command does.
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
        elseif ($l -match '^    runs-on:(.*)$') { $runsOn[$job] = Get-PSMutantYamlText -Text $Matches[1] }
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
        if ($l -match '^      (?:- |  )name:(.+)$') { $steps[-1].Name = Get-PSMutantYamlText -Text $Matches[1] }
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
        $value = Get-PSMutantYamlText -Text $Matches[2]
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
            $id = Get-PSMutantYamlText -Text $Matches[1]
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

function Get-PSMutantJobResultFault {
    # The jobs that did not succeed. Anything but `success` is a fault: skipped and cancelled prove
    # nothing either, and an empty list is a check that waited for nobody.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable]$Result)
    if ($Result.Count -eq 0) { return [string[]]@('No job results were given, so nothing was checked.') }
    return [string[]]@(foreach ($job in $Result.Keys | Sort-Object) {
            if ($Result[$job] -ne 'success') { "The job '$job' did not succeed: its result is '$($Result[$job])'." }
        })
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

function Get-PSMutantMutationPartFault {
    <#
    .SYNOPSIS
        Why one part of the self-mutation run may not start, or $null when it may.
    .DESCRIPTION
        A workflow that runs fewer parts than there are would pass with mutants nobody evaluated.
        No part can see that from its own work, so each compares the counts.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Requested,
        [Parameter(Mandatory)] [int]$Of,
        [Parameter(Mandatory)] [string[]]$Name
    )
    if ($Of -ne $Name.Count) {
        return "The workflow runs $Of part(s) of the self-mutation run and there are $($Name.Count): $($Name -join ', '). A part nobody runs is source nobody checked."
    }
    if ($Requested -notin $Name) { return "There is no part '$Requested' of the self-mutation run. The parts are $($Name -join ', ')." }
    return $null
}

function Get-PSMutantSelfMutationFault {
    <#
    .SYNOPSIS
        Why a self-mutation run fails the gate, or $null when it holds.
    .DESCRIPTION
        Exit code 1 has more than one cause, so the message comes from the reason the run gives
        rather than assuming a low score.

        No mutant at all is a fault here although PSMutant passes a run whose named lines hold none.
        For a pull request that is an honest answer; for a part of the gate it means the part was
        divided wrongly, and it would pass every time.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    if ($Result.FailureReason -eq 'StaleEquivalents') {
        return "Equivalence declarations no longer describe this run: $($Result.StaleEquivalents -join '; '). A declaration that stopped matching is inflating the score; delete it or fix the key."
    }
    if ($Result.ExitCode -ne 0) { return "Mutation score $($Result.Score)% does not pass ($($Result.FailureReason))." }
    if ($Result.Total -le 0) { return 'The run evaluated no mutants, so it proved nothing.' }
    return $null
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

function Get-PSMutantCiRunVerdict {
    <#
    .SYNOPSIS
        Whether CI proved this commit, so that it may be published. Pure.
    .DESCRIPTION
        Only a run of ci.yml that was not started by a pull request counts. Such a run also reports
        `test` on the branch's own commit, but it tests the merge with main and skips the gates the
        change cannot reach, so it does not prove the commit.

        The newest run decides, because an older one can say something else about the same commit.

        A run cancelled while it waited to start has no `test` job at all. It is refused as soon as it
        has ended, and so is a commit without any run: waiting cannot change either.
    .OUTPUTS
        One object: State is 'passed', 'waiting' or 'refused', and Message says why.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # The full id of the commit to publish.
        [Parameter(Mandatory)] [string]$Commit,
        # The runs as GitHub's API returns them: id, head_sha, event, status and conclusion. $null when
        # GitHub did not answer, which says nothing about the commit.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Run,
        # The conclusion of the newest run's `test` job. Empty while there is none.
        [AllowEmptyString()] [string]$TestConclusion = '',
        [Parameter(Mandatory)] [double]$WaitedMinutes,
        [Parameter(Mandatory)] [double]$LimitMinutes,
        # A run appears seconds after the push that starts it. This leaves room for a slow GitHub.
        [double]$StartMinutes = 5
    )
    $state = 'waiting'
    $newest = Get-PSMutantNewestCiRun -Run $Run -Commit $Commit
    if ($null -eq $Run) { $message = 'GitHub did not say which CI runs this commit has.' }
    elseif ($null -eq $newest) {
        $message = 'CI has no run for this commit. A pull request''s run does not count.'
        if ($WaitedMinutes -ge $StartMinutes) { $state = 'refused' }
    }
    elseif ($newest.status -ne 'completed') { $message = "CI run $($newest.id) is $($newest.status)." }
    elseif ($newest.conclusion -eq 'success' -and $TestConclusion -eq 'success') {
        return [pscustomobject]@{ State = 'passed'; Message = "CI run $($newest.id) passed." }
    }
    else {
        $state = 'refused'
        $message = "CI run $($newest.id) did not pass: the run is '$($newest.conclusion)' and its test job '$TestConclusion'."
    }
    if ($state -eq 'waiting' -and $WaitedMinutes -ge $LimitMinutes) {
        $state = 'refused'
        $message = "CI did not pass within $LimitMinutes minutes. $message"
    }
    return [pscustomobject]@{ State = $state; Message = $message }
}

function Get-PSMutantNewestCiRun {
    # The newest run that can prove a commit, or $null. Ids only go up, and a re-run keeps its id.
    # The commit is compared here too: a list GitHub did not filter holds other commits' green runs.
    [OutputType([object])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Run,
        [Parameter(Mandatory)] [string]$Commit
    )
    $newest = $null
    foreach ($r in $Run) {
        if ($r.head_sha -eq $Commit -and $r.event -notlike 'pull_request*' -and ($null -eq $newest -or [long]$r.id -gt [long]$newest.id)) { $newest = $r }
    }
    return $newest
}
