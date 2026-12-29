# The record a run makes of its unmutated tests when `selectedTests` is on: which test reaches which
# line, and what each test finds when it starts, once in the whole covering files and once alone.
# PSMutation.TestSelection.ps1 decides from it which tests a mutant tries first and which kill it.
#
# Made in worker processes of its own, over copies of the sandbox whose test files carry the calls
# that record. Both are gone before the first mutant, so nothing of this reaches one.

function Invoke-PSMutationRecorder {
    <#
    .SYNOPSIS
        The body one recording job runs in a worker process: the test files whole, or each named test
        in a run of its own, with what every test found and ran.
    .DESCRIPTION
        Its TEXT is what runs there, as Invoke-PSMutationChild's is, so it calls nothing of this
        module. Its variables and functions start with psmutant, because a test sees them.

        Lines are counted by breakpoints that stay for the whole job, read at the start and the end of
        each test. What runs between two tests is setup, counted apart.
    .OUTPUTS
        [string] { Command; Run } as serialized text, because a value handed over from a worker process
        keeps only its first levels. Each run: { Name; Result; Seconds; Record; Test; Tail; Left }.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'The calls in the test files reach the recorder by it, whatever scope or module a test runs in. Removed when the job ends.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'Read by the functions inside, which run in this scope.')]
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # This worker's sandbox, and the files in it, relative to it with forward slashes.
        [string]$psmutantRoot, [string[]]$psmutantTests, [string[]]$psmutantSource,
        # The commands to count, from an earlier job; empty finds them.
        [object[]]$psmutantCommand = @(),
        # The tests to run alone, by the path a filter matches; empty runs the files whole.
        [string[]]$psmutantAlone = @(),
        # From Get-PSMutationStateUse: the state to read, the $global: names among it, and the functions.
        [string[]]$psmutantWatch = @(), [string[]]$psmutantGlobal = @(), [string[]]$psmutantFunction = @()
    )
    function Get-PSMutantRecorderConfig($Filter) {
        $c = New-PesterConfiguration
        $c.Run.Path = [string[]]@(foreach ($t in $psmutantTests) { [WildcardPattern]::Escape("$psmutantRoot/$t") })
        $c.Run.PassThru = $true
        $c.Output.Verbosity = 'None'
        foreach ($ciFormat in $c.Output.PSObject.Properties['CIFormat']) { $ciFormat.Value = 'None' }
        $c.Filter.FullName = [string[]]@(foreach ($f in $Filter) { [WildcardPattern]::Escape($f) })
        return $c
    }
    function Get-PSMutantRecorderCommand {
        # What Pester's coverage counts, so a test reaches a line here exactly when the baseline would
        # call that line covered. No test has the name, so this runs none.
        $c = Get-PSMutantRecorderConfig -Filter "psmutant $([guid]::NewGuid())"
        $c.CodeCoverage.Enabled = $true
        $c.CodeCoverage.Path = [string[]]@(foreach ($s in $psmutantSource) { [WildcardPattern]::Escape("$psmutantRoot/$s") })
        $c.CodeCoverage.OutputPath = "$psmutantRoot/coverage.xml"
        foreach ($k in (Invoke-Pester -Configuration $c).CodeCoverage.CommandsMissed) {
            [pscustomobject]@{ File = [System.IO.Path]::GetRelativePath($psmutantRoot, $k.File).Replace('\', '/')
                StartLine = $k.StartLine; StartColumn = $k.StartColumn; EndLine = $k.EndLine }
        }
        Remove-Item -LiteralPath "$psmutantRoot/coverage.xml" -ErrorAction Ignore
    }
    function Get-PSMutantRecorderWritten([string]$Path) {
        # A path as it stands in serialized text, where some characters are written another way: a
        # TestDrive named Pester_x1ab has another underscore there, and an & is &amp;.
        return [System.Management.Automation.PSSerializer]::Serialize($Path) -replace '(?s)^.*<S>|</S>.*$'
    }
    function Get-PSMutantRecorderPrint($Value) {
        # A value as a short text that is equal for equal values in two processes. The names that
        # differ in every run are taken out: this sandbox, the TestDrive, a GUID, the process id. The lines are sorted,
        # because a hashtable gives its keys in another order in another process. A value that cannot be
        # read is equal to nothing. An object of a class is written out as far as one inside it, for speed.
        # A module says no more than which one it is, and takes most of a second to write out. A type
        # would be written out with its address.
        $Value = @(foreach ($v in $Value) { $v -is [System.Management.Automation.PSModuleInfo] ? $v.Path : $v -is [type] ? $v.FullName : (, $v) })
        try { $text = [System.Management.Automation.PSSerializer]::Serialize($Value, 2) }
        catch { return [guid]::NewGuid().ToString() }
        foreach ($own in $global:PSMutantRecorder.Written) { $text = $text.Replace($own, '') }
        $lines = ($text -replace "[0-9a-fA-F]{8}-?([0-9a-fA-F]{4}-?){3}[0-9a-fA-F]{12}|RefId=`"\d+`"|(?<!\d)$PID(?!\d)").Split("`n")
        [array]::Sort($lines, [System.StringComparer]::Ordinal)
        return [System.BitConverter]::ToString($global:PSMutantRecorder.Hash.ComputeHash([System.Text.Encoding]::UTF8.GetBytes([string]::Join("`n", $lines))))
    }
    function Get-PSMutantRecorderFile {
        foreach ($f in [System.IO.DirectoryInfo]::new($global:PSMutantRecorder.Root).EnumerateFiles('*', 'AllDirectories')) { $f }
    }
    function Get-PSMutantRecorderModule {
        # The loaded modules of this sandbox.
        foreach ($psmutantM in Get-Module) { if ($psmutantM.Path -and $psmutantM.Path.StartsWith($global:PSMutantRecorder.Own, [System.StringComparison]::OrdinalIgnoreCase)) { $psmutantM } }
    }
    function Get-PSMutantRecorderVariable([string]$psmutantName, [object[]]$psmutantModules, [hashtable]$psmutantBefore) {
        # Every variable of this name: the one a test sees from here, then each module's own.
        @(
            $psmutantBefore.Count ? ($psmutantBefore[$psmutantName] ?? $ExecutionContext.SessionState.PSVariable.Get("script:$psmutantName")) : $ExecutionContext.SessionState.PSVariable.Get($psmutantName)
            foreach ($psmutantM in $psmutantModules) { $psmutantM.SessionState.PSVariable.Get($psmutantName) }
        ).Where({ $_ })
    }
    function Get-PSMutantRecorderState {
        # What a test finds: every watched name with a value, the files of the sandbox, and the location.
        # Every name in here starts with psmutant: a watched name is looked up from here, and a test's own $m
        # would be hidden by another $m. -psmutantBefore gives the variables an earlier call found, so that a
        # test's own locals do not hide them.
        param([hashtable]$psmutantBefore = @{})
        $psmutantX = $global:PSMutantRecorder
        $psmutantX.Written = @($psmutantX.Root, $ExecutionContext.SessionState.PSVariable.GetValue('TestDrive', $psmutantX.Root) | ForEach-Object { Get-PSMutantRecorderWritten $_ })
        $psmutantModules = @(Get-PSMutantRecorderModule)
        $psmutantState = @{}
        $psmutantFound = @{}
        foreach ($psmutantName in $psmutantX.Watch) {
            if ($psmutantName.StartsWith('env:')) { $psmutantState[$psmutantName] = [string][System.Environment]::GetEnvironmentVariable($psmutantName.Substring(4)); continue }
            $psmutantVariables = @(Get-PSMutantRecorderVariable -psmutantName $psmutantName -psmutantModules $psmutantModules -psmutantBefore $psmutantBefore)
            if ($psmutantVariables.Count -eq 0) { continue }
            $psmutantFound[$psmutantName] = $psmutantVariables[0]
            $psmutantState[$psmutantName] = Get-PSMutantRecorderPrint -Value @(foreach ($psmutantV in $psmutantVariables) { , $psmutantV.Value })
        }
        $psmutantState['<files>'] = Get-PSMutantRecorderPrint -Value @(foreach ($psmutantF in Get-PSMutantRecorderFile) { "$($psmutantF.FullName) $($psmutantF.Length)" })
        $psmutantState['<location>'] = Get-PSMutantRecorderPrint -Value "$PWD"
        return @{ State = $psmutantState; Found = $psmutantFound }
    }
    function Get-PSMutantRecorderHit {
        # What ran since the last call: index -> times.
        $x = $global:PSMutantRecorder
        $hit = @{}
        for ($i = 0; $i -lt $x.Point.Count; $i++) {
            $times = $x.Point[$i].HitCount - $x.Count[$i]
            if ($times) { $hit[$i] = $times; $x.Count[$i] += $times }
        }
        return $hit
    }
    function Get-PSMutantRecorderLeftover {
        # What outlives a run in this process or this sandbox. LASTEXITCODE is set by Pester itself.
        $left = @{ '<location>' = "$PWD" }
        foreach ($e in [System.Environment]::GetEnvironmentVariables().GetEnumerator()) { $left["env:$($e.Key)"] = $e.Value }
        foreach ($name in $global:PSMutantRecorder.Global) {
            if ($name -eq 'lastexitcode') { continue }
            foreach ($v in Get-Variable -Name $name -Scope Global -ErrorAction Ignore) { $left["global:$name"] = Get-PSMutantRecorderPrint -Value @(, $v.Value) }
        }
        foreach ($f in Get-PSMutantRecorderFile) {
            $left[[System.IO.Path]::GetRelativePath($global:PSMutantRecorder.Root, $f.FullName)] = "$($f.Length) $($f.LastWriteTimeUtc.Ticks)"
        }
        return $left
    }
    function Invoke-PSMutantRecorderRun([string]$psmutantName) {
        # One run and what it left: the files whole, or the one test of this name.
        # As before each mutant: the next import has to read the file, not a module still loaded.
        Get-PSMutantRecorderModule | Remove-Module -Force
        $global:PSMutantRecorder.Record = [System.Collections.Generic.List[object]]::new()
        $null = Get-PSMutantRecorderHit
        $psmutantBefore = Get-PSMutantRecorderLeftover
        $psmutantResult = Invoke-Pester -Configuration (Get-PSMutantRecorderConfig -Filter @($psmutantName).Where({ $_ }))
        # The calls in the tests do nothing without it, and say nothing either.
        if (-not [object]::ReferenceEquals($global:PSMutantRecorder, $psmutantMine)) { throw 'the tests took the recorder away' }
        $psmutantAfter = Get-PSMutantRecorderLeftover
        [pscustomobject]@{
            Name = $psmutantName; Result = [string]$psmutantResult.Result; Seconds = $psmutantResult.Duration.TotalSeconds
            Record = $global:PSMutantRecorder.Record.ToArray(); Tail = Get-PSMutantRecorderHit
            Test = @(foreach ($t in $psmutantResult.Tests) {
                    if ($t.Executed -and -not $t.Skip) {
                        [pscustomobject]@{ Path = $t.Path -join '.'; Seconds = $t.Duration.TotalSeconds
                            Key = "$([System.IO.Path]::GetRelativePath($psmutantRoot, $t.ScriptBlock.File).Replace('\', '/')):$($t.StartLine)" }
                    }
                })
            Left = @(foreach ($k in @(@($psmutantBefore.Keys) + @($psmutantAfter.Keys) | Select-Object -Unique)) { if ($psmutantBefore[$k] -cne $psmutantAfter[$k]) { $k } })
        }
    }
    if ($psmutantCommand.Count -eq 0) { $psmutantCommand = @(Get-PSMutantRecorderCommand) }
    $psmutantOwn = $psmutantRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $global:PSMutantRecorder = @{
        Root = $psmutantRoot; Own = $psmutantOwn; Written = @(Get-PSMutantRecorderWritten $psmutantRoot); Watch = $psmutantWatch; Global = $psmutantGlobal
        Hash = [System.Security.Cryptography.SHA256]::Create()
        Point = @(
            foreach ($psmutantC in $psmutantCommand) { Set-PSBreakpoint -Script ([WildcardPattern]::Escape("$psmutantRoot/$($psmutantC.File)")) -Line $psmutantC.StartLine -Column $psmutantC.StartColumn -Action {} }
            foreach ($psmutantF in $psmutantFunction) { Set-PSBreakpoint -Command ([WildcardPattern]::Escape($psmutantF)) -Action {} }
        )
        Enter = {
            param($psmutantKey)
            $psmutantX = $global:PSMutantRecorder
            $psmutantSetup = Get-PSMutantRecorderHit
            $psmutantStart = Get-PSMutantRecorderState
            $psmutantX.Found = $psmutantStart.Found
            $psmutantX.Open = [pscustomobject]@{ Key = $psmutantKey; Setup = $psmutantSetup; Start = $psmutantStart.State; Hit = $null; End = $null }
            # Reading the state can run code of a module, which is not the test's.
            $null = Get-PSMutantRecorderHit
        }
        Leave = {
            $psmutantX = $global:PSMutantRecorder
            $psmutantX.Open.Hit = Get-PSMutantRecorderHit
            # A table that holds something, so that a test that found nothing still asks for the script's.
            $psmutantX.Open.End = (Get-PSMutantRecorderState -psmutantBefore ($psmutantX.Found + @{ '<left>' = '' })).State
            $psmutantX.Record.Add($psmutantX.Open)
            $null = Get-PSMutantRecorderHit
        }
    }
    $global:PSMutantRecorder.Count = [int[]]::new($global:PSMutantRecorder.Point.Count)
    $psmutantMine = $global:PSMutantRecorder
    try {
        $psmutantRun = foreach ($psmutantName in ($psmutantAlone.Count ? $psmutantAlone : @(''))) {
            Invoke-PSMutantRecorderRun -psmutantName $psmutantName
        }
    }
    finally {
        $psmutantMine.Point | Remove-PSBreakpoint
        Remove-Variable -Name PSMutantRecorder -Scope Global -ErrorAction Ignore
    }
    return [System.Management.Automation.PSSerializer]::Serialize([pscustomobject]@{ Command = $psmutantCommand; Run = @($psmutantRun) }, [int]::MaxValue)
}

# Recording a suite costs it whole once, slowed by the breakpoints, and each test that reaches a mutant
# once alone. Under this many mutants a suite does not win back even the first.
$script:PSMutationMapMinimumMutant = 10

# What one test alone costs beside its own time, in seconds: Pester finds the tests of its file again.
$script:PSMutationAloneOverhead = 0.25

# The number of the first recording worker, past any number a mutant's worker can have.
$script:PSMutationRecorderWorker = 100000

# How many tests one job runs alone. Small enough to spread a suite over the workers, large enough that
# setting the breakpoints, once for each job, costs little beside them.
$script:PSMutationAloneBatch = 40

function Get-PSMutationMappedSuite {
    <#
    .SYNOPSIS
        The covering suites with enough mutants to be worth recording, the slowest first. Pure.
    .OUTPUTS
        { Key; Tests; Source; Candidate; Seconds }: Source is the mutated files the suite covers.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests,
        # Mutate file -> seconds its suite took in the check of the workers.
        [Parameter(Mandatory)] [hashtable]$FileSeconds
    )
    $groups = @{}
    foreach ($c in $Candidates) {
        $tests = Get-PSMutationCoveringSuite -File $c.File -TestsByFile $TestsByFile -AllTests $AllTests
        $key = $tests -join "`n"
        if (-not $groups.ContainsKey($key)) {
            $groups[$key] = [pscustomobject]@{ Key = $key; Tests = $tests; Source = @(); Seconds = [double]$FileSeconds[$c.File]
                Candidate = [System.Collections.Generic.List[object]]::new()
                # Filled in as it is recorded.
                Whole = $null; Alone = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal); Fault = ''
                CandidateCommand = $null; FirstFunction = $null }
        }
        $groups[$key].Candidate.Add($c)
    }
    foreach ($g in @($groups.Values | Sort-Object -Property Seconds, Key -Descending)) {
        if ($g.Candidate.Count -lt $script:PSMutationMapMinimumMutant) { continue }
        $g.Source = [string[]]@($g.Candidate.File | Select-Object -Unique)
        $g
    }
}

