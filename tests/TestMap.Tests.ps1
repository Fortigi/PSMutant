# The record of the unmutated tests. The recorder itself runs here, in this process, over a small
# fixture; the jobs around it are handed what it would give, and no worker process starts.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    foreach ($f in 'PSMutation.Operators.ps1', 'PSMutation.Sandbox.ps1', 'PSMutation.Pester.ps1', 'PSMutation.Output.ps1', 'PSMutation.Coverage.ps1',
        'PSMutation.Verdict.ps1', 'PSMutation.TestSelection.ps1', 'PSMutation.Runner.ps1', 'PSMutation.Preparation.ps1',
        'PSMutation.StateUse.ps1', 'PSMutation.TestMap.ps1') { . (Join-Path $src $f) }
    function script:New-Dir { $d = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $d); $d }
}

Describe 'Invoke-PSMutationRecorder' {
    BeforeAll {
        # With characters that serialized text writes another way.
        $script:root = Join-Path (New-Dir) 'a_x1ab & b'
        [void](New-Item -ItemType Directory -Path (Join-Path $script:root 'src'), (Join-Path $script:root 'tests [x]'))
        @'
$script:loaded = 1
class Unreadable : System.Collections.IEnumerable { [System.Collections.IEnumerator] GetEnumerator() { throw 'no' } }; class Box { $In; Box($v) { $this.In = $v } }
function Get-Double {
    param($n)
    return $n * 2
}
function Get-Cached {
    if ($null -eq $script:cache) {
        $script:cache = Get-Double 3
    }
    return $script:cache
}
function Get-Never { 1 }
'@ | Set-Content (Join-Path $script:root 'src/v.psm1') -Encoding utf8
        $text = @'
BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/v.psm1')
    $script:drive = "$TestDrive/a"
    $script:own = "$PSScriptRoot [$([guid]::NewGuid())]"
    $script:deep, $script:deeper = & (Get-Module v) { [Box]::new([Box]::new(1)); [Box]::new([Box]::new([Box]::new(1))) }
    $script:table = @{ one = 1; two = 2; three = 3 }
    $script:own_module = Get-Module v
    $script:same_process = 'a--b'; $script:loaded = 5; $script:rooted = "a$(Split-Path -Parent $PSScriptRoot)b"; $script:driven = "a$($TestDrive)b"; $script:process = "a-$PID-b"; $script:number = "1$($PID)2"; $script:type = [string]
    $script:module_path = "$((Get-Module v).Path)"
    $script:bad = & (Get-Module v) { , [Unreadable]::new() }
    Get-Double 0
}
Describe 'd' {
    BeforeEach { $script:each = Get-Double 1 }
    It 'fills [the] cache' { Get-Cached | Should -Be 6 }
    It 'case <n>' -ForEach @(@{ n = 1 }, @{ n = 2 }) { Get-Double $n | Should -Be ($n * 2) }
    It 'reads the cache' { Get-Cached | Should -Be 6; $late = 1; $late | Should -Be 1 }
    It 'leaves things' {
        $script:late = 'x'
        [System.IO.File]::WriteAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'left.txt'), 'x')
        $env:PSMUT_RECORDER_FIXTURE = 'left'; $env:PSMUT_RECORDER_CASE = 'CASE'; $script:deep.In.In = 2; $script:deeper.In.In.In = 2; $global:PSMutRecorderFixture = 'left'
        1 | Should -Be 1
    }
    It 'after it' { 1 | Should -Be 1 }
    It 'skipped' -Skip { 1 }
    AfterAll { Get-Double 9 }
}
'@
        $script:label = 'tests [x]/v.Tests.ps1'
        [System.IO.File]::WriteAllText((Join-Path $script:root $script:label), (Get-PSMutationRecordHook -Text $text -Label $script:label))
        # Short names a test can use as well. The fixture sets none of them, and one that whoever
        # started this run has set is left out, because the recorder runs in this process here.
        $script:ordinary = 'x', 'm', 'v', 'i', 'key', 'state', 'found', 'before', 'variables', 'modules', 'setup', 'start', 'hit', 'times', 'value' |
            Where-Object { -not (Get-Variable -Name $_ -ErrorAction Ignore) }
        $script:argument = @{ psmutantRoot = $script:root; psmutantTests = @($script:label); psmutantSource = @('src/v.psm1')
            psmutantWatch = @('cache', 'drive', 'own', 'table', 'bad', 'n', 'late', 'env:PSMUT_RECORDER_FIXTURE', 'nowhere', 'own_module', 'module_path', 'deep', 'deeper', 'process', 'number', 'type', 'same_process', 'loaded', 'rooted', 'driven') + $script:ordinary
            psmutantGlobal = @('psmutrecorderfixture', 'lastexitcode'); psmutantFunction = @('Get-Never', 'Get-Double') }
        function script:Clear-Left {
            Remove-Item (Join-Path $script:root 'left.txt') -ErrorAction Ignore
            foreach ($e in 'PSMUT_RECORDER_FIXTURE', 'PSMUT_RECORDER_CASE') { Remove-Item "env:$e" -ErrorAction Ignore }
            Remove-Variable -Name PSMutRecorderFixture -Scope Global -ErrorAction Ignore
        }
        function script:Record { param([hashtable]$Extra = @{})
            # An error in the recorder has to be seen: CI runs under Stop as well.
            $ErrorActionPreference = 'Stop'
            Clear-Left
            [System.Environment]::SetEnvironmentVariable('PSMUT_RECORDER_CASE', 'case')
            $was = @(Get-PSBreakpoint).Count
            $global:LASTEXITCODE = 7
            $got = [System.Management.Automation.PSSerializer]::Deserialize((Invoke-PSMutationRecorder @script:argument @Extra))
            $script:breakpointsLeft = @(Get-PSBreakpoint).Count - $was
            return $got
        }
        $script:whole = Record
        $script:run = $script:whole.Run[0]
        $script:alone = Record @{ psmutantCommand = @($script:whole.Command | Select-Object -SkipLast 1); psmutantAlone = @('d.reads the cache', 'd.fills [the] cache', 'd.leaves things') }
        # Command -> its index, by the line it starts on. Line 1 is the module's own code.
        $script:at = @{}
        for ($i = 0; $i -lt $script:whole.Command.Count; $i++) { $script:at[[int]$script:whole.Command[$i].StartLine] = $i }
        function script:Entry { param([string]$Line) , @($script:run.Record | Where-Object { $_.Key -eq "$($script:label):$Line" }) }
        # The text the recorder gives a value that holds nothing of its own run.
        function script:Get-Expected { param([string]$Value)
            $lines = ([System.Management.Automation.PSSerializer]::Serialize(@($Value), 2) -replace 'RefId="\d+"').Split("`n")
            [array]::Sort($lines, [System.StringComparer]::Ordinal)
            [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]::Join("`n", $lines))))
        }
    }
    AfterAll { Clear-Left; Remove-Module v -Force -ErrorAction Ignore }

    It 'finds the commands that coverage counts, in every file asked for' {
        (@($script:at.Keys) | Sort-Object) -join ',' | Should-Be '1,2,5,8,9,11,13'
        $command = $script:whole.Command[$script:at[8]]
        "$($command.File) $($command.StartColumn) $($command.EndLine)" | Should-Be 'src/v.psm1 9 8'
        # Its own coverage file, which the first test would find, is gone again.
        Test-Path (Join-Path $script:root 'coverage.xml') | Should-BeFalse
    }

    It 'names every test that ran, with its line, and none that did not' {
        "$($script:run.Result) $($script:run.Name)" | Should-Be 'Passed '
        @($script:run.Test | ForEach-Object { "$($_.Path)@$($_.Key.Split(':')[1])" } | Sort-Object) -join '|' |
            Should-Be 'd.after it@24|d.case <n>@16|d.case <n>@16|d.fills [the] cache@15|d.leaves things@18|d.reads the cache@17'
        @($script:run.Test | Where-Object { $_.Key -notlike 'tests ?x]/v.Tests.ps1:*' }).Count | Should-Be 0
        @($script:run.Test | Where-Object { $_.Seconds -le 0 }).Count | Should-Be 0
        $script:run.Seconds | Should-BeGreaterThan 0
        $script:run.Record.Count | Should-Be 6
    }

    It 'counts what each test ran, and apart from it what ran before' {
        # The first call fills the cache, through Get-Double; the second only reads it.
        $double = $script:at[5]; $called = $script:whole.Command.Count
        $first = (Entry 15)[0]
        "$($first.Hit[$double]) $($first.Hit[$script:at[9]]) $($first.Hit[$script:at[11]]) $($first.Hit[$called + 1])" | Should-Be '1 1 1 1'
        # The BeforeAll once and the BeforeEach once.
        "$($first.Setup[$double]) $($first.Setup[$script:at[1]])" | Should-Be '2 1'
        $second = (Entry 17)[0]
        $second.Hit.ContainsKey($script:at[9]) | Should-BeFalse
        $second.Hit[$script:at[11]] | Should-Be 1
        $second.Setup[$double] | Should-Be 1
        $second.Setup.ContainsKey($script:at[1]) | Should-BeFalse
        # A function nobody called counts nothing, and the AfterAll is in what is left over.
        @($script:run.Record | Where-Object { $_.Hit.ContainsKey($called) }).Count | Should-Be 0
        $script:run.Tail[$double] | Should-Be 1
        (Entry 16).Count | Should-Be 2
    }

    It 'reads what a test finds, in the test file and in the module under test' {
        $first = (Entry 15)[0]
        # Nothing has set the cache yet, which is a value of its own in the module.
        $first.Start['cache'] | Should-NotBe $first.End['cache']
        (Entry 17)[0].Start['cache'] | Should-Be $first.End['cache']
        $first.Start.ContainsKey('nowhere') | Should-BeFalse
        # The data of a case, which is the test's own.
        $cases = Entry 16
        $cases[0].Start['n'] | Should-NotBe $cases[1].Start['n']
    }

    It 'never takes a variable of its own for one of the test' {
        # A recorder with an $x of its own would read that one, and miss the $x a test left behind.
        foreach ($r in $script:run.Record) {
            @($script:ordinary | Where-Object { $r.Start.ContainsKey($_) -or $r.End.ContainsKey($_) }) -join ',' | Should-Be ''
        }
    }

    It 'takes a module for its path' {
        # Written out as an object, one module costs most of a second for every test.
        $first = (Entry 15)[0]
        $first.Start['module_path'] | Should-NotBeNull
        $first.Start['own_module'] | Should-Be $first.Start['module_path']
    }

    It 'finds the same in a test that changes nothing, also for a name the module has too' {
        $first = (Entry 15)[0]
        $first.Start['loaded'] | Should-NotBeNull
        $first.End['loaded'] | Should-Be $first.Start['loaded']
    }

    It 'leaves the process id out of a text, and not a part of another number' {
        $first = (Entry 15)[0]
        $first.Start['process'] | Should-Be $first.Start['same_process']
        $first.Start['number'] | Should-Be (Get-Expected "1$($PID)2")
        $first.Start['type'] | Should-Be (Get-Expected 'System.String')
        # The folders of this run, whatever characters are in them.
        $first.Start['rooted'] | Should-Be (Get-Expected 'ab')
        $first.Start['driven'] | Should-Be (Get-Expected 'ab')
    }

    It 'looks into an object as far as one object in another' {
        $entry = (Entry 18)[0]
        # A value further down is not compared: writing out everything takes too long for each test.
        "$($entry.Start['deep'] -ceq $entry.End['deep']) $($entry.Start['deeper'] -ceq $entry.End['deeper'])" | Should-Be 'False True'
    }

    It 'sees what a test leaves in its file, and not its locals' {
        (Entry 17)[0].End.ContainsKey('late') | Should-BeFalse
        (Entry 18)[0].Start.ContainsKey('late') | Should-BeFalse
        (Entry 18)[0].End.ContainsKey('late') | Should-BeTrue
        (Entry 24)[0].Start['late'] | Should-Be (Entry 18)[0].End['late']
        foreach ($name in 'env:PSMUT_RECORDER_FIXTURE', '<files>') {
            (Entry 18)[0].Start[$name] | Should-NotBe (Entry 18)[0].End[$name]
            (Entry 24)[0].Start[$name] | Should-Be (Entry 18)[0].End[$name]
        }
        (Entry 18)[0].End['env:PSMUT_RECORDER_FIXTURE'] | Should-Be 'left'
        (Entry 18)[0].Start['<location>'] | Should-Be (Entry 18)[0].End['<location>']
    }

    It 'gives equal values the same text in another run, and a value it cannot read never' {
        $other = $script:alone.Run[1].Record[0]
        $other.Key | Should-Be "$($script:label):15"
        # A folder of its own, a GUID and the order of a table differ in every run.
        foreach ($name in 'drive', 'own', 'table', '<files>', '<location>') { $other.Start[$name] | Should-Be (Entry 15)[0].Start[$name] }
        $other.Start['bad'] | Should-NotBe (Entry 15)[0].Start['bad']
        $other.Start['drive'] | Should-NotBe $other.Start['own']
    }

    It 'runs each named test on its own, from the start' {
        @($script:alone.Run | ForEach-Object { "$($_.Name) $($_.Result) $(@($_.Record).Count)" }) -join '|' |
            Should-Be 'd.reads the cache Passed 1|d.fills [the] cache Passed 1|d.leaves things Passed 1'
        # Alone it has to fill the cache itself: the module of the run before it is gone.
        foreach ($i in 0, 1) { $script:alone.Run[$i].Record[0].Hit[$script:at[9]] | Should-Be 1 }
        # The commands it was given are the ones it counts, and gives back.
        $script:alone.Command.Count | Should-Be ($script:whole.Command.Count - 1)
    }

    It 'says what a run left behind, by name, and nothing for one that left nothing' {
        (@($script:run.Left) | Sort-Object) -join '|' | Should-Be 'env:PSMUT_RECORDER_CASE|env:PSMUT_RECORDER_FIXTURE|global:psmutrecorderfixture|left.txt'
        @($script:alone.Run[0].Left).Count | Should-Be 0
        @($script:alone.Run[2].Left).Count | Should-Be 4
    }

    It 'leaves no breakpoint and no variable of its own' {
        $script:breakpointsLeft | Should-Be 0
        Should-BeNull -Actual (Get-Variable -Name PSMutantRecorder -Scope Global -ErrorAction Ignore)
    }

    It 'has no record to give when a test took the recorder away' {
        # Without the refusal it gives a run with no records, or none at all, which reads like a suite without tests.
        $label = 'tests [x]/w.Tests.ps1'
        [System.IO.File]::WriteAllText((Join-Path $script:root $label), "Describe 'w' { It 'takes it' { Remove-Variable -Name PSMutantRecorder -Scope Global } }")
        $argument = $script:argument.Clone()
        $argument.psmutantTests = @($label)
        { Invoke-PSMutationRecorder @argument } | Should-Throw -ExceptionMessage 'the tests took the recorder away'
        # Only those of the fixture: a coverage run removes its own as lines run.
        @(Get-PSBreakpoint | Where-Object { "$($_.Script)".Contains((Split-Path -Leaf $script:root)) }).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationMappedSuite' {
    It 'is each suite with ten mutants or more, the slowest first, with its files' {
        $c = @(foreach ($f in @('a') * 9 + @('b') * 6 + @('c') * 4 + @('d') * 10) { [pscustomobject]@{ File = $f } })
        $got = @(Get-PSMutationMappedSuite -Candidates $c -TestsByFile @{ a = @('ta'); b = @('t1', 't2'); c = @('t1', 't2') } -AllTests @('all') -FileSeconds @{ a = 9; b = 2; c = 2; d = 3 })
        ($got | ForEach-Object { "$($_.Tests -join '+') $($_.Source -join '+') $($_.Candidate.Count) $($_.Seconds)" }) -join '|' | Should-Be 'all d 10 3|t1+t2 b+c 10 2'
        $got[1].Key | Should-Be "t1`nt2"
        # Names of tests differ by case.
        $got[1].Alone['x'] = 1
        $got[1].Alone.ContainsKey('X') | Should-BeFalse
    }
    It 'is none without candidates' {
        @(Get-PSMutationMappedSuite -Candidates @() -TestsByFile @{} -AllTests @() -FileSeconds @{}).Count | Should-Be 0
    }
}

