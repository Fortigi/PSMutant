# What an outcome says about a mutant, and the row the report publishes. No run is started here, so
# this is the cheap covering suite of src/PSMutation.Verdict.ps1.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    . (Join-Path $src 'PSMutation.Coverage.ps1')
    . (Join-Path $src 'PSMutation.Verdict.ps1')
}

Describe 'Get-PSMutationFirstLine' {
    It 'gives the first line that is not blank, trimmed' {
        Get-PSMutationFirstLine -Message "`r`n  `r`n  Expected 1.`r`n  at line 3" | Should-Be 'Expected 1.'
    }

    It 'gives an empty string, not $null, for a message without one: <name>' -ForEach @(
        @{ Name = 'blank lines'; Message = "`r`n  `n" }
        @{ Name = 'empty'; Message = '' }
    ) {
        $line = Get-PSMutationFirstLine -Message $Message
        Should-BeTrue -Actual ($line -is [string])
        $line | Should-Be ''
    }
}

Describe 'Get-PSMutationRunFailure' {
    It 'caps the names at ten and counts the rest' {
        $eleven = @(1..11 | ForEach-Object { "T.$_" })
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = $eleven })
        $f | Should-Be ' Failed: T.1; T.2; T.3; T.4; T.5; T.6; T.7; T.8; T.9; T.10 (and 1 more).'
    }

    It 'names exactly ten without counting a remainder' {
        # The boundary: ten names is the cap, not past it.
        $ten = @(1..10 | ForEach-Object { "T.$_" })
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = $ten })
        $f | Should-Be ' Failed: T.1; T.2; T.3; T.4; T.5; T.6; T.7; T.8; T.9; T.10.'
    }

    It 'sends the reader to the file alone when no test failed and Pester reported no error' {
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @() })
        $f | Should-Be ' No test failed, and Pester reported no error of a block or a test file: run the file alone in a new session to see it.'
    }

    It 'gives what Pester reported when no test failed (#329)' {
        # A failed AfterAll, or a TestDrive Pester could not remove, fails no test, and the file run
        # alone passes when the failure is the worker's own. The error is the one clue.
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('Add-One: locked') })
        $f | Should-Be ' No test failed, but Pester reported: Add-One: locked.'
    }

    It 'ends an error that ends its own sentence with one full stop' {
        # Measured: the error of a TestDrive that Pester could not remove ends with a full stop.
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('Add-One: in use by another process.') })
        $f | Should-Be ' No test failed, but Pester reported: Add-One: in use by another process.'
    }

    It 'caps the errors at ten and counts the rest' {
        $eleven = @(1..11 | ForEach-Object { "E.$_" })
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = $eleven })
        $f | Should-Be ' No test failed, but Pester reported: E.1; E.2; E.3; E.4; E.5; E.6; E.7; E.8; E.9; E.10 (and 1 more).'
    }

    It 'names a failed test, and not the error of its block' {
        # Pester 6.1.0 replaces the error of a failed BeforeAll, which fails its tests, with the text
        # of its own guard for break and continue.
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one'); Errors = @('A: guard text') })
        $f | Should-Be ' Failed: A.one.'
    }

    It 'gives the error of the block when no failed test carries one' {
        # A failed BeforeAll: Pester keeps its error on the block, so the names alone say nothing.
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one', 'A.two'); Unexplained = 2; Errors = @('A: setup failed.') })
        $f | Should-Be ' Failed: A.one; A.two. None of them carried an error, but Pester reported: A: setup failed.'
    }

    It 'leaves the error of the block out when one failed test carries its own' {
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked', 'A.two'); Unexplained = 1; Errors = @('A: teardown') })
        $f | Should-Be ' Failed: A.one -- locked; A.two.'
    }

    It 'leaves out the guard text that Pester 6.1.0 puts in place of the error, and keeps the rest' {
        $guard = "A: A 'break' or 'continue' statement with a label that does not match any enclosing loop escaped from your code."
        $run = [pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one'); Unexplained = 1; Errors = @($guard) }
        Get-PSMutationRunFailure -Run $run |
            Should-Be ' Failed: A.one.'
        $run.Errors = @($guard, 'B: setup failed')
        Get-PSMutationRunFailure -Run $run |
            Should-Be ' Failed: A.one. None of them carried an error, but Pester reported: B: setup failed.'
    }

    It 'gives the error of each failed test, with one full stop after the last (#329)' {
        # The file run alone in a new session passes when the failure is the worker's own, so the
        # error is the one clue. Measured on Pester 6: an assertion message ends with a full stop.
        $f = Get-PSMutationRunFailure -Run ([pscustomobject]@{ Result = 'Failed'; KillerReason = @('A.one -- locked', 'A.two -- Expected 1, but got 2.') })
        $f | Should-Be ' Failed: A.one -- locked; A.two -- Expected 1, but got 2.'
    }
}