function New-PSMutationRecorderSandbox {
    # Copies of the sandbox to record in, whose test files carry the recorder's calls.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only copies inside throwaway sandboxes; -WhatIf reaches the sandbox it creates.')]
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [Parameter(Mandatory)] [int]$Count,
        # In the primary sandbox.
        [Parameter(Mandatory)] [string[]]$TestFile
    )
    $hooked = foreach ($f in $TestFile) {
        $label = ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot
        [pscustomobject]@{ Path = $f; Text = Get-PSMutationRecordHook -Text ([System.IO.File]::ReadAllText($f)) -Label $label }
    }
    $roots = New-PSMutationWorkerSandbox -SandboxRoot $SandboxRoot -Subtrees $Subtrees -Count $Count
    foreach ($root in $roots) {
        foreach ($h in $hooked) {
            # With a byte-order mark, so that PowerShell reads the text as it was read here.
            [System.IO.File]::WriteAllText((Get-PSMutationWorkerPath -Path $h.Path -SandboxRoot $SandboxRoot -WorkerRoot $root),
                $h.Text, [System.Text.UTF8Encoding]::new($true))
        }
        $root
    }
}

function Start-PSMutationRecorderJob {
    # Start one recording job in a worker process, over that worker's own copy, without waiting.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an unmutated test run in a worker process this module owns.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$WorkerId,
        [Parameter(Mandatory)] [string]$Root,
        # { Suite; Alone; Argument }.
        [Parameter(Mandatory)] $Work,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    $ps = Get-PSMutationWarmShell -WorkerId $WorkerId -Process
    $ps.Commands.Clear()
    [void]$ps.AddScript(${function:Invoke-PSMutationRecorder}.ToString()).AddParameter('psmutantRoot', $Root).AddParameters($Work.Argument)
    return [pscustomobject]@{
        WorkerId = $WorkerId; Work = $Work; Shell = $ps; Async = $ps.BeginInvoke()
        Clock = [System.Diagnostics.Stopwatch]::StartNew(); TimeoutSeconds = $TimeoutSeconds
    }
}