Describe 'New-PSMutationRecorderSandbox' {
    It 'gives copies whose test files carry the calls, and leaves the primary as it was' {
        $primary = New-Dir
        [void](New-Item -ItemType Directory -Path (Join-Path $primary 'tests'))
        $a = Join-Path $primary 'tests/a.Tests.ps1'; $b = Join-Path $primary 'tests/b.Tests.ps1'
        Set-Content -LiteralPath $a, $b -Value "It 'x' { 'caf$([char]233)' }" -Encoding utf8
        $roots = @(New-PSMutationRecorderSandbox -SandboxRoot $primary -Subtrees @('tests') -Count 2 -TestFile @($a))
        try {
            $roots.Count | Should-Be 2
            foreach ($r in $roots) {
                # Read as a script is, so a byte-order mark counts.
                $text = (Get-Command (Join-Path $r 'tests/a.Tests.ps1')).ScriptBlock.ToString()
                $text | Should-BeLikeString "*Enter 'tests/a.Tests.ps1:1'*caf$([char]233)*"
                [System.IO.File]::ReadAllBytes((Join-Path $r 'tests/a.Tests.ps1'))[0] | Should-Be 0xEF
                Get-Content (Join-Path $r 'tests/b.Tests.ps1') -Raw | Should-NotBeLikeString '*Enter*'
            }
            Get-Content $a -Raw | Should-NotBeLikeString '*Enter*'
        }
        finally { $roots | ForEach-Object { Remove-Item $_ -Recurse -Force } }
    }
}