Describe 'Get-PSMutationVerdict' {
    It 'reports Survived only when the suite still fully passes' {
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @() })).Status |
            Should-Be 'Survived'
    }

    It 'reports RuntimeError, with no killers, for a pass over no test at all (#251)' {
        # A mutant that ended the tests' discovery: nothing looked at it, so it neither survived
        # nor was killed.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 0; Killers = @('x') })
        $v.Status | Should-Be 'RuntimeError'
        @($v.Killers).Count | Should-Be 0
    }

    It 'still reports Killed for a failing run, whatever its count' {
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Ran = 0; Killers = @() })).Status | Should-Be 'Killed'
    }

    It 'takes a failure under another Pester for no verdict, and a pass there for a survivor' {
        $run = [pscustomobject]@{ Result = 'Failed'; Ran = 1; Killers = @('t'); FailedFile = @('tests/a.Tests.ps1'); PesterReplaced = $true }
        $v = Get-PSMutationVerdict -Run $run
        $v.Status | Should-Be 'RuntimeError'
        @($v.Killers).Count | Should-Be 0
        $v.WorkerClosed | Should-BeTrue
        $run.Result = 'Passed'
        $v = Get-PSMutationVerdict -Run $run
        $v.Status | Should-Be 'Survived'
        $v.WorkerClosed | Should-BeTrue
        $run.Ran = 0
        (Get-PSMutationVerdict -Run $run).WorkerClosed | Should-BeTrue
        $run.PesterReplaced = $false
        (Get-PSMutationVerdict -Run $run).WorkerClosed | Should-BeFalse
        $run.Ran = 1
        (Get-PSMutationVerdict -Run $run).WorkerClosed | Should-BeFalse
        $run.Result = 'Failed'
        (Get-PSMutationVerdict -Run $run).Status | Should-Be 'Killed'
    }

    It 'reports TimedOut apart from Killed, because a hang is not evidence' {
        # The bounded runner has always distinguished this; the verdict was discarded one
        # line later, so a suite that was merely too slow scored kills it never earned.
        (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @() })).Status |
            Should-Be 'TimedOut'
    }

    It 'reports Killed for any outcome that is not a clean pass' {
        # Anything but Passed is a kill, which is why an outcome that means "we could
        # not tell" must never reach here -- see Receive-PSMutationJob.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @('a test'); FailedFile = @('tests/a.Tests.ps1') })
        $v.Status | Should-Be 'Killed'
        $v.Killers | Should-BeCollection @('a test')
        $v.KillerFile | Should-BeCollection @('tests/a.Tests.ps1')
    }

    It 'carries an EMPTY killer list for a survivor and a timeout, never none' {
        # "Nothing killed it" and "we did not look" must not be the same value, and they differ
        # most at exactly these two verdicts.
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Passed'; Ran = 1; Killers = @('x') })).Killers).Count | Should-Be 0
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'TimedOut'; Killers = @('x') })).Killers).Count | Should-Be 0
    }

    It 'reports Killed, naming no test, for a mutant that ended its worker process (#256)' {
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() })
        $v.Status | Should-Be 'Killed'
        @($v.Killers).Count | Should-Be 0
    }

    It 'carries what Pester reported on a kill that no test made (#329)' {
        # A failed AfterAll, or a TestDrive Pester could not remove, fails no test. Without the error
        # the report cannot tell such a kill from a kill by a test.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @(); Errors = @('d: teardown failed') })
        "$($v.Status)|$($v.Errors -join '|')" | Should-Be 'Killed|d: teardown failed'
    }

    It 'leaves the errors out beside a failed test' {
        # Pester 6.1.0 replaces the error of a failed BeforeAll, which fails its tests, with the text
        # of its own guard for break and continue. Beside a failed test, the error misleads.
        $v = Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Failed'; Killers = @('a test'); Errors = @('d: guard text') })
        @($v.Errors).Count | Should-Be 0
    }

    It 'carries no error for a run that returned none' {
        # A crashed run, and a child of an older PSMutant, return no Errors at all.
        @((Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() })).Errors).Count | Should-Be 0
    }

    It 'refuses an outcome it does not model rather than scoring it' {
        # The collapse below is toward the FLATTERING answer: an unmodelled value would be
        # scored Killed, so a Pester that grew a third run-level state would report a perfect
        # score with no test failing and nothing to notice. A rename fails loudly at the
        # baseline; a widening does not, which is why the set is closed here.
        { Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Inconclusive'; Killers = @() }) } |
            Should-Throw -ExceptionMessage '*flatters the score*'
        # Asserted on the LAST fragment of the message, not the first. Breaking a `+` between
        # the fragments raises a conversion error that QUOTES its left operand, so a pattern
        # taken from an earlier fragment matches the mutant's own failure and the assertion
        # passes against a message that was never built.
    }
}