function Receive-PSMutationRecorderJob {
    <#
    .SYNOPSIS
        What a recording job found, or $null and its reason when it found nothing: { Data; Fault }.
    .DESCRIPTION
        Nothing here stops the run. The suites passed in every worker just before this, and without a
        record a mutant runs its whole files, which is the exact answer.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string]$State)
    if ($State -ne 'Complete') {
        Stop-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        return [pscustomobject]@{ Data = $null; Fault = $State -eq 'Crashed' ? 'the tests ended the process' : 'the tests took too long' }
    }
    try { return [pscustomobject]@{ Data = [System.Management.Automation.PSSerializer]::Deserialize(($Job.Shell.EndInvoke($Job.Async) | Select-Object -Last 1)); Fault = '' } }
    catch {
        # Ended rather than reused: the breakpoints of a run that threw may still be set.
        Stop-PSMutationWarmRunspace -WorkerId $Job.WorkerId
        return [pscustomobject]@{ Data = $null; Fault = $_.Exception.GetBaseException().Message }
    }
}

function Get-PSMutationWholeRunFault {
    # Why a whole recorded run says nothing about its tests, or nothing. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    if ($Run.Result -ne 'Passed') { return 'its tests do not pass while they are recorded' }
    if (@($Run.Left).Count -gt 0) { return "its tests leave something behind: $(Join-PSMutationCappedList -Item $Run.Left)" }
}