Describe 'one recording job' {
    It 'has a number no worker of the mutants can have' {
        $script:PSMutationRecorderWorker | Should-Be 100000
    }

    It 'runs the recorder in a worker process, over that worker''s copy' {
        $shell = [powershell]::Create()
        try {
            Mock Get-PSMutationWarmShell { $shell }
            Mock Get-Item { }
            [void]$shell.AddScript('an earlier job')
            # A source and a test that are not there: only what the job is told is asked here.
            $root = New-Dir
            $job = Start-PSMutationRecorderJob -WorkerId 7 -Root $root -Work ([pscustomobject]@{ Argument = @{ psmutantTests = @('t'); psmutantSource = @() } }) -TimeoutSeconds 9
            Should-Invoke Get-PSMutationWarmShell -Exactly 1 -ParameterFilter { $WorkerId -eq 7 -and $Process }
            $command = $shell.Commands.Commands
            $command.Count | Should-Be 1
            $command[0].CommandText | Should-Be ${function:Invoke-PSMutationRecorder}.ToString()
            (@($command[0].Parameters | ForEach-Object { "$($_.Name)=$($_.Value)" }) | Sort-Object) -join '|' | Should-Be "psmutantRoot=$root|psmutantSource=|psmutantTests=t"
            "$($job.WorkerId) $($job.TimeoutSeconds) $($job.Clock.IsRunning)" | Should-Be '7 9 True'
            $job.Work.Argument.psmutantTests | Should-Be 't'
        }
        finally { $shell.Stop(); $shell.Dispose() }
    }

    It 'hands back what the recorder found' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript('"noise"; [System.Management.Automation.PSSerializer]::Serialize([pscustomobject]@{ Run = 5 })')
        $got = Receive-PSMutationRecorderJob -Job ([pscustomobject]@{ WorkerId = 7; Shell = $shell; Async = $shell.BeginInvoke() }) -State 'Complete'
        "$($got.Data.Run) [$($got.Fault)]" | Should-Be '5 []'
    }

    It 'ends the worker of a job that failed, and says why, without stopping the run' -ForEach @(
        @{ State = 'Crashed'; Fault = 'the tests ended the process' }
        @{ State = 'Expired'; Fault = 'the tests took too long' }
        @{ State = 'Complete'; Fault = 'it broke' }
    ) {
        Mock Stop-PSMutationWarmRunspace { }
        $shell = [powershell]::Create()
        [void]$shell.AddScript('throw "it broke"')
        $got = Receive-PSMutationRecorderJob -Job ([pscustomobject]@{ WorkerId = 7; Shell = $shell; Async = $shell.BeginInvoke() }) -State $State
        Should-BeNull -Actual $got.Data
        $got.Fault | Should-Be $Fault
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq 7 }
    }
}