Describe 'Get-PSMutationOutsideTestError' {
    It 'gives the first line of each error, after the path of its block or the name of its file' {
        $lines = Get-PSMutationOutsideTestError -Errors @(
            [pscustomobject]@{ Where = 'Add-One'; Message = "teardown failed`nat <ScriptBlock>, a.Tests.ps1: line 9" }
            [pscustomobject]@{ Where = 'b.Tests.ps1'; Message = 'file teardown failed' }
        )
        ($lines -join '|') | Should-Be 'Add-One: teardown failed|b.Tests.ps1: file teardown failed'
    }

    It 'gives the error under the header of a failure of Pester''s own teardown' {
        # Measured on Pester 6.1.0 and 6.2.0: a TestDrive that Pester could not remove is
        # "Framework failed:", then the error, then the stack.
        $message = "Framework failed:`r`n  Result 2 - Error 1:MethodInvocationException: locked  `r`n`r`nat Remove-TestDrive"
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = 'a.Tests.ps1'; Message = $message }) |
            Should-Be 'a.Tests.ps1: Result 2 - Error 1:MethodInvocationException: locked'
    }

    It 'skips the blank lines before the error' {
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = 'd'; Message = "`n   `nfailed" }) | Should-Be 'd: failed'
    }

    It 'gives the line alone when the error names no block or file' {
        Get-PSMutationOutsideTestError -Errors @([pscustomobject]@{ Where = ''; Message = 'failed' }) | Should-Be 'failed'
    }

    It 'leaves out an error with no line to show' {
        $lines = @(Get-PSMutationOutsideTestError -Errors @(
                [pscustomobject]@{ Where = 'd'; Message = "Framework failed:`n " }
                [pscustomobject]@{ Where = 'e'; Message = 'second' }
            ))
        ($lines -join '|') | Should-Be 'e: second'
    }

    It 'gives nothing for a run that returned no errors' {
        # A child of an older PSMutant, or a stub, returns no Errors at all.
        @(Get-PSMutationOutsideTestError -Errors $null).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationKillerReason' {
    It 'gives each failed test with the first line of its error that is not blank, in the order of the run' {
        # The worker refusal reads as the baseline refusal does. A CRLF message would otherwise keep a
        # carriage return in the middle of the one line of the refusal.
        $lines = Get-PSMutationKillerReason -KillerError @(
            [pscustomobject]@{ Name = 'B.second'; Message = "`r`n   `r`n  Expected 1, but got 2.  `r`nat <ScriptBlock>" }
            [pscustomobject]@{ Name = 'A.first'; Message = 'locked' }
        )
        ($lines -join '|') | Should-Be 'B.second -- Expected 1, but got 2.|A.first -- locked'
    }

    It 'gives the name alone when the error has no line to show' {
        # "A.one -- " would read as a reason that was lost.
        $lines = Get-PSMutationKillerReason -KillerError @(
            [pscustomobject]@{ Name = 'A.empty'; Message = '' }
            [pscustomobject]@{ Name = 'A.blank'; Message = "  `n " }
            [pscustomobject]@{ Name = 'A.null'; Message = $null }
        )
        ($lines -join '|') | Should-Be 'A.empty|A.blank|A.null'
    }

    It 'gives nothing for a run that returned no failed test' {
        # A stub returns no KillerError at all.
        @(Get-PSMutationKillerReason -KillerError $null).Count | Should-Be 0
    }
}

