# Which tests a mutant tries first, and which of them may kill it (`selectedTests`).
#
# A mutant's first pass runs only the tests that reach its line, in file order. A kill there counts
# at once only when the failing test is TRUSTED: it finds the same and runs the same alone as in its
# place in the whole files. Otherwise the kill can be one the whole files would not give. When an
# earlier test leaves state behind, such as a cached value, the whole file may never run the mutated
# line, while the test alone does, and fails. Everything else is decided by the whole files.
#
# What it cannot see is state that nothing names: a value in a .NET static, set by a test that never
# reaches the line. So one in twenty quick kills is checked against the whole files, and a suite where
# the two disagree is not tried again.
#
# Pure: PSMutation.TestMap.ps1 makes the records this reads, and the runner owns the jobs.

# The largest part of the whole files' time that a first pass may take when every test in it is trusted;
# with half of them trusted, half of this. Over that, it costs more than it is likely to save: the whole
# files stop at their first failure too, and a failure of a test that is not trusted saves nothing.
$script:PSMutationFirstPassShare = 0.5

function Get-PSMutationRecordByKey {
    # The records of one run by 'file:line', each with its place in the run. Pure.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    $byKey = @{}
    for ($i = 0; $i -lt $Run.Record.Count; $i++) {
        $r = $Run.Record[$i]
        if (-not $byKey.ContainsKey($r.Key)) { $byKey[$r.Key] = [System.Collections.Generic.List[object]]::new() }
        $byKey[$r.Key].Add([pscustomobject]@{ Place = $i; Key = $r.Key; Setup = $r.Setup; Start = $r.Start; Hit = $r.Hit; End = $r.End })
    }
    return $byKey
}

function Get-PSMutationRecordedTest {
    <#
    .SYNOPSIS
        The tests of one whole recorded run by the name a filter matches, in the order they ran. Pure.
    .DESCRIPTION
        { Name; File; Seconds; Record }. A name can have many records, one for each -ForEach case, and
        stand in more than one file. Record is $null when the records cannot be told apart from those
        of another name, or are missing: an It in a loop that makes its name has one line and many
        names, and an It whose body is a variable has no hook.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    $recordsByKey = Get-PSMutationRecordByKey -Run $Run
    $executed = @{}
    foreach ($t in $Run.Test) { $executed[$t.Key] = 1 + $executed[$t.Key] }
    foreach ($g in @($Run.Test | Group-Object -Property Path -CaseSensitive)) {
        $keys = @($g.Group.Key | Select-Object -Unique)
        $records = @(foreach ($k in $keys) { foreach ($r in $recordsByKey[$k]) { $r } })
        # As many records as tests with this name, and as many as tests on these lines.
        $clear = $records.Count -eq $g.Count -and $records.Count -eq (@(foreach ($k in $keys) { $executed[$k] }) | Measure-Object -Sum).Sum
        [pscustomobject]@{
            Name = $g.Name
            File = [string[]]@($keys | ForEach-Object { $_.Substring(0, $_.LastIndexOf(':')) } | Select-Object -Unique)
            Seconds = ($g.Group | Measure-Object -Property Seconds -Sum).Sum
            Record = $clear ? $records : $null
        }
    }
}

function Get-PSMutationHitText {
    # The commands and functions a test ran and how often, as one text. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Hit)
    return @(foreach ($i in ($Hit.Keys | Sort-Object)) { "$i=$($Hit[$i])" }) -join ','
}

function Test-PSMutationInBlock {
    # True when the test 'file:line' stands in the block 'file:first-last'. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Key, [Parameter(Mandatory)] [string]$Block)
    $file, $line = $Key -split ':(?=\d+$)'
    $blockFile, $first, $last = $Block -split ':(?=\d+-\d+$)|-(?=\d+$)'
    return $file -ceq $blockFile -and [int]$line -ge [int]$first -and [int]$line -le [int]$last
}

function Get-PSMutationRecordRead {
    # The state one record of a test can have read, by the test itself, the mocks around it and the
    # functions it ran. A name can come more than once. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Record,
        [Parameter(Mandatory)] [hashtable]$Use,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Function,
        [Parameter(Mandatory)] [int]$FirstFunction
    )
    $Use.Test[$Record.Key]
    foreach ($b in $Use.Block.Keys) { if (Test-PSMutationInBlock -Key $Record.Key -Block $b) { $Use.Block[$b] } }
    foreach ($i in $Record.Hit.Keys) { if ($i -ge $FirstFunction) { $Use.Function[$Function[$i - $FirstFunction]] } }
}