Describe 'Get-PSMutationWholeRunFault' {
    It 'is [<Expected>] for <Result> and <Left>' -ForEach @(
        @{ Result = 'Passed'; Left = @(); Expected = '' }
        @{ Result = 'Failed'; Left = @(); Expected = 'its tests do not pass while they are recorded' }
        @{ Result = 'Passed'; Left = @('c'); Expected = 'its tests leave something behind: c' }
        @{ Result = 'Passed'; Left = @('env:A', 'b.txt'); Expected = 'its tests leave something behind: env:A; b.txt' }
    ) {
        "$(Get-PSMutationWholeRunFault -Run ([pscustomobject]@{ Result = $Result; Left = $Left }))" | Should-Be $Expected
    }
}

Describe 'Get-PSMutationCandidateCommand' {
    It 'gives a mutant the commands that decide its line, in its own file' {
        $root = New-Dir
        $a = Join-Path $root 'a.ps1'; $b = Join-Path $root 'b.ps1'; $c = Join-Path $root 'c.ps1'
        "function F {`n    param([Parameter(Mandatory = `$true)] `$x)`n    `$x`n}" | Set-Content -LiteralPath $a -Encoding utf8 -NoNewline
        Set-Content -LiteralPath $b, $c -Value '1'
        $command = @(
            [pscustomobject]@{ File = 'b.ps1'; StartLine = 1; StartColumn = 1; EndLine = 2 }
            [pscustomobject]@{ File = 'a.ps1'; StartLine = 3; StartColumn = 5; EndLine = 3 }
            [pscustomobject]@{ File = 'b.ps1'; StartLine = 1; StartColumn = 4; EndLine = 1 }
        )
        $offset = (Get-Content $a -Raw).IndexOf('$true')
        $cands = @(
            [pscustomobject]@{ File = $a; Line = 3; StartOffset = 90; EndOffset = 91 }
            # In the argument of an attribute, where the lines of the body decide.
            [pscustomobject]@{ File = $a; Line = 2; StartOffset = $offset; EndOffset = $offset + 5 }
            [pscustomobject]@{ File = $a; Line = 2; StartOffset = 0; EndOffset = 1 }
            [pscustomobject]@{ File = $b; Line = 1; StartOffset = 0; EndOffset = 1 }
            [pscustomobject]@{ File = $b; Line = 2; StartOffset = 0; EndOffset = 1 }
            # A file with no command at all.
            [pscustomobject]@{ File = $c; Line = 1; StartOffset = 0; EndOffset = 1 }
        )
        $got = Get-PSMutationCandidateCommand -Candidate $cands -Command $command -SandboxRoot $root
        @($cands | ForEach-Object { $got[$_] -join '+' }) -join '|' | Should-Be '1|1||0+2|0|'
    }
}