Describe 'Test-PSMutationUnnamedKill' {
    It '<Expected> for <Name>' -ForEach @(
        @{ Name = 'a timeout'; Status = 'TimedOut'; KilledBy = @(); Expected = $true }
        @{ Name = 'a kill with no failed test'; Status = 'Killed'; KilledBy = @(); Expected = $true }
        @{ Name = 'a kill by a test'; Status = 'Killed'; KilledBy = @('t'); Expected = $false }
        # Nobody failed for a survivor either, and it needs no second run.
        @{ Name = 'a survivor'; Status = 'Survived'; KilledBy = @(); Expected = $false }
    ) {
        Test-PSMutationUnnamedKill -Row ([pscustomobject]@{ Status = $Status; KilledBy = $KilledBy }) | Should-Be $Expected
    }
}

Describe 'New-PSMutationResultRow' {
    BeforeAll {
        $script:rowCandidate = [pscustomobject]@{ Id = 3; Function = 'F'; Line = 2; Operator = 'BinaryOperator'; Description = '-gt -> -le' }
    }

    It 'adds KilledByError, as a list, to a kill that no test made (#329)' {
        $row = New-PSMutationResultRow -Candidate $script:rowCandidate -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @(); Errors = @('d: teardown failed') })
        ($row.PSObject.Properties.Name -join ',') | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy,KilledByError'
        Should-BeTrue -Actual ($row.KilledByError -is [object[]])
        ($row.KilledByError -join '|') | Should-Be 'd: teardown failed'
    }

    It 'keeps the shape of every other row' {
        # On every row the field would widen the published shape for the few rows that need it.
        $row = New-PSMutationResultRow -Candidate $script:rowCandidate -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @('t'); Errors = @() })
        ($row.PSObject.Properties.Name -join ',') | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy'
    }
}

Describe 'the test files a mutant was killed by' {
    BeforeAll {
        $script:kfCand = [pscustomobject]@{ Id = 1; Function = 'F'; Line = 1; Operator = 'BinaryOperator'; Description = 'x' }
    }

    It 'carries them on a killed row, as an array even for one' {
        $row = New-PSMutationResultRow -Candidate $script:kfCand -DisplayFile 'src/a.ps1' `
            -Verdict ([pscustomobject]@{ Status = 'Killed'; Killers = @('t'); KillerFile = @('tests/a.Tests.ps1') })
        Should-BeTrue -Actual ($row.KilledByFile -is [array])
        $row.KilledByFile -join '|' | Should-Be 'tests/a.Tests.ps1'
    }

    It 'leaves the field off a kill that no file can be named for' {
        # A worker process that died, through the verdict that a crashed run gets: it has no list of
        # files, and an empty name in place of one makes the whole report fail its schema.
        $row = New-PSMutationResultRow -Candidate $script:kfCand -DisplayFile 'src/a.ps1' `
            -Verdict (Get-PSMutationVerdict -Run ([pscustomobject]@{ Result = 'Crashed'; Killers = @() }))
        $row.Status | Should-Be 'Killed'
        $row.PSObject.Properties.Name -join ',' | Should-Be 'Id,Function,File,Line,Operator,Description,Status,KilledBy'
    }
}