function Get-PSMutationCandidateCommand {
    # The index of each candidate -> the commands that decide its line. Pure, apart from parsing the
    # source for the ranges of its [Parameter()] arguments.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidate,
        # As the recorder names them: File is relative.
        [Parameter(Mandatory)] [object[]]$Command,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $byFile = @{}
    for ($i = 0; $i -lt $Command.Count; $i++) {
        if (-not $byFile.ContainsKey($Command[$i].File)) { $byFile[$Command[$i].File] = [System.Collections.Generic.List[object]]::new() }
        $byFile[$Command[$i].File].Add([pscustomobject]@{ Index = $i; StartLine = $Command[$i].StartLine
                StartColumn = $Command[$i].StartColumn; EndLine = $Command[$i].EndLine })
    }
    $file = @{}
    $out = @{}
    foreach ($c in $Candidate) {
        $own = $byFile[(ConvertFrom-PSMutationSandboxPath -Path $c.File -SandboxRoot $SandboxRoot)]
        # Once for each file.
        $file[$c.File] ??= @{
            Line = $own ? (Get-PSMutationLineCommand -Command $own.ToArray()) : @{}
            Range = Get-PSMutationParamAttributeRange -Path $c.File
        }
        $lines = Get-PSMutationDecidingLine -Candidate $c -AttributeRanges $file[$c.File].Range
        $out[$c] = [int[]]@(foreach ($l in $lines) { foreach ($k in $file[$c.File].Line[$l]) { $k.Index } })
    }
    return $out
}