Describe 'which tests run alone' {
    BeforeAll {
        function script:Whole { param([int]$Tests = 3, [double]$Seconds = 1)
            [pscustomobject]@{ Result = 'Passed'; Left = @(); Seconds = 1; Tail = @{}
                Test = @(for ($i = 0; $i -lt $Tests; $i++) { [pscustomobject]@{ Path = "d.$i"; Key = "t:$i"; Seconds = $Seconds } })
                Record = @(for ($i = 0; $i -lt $Tests; $i++) { [pscustomobject]@{ Key = "t:$i"; Setup = @{}; Start = @{}; End = @{}; Hit = @{ $i = 1 } } }) }
        }
        function script:Suite { param([int]$Mutants = 10, [double]$Seconds = 1) [pscustomobject]@{ Candidate = @(1) * $Mutants; Seconds = $Seconds
                Argument = @{ psmutantTests = @('t'); psmutantWatch = @('w') } } }
    }
    It 'is the ones that reach a mutant and have a record' {
        $run = Whole 4
        # The third has no record of its own.
        $run.Record = @($run.Record | Where-Object Key -NE 't:2')
        $got = @(Get-PSMutationAloneTest -Suite (Suite) -Run $run -CandidateCommand @{ x = [int[]]@(1); y = [int[]]@(2, 3); z = [int[]]@() })
        ($got | ForEach-Object { "$($_.Name) $($_.File)" }) -join '|' | Should-Be 'd.1 t|d.3 t'
    }
    It 'is none when that takes more than half of what the mutants would take' {
        # Two tests of a second and a quarter each take 2.5: worth it from 5 seconds of mutants on.
        # The mutants take 2 seconds each.
        $reach = @{ x = [int[]]@(1, 2) }
        @(Get-PSMutationAloneTest -Suite (Suite 3 2) -Run (Whole) -CandidateCommand $reach).Count | Should-Be 2
        @(Get-PSMutationAloneTest -Suite (Suite 5) -Run (Whole) -CandidateCommand $reach).Count | Should-Be 2
        @(Get-PSMutationAloneTest -Suite (Suite 2 2) -Run (Whole) -CandidateCommand $reach).Count | Should-Be 0
    }
    It 'is none when none reaches a mutant' {
        @(Get-PSMutationAloneTest -Suite (Suite) -Run (Whole) -CandidateCommand @{ x = [int[]]@(9) }).Count | Should-Be 0
    }
    It 'runs them in batches of forty, each with only the files its tests stand in' {
        $tests = @(foreach ($i in 1..41) { [pscustomobject]@{ Name = "a$i"; File = @('a') } }) + [pscustomobject]@{ Name = 'both'; File = @('a', 'b') }
        $suite = Suite
        $got = @(Get-PSMutationAloneWork -Suite $suite -Test $tests -Command @('c1', 'c2'))
        ($got | ForEach-Object { "$($_.Argument.psmutantTests -join '+') $($_.Argument.psmutantAlone.Count) $($_.Argument.psmutantAlone[0]) $($_.Argument.psmutantCommand -join '+') $($_.Argument.psmutantWatch)" }) -join '|' |
            Should-Be 'a 40 a1 c1+c2 w|a 1 a41 c1+c2 w|a+b 1 both c1+c2 w'
        [object]::ReferenceEquals($got[0].Suite, $suite) | Should-BeTrue
        # The whole run's own arguments are not changed by it.
        $suite.Argument.Count | Should-Be 2
    }
}