function Get-PSMutationUsedState {
    # The names of the state these records of one test can have read. Pure.
    [OutputType([string], [System.Collections.Generic.HashSet[string]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]]$Record,
        # From Get-PSMutationStateUse.
        [Parameter(Mandatory)] [hashtable]$Use,
        # The functions the recorder counted, and the index of the first of them in a Hit.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Function,
        [Parameter(Mandatory)] [int]$FirstFunction
    )
    $used = [System.Collections.Generic.HashSet[string]]::new([string[]]@('<files>', '<location>'))
    foreach ($n in $Use.Always) { [void]$used.Add($n) }
    foreach ($r in $Record) {
        foreach ($n in Get-PSMutationRecordRead -Record $r -Use $Use -Function $Function -FirstFunction $FirstFunction) {
            foreach ($one in $n) { [void]$used.Add($one) }
        }
    }
    return $used
}

function Get-PSMutationStateChange {
    # State name -> the tests of the whole run that left it other than they found it: { Place; End }.
    # Pure.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Record)
    $change = @{}
    for ($i = 0; $i -lt $Record.Count; $i++) {
        $r = $Record[$i]
        foreach ($name in @(@($r.Start.Keys) + @($r.End.Keys) | Select-Object -Unique)) {
            if ($r.Start[$name] -ceq $r.End[$name]) { continue }
            $change[$name] ??= [System.Collections.Generic.List[object]]::new()
            $change[$name].Add([pscustomobject]@{ Place = $i; End = $r.End[$name] })
        }
    }
    return $change
}

function Get-PSMutationSetupPlace {
    # Test file -> command -> the place of the first test before which that file's setup ran it. Pure.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Record)
    $first = @{}
    for ($i = 0; $i -lt $Record.Count; $i++) {
        $file = $Record[$i].Key.Substring(0, $Record[$i].Key.LastIndexOf(':'))
        if (-not $first.ContainsKey($file)) { $first[$file] = @{} }
        foreach ($c in $Record[$i].Setup.Keys) { if (-not $first[$file].ContainsKey($c)) { $first[$file][$c] = $i } }
    }
    return $first
}

function Test-PSMutationSetupDifference {
    # True when the setup of a test ran a command alone that no setup of its file had run by then in
    # the whole files, such as one an earlier file's cached value made unnecessary. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        # The same test's record in the whole files and alone.
        [Parameter(Mandatory)] $There, [Parameter(Mandatory)] $Here,
        # From Get-PSMutationSetupPlace.
        [Parameter(Mandatory)] [hashtable]$SetupPlace
    )
    $first = $SetupPlace[$There.Key.Substring(0, $There.Key.LastIndexOf(':'))]
    foreach ($c in $Here.Setup.Keys) { if (-not $first.ContainsKey($c) -or $first[$c] -gt $There.Place) { return $true } }
    return $false
}

function Get-PSMutationStateReason {
    # Why the state one record of a test found says that its run alone proves nothing, or nothing. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The record in the whole run, and the one alone.
        [Parameter(Mandatory)] $There,
        [Parameter(Mandatory)] $Here,
        [Parameter(Mandatory)] [string[]]$Used,
        # From Get-PSMutationStateChange.
        [Parameter(Mandatory)] [hashtable]$Change
    )
    foreach ($name in $Used) {
        if ($There.Start[$name] -cne $Here.Start[$name]) { return "finds another $name alone" }
        foreach ($c in $Change[$name]) {
            if ($c.Place -lt $There.Place -and $c.End -cne $There.Start[$name]) { return "an earlier test changes $name" }
        }
    }
}

function Get-PSMutationDistrustReason {
    <#
    .SYNOPSIS
        Why a kill by this test alone may not be one the whole files give, or nothing. Pure.
    .DESCRIPTION
        Asked of unmutated runs, so it asks for more than the same result: the same commands the same
        number of times, and the same value in everything the test can read. An earlier test that
        changed such a value counts too, even when it was put right again before this test: under a
        mutant it may not be.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # One of Get-PSMutationRecordedTest.
        [Parameter(Mandatory)] $Test,
        # Its run alone; $null when it had none.
        [Parameter(Mandatory)] [AllowNull()] $Alone,
        # Of the whole run: Get-PSMutationStateChange.
        [Parameter(Mandatory)] [hashtable]$Change,
        # Of the whole run: Get-PSMutationSetupPlace.
        [Parameter(Mandatory)] [hashtable]$SetupPlace,
        # Get-PSMutationUsedState's arguments but the records.
        [Parameter(Mandatory)] [hashtable]$Reader
    )
    if ($null -eq $Test.Record) { return 'no record of its own' }
    if ($null -eq $Alone) { return 'not run alone' }
    if ($Alone.Result -ne 'Passed') { return 'fails alone' }
    if ($Alone.Record.Count -ne $Test.Record.Count) { return 'runs another number of times alone' }
    $used = @(Get-PSMutationUsedState -Record @(@($Test.Record) + @($Alone.Record)) @Reader)
    $i = 0
    foreach ($there in $Test.Record) {
        $here = $Alone.Record[$i++]
        if ((Get-PSMutationHitText -Hit $there.Hit) -ne (Get-PSMutationHitText -Hit $here.Hit)) { return 'runs other code alone' }
        if (Test-PSMutationSetupDifference -There $there -Here $here -SetupPlace $SetupPlace) { return 'its setup runs other code alone' }
        $reason = Get-PSMutationStateReason -There $there -Here $here -Used $used -Change $Change
        if ($reason) { return $reason }
    }
}