function Get-PSMutationAloneTest {
    <#
    .SYNOPSIS
        The tests of a recorded suite worth running alone: the ones that reach a mutant. Pure.
    .DESCRIPTION
        { Name; File }, or nothing when running them would take longer than half of what the suite's
        mutants would take if each ran it whole, which is about what a first pass can save.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Suite,
        [Parameter(Mandatory)] $Run,
        # From Get-PSMutationCandidateCommand.
        [Parameter(Mandatory)] [hashtable]$CandidateCommand
    )
    $wanted = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($commands in $CandidateCommand.Values) { $wanted.UnionWith([int[]]$commands) }
    $tests = @(foreach ($t in Get-PSMutationRecordedTest -Run $Run) {
            if ($null -ne $t.Record -and (Get-PSMutationReach -Test $t -Alone $null -Run $Run).Overlaps($wanted)) { $t }
        })
    $cost = ($tests | Measure-Object -Property Seconds -Sum).Sum + $tests.Count * $script:PSMutationAloneOverhead
    if ($cost * 2 -gt $Suite.Candidate.Count * $Suite.Seconds) { return }
    $tests | Select-Object -Property Name, File
}

function Get-PSMutationAloneWork {
    # The jobs that run these tests alone: batches of tests that stand in the same file. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Suite,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Test,
        [Parameter(Mandatory)] [object[]]$Command
    )
    foreach ($g in @($Test | Group-Object -Property { $_.File -join "`n" } -CaseSensitive)) {
        for ($i = 0; $i -lt $g.Count; $i += $script:PSMutationAloneBatch) {
            $argument = $Suite.Argument.Clone()
            $argument.psmutantTests = [string[]]@($g.Group.File | Select-Object -Unique)
            $argument.psmutantCommand = $Command
            $argument.psmutantAlone = [string[]]@(foreach ($t in $g.Group | Select-Object -Skip $i -First $script:PSMutationAloneBatch) { $t.Name })
            [pscustomobject]@{ Suite = $Suite; Argument = $argument }
        }
    }
}