Describe 'Get-PSMutationTestWithoutKill' {
    BeforeAll {
        # Sandbox paths in, as the plan holds them. A fixture already in the report's spelling would
        # pass over a list that compares the two and so names every file.
        $script:wkRoot = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-wk-$([System.Guid]::NewGuid().ToString('N'))"
        function script:WkPath([string[]]$Name) { foreach ($n in $Name) { Join-Path $script:wkRoot $n } }
        function script:WkRow($File, $Status, $By) {
            $row = [pscustomobject]@{ File = $File; Status = $Status }
            if ($By) { $row | Add-Member -NotePropertyName KilledByFile -NotePropertyValue @($By) }
            return $row
        }
        function script:WkList($Rows) {
            # a.ps1 is covered by a and shared, b.ps1 by b and shared, and c.ps1 has no tests entry.
            $byFile = @{
                (script:WkPath 'src/a.ps1') = @(script:WkPath 'tests/a.Tests.ps1', 'tests/shared.Tests.ps1')
                (script:WkPath 'src/b.ps1') = @(script:WkPath 'tests/b.Tests.ps1', 'tests/shared.Tests.ps1')
            }
            $all = @(script:WkPath 'tests/a.Tests.ps1', 'tests/shared.Tests.ps1', 'tests/b.Tests.ps1', 'tests/shared.Tests.ps1')
            $list = Get-PSMutationTestWithoutKill -Results @($Rows) -TestsByFile $byFile -AllTests $all -SandboxRoot $script:wkRoot
            return $list -join '|'
        }
    }

    It 'names the mapped files that killed nothing, once each and by their repo-relative paths' {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'tests/a.Tests.ps1') | Should-Be 'tests/shared.Tests.ps1|tests/b.Tests.ps1'
    }

    It 'names none when every file killed something, as an array and not as nothing' {
        $rows = @((script:WkRow -File 'src/a.ps1' -Status 'Killed' -By @('tests/a.Tests.ps1', 'tests/shared.Tests.ps1')), (script:WkRow -File 'src/b.ps1' -Status 'Killed' -By 'tests/b.Tests.ps1'))
        script:WkList $rows | Should-Be ''
        $none = Get-PSMutationTestWithoutKill -Results @() -TestsByFile @{} -AllTests @() -SandboxRoot $script:wkRoot
        Should-BeTrue -Actual ($none -is [array])
    }

    It 'names a file whose mutants <Status>, because that is no kill' -ForEach @(
        @{ Status = 'Survived' }
        @{ Status = 'RuntimeError' }
    ) {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status $Status) | Should-Be 'tests/a.Tests.ps1|tests/shared.Tests.ps1|tests/b.Tests.ps1'
    }

    It 'leaves off every file that covers a mutant killed by none in particular: <Case>' -ForEach @(
        @{ Case = 'a timeout'; Status = 'TimedOut'; By = $null }
        @{ Case = 'a worker process that died'; Status = 'Killed'; By = $null }
        @{ Case = 'a file that is not mapped'; Status = 'Killed'; By = 'elsewhere/a.Tests.ps1' }
    ) {
        # Any of them may have done it, and a reader deletes what this list names. b.Tests.ps1 does
        # not cover the mutant, so it stays: one timeout does not empty the list.
        script:WkList (script:WkRow -File 'src/a.ps1' -Status $Status -By $By) | Should-Be 'tests/b.Tests.ps1'
    }

    It 'leaves off every file when such a mutant is in a file with no tests entry' {
        script:WkList (script:WkRow -File 'src/c.ps1' -Status 'TimedOut') | Should-Be ''
    }

    It 'leaves off a mapped directory when a file in it killed, and only that directory' {
        # KilledByFile names the file. 'tests/un' is a prefix of the killer's path and not its
        # directory, and 'tests/unit/' is the directory with the slash a config may end it in.
        $all = @(script:WkPath 'tests/unit/', 'tests/un', 'tests/other')
        $list = Get-PSMutationTestWithoutKill -Results @(script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'tests/unit/a.Tests.ps1') `
            -TestsByFile @{} -AllTests $all -SandboxRoot $script:wkRoot
        $list -join '|' | Should-Be 'tests/un|tests/other'
    }

    It 'matches a file whose casing differs from the config''s' {
        script:WkList (script:WkRow -File 'src/a.ps1' -Status 'Killed' -By 'Tests/A.Tests.ps1') | Should-Be 'tests/shared.Tests.ps1|tests/b.Tests.ps1'
    }
}