Describe 'Add-PSMutationSuiteUse' {
    It 'tells a suite''s jobs what its tests and all the code can read' {
        $root = New-Dir
        [void](New-Item -ItemType Directory -Path (Join-Path $root 'src'), (Join-Path $root 'tests'))
        Set-Content (Join-Path $root 'src/a.ps1') -Value 'function Get-A { $global:fromA }'
        Set-Content (Join-Path $root 'src/m.psm1') -Value 'function Get-M { $fromM }'
        Set-Content (Join-Path $root 'src/data.txt') -Value 'function Get-T { $fromText }'
        $t = Join-Path $root 'tests/a.Tests.ps1'; $u = Join-Path $root 'tests/u.Tests.ps1'
        Set-Content -LiteralPath $t -Value "It 'x' { `$fromTest }"
        Set-Content -LiteralPath $u -Value "It 'x' { `$fromOther }"
        $suites = @([pscustomobject]@{ Tests = @($t); Source = @((Join-Path $root 'src/a.ps1')) }, [pscustomobject]@{ Tests = @($t, $u); Source = @() })
        Mock Get-PSMutationFileRead { & $script:realRead -Path $Path -Test:$Test }
        $script:realRead = ${function:Get-PSMutationFileRead}
        Add-PSMutationSuiteUse -Suite $suites -SandboxRoot $root
        ($suites[0].Argument.psmutantWatch | Sort-Object) -join ',' | Should-Be 'froma,fromm,fromtest'
        ($suites[1].Argument.psmutantWatch | Sort-Object) -join ',' | Should-Be 'froma,fromm,fromother,fromtest'
        "$($suites[0].Argument.psmutantTests) $($suites[0].Argument.psmutantSource) $($suites[0].Argument.psmutantGlobal)" | Should-Be 'tests/a.Tests.ps1 src/a.ps1 froma'
        ($suites[0].Function | Sort-Object) -join ',' | Should-Be 'Get-A,Get-M'
        $suites[0].Argument.psmutantFunction -join ',' | Should-Be ($suites[0].Function -join ',')
        @($suites[0].Use.Test.Keys) -join ',' | Should-Be 'tests/a.Tests.ps1:1'
    }
}