function Add-PSMutationSuiteUse {
    # Give each suite what its recorder jobs are told, and what decides from their records: Argument
    # and Reader.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]]$Suite, [Parameter(Mandatory)] [string]$SandboxRoot)
    $source = @(foreach ($f in Get-ChildItem -LiteralPath $SandboxRoot -Recurse -File -Force) {
            if ($f.Extension -in '.ps1', '.psm1' -and $f.Name -notlike '*.Tests.ps1') { Get-PSMutationFileRead -Path $f.FullName }
        })
    $test = @{}
    foreach ($s in $Suite) {
        $own = @{}
        foreach ($f in Get-PSMutationBaselineTestFile -Path $s.Tests) {
            $label = ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot
            $test[$label] ??= Get-PSMutationFileRead -Path $f -Test
            $own[$label] = $test[$label]
        }
        $use = Get-PSMutationStateUse -Source $source -Test $own
        $function = [string[]]@($use.Function.Keys)
        $s | Add-Member -NotePropertyName Use -NotePropertyValue $use
        $s | Add-Member -NotePropertyName Function -NotePropertyValue $function
        $s | Add-Member -NotePropertyName Argument -NotePropertyValue @{
            psmutantTests = [string[]]@(foreach ($f in $s.Tests) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot })
            psmutantSource = [string[]]@(foreach ($f in $s.Source) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot })
            psmutantWatch = $use.Watch; psmutantGlobal = $use.Global; psmutantFunction = $function
        }
    }
}

