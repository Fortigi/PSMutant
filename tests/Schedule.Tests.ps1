# Which run a worker does next, and when a verdict counts. No run is started here, so this is the cheap
# covering suite of src/PSMutation.Schedule.ps1.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Verdict.ps1')
    . (Join-Path $src 'PSMutation.Schedule.ps1')

    # One mutant per letter, whose covering tests that letter names. A capital is a mutant whose run
    # gets a process of its own.
    function NewSchedule([string]$Suites = 'aaa', [int]$Workers = 1) {
        New-PSMutationSchedule -Workers $Workers -Suite ([string[]]$Suites.ToLowerInvariant().ToCharArray()) `
            -OwnProcess ([bool[]]@(foreach ($c in $Suites.ToCharArray()) { [char]::IsUpper($c) }))
    }

    # What an idle worker does next, as 'Mutant 3', 'Check 3' or 'None'.
    function Next($Schedule, [int]$WorkerId = 0) {
        $step = Get-PSMutationNextStep -Schedule $Schedule -WorkerId $WorkerId
        $step.Kind -eq 'None' ? 'None' : "$($step.Kind) $($step.Index)"
    }

    # Run one mutant from start to end in a worker, whichever is next there or -Index.
    function Run($Schedule, [int]$WorkerId = 0, [int]$Index = -1, [string]$Status = 'Killed') {
        if ($Index -lt 0) { $Index = (Get-PSMutationNextStep -Schedule $Schedule -WorkerId $WorkerId).Index }
        $proven = Register-PSMutationStart -Schedule $Schedule -WorkerId $WorkerId -Index $Index
        # As the runner does for every finished mutant: it no longer waits for a run.
        $row = [pscustomobject]@{ Status = $Status; KilledBy = @('t') }
        $job = [pscustomobject]@{ Index = $Index; WorkerId = $WorkerId; Proven = $proven }
        $null = Add-PSMutationSecondRun -Schedule $Schedule -Job $job -State 'Complete' -Row $row
        Add-PSMutationFinished -Schedule $Schedule -Job $job -Finished ([pscustomobject]@{ Row = $row })
    }

    function Check($Schedule, [bool]$Passed, [int]$WorkerId = 0, [int]$Index = -1) {
        if ($Index -lt 0) { $Index = (Get-PSMutationNextStep -Schedule $Schedule -WorkerId $WorkerId).Index }
        Add-PSMutationCheckResult -Schedule $Schedule -Passed $Passed -Job ([pscustomobject]@{ Index = $Index; WorkerId = $WorkerId })
    }

    function Recorded($Schedule) { @($Schedule.Parked.Keys | Sort-Object) -join ',' }
    function Again($Schedule) { @($Schedule.Again | ForEach-Object { "$($_.Index)@$($_.WorkerId)" }) -join ',' }
}

Describe 'Get-PSMutationFreeWorker' {
    It 'takes the LOWEST idle worker, so the choice is a fact rather than an enumeration order' {
        Get-PSMutationFreeWorker -InFlight @('busy', $null, $null) | Should-Be 1
    }

    It 'reports -1 when every worker is busy' {
        # Not 0 and not $null: the dispatch loop compares against zero to decide whether to stop,
        # and either of those would look like "worker 0 is free" and start a second mutant on a
        # [PowerShell] instance that is already running one, which throws.
        Get-PSMutationFreeWorker -InFlight @('busy', 'busy') | Should-Be -1
    }

    It 'binds an IDLE POOL, which is an array whose every element is null' {
        # PowerShell's mandatory check unwraps a single-element collection before testing it, so a
        # one-worker pool with nothing in flight is `@($null)` and binds as null -- refused unless
        # the parameter also says [AllowNull()]. The serial case, which every other test here
        # exercises, failed at the first dispatch while every parallel one bound fine.
        Get-PSMutationFreeWorker -InFlight ([object[]]::new(1)) | Should-Be 0
    }
}

Describe 'a kill waits for a check' {
    It 'is not recorded before the unmutated tests passed after it' {
        $s = NewSchedule
        1..3 | ForEach-Object { Next $s | Should-Be "Mutant $($_ - 1)"; Run $s }
        Recorded $s | Should-Be ''
        # Nothing is left to run, so the check comes now.
        Next $s | Should-Be 'Check 2'
        Check $s $true | Should-Be 'Passed'
        Recorded $s | Should-Be '0,1,2'
        Next $s | Should-Be 'None'
    }

    It 'is checked before the worker goes on to other tests, with its own' {
        $s = NewSchedule 'aab'
        Run $s; Run $s
        Next $s | Should-Be 'Check 1'
        $null = Check $s $true
        Recorded $s | Should-Be '0,1'
        Next $s | Should-Be 'Mutant 2'
        # The check was of other tests, so it proves nothing about this one.
        Run $s
        Recorded $s | Should-Be '0,1'
        Next $s | Should-Be 'Check 2'
    }

    It 'is checked after five mutants, then after twice as many, and never after more than twenty-five' {
        $s = NewSchedule ('a' * 100)
        $at = foreach ($i in 1..85) {
            Run $s
            if ((Next $s) -like 'Check*') { $i; $null = Check $s $true }
        }
        # Not the mutant right after a check: that one waits for nothing.
        $at -join ',' | Should-Be '5,16,37,63'
    }

    It 'is recorded at once when a check of the same tests passed right before it' {
        $s = NewSchedule ('a' * 60)
        1..5 | ForEach-Object { Run $s }
        $null = Check $s $true
        Run $s
        $s.Parked.ContainsKey(5) | Should-BeTrue
        # And only that one: what it left behind can have killed the next.
        Run $s
        $s.Parked.ContainsKey(6) | Should-BeFalse
    }

    It 'holds a survivor after it, and not one before it' {
        $s = NewSchedule
        Run $s -Status 'Survived'
        Recorded $s | Should-Be '0'
        Run $s
        Run $s -Status 'Survived'
        Recorded $s | Should-Be '0'
        $null = Check $s $true
        Recorded $s | Should-Be '0,1,2'
    }

    It 'needs no check when every mutant survived' {
        $s = NewSchedule
        1..3 | ForEach-Object { Run $s -Status 'Survived' }
        Next $s | Should-Be 'None'
    }

    It 'holds a mutant without a verdict too, unless that was known without a run' {
        $s = NewSchedule
        Run $s -Status 'RuntimeError'
        Recorded $s | Should-Be ''
        Register-PSMutationStart -Schedule $s -WorkerId 0 -Index 1 -Decided | Should-BeTrue
        # Taken, and nothing ran: the mutant before it is still the last one.
        Next $s | Should-Be 'Mutant 2'
        $s.Worker[0].Last | Should-Be 0
    }

    It 'counts what has run, also when it waits' {
        $s = NewSchedule 'aaaaaaaa' -Workers 2
        $s.Retired = 2
        $s.Pending.RemoveRange(0, 2)
        Run $s 0 -Status 'Survived'
        Run $s 0; Run $s 0
        Run $s 1
        Get-PSMutationFinishedCount -Schedule $s | Should-Be 6
    }

    It 'keeps the mutants of two workers apart' {
        $s = NewSchedule -Workers 2
        Run $s 0
        Run $s 1
        Run $s 1
        Next $s 0 | Should-Be 'Check 0'
        $null = Check $s $true -WorkerId 1
        Recorded $s | Should-Be '1,2'
    }
}

Describe 'a check that fails' {
    It 'records nothing, and gives each mutant that waited a run right after a check that passed' {
        $s = NewSchedule 'aaaa'
        1..2 | ForEach-Object { Run $s }
        # The third one in another state of the list: two have waited, two are left.
        Check $s $false -WorkerId 0 -Index 1 | Should-Be 'Failed'
        Recorded $s | Should-Be ''
        Again $s | Should-Be '0@0,1@0'
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        foreach ($i in 0, 1) {
            # Before every one of them, also after one that left nothing behind.
            Next $s | Should-Be "Check $i"
            $null = Check $s $true
            Next $s | Should-Be "Mutant $i"
            Run $s
            $s.Parked.ContainsKey($i) | Should-BeTrue
        }
        Again $s | Should-Be ''
        Next $s | Should-Be 'Mutant 2'
    }

    It 'replaces the worker again when it fails after one of those, whose own verdict stands' {
        $s = NewSchedule
        Run $s; Run $s
        $null = Check $s $false -WorkerId 0 -Index 1
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        $null = Check $s $true
        Run $s
        Check $s $false | Should-Be 'Failed'
        Recorded $s | Should-Be '0'
        Again $s | Should-Be '1@0'
    }

    It 'stops the run only after a second failure in a new worker' {
        $s = NewSchedule
        Run $s
        $null = Check $s $false -WorkerId 0 -Index 0
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        Check $s $false | Should-Be 'Suspect'
        Next $s | Should-Be 'Check 0'
        Check $s $false | Should-Be 'Stop'
    }

    It 'goes on when the second one passes, and can stop only after two new failures' {
        $s = NewSchedule
        Run $s
        $null = Check $s $false -WorkerId 0 -Index 0
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        $null = Check $s $false
        Check $s $true | Should-Be 'Passed'
        Next $s | Should-Be 'Mutant 0'
        Run $s
        # A mutant ran, so this failure is that mutant's.
        Check $s $false -WorkerId 0 -Index 1 | Should-Be 'Failed'
    }
}

Describe 'a run that needs the machine for itself' {
    It 'is the check after a failure in a new worker, once every other worker checked what it ran' {
        $s = NewSchedule 'aaaabbbb' -Workers 2
        Run $s 1
        Run $s 0
        $null = Check $s $false -WorkerId 1 -Index 0
        Register-PSMutationReplaced -Schedule $s -WorkerId 1
        Check $s $false -WorkerId 1 -Index 0 | Should-Be 'Suspect'
        # A file its test left in the temp folder often goes when that test passes.
        Next $s 1 | Should-Be 'None'
        Next $s 0 | Should-Be 'Check 1'
        $s.InFlight[0] = 'a check'
        $null = Check $s $true -WorkerId 0 -Index 1
        Next $s 1 | Should-Be 'None'
        $s.InFlight[0] = $null
        Next $s 0 | Should-Be 'None'
        Next $s 1 | Should-Be 'Check 0'
        $null = Check $s $true -WorkerId 1 -Index 0
        Next $s 0 | Should-Be 'Mutant 2'
    }

    It 'is the second run of a mutant that ran out of time, but not the check before it' {
        $s = NewSchedule 'aaaa' -Workers 2
        Run $s -WorkerId 0 -Index 0
        $s.Again.Add((New-PSMutationAgain -Index 1 -WorkerId 1 -Alone -Unnamed))
        $s.InFlight[0] = 'a mutant'
        Next $s 1 | Should-Be 'Check 1'
        $null = Check $s $true -WorkerId 1 -Index 1
        Next $s 1 | Should-Be 'None'
        $s.InFlight[0] = $null
        Next $s 1 | Should-Be 'Mutant 1'
        # The other one starts nothing, not even its check.
        Next $s 0 | Should-Be 'None'
    }

    It 'comes before every new mutant, also in the last worker, and one at a time' {
        $s = NewSchedule 'aaaa' -Workers 3
        $s.Again.Add((New-PSMutationAgain -Index 0 -WorkerId 2 -Alone -Unnamed))
        $s.Again.Add((New-PSMutationAgain -Index 1 -WorkerId 1 -Alone -Unnamed))
        0..2 | ForEach-Object { Next $s $_ } | Should-BeCollection @('None', 'Check 1', 'None')
    }

    It 'is not one that was killed without a failed test, which runs beside others' {
        $s = NewSchedule 'aaaa' -Workers 2
        $s.Again.Add((New-PSMutationAgain -Index 0 -WorkerId 1 -Unnamed))
        $null = Check $s $true -WorkerId 1 -Index 0
        $s.InFlight[0] = 'a mutant'
        Next $s 1 | Should-Be 'Mutant 0'
    }

    It 'gets another run after <Name>: <Expected>' -ForEach @(
        # What the run before was, whether this one ran out of time, and whether another one follows.
        @{ Name = 'a first kill by a test'; Before = $null; State = 'Complete'; KilledBy = @('t'); Expected = $false }
        @{ Name = 'a first crash'; Before = $null; State = 'Crashed'; KilledBy = @(); Expected = $true }
        @{ Name = 'a second crash'; Before = 'Unnamed'; State = 'Crashed'; KilledBy = @(); Expected = $false }
        # Beside other mutants, so this timeout is its first evidence of that kind.
        @{ Name = 'a crash and then a timeout'; Before = 'Unnamed'; State = 'Expired'; KilledBy = @(); Expected = $true }
        @{ Name = 'a timeout and then a crash'; Before = 'Alone'; State = 'Crashed'; KilledBy = @(); Expected = $false }
        @{ Name = 'a timeout alone'; Before = 'Alone'; State = 'Expired'; KilledBy = @(); Expected = $false }
        # It ran again because a check failed, not because of an unnamed kill, so this is the first one.
        @{ Name = 'a failed check and then a crash'; Before = 'Checked'; State = 'Crashed'; KilledBy = @(); Expected = $true }
        @{ Name = 'a failed check and then a kill by a test'; Before = 'Checked'; State = 'Complete'; KilledBy = @('t'); Expected = $false }
    ) {
        $s = NewSchedule
        if ($Before) { $s.Again.Add((New-PSMutationAgain -Index 0 -WorkerId 0 -Alone:($Before -eq 'Alone') -Unnamed:($Before -ne 'Checked'))) }
        # One that waits for its turn in the same worker.
        $s.Again.Add((New-PSMutationAgain -Index 1 -WorkerId 0))
        $row = [pscustomobject]@{ Status = ($State -eq 'Expired' ? 'TimedOut' : 'Killed'); KilledBy = $KilledBy }
        Add-PSMutationSecondRun -Schedule $s -Job ([pscustomobject]@{ Index = 0; WorkerId = 0 }) -State $State -Row $row |
            Should-Be $Expected
        # First in line, because the others can be waiting for it.
        $first = $Expected ? "0 0 $($State -eq 'Expired') True" : '1 0 False False'
        "$($s.Again[0].Index) $($s.Again[0].WorkerId) $($s.Again[0].Alone) $($s.Again[0].Unnamed)" | Should-Be $first
        $s.Again.Count | Should-Be ([int]$Expected + 1)
    }
}

Describe 'a worker that is gone before its check' {
    It 'gives its mutants back, in their old place' {
        $s = NewSchedule 'aaaaa'
        Run $s; Run $s
        Undo-PSMutationUnconfirmed -Schedule $s -WorkerId 0
        $s.Pending | Should-BeCollection @(0, 1, 2, 3, 4)
        $s.Worker[0].Open.Count | Should-Be 0
        $s.Again.Count | Should-Be 0
    }

    It 'gives the one that ended it a run of its own, so it does not end the next worker the same way' {
        $s = NewSchedule 'aaaaa'
        Run $s; Run $s
        Undo-PSMutationUnconfirmed -Schedule $s -WorkerId 0 -LastEndedIt
        $s.Pending | Should-BeCollection @(0, 2, 3, 4)
        Again $s | Should-Be '1@0'
    }

    It 'starts its mutants over when the next run is in another shell than theirs' {
        # Else the check of a clean new process approves what they did in the old one.
        $s = NewSchedule 'aaaaa'
        $old, $new = [object]::new(), [object]::new()
        foreach ($n in 1, 2) { Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell $old; Run $s }
        # The same shell, and a mutant that is decided without one.
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell $old
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell $null
        $s.Worker[0].Open.Count | Should-Be 2
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell $new
        $s.Worker[0].Open.Count | Should-Be 0
        $s.Pending | Should-BeCollection @(0, 2, 3, 4)
        # The last one runs by itself, so each such loss leaves fewer to run together.
        Again $s | Should-Be '1@0'
        $s.Worker[0].New | Should-BeTrue
        [object]::ReferenceEquals($s.Worker[0].Shell, $new) | Should-BeTrue
    }

    It 'keeps the mutants that had a process of their own, whatever the next shell is' {
        # Each of them gets another one. Taken for a lost process, they would start over every time.
        $s = NewSchedule 'AAAA'
        foreach ($n in 1, 2, 3) { Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell ([object]::new()); Run $s }
        $s.Worker[0].Open.Count | Should-Be 3
        # One of the other kind among them did leave its traces in the process that is gone.
        $s = NewSchedule 'Aa'
        Run $s -Index 0
        Run $s -Index 1
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell ([object]::new())
        $s.Worker[0].Open.Count | Should-Be 0
    }

    It 'checks the mutants of a shared process before one with its own, though the tests are the same' {
        # That one ends the shared process, and what the mutants left in it goes unseen.
        $s = NewSchedule 'aaAAa'
        Run $s; Run $s
        Next $s | Should-Be 'Check 1'
        $null = Check $s $true
        Next $s | Should-Be 'Mutant 2'
        Run $s; Run $s
        Next $s | Should-Be 'Check 3'
    }

    It 'takes another shell as it is when no mutant waited' {
        $s = NewSchedule
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell ([object]::new())
        $s.Worker[0].New | Should-BeFalse
        # One that waits is enough.
        Run $s
        Register-PSMutationShell -Schedule $s -WorkerId 0 -Shell ([object]::new())
        Again $s | Should-Be '0@0'
    }

    It 'has nothing to give back when no mutant waited' {
        $s = NewSchedule 'aa'
        Undo-PSMutationUnconfirmed -Schedule $s -WorkerId 0 -LastEndedIt
        $s.Again.Count | Should-Be 0
        $s.Pending | Should-BeCollection @(0, 1)
    }

    It 'keeps a check that passed there, because only unmutated tests ran since' {
        $s = NewSchedule
        $s.Again.Add((New-PSMutationAgain -Index 0 -WorkerId 0))
        $null = Check $s $true
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        # A suite that needs a new sandbox after every run would otherwise be checked forever.
        Next $s | Should-Be 'Mutant 0'
    }
}

Describe 'New-PSMutationSchedule' {
    It 'has nothing to do without mutants' {
        $s = New-PSMutationSchedule -Workers 2 -Suite @() -OwnProcess @()
        $s.InFlight.Count | Should-Be 2
        $s.Worker.Count | Should-Be 2
        $step = Get-PSMutationNextStep -Schedule $s -WorkerId 1
        "$($step.Kind) $($step.Index)" | Should-Be 'None -1'
    }

    It 'starts with nothing retired, and workers in which nothing ran' {
        $s = NewSchedule
        $s.Retired | Should-Be 0
        $w = $s.Worker[0]
        "$($w.Last) [$($w.Green)] $($w.New) $($w.Suspect)" | Should-Be '-1 [] False -1'
    }
}

Describe 'the first mutant counts like any other' {
    # Its number is 0, which is easily taken for "none".
    It 'as the one whose tests failed in a new worker, also in the first worker' {
        $s = NewSchedule 'aaaa' -Workers 2
        Run $s -WorkerId 1 -Index 0
        $s.Worker[0].Suspect = 1
        Get-PSMutationAloneWorker -Schedule $s | Should-Be 0
        Test-PSMutationIdle -Schedule $s | Should-BeTrue
        Test-PSMutationIdle -Schedule $s -Checked | Should-BeFalse
        Next $s 1 | Should-Be 'Check 0'
        Next $s 0 | Should-Be 'None'
        $s.Worker[0].Suspect = -1
        Get-PSMutationAloneWorker -Schedule $s | Should-Be -1
        $s.InFlight[0] = 'a mutant'
        Test-PSMutationIdle -Schedule $s | Should-BeFalse
    }

    It 'as the next one, when it was given back' {
        $s = NewSchedule 'aaaa' -Workers 2
        Run $s -WorkerId 1 -Index 0
        Run $s -WorkerId 0 -Index 1
        Undo-PSMutationUnconfirmed -Schedule $s -WorkerId 1
        # The same tests, so the kill that waits here can wait longer.
        Next $s 0 | Should-Be 'Mutant 0'
    }

    It 'as the only one that waited in the worker it ended' {
        $s = NewSchedule
        Run $s
        Undo-PSMutationUnconfirmed -Schedule $s -WorkerId 0 -LastEndedIt
        Again $s | Should-Be '0@0'
        $s.Pending | Should-BeCollection @(1, 2)
    }
}

Describe 'what a worker remembers' {
    It 'is no mutant and no suspicion after a check: passed <Passed>' -ForEach @(@{ Passed = $true }, @{ Passed = $false }) {
        $s = NewSchedule
        Run $s
        $null = Check $s $Passed -WorkerId 0 -Index 0
        "$($s.Worker[0].Last) $($s.Worker[0].Suspect)" | Should-Be '-1 -1'
    }

    It 'is no mutant once it is replaced' {
        $s = NewSchedule
        Run $s
        Register-PSMutationReplaced -Schedule $s -WorkerId 0
        "$($s.Worker[0].Last) $($s.Worker[0].New)" | Should-Be '-1 True'
    }

    It 'tells tests apart whose paths differ only in case' {
        # Not through NewSchedule, where a capital says something else.
        $s = New-PSMutationSchedule -Workers 1 -Suite @('a', 'A') -OwnProcess @($false, $false)
        Run $s
        Next $s | Should-Be 'Check 0'
        $null = Check $s $true
        $s.Again.Add((New-PSMutationAgain -Index 1 -WorkerId 0))
        Next $s | Should-Be 'Check 1'
        Register-PSMutationStart -Schedule $s -WorkerId 0 -Index 1 | Should-BeFalse
    }
}