Describe 'Complete-PSMutationRecorderJob' {
    BeforeEach {
        $script:schedule = [pscustomobject]@{ Queue = [System.Collections.Generic.Queue[object]]::new(); SandboxRoot = 'root' }
        $script:suite = [pscustomobject]@{ Whole = $null; Alone = @{}; Fault = ''; CandidateCommand = $null; FirstFunction = 0; Candidate = @('c') }
        $script:job = [pscustomobject]@{ Work = [pscustomobject]@{ Suite = $script:suite } }
        Mock Get-PSMutationCandidateCommand { @{ c = [int[]]@(1) } }
        Mock Get-PSMutationAloneTest { 'test' }
        Mock Get-PSMutationAloneWork { 'work1', 'work2' }
    }
    It 'keeps a whole run, and queues the runs alone that follow' {
        Mock Receive-PSMutationRecorderJob { [pscustomobject]@{ Fault = ''; Data = [pscustomobject]@{ Command = @('a', 'b'); Run = @([pscustomobject]@{ Result = 'Passed'; Left = @() }) } } }
        Complete-PSMutationRecorderJob -Schedule $script:schedule -Job $script:job -State 'Complete'
        "$($script:suite.Whole.Result) $($script:suite.FirstFunction) $($script:suite.CandidateCommand.c) [$($script:suite.Fault)]" | Should-Be 'Passed 2 1 []'
        $script:schedule.Queue.ToArray() -join ',' | Should-Be 'work1,work2'
        Should-Invoke Get-PSMutationAloneWork -Exactly 1 -ParameterFilter { $Test[0] -eq 'test' -and $Command.Count -eq 2 }
    }
    It 'keeps why a whole run is no use, and queues nothing' -ForEach @(
        @{ Data = $null; Fault = 'the tests took too long'; Expected = 'the tests took too long' }
        @{ Data = [pscustomobject]@{ Command = @('a'); Run = @([pscustomobject]@{ Result = 'Failed'; Left = @() }) }; Fault = ''; Expected = 'its tests do not pass while they are recorded' }
    ) {
        $script:got = [pscustomobject]@{ Fault = $Fault; Data = $Data }
        Mock Receive-PSMutationRecorderJob { $script:got }
        Complete-PSMutationRecorderJob -Schedule $script:schedule -Job $script:job -State 'Expired'
        $script:suite.Fault | Should-Be $Expected
        Should-BeNull -Actual $script:suite.Whole
        $script:schedule.Queue.Count | Should-Be 0
    }
    It 'keeps the runs alone by name, and loses only those of a job that failed' {
        $script:suite.Whole = 'whole'
        Mock Receive-PSMutationRecorderJob { [pscustomobject]@{ Fault = ''; Data = [pscustomobject]@{ Run = @([pscustomobject]@{ Name = 'a' }, [pscustomobject]@{ Name = 'b' }) } } }
        Complete-PSMutationRecorderJob -Schedule $script:schedule -Job $script:job -State 'Complete'
        Mock Receive-PSMutationRecorderJob { [pscustomobject]@{ Fault = 'gone'; Data = $null } }
        Complete-PSMutationRecorderJob -Schedule $script:schedule -Job $script:job -State 'Crashed'
        (@($script:suite.Alone.Keys) | Sort-Object) -join ',' | Should-Be 'a,b'
        "$($script:suite.Whole) [$($script:suite.Fault)]" | Should-Be 'whole []'
    }
}

Describe 'Invoke-PSMutationRecording' {
    BeforeEach {
        $script:started = [System.Collections.Generic.List[string]]::new()
        $script:ended = [System.Collections.Generic.List[string]]::new()
        Mock Start-PSMutationRecorderJob {
            $script:started.Add("$($WorkerId - $script:PSMutationRecorderWorker) $Root $($Work.Suite) $($Work.Argument) $TimeoutSeconds")
            [pscustomobject]@{ WorkerId = $WorkerId; Work = $Work; Clock = [System.Diagnostics.Stopwatch]::StartNew(); TimeoutSeconds = $Work.Limit ?? 60
                Async = [pscustomobject]@{ IsCompleted = -not $Work.Limit; AsyncWaitHandle = [System.Threading.ManualResetEvent]::new(-not $Work.Limit) } }
        }
        Mock Complete-PSMutationRecorderJob {
            $script:ended.Add("$($Job.Work.Suite) $State")
            if ("$($Job.Work.Suite)" -ne 's1') { return }
            $Schedule.Queue.Enqueue([pscustomobject]@{ Suite = 'more'; Argument = 'x'; Limit = 0.3 })
            $Schedule.Queue.Enqueue([pscustomobject]@{ Suite = 'slow'; Argument = 'x'; Limit = 0.9 })
        }
        Mock Stop-PSMutationWarmRunspace { }
        $script:realWait = ${function:Wait-PSMutationWorker}
        Mock Wait-PSMutationWorker { & $script:realWait -Schedule $Schedule -Context $Context }
        $script:suites = @(foreach ($n in 1..3) { [pscustomobject]@{ Argument = "a$n" } | Add-Member -MemberType ScriptMethod -Name ToString -Value { "s$($this.Argument[1])" } -Force -PassThru })
    }
    It 'runs every job, the ones a job adds too, and no more at once than there are copies' {
        Invoke-PSMutationRecording -Suite $script:suites -Root @('r0', 'r1') -SandboxRoot 'sb' -TimeoutSeconds 9
        ($script:started | Select-Object -First 2) -join '|' | Should-Be '0 r0 s1 a1 9|1 r1 s2 a2 9'
        ($script:ended | Sort-Object) -join '|' | Should-Be 'more Expired|s1 Complete|s2 Complete|s3 Complete|slow Expired'
        # Its workers are processes, which can die without completing their job.
        Should-Invoke Wait-PSMutationWorker -Exactly 0 -ParameterFilter { -not $Context.Process }
    }
    It 'ends its own workers, also when it throws, and no other' {
        Mock Complete-PSMutationRecorderJob { throw 'broken' }
        { Invoke-PSMutationRecording -Suite $script:suites -Root @('r0', 'r1') -SandboxRoot 'sb' -TimeoutSeconds 9 } | Should-Throw -ExceptionMessage 'broken'
        Should-Invoke Stop-PSMutationWarmRunspace -Exactly 2
        foreach ($w in 0, 1) { Should-Invoke Stop-PSMutationWarmRunspace -Exactly 1 -ParameterFilter { $WorkerId -eq $script:PSMutationRecorderWorker + $w } }
        # Past any number a mutant's worker has.
        $script:PSMutationRecorderWorker | Should-BeGreaterThan 9999
    }
}