function Complete-PSMutationRecorderJob {
    # Keep what one job found with its suite. A whole run queues the runs alone that follow from it.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string]$State)
    $suite = $Job.Work.Suite
    $got = Receive-PSMutationRecorderJob -Job $Job -State $State
    if ($suite.Whole) {
        # Tests whose runs alone were lost are not trusted; the others still are.
        foreach ($r in $got.Data.Run) { $suite.Alone[$r.Name] = $r }
        return
    }
    # A job that runs the files whole gives one run.
    $run, $null = $got.Data.Run
    $suite.Fault = $run ? "$(Get-PSMutationWholeRunFault -Run $run)" : $got.Fault
    if ($suite.Fault) { return }
    $suite.Whole = $run
    $suite.CandidateCommand = Get-PSMutationCandidateCommand -Candidate $suite.Candidate -Command $got.Data.Command -SandboxRoot $Schedule.SandboxRoot
    $suite.FirstFunction = $got.Data.Command.Count
    $tests = @(Get-PSMutationAloneTest -Suite $suite -Run $suite.Whole -CandidateCommand $suite.CandidateCommand)
    foreach ($w in Get-PSMutationAloneWork -Suite $suite -Test $tests -Command $got.Data.Command) { $Schedule.Queue.Enqueue($w) }
}

function Start-PSMutationQueuedRecording {
    # Give every free process its next job, as long as there are any.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts unmutated test runs in worker processes this module owns.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule, [Parameter(Mandatory)] [string[]]$Root, [Parameter(Mandatory)] [int]$TimeoutSeconds)
    while ($Schedule.Queue.Count -gt 0 -and ($w = Get-PSMutationFreeWorker -InFlight $Schedule.InFlight) -ge 0) {
        $Schedule.InFlight[$w] = Start-PSMutationRecorderJob -WorkerId ($w + $script:PSMutationRecorderWorker) -Root $Root[$w] `
            -Work $Schedule.Queue.Dequeue() -TimeoutSeconds $TimeoutSeconds
    }
}

function Complete-PSMutationFinishedRecording {
    # Take in every job that has ended, and free its process.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schedule)
    foreach ($job in @($Schedule.InFlight | Where-Object { $_ })) {
        Resume-PSMutationWorkerBreakpoint -WorkerId $job.WorkerId
        $state = Get-PSMutationJobState -Completed $job.Async.IsCompleted -Exited (Test-PSMutationWorkerExited -WorkerId $job.WorkerId) `
            -ElapsedSeconds $job.Clock.Elapsed.TotalSeconds -TimeoutSeconds $job.TimeoutSeconds
        if ($state -eq 'Running') { continue }
        $Schedule.InFlight[$job.WorkerId - $script:PSMutationRecorderWorker] = $null
        Complete-PSMutationRecorderJob -Schedule $Schedule -Job $job -State $state
    }
}

function Invoke-PSMutationRecording {
    <#
    .SYNOPSIS
        Record every suite, whole and then test by test, side by side in worker processes.
    .DESCRIPTION
        The processes are numbered after the mutants' own, which stay warm and untouched, and are
        ended before this returns or throws.
    #>
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]]$Suite,
        # The sandboxes to record in, one for each process.
        [Parameter(Mandatory)] [string[]]$Root,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    # What Wait-PSMutationWorker asks of a context.
    $context = [pscustomobject]@{ Process = $true; TimeoutSeconds = $TimeoutSeconds }
    $schedule = [pscustomobject]@{ InFlight = [object[]]::new($Root.Count); Queue = [System.Collections.Generic.Queue[object]]::new(); SandboxRoot = $SandboxRoot }
    foreach ($s in $Suite) { $schedule.Queue.Enqueue([pscustomobject]@{ Suite = $s; Argument = $s.Argument }) }
    try {
        while ($true) {
            Start-PSMutationQueuedRecording -Schedule $schedule -Root $Root -TimeoutSeconds $TimeoutSeconds
            if (@($schedule.InFlight | Where-Object { $_ }).Count -eq 0) { return }
            Wait-PSMutationWorker -Schedule $schedule -Context $context
            Complete-PSMutationFinishedRecording -Schedule $schedule
        }
    }
    finally {
        # Stopped, never closed: a process still running a test would be waited for.
        for ($w = 0; $w -lt $Root.Count; $w++) { Stop-PSMutationWarmRunspace -WorkerId ($w + $script:PSMutationRecorderWorker) }
    }
}

