# Pinned versions: reading one, and deciding which of them have fallen behind.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GatePinValue {
    # The value of one key in .github/pins.env, or $null when it is not there.
    #
    # A decision rather than plumbing, and the reason it is tested: the analyzer gate derives
    # the paths it scans from PSSA_PATHS. A parser that quietly returns nothing makes that
    # gate scan NOTHING and pass -- green, fast, and blind.
    #
    # Split on the FIRST '=' only. Values legitimately contain both '=' and spaces, since
    # PSSA_PATHS is a space-separated list. Comment and blank lines are ignored, and the key
    # must match in full so PSSA_VERSION does not answer for PSSA_VERSION_EXTRA.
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

function Get-GateVersionMinor {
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

function Get-GateVersionListFault {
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
    # "Could not look" is not "nothing newer", and the difference has to be said:
    # a checker that reads an unreachable feed as good news stops being able to fail.
    if (-not $Available) {
        return [string[]]@("$Name compatibility versions could not be checked; the feed did not answer, so freshness is unknown.")
    }

    $ourMinors = @($Ours | ForEach-Object { Get-GateVersionMinor -Version $_ } | Where-Object { $_ })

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
    $availMinors = @($Available | ForEach-Object { Get-GateVersionMinor -Version $_ } |
            Where-Object { $_ -and [version]$_ -ge [version]$floor } | Sort-Object -Unique)

    # Tier 1 -- a leg that is no longer the newest patch of its own minor. The rule for these lists
    # is the newest patch of every minor, with no exception, so this needs no judgement to act on.
    foreach ($leg in $Ours) {
        $minor = Get-GateVersionMinor -Version $leg
        $newest = @($Available | Where-Object { (Get-GateVersionMinor -Version $_) -eq $minor } |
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

function Get-GateExemptHostFault {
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

function Get-GatePin {
    # One pinned value, preferring what the environment already holds. Throws when it is in neither.
    #
    # The workflows load pins.env into $env: after checkout. A run by hand has no such step, and reading
    # the file is what keeps it from using another version, or another list, than the gate does.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Name,
        # The pins.env to read.
        [Parameter(Mandatory)] [string]$Path
    )
    $value = [Environment]::GetEnvironmentVariable($Name)
    if (-not $value) { $value = Get-GatePinValue -Line (Get-Content -LiteralPath $Path) -Name $Name }
    if (-not $value) { throw "$Name is set neither in the environment nor in $Path." }
    return $value
}

function Get-GateStalePinFault {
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
    # A stale pin never breaks the build. It only stops protecting it, so something has to look.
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