Describe 'Get-PSMutationFirstPassMap' {
    BeforeEach {
        $script:map = @{ TestsByFile = @{ a = @('/sb/ta'); b = @('/sb/tb', '/sb/tc') }; AllTests = @('/sb/ta', '/sb/tb'); FileSeconds = @{ a = 2; b = 1 }; SandboxRoot = '/sb'; Subtrees = @('src'); Workers = 2; TimeoutSeconds = 6 }
        $script:cands = @(foreach ($f in @('a') * 9 + @('b') * 10 + 'c' + 'a') { [pscustomobject]@{ File = $f } })
        Mock Add-PSMutationSuiteUse { }
        Mock Get-PSMutationBaselineTestFile { $Path }
        Mock New-PSMutationRecorderSandbox { 'copy1', 'copy2' }
        Mock Remove-PSMutationSandbox { }
        Mock Invoke-PSMutationRecording { $Suite[0].Whole = 'run'; $Suite[1].Fault = 'why not' }
        Mock Get-PSMutationSuiteSelection { 'tests' }
        # The second mutant of the suite has a command that no test reaches.
        Mock Get-PSMutationFirstPass { if ($Command[0] -eq 1) { [pscustomobject]@{ Name = @('n') } } }
    }
    It 'gives a pass to each mutant that has one, by its place, and says what it did' {
        Mock Invoke-PSMutationRecording {
            $Suite[0].Whole = 'run'; $Suite[1].Fault = 'why not'
            $Suite[0].CandidateCommand = @{}
            for ($i = 0; $i -lt 10; $i++) { $Suite[0].CandidateCommand[$Suite[0].Candidate[$i]] = [int[]]@([int]($i -ne 1)) }
        }
        $got = Get-PSMutationFirstPassMap @script:map -Candidates $script:cands
        ($got.FirstPass.Keys | Sort-Object) -join ',' | Should-Be '0,2,3,4,5,6,7,8,20'
        $got.FirstPass[20].Suite | Should-Be '/sb/ta'
        ($got.Lines | ForEach-Object Text) -join '|' |
            Should-Be '  Selected tests: 9 of 21 mutant(s) try the tests that reach their line first.|  Every mutant of tb, tc runs the whole files: why not'
        Should-Invoke New-PSMutationRecorderSandbox -Exactly 1 -ParameterFilter { $Count -eq 2 -and ($TestFile -join ',') -eq '/sb/ta,/sb/tb,/sb/tc' }
        # Ten times one mutant's deadline.
        Should-Invoke Invoke-PSMutationRecording -Exactly 1 -ParameterFilter { $TimeoutSeconds -eq 60 -and ($Root -join ',') -eq 'copy1,copy2' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 2
        # A run that nobody watches must not stop to ask.
        Should-Invoke Remove-PSMutationSandbox -Exactly 2 -ParameterFilter { $PesterBoundParameters.Confirm -eq $false }
    }
    It 'records nothing without a suite that is worth it' {
        $got = Get-PSMutationFirstPassMap @script:map -Candidates @($script:cands | Select-Object -First 9)
        $got.FirstPass.Count | Should-Be 0
        ($got.Lines | ForEach-Object Text) -join '|' | Should-Be '  Selected tests: 0 of 9 mutant(s) try the tests that reach their line first.'
        Should-Invoke New-PSMutationRecorderSandbox -Exactly 0
    }
    It 'removes its copies when the recording throws' {
        Mock Invoke-PSMutationRecording { throw 'broken' }
        { Get-PSMutationFirstPassMap @script:map -Candidates $script:cands } | Should-Throw -ExceptionMessage 'broken'
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy1' }
        Should-Invoke Remove-PSMutationSandbox -Exactly 1 -ParameterFilter { $SandboxRoot -eq 'copy2' }
    }
}