function Get-PSMutationFirstPassMap {
    <#
    .SYNOPSIS
        The first pass of each mutant that gets one: @{ FirstPass = @{ index -> pass }; Lines }.
    .DESCRIPTION
        Every covering suite with enough mutants is recorded in copies of the sandbox that are removed
        again. The index is the mutant's place in the candidates, and each pass carries its Suite.

        Lines says what was found, and names every suite whose mutants all run their whole files.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$TestsByFile,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AllTests,
        [Parameter(Mandatory)] [hashtable]$FileSeconds,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [Parameter(Mandatory)] [int]$Workers,
        # The deadline of one mutant. A job gets ten times this: it runs up to forty tests, slowed.
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    $suites = @(Get-PSMutationMappedSuite -Candidates $Candidates -TestsByFile $TestsByFile -AllTests $AllTests -FileSeconds $FileSeconds)
    if ($suites.Count -eq 0) { return @{ FirstPass = @{}; Lines = @(Get-PSMutationFirstPassLine -Suite @() -Total $Candidates.Count -Count 0 -SandboxRoot $SandboxRoot) } }
    Add-PSMutationSuiteUse -Suite $suites -SandboxRoot $SandboxRoot
    $files = [string[]]@(foreach ($s in $suites) { Get-PSMutationBaselineTestFile -Path $s.Tests }) | Select-Object -Unique
    $roots = @()
    try {
        $roots = [string[]]@(New-PSMutationRecorderSandbox -SandboxRoot $SandboxRoot -Subtrees $Subtrees -Count $Workers -TestFile $files)
        Invoke-PSMutationRecording -Suite $suites -Root $roots -SandboxRoot $SandboxRoot -TimeoutSeconds ($TimeoutSeconds * 10)
    }
    finally { foreach ($r in $roots) { Remove-PSMutationSandbox -SandboxRoot $r -Confirm:$false } }
    $passes = @{}
    foreach ($s in $suites) { Add-PSMutationSuitePass -Suite $s -Pass $passes }
    $byIndex = @{}
    for ($i = 0; $i -lt $Candidates.Count; $i++) { if ($passes.ContainsKey($Candidates[$i])) { $byIndex[$i] = $passes[$Candidates[$i]] } }
    return @{ FirstPass = $byIndex; Lines = @(Get-PSMutationFirstPassLine -Suite $suites -Total $Candidates.Count -Count $byIndex.Count -SandboxRoot $SandboxRoot) }
}

function Add-PSMutationSuitePass {
    # Add the first pass of each of one suite's mutants, keyed by the mutant.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Suite, [Parameter(Mandatory)] [hashtable]$Pass)
    if (-not $Suite.Whole) { return }
    $tests = @(Get-PSMutationSuiteSelection -Run $Suite.Whole -Alone $Suite.Alone `
            -Reader @{ Use = $Suite.Use; Function = $Suite.Function; FirstFunction = $Suite.FirstFunction })
    foreach ($c in $Suite.Candidate) {
        $first = Get-PSMutationFirstPass -Test $tests -Command $Suite.CandidateCommand[$c]
        if (-not $first) { continue }
        $first | Add-Member -NotePropertyName Suite -NotePropertyValue $Suite.Key
        $Pass[$c] = $first
    }
}

function Get-PSMutationFirstPassLine {
    # What the map found, for the console. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Suite,
        [Parameter(Mandatory)] [int]$Total,
        [Parameter(Mandatory)] [int]$Count,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    New-PSMutationLine -Role 'Muted' -Text "  Selected tests: $Count of $Total mutant(s) try the tests that reach their line first."
    foreach ($s in $Suite) {
        if (-not $s.Fault) { continue }
        $shown = @(foreach ($t in $s.Tests) { ConvertFrom-PSMutationSandboxPath -Path $t -SandboxRoot $SandboxRoot }) -join ', '
        New-PSMutationLine -Role 'Muted' -Text "  Every mutant of $shown runs the whole files: $($s.Fault)"
    }
}