function Get-PSMutationReach {
    # The indexes of the commands that ran for one test: in it, in its setup and in its teardown, in
    # the whole files and alone. Pure.
    [OutputType([System.Collections.Generic.HashSet[int]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Test,
        [Parameter(Mandatory)] [AllowNull()] $Alone,
        # The whole run, for what ran between this test and the next: its AfterEach is there.
        [Parameter(Mandatory)] $Run
    )
    $reach = [System.Collections.Generic.HashSet[int]]::new()
    $hits = @(
        foreach ($r in $Test.Record) {
            $r.Setup; $r.Hit
            $r.Place + 1 -lt $Run.Record.Count ? $Run.Record[$r.Place + 1].Setup : $Run.Tail
        }
        foreach ($r in $Alone.Record) { $r.Setup; $r.Hit }
    )
    foreach ($h in $hits) { foreach ($i in $h.Keys) { [void]$reach.Add($i) } }
    return , $reach
}

function Get-PSMutationSuiteSelection {
    <#
    .SYNOPSIS
        What one covering suite's records say about its tests, in the order they run. Pure.
    .OUTPUTS
        One { Name; File; Seconds; AloneSeconds; Reach; Distrust; Leaves } for each test. Distrust is
        the reason it is not trusted, empty when it is. Leaves is true when a run of it alone changes
        something outside the test, which a first pass would hand to the next mutant.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Run,
        # Test name -> its run alone.
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Alone,
        [Parameter(Mandatory)] [hashtable]$Reader
    )
    $place = @{ Change = Get-PSMutationStateChange -Record $Run.Record; SetupPlace = Get-PSMutationSetupPlace -Record $Run.Record }
    foreach ($t in Get-PSMutationRecordedTest -Run $Run) {
        $own = $Alone[$t.Name]
        [pscustomobject]@{
            Name = $t.Name; File = $t.File; Seconds = $t.Seconds; AloneSeconds = [double]$own.Seconds
            Reach = Get-PSMutationReach -Test $t -Alone $own -Run $Run
            Distrust = "$(Get-PSMutationDistrustReason -Test $t -Alone $own @place -Reader $Reader)"
            Leaves = @(foreach ($l in $own.Left) { $l }).Count -gt 0
        }
    }
}

function Get-PSMutationFirstPass {
    <#
    .SYNOPSIS
        The first pass of one mutant, or nothing when only the whole files are worth running. Pure.
    .DESCRIPTION
        Every test that reaches the line, trusted or not: leaving one out would change what the next
        one finds. None at all when that is no gain: the tests take too much of the whole files' time
        for how many of them can give the kill. And none when a run of one of them leaves something
        behind.
    .OUTPUTS
        { Name; File; Trusted; Seconds }: Seconds is what these tests took alone, for the deadline.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # From Get-PSMutationSuiteSelection.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Test,
        # The commands that decide the mutant's line.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [int[]]$Command
    )
    $reaching = @(foreach ($t in $Test) { if ($t.Reach.Overlaps($Command)) { $t } })
    $trusted = @(foreach ($t in $reaching) { if (-not $t.Distrust) { $t } })
    if ($trusted.Count -eq 0 -or @($reaching.Leaves) -contains $true) { return }
    $worth = ($Test | Measure-Object -Property Seconds -Sum).Sum * $script:PSMutationFirstPassShare * $trusted.Count / $reaching.Count
    if (($reaching | Measure-Object -Property Seconds -Sum).Sum -gt $worth) { return }
    return [pscustomobject]@{
        Name = [string[]]@($reaching.Name)
        File = [string[]]@($reaching.File | Select-Object -Unique)
        Trusted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($trusted.Name))
        Seconds = ($reaching | Measure-Object -Property AloneSeconds -Sum).Sum
    }
}

function Test-PSMutationQuickKill {
    # True when a finished first pass kills the mutant: it names the tests that failed, and every one
    # is trusted. A run that failed without a failed test -- in an AfterAll -- names none. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run, [Parameter(Mandatory)] $FirstPass)
    if ($Run.Result -ne 'Failed' -or $Run.FailedPath.Count -eq 0) { return $false }
    return $FirstPass.Trusted.IsSupersetOf([string[]]$Run.FailedPath)
}

function Get-PSMutationFirstPassTimeout {
    # The deadline of a first pass, in whole seconds: what its tests took alone times the factor, never
    # under the floor, and never over Cap -- the deadline of the whole files. Not times the workers
    # (#310): the tests were timed while the other workers ran theirs, so the load is in it. Pure.
    [OutputType([int])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$Seconds,
        # { Factor; Floor }: the run's timeoutFactor and timeoutFloorSeconds.
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [int]$Cap
    )
    return [int][math]::Min($Cap, [math]::Ceiling([math]::Max([double]$Rule.Floor, $Seconds * $Rule.Factor)))
}
