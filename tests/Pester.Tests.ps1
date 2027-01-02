# Unit tests for src/PSMutation.Pester.ps1 -- the module's boundary with Pester.
#
# These used to be split across Orchestrator.Tests.ps1 and Runner.Tests.ps1, matching the
# two copies of the resolution they cover (#38). They are together now because they test
# one question -- WHICH Pester -- and the failure they guard is the two answers
# disagreeing: validate one version, hand the child another, and every mutant dies on an
# assembly collision while the run reports a silent, entirely fake 100% (#16).

BeforeAll {
    # What a run of the child in this process has to leave as it was.
    $script:sessionCulture = @{ culture = [cultureinfo]::CurrentCulture.Name; uiCulture = [cultureinfo]::CurrentUICulture.Name }
    . (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src' -AdditionalChildPath 'PSMutation.Pester.ps1')
    # Removes a worker's folder.
    . (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src' -AdditionalChildPath 'PSMutation.Sandbox.ps1')
}

Describe 'Get-PSMutationLoadedPester' {
    It 'picks the newest when the session holds more than one Pester' {
        # The single definition of "which Pester", so this is where highest-wins is
        # pinned. Two Pester 5.x releases CAN coexist in one process -- the dll guard
        # only rejects a LOWER loaded version -- and the newer is the one whose assembly
        # is actually serving calls, so anything else answers about a Pester that is not
        # running the tests.
        Mock Get-Module {
            @(
                [pscustomobject]@{ Version = [version]'5.8.0'; Path = 'p580' }
                [pscustomobject]@{ Version = [version]'6.1.0'; Path = 'p610' }
            )
        }
        (Get-PSMutationLoadedPester).Path | Should-Be 'p610'
    }

    It 'returns nothing when no Pester is loaded' {
        # Both callers branch on this, and they branch in opposite directions -- one
        # imports, one throws -- so an empty answer has to be distinguishable rather
        # than an error.
        Mock Get-Module { }
        Should-BeNull -Actual (Get-PSMutationLoadedPester)
    }
}

Describe 'Assert-PSMutationPester' {
    BeforeEach {
        # Pester 6 dropped mock fall-through, so BOTH shapes of the Get-Module call this
        # function makes -- loaded modules, and -ListAvailable -- need their own mock, or
        # the unmatched one throws instead of answering.
        $script:loaded = @()
        $script:available = @()
        Mock Get-Module { $script:loaded } -ParameterFilter { -not $ListAvailable }
        Mock Get-Module { $script:available } -ParameterFilter { $ListAvailable }
        Mock Import-Module { }
    }

    It 'accepts the Pester already loaded rather than importing a second one' {
        # THE regression. Import-Module -MinimumVersion is not the no-op it looks like
        # when a satisfying Pester is already loaded: it re-resolves the name to the
        # NEWEST version installed, and on a machine holding two that collides with the
        # Pester.dll already in the process. Every end-to-end test failed this way,
        # before a single mutant ran.
        $script:loaded = @([pscustomobject]@{ Version = [version]'5.8.0' })
        $script:available = @([pscustomobject]@{ Version = [version]'6.1.0' })

        Assert-PSMutationPester
        Should-NotInvoke Import-Module
    }

    It 'imports Pester when the session has none loaded yet' {
        $script:available = @([pscustomobject]@{ Version = [version]'5.8.0' })
        Assert-PSMutationPester
        Should-Invoke Import-Module -Times 1 -Exactly
    }

    It 'refuses when nothing installed is new enough' {
        # Pester 4 has no code-coverage API and a different Should surface, so without
        # this the run dies much later, inside the baseline, with an unrelated error.
        $script:available = @([pscustomobject]@{ Version = [version]'4.10.1' })
        { Assert-PSMutationPester } | Should-Throw -ExceptionMessage '*Pester 5.2.0 or later is required*'
    }

    It 'refuses when the LOADED Pester is too old, even though a newer one is installed' {
        # The tempting repair -- import the newer one -- is itself the bug: the old
        # assembly is already in the process, so the import fails rather than upgrades.
        # Refusing names the real problem while the session can still be restarted.
        $script:loaded = @([pscustomobject]@{ Version = [version]'4.10.1' })
        $script:available = @([pscustomobject]@{ Version = [version]'6.1.0' })
        { Assert-PSMutationPester } | Should-Throw -ExceptionMessage '*Pester 5.2.0 or later is required*'
        Should-NotInvoke Import-Module
    }

    It 'accepts a loaded Pester of exactly the minimum version' {
        # -lt, not -le. 5.2.0 is the documented floor, so the boundary value itself has to pass
        # -- rejecting it would refuse the very version the manifest asks for.
        #
        # The floor moved from 5.0.0 in #161, and it moved because it was measured rather than
        # declared: New-PesterConfiguration arrives in 5.2.0 and this module cannot work without
        # it, so the two versions below the new floor never worked at all.
        $script:loaded = @([pscustomobject]@{ Version = [version]'5.2.0' })
        Assert-PSMutationPester
        Should-NotInvoke Import-Module
    }

    It 'refuses the version that used to be the documented floor' {
        # The other half, and the point of #161: 5.1.0 satisfied the old promise and does not
        # work. It now fails with a message naming the requirement, rather than an assembly
        # version error that never mentions this module.
        $script:loaded = @([pscustomobject]@{ Version = [version]'5.1.0' })
        { Assert-PSMutationPester } | Should-Throw -ExceptionMessage '*Pester 5.2.0 or later is required*'
    }

    It 'judges by the newest module loaded when the session holds more than one' {
        # Pester 3 ships with Windows and can sit in a session next to a modern one.
        # Judging by the wrong element refuses a session perfectly able to run.
        $script:loaded = @(
            [pscustomobject]@{ Version = [version]'3.4.0' }
            [pscustomobject]@{ Version = [version]'5.8.0' }
        )
        Assert-PSMutationPester
        Should-NotInvoke Import-Module
    }
}

Describe 'Get-PSMutationPesterPath' {
    It 'returns the path of the newest Pester loaded in this process' {
        # Two Pester 5.x releases CAN sit in one process -- the dll guard only rejects a
        # LOWER loaded version -- and the newer is the one actually serving calls.
        # Handing the child the older path reintroduces the collision it exists to stop.
        $old = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'p580') -Force
        $new = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'p610') -Force
        foreach ($d in $old, $new) { Set-Content -LiteralPath (Join-Path $d.FullName 'Pester.psd1') -Value '@{}' }
        Mock Get-Module {
            @(
                [pscustomobject]@{ Version = [version]'5.8.0'; Path = (Join-Path $old.FullName 'Pester.psm1'); ModuleBase = $old.FullName }
                [pscustomobject]@{ Version = [version]'6.1.0'; Path = (Join-Path $new.FullName 'Pester.psm1'); ModuleBase = $new.FullName }
            )
        }
        Get-PSMutationPesterPath | Should-Be (Join-Path $new.FullName 'Pester.psd1')
    }

    It 'hands over the MANIFEST, not the .psm1 the module reports as its path (#322)' {
        # Get-Module's Path names Pester.psm1. Imported by that, Pester loads as version 0.0, and a
        # test file opening with a versioned `#Requires -Modules Pester` cannot run -- its mutant
        # was then scored Killed with no test named.
        $base = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'withmanifest') -Force
        Set-Content -LiteralPath (Join-Path $base.FullName 'Pester.psd1') -Value '@{}'
        Mock Get-Module { [pscustomobject]@{ Version = [version]'6.1.0'; Path = (Join-Path $base.FullName 'Pester.psm1'); ModuleBase = $base.FullName } }
        Get-PSMutationPesterPath | Should-Be (Join-Path $base.FullName 'Pester.psd1')
    }

    It 'falls back to the loaded path when no manifest sits beside it' {
        $base = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'nomanifest') -Force
        Mock Get-Module { [pscustomobject]@{ Version = [version]'6.1.0'; Path = (Join-Path $base.FullName 'Pester.psm1'); ModuleBase = $base.FullName } }
        Get-PSMutationPesterPath | Should-Be (Join-Path $base.FullName 'Pester.psm1')
    }

    It 'gives a fresh runspace the Pester VERSION this process runs (#322)' {
        # The property the manifest is for, against the real loaded Pester rather than a stand-in.
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        $shell = [PowerShell]::Create(); $shell.Runspace = $rs
        try {
            [void]$shell.AddScript('param($p) Import-Module $p -Force; [string](Get-Module Pester).Version').AddArgument((Get-PSMutationPesterPath))
            [string]($shell.Invoke() | Select-Object -Last 1) | Should-Be ([string](Get-PSMutationLoadedPester).Version)
        }
        finally { $shell.Dispose(); $rs.Dispose() }
    }

    It 'refuses when no Pester is loaded at all' {
        # With no path to hand over, the child would resolve the name itself and pick
        # whatever is newest on disk -- exactly the behaviour being prevented.
        Mock Get-Module { }
        { Get-PSMutationPesterPath } | Should-Throw -ExceptionMessage '*not loaded*'
    }
}

Describe 'Get-PSMutationShellPath' {
    It 'finds <Name> in a folder with [ ] in its name' -ForEach @(@{ Name = 'pwsh' }, @{ Name = 'pwsh.exe' }) {
        $folder = Join-Path $TestDrive "PowerShell[7] $Name"
        $null = [System.IO.Directory]::CreateDirectory($folder)
        $file = Join-Path $folder $Name
        [System.IO.File]::WriteAllText($file, '')
        Get-PSMutationShellPath -Folder $folder | Should-Be $file
    }

    It 'says so when there is none, and does not take a folder of that name' {
        $folder = Join-Path $TestDrive 'none'
        $null = [System.IO.Directory]::CreateDirectory((Join-Path $folder 'pwsh'))
        { Get-PSMutationShellPath -Folder $folder } | Should-Throw -ExceptionMessage "PSMutant runs your tests in a new PowerShell process, and found no pwsh to start in $folder."
    }
}

# These tests start no process, so they come before the ones that do. A mutant is done at its first failing test,
# and behind those it would wait half a minute for the answer.
Describe 'what a worker may take, and what is said of one that did not start' {
    It 'waits a minute for a worker to open its pipe' {
        # A decision, pinned as the process lifetime is: a cold pwsh opens in a second or two, and a
        # loaded CI machine starting several at once in several times that.
        $script:PSMutationWorkerOpenTimeoutMs | Should-Be 60000
    }

    It 'serves five hundred mutants before it is renewed' {
        # A decision, pinned: the test of the lifetime sets the variable. A larger number buys almost nothing,
        # and widens the window in which what one covering suite left behind can reach another mutant.
        $script:PSMutationWarmProcessLifetime | Should-Be 500
    }

    It 'tries three times, and waits two seconds for a failed start to end' {
        # Decisions, pinned: the tests of a failed start are written in terms of the variables. Three starts
        # that each fail are no accident; two seconds covers a process that closed its pipe and
        # has not exited yet, which the runspace sees first.
        $script:PSMutationWorkerStartAttempts | Should-Be 3
        $script:PSMutationWorkerEndWaitMs | Should-Be 2000
    }

    It 'says how the process of a failed start ended, and what it wrote<Name>' -ForEach @(
        @{ Name = ''; Complete = $true; Wrote = 'wrote' }
        @{ Name = ' until then, when something still holds its error stream'; Complete = $false; Wrote = 'wrote so far' }
    ) {
        # The one lead on a worker that dies at every start: its files are removed with it.
        $dir = Join-Path $TestDrive "wrote-$Complete"
        $null = New-Item -ItemType Directory -Path $dir
        $file = [System.IO.File]::Open((Join-Path $dir 'stderr'), 'CreateNew', 'Write', 'ReadWrite')
        # Its last words can still be on their way to the file when the process has ended.
        $copy = [pscustomobject]@{}
        $copy | Add-Member -MemberType ScriptMethod -Name Wait -Value {
            param($Limit)
            if ($Limit -ne 2000) { throw 'No limit.' }
            $file.Write([System.Text.Encoding]::ASCII.GetBytes("Out of memory.`nat line 2"))
            $Complete
        }.GetNewClosure()
        $script:PSMutationWarmProcess[34] = [pscustomobject]@{
            Process = [pscustomobject]@{ ExitCode = 137 }; Directory = $dir; ErrorFile = $file; ErrorCopy = $copy
        }
        try {
            Get-PSMutationWorkerEndText -WorkerId 34 -Ended $true |
                Should-Be "Its process had ended with exit code 137 and ${Wrote}: Out of memory.`nat line 2"
        }
        finally { $script:PSMutationWarmProcess.Remove(34); $file.Dispose() }
    }

    It 'says so when a failed start had no process, and when its process still runs' {
        Get-PSMutationWorkerEndText -WorkerId 34 -Ended $true | Should-Be 'It had no process.'
        $script:PSMutationWarmProcess[34] = [pscustomobject]@{}
        try { Get-PSMutationWorkerEndText -WorkerId 34 -Ended $false | Should-Be 'Its process was still running.' }
        finally { $script:PSMutationWarmProcess.Remove(34) }
    }
}

Describe 'Invoke-PSMutationIsolatedPester (#322)' {
    BeforeAll {
        function Get-IsolatedFixture([string]$Body) {
            $f = Join-Path $TestDrive "iso-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
            Set-Content -LiteralPath $f -Value $Body
            $c = New-PesterConfiguration
            $c.Run.Path = $f; $c.Run.PassThru = $true; $c.Output.Verbosity = 'None'
            return $c
        }
    }

    It 'runs a suite that declares, by version, the Pester it needs' {
        $c = Get-IsolatedFixture @'
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
Describe 'requires' { It 'runs' { 1 | Should-Be 1 } }
'@
        $r = Invoke-PSMutationIsolatedPester -Configuration $c
        $r.Result | Should-Be 'Passed'
        $r.PassedCount | Should-Be 1
    }

    It 'shows the suite none of the caller''s variables' {
        # A parameter filter reading `$ConfigFile` for a parameter its call never bound found
        # Invoke-PSMutation's own -ConfigFile, and the suite went red only under PSMutant.
        $c = Get-IsolatedFixture @'
Describe 'leak' { It 'sees no ConfigFile' { $ConfigFile | Should-BeNull } }
'@
        $ConfigFile = 'leaked.json'
        $r = Invoke-PSMutationIsolatedPester -Configuration $c
        $ConfigFile | Should-Be 'leaked.json'
        $r.Result | Should-Be 'Passed'
    }

    It 'starts the suite where the caller stands' {
        $here = New-Item -ItemType Directory -Path (Join-Path $TestDrive "cwd-$([System.Guid]::NewGuid().ToString('N'))") -Force
        $c = Get-IsolatedFixture @"
Describe 'cwd' { It 'starts here' { (Get-Location).ProviderPath | Should-Be '$($here.FullName)' } }
"@
        Push-Location -LiteralPath $here.FullName
        try { $r = Invoke-PSMutationIsolatedPester -Configuration $c }
        finally { Pop-Location }
        $r.Result | Should-Be 'Passed'
    }

    It 'refuses a run that produced no result, naming what the runspace wrote' {
        # A missing result read as a red suite would send the reader to tests that never ran.
        $fake = Join-Path $TestDrive "fake-$([System.Guid]::NewGuid().ToString('N')).psm1"
        Set-Content -LiteralPath $fake -Value "function Invoke-Pester { Write-Error 'the fake Pester wrote this' }"
        Mock Get-PSMutationPesterPath { $fake }
        { Invoke-PSMutationIsolatedPester -Configuration (New-PesterConfiguration) } |
            Should-Throw -ExceptionMessage '*Pester returned no result: the fake Pester wrote this*'
    }

    It 'returns the result object alone, whatever else reached the output first' {
        # The result is the LAST thing Invoke-Pester emits; anything written to the output before
        # it would otherwise turn the result into an array whose .Result reads as nothing.
        $fake = Join-Path $TestDrive "fake-$([System.Guid]::NewGuid().ToString('N')).psm1"
        Set-Content -LiteralPath $fake -Value "function Invoke-Pester { 'stray output'; [pscustomobject]@{ Result = 'Passed' } }"
        Mock Get-PSMutationPesterPath { $fake }
        $r = Invoke-PSMutationIsolatedPester -Configuration (New-PesterConfiguration)
        @($r).Count | Should-Be 1
        $r.Result | Should-Be 'Passed'
    }
}

Describe 'coverage of a source file with a wildcard character in its name' {
    BeforeAll {
        $script:oddDir = Join-Path $TestDrive 'odd'
        [void][System.IO.Directory]::CreateDirectory($script:oddDir)
        $script:oddFile = Join-Path $script:oddDir 'a[1].ps1'
        [System.IO.File]::WriteAllText($script:oddFile, "function Get-Odd {`n    'ran'`n}")
        # The file a wildcard a[1] matches: a breakpoint meant for the other one lands here.
        $script:decoy = Join-Path $script:oddDir 'a1.ps1'
        [System.IO.File]::WriteAllText($script:decoy, "function Get-Decoy {`n    'never'`n}")
        function Get-StandIn { New-Module { $script:SafeCommands = @{ 'Set-PSBreakpoint' = 'the original' } } }
    }

    It 'says a path was escaped only when a wildcard character is in it' {
        Test-PSMutationEscapedPath -Path @('/s/plain.ps1', '/s/a`[1`].ps1') | Should-BeTrue
        Test-PSMutationEscapedPath -Path @('/s/plain.ps1', '/s/b.ps1') | Should-BeFalse
        Test-PSMutationEscapedPath -Path $null | Should-BeFalse
    }

    It 'sets the breakpoint in the file named, with the line, column and action Pester gave' {
        $module = Get-StandIn
        $seen = [System.Collections.Generic.HashSet[string]]::new()
        Use-PSMutationLiteralBreakpoint -Pester $module -Seen $seen
        $set = & $module { $SafeCommands['Set-PSBreakpoint'] }
        $location = @{ Script = $script:oddFile; Line = 2; Column = 5; Action = { 'hit' } }
        $b = & $set @location
        try {
            $b.Script | Should-Be $script:oddFile
            $b.Line | Should-Be 2
            $b.Column | Should-Be 5
            "$($b.Action)".Trim() | Should-Be "'hit'"
            @($seen) | Should-BeCollection @($script:oddFile)
        }
        finally { $b | Remove-PSBreakpoint }
    }

    It 'refuses a Pester without the table it changes, instead of dropping the mutants' {
        { Use-PSMutationLiteralBreakpoint -Pester (New-Module { $script:SafeCommands = @{} }) -Seen ([System.Collections.Generic.HashSet[string]]::new()) } |
            Should-Throw -ExceptionMessage 'PSMutant cannot measure coverage of a file with a wildcard character in its name*'
    }

    It 'refuses a file with such a name in <List> that no breakpoint was set in' -ForEach @{ List = 'CommandsExecuted' }, @{ List = 'CommandsMissed' } {
        # A Pester that has the table and sets its breakpoints another way.
        $seen = [System.Collections.Generic.HashSet[string]]::new()
        $coverage = [pscustomobject]@{ CommandsExecuted = @(); CommandsMissed = @() }
        $coverage.$List = @([pscustomobject]@{ File = '/s/a1.ps1' }, [pscustomobject]@{ File = '/s/a[1].ps1' })
        { Assert-PSMutationLiteralBreakpoint -Coverage $coverage -Seen $seen } |
            Should-Throw -ExceptionMessage "PSMutant cannot measure coverage of '/s/a``[1``].ps1' under this Pester*or use an older Pester."
        [void]$seen.Add('/s/a[1].ps1')
        Should-BeNull -Actual (Assert-PSMutationLiteralBreakpoint -Coverage $coverage -Seen $seen)
        Should-BeNull -Actual (Assert-PSMutationLiteralBreakpoint -Coverage $null -Seen $seen)
    }

    It 'refuses a real run in which the command was not used' {
        $test = Join-Path $script:oddDir 'unused.Tests.ps1'
        [System.IO.File]::WriteAllText($test, "Describe 'odd' { It 'runs' { 1 | Should -Be 1 } }")
        $c = New-PesterConfiguration
        $c.Run.Path = $test; $c.Run.PassThru = $true; $c.Output.Verbosity = 'None'
        $c.CodeCoverage.Enabled = $true; $c.CodeCoverage.UseBreakpoints = $true
        $c.CodeCoverage.OutputPath = Join-Path $script:oddDir 'unused.xml'
        $c.CodeCoverage.Path = [string[]]@([WildcardPattern]::Escape($script:oddFile))
        # Replaced and not mocked: its text is what runs, in another runspace.
        $real = ${function:Use-PSMutationLiteralBreakpoint}
        try {
            ${function:Use-PSMutationLiteralBreakpoint} = { param($Pester, $Seen) $null = $Pester, $Seen }
            { Invoke-PSMutationIsolatedPester -Configuration $c } | Should-Throw -ExceptionMessage 'PSMutant cannot measure coverage of *'
        }
        finally { ${function:Use-PSMutationLiteralBreakpoint} = $real }
    }

    It 'measures the file through a real Pester run' {
        $test = Join-Path $script:oddDir 'odd.Tests.ps1'
        [System.IO.File]::WriteAllText($test, "Describe 'odd' { It 'runs' { . '$($script:oddFile)'; Get-Odd | Should -Be 'ran' } }")
        $c = New-PesterConfiguration
        $c.Run.Path = $test; $c.Run.PassThru = $true; $c.Output.Verbosity = 'None'
        $c.CodeCoverage.Enabled = $true; $c.CodeCoverage.UseBreakpoints = $true
        $c.CodeCoverage.OutputPath = Join-Path $script:oddDir 'coverage.xml'
        $c.CodeCoverage.Path = [string[]]@([WildcardPattern]::Escape($script:oddFile), $script:decoy)
        $r = Invoke-PSMutationIsolatedPester -Configuration $c
        $r.Result | Should-Be 'Passed'
        @($r.CodeCoverage.CommandsExecuted | ForEach-Object { "$(Split-Path -Leaf $_.File):$($_.Line)" }) -join ',' | Should-Be 'a[1].ps1:2'
        @($r.CodeCoverage.CommandsMissed | ForEach-Object { "$(Split-Path -Leaf $_.File):$($_.Line)" }) -join ',' | Should-Be 'a1.ps1:2'
    }

    It 'leaves Pester alone when no path needs it' {
        # The fake has no command table, so changing it would throw.
        $fake = Join-Path $TestDrive "fake-$([System.Guid]::NewGuid().ToString('N')).psm1"
        Set-Content -LiteralPath $fake -Value "function Invoke-Pester { [pscustomobject]@{ Result = 'Passed' } }"
        Mock Get-PSMutationPesterPath { $fake }
        $c = New-PesterConfiguration
        $c.CodeCoverage.Path = '/s/plain.ps1'
        Mock Assert-PSMutationLiteralBreakpoint { }
        (Invoke-PSMutationIsolatedPester -Configuration $c).Result | Should-Be 'Passed'
        # It goes through every covered command, which takes long in a large project.
        Should-NotInvoke Assert-PSMutationLiteralBreakpoint
        $c.CodeCoverage.Path = '/s/a`[1`].ps1'
        { Invoke-PSMutationIsolatedPester -Configuration $c } | Should-Throw -ExceptionMessage '*cannot measure coverage*'
    }
}

Describe 'Get-PSMutationRunspaceError' {
    It 'joins every message the child wrote to its error stream' {
        $fake = [pscustomobject]@{ Streams = [pscustomobject]@{ Error = @(
                    [pscustomobject]@{ Exception = [pscustomobject]@{ Message = 'first' } }
                    [pscustomobject]@{ Exception = [pscustomobject]@{ Message = 'second' } }
                ) } }
        Get-PSMutationRunspaceError -Runspace $fake | Should-Be 'first; second'
    }

    It 'says so when the child died without writing an error' {
        # This text lands inside a thrown exception. An empty string there would
        # report "produced no result: " and name nothing at all.
        $fake = [pscustomobject]@{ Streams = [pscustomobject]@{ Error = @() } }
        Get-PSMutationRunspaceError -Runspace $fake | Should-Be 'the child runspace reported no error'
    }
}

# Moved here from tests/Runner.Tests.ps1 with the function itself. Get-PSMutationRunspaceError
# reads a child RUNSPACE's error stream, which is this file's stated domain, and leaving it in
# Runner made PSMutation.Pester.ps1 call upward into PSMutation.Runner.ps1 -- a cycle
# tests/Layering.Tests.ps1 caught on the first run. A test left behind in the other file would
# still COVER the function while being unable to kill any of its mutants, because
# psmutant.self.config.json maps each source file to one covering suite.

Describe 'the pool of warm workers' {
    # Without a process: which shell a worker gets, and for how long, does not depend on where it lives.
    BeforeEach {
        Mock New-PSMutationWarmShell {
            $shell = [powershell]::Create()
            $shell.Runspace = [runspacefactory]::CreateRunspace()
            $shell
        }
    }
    AfterEach {
        Close-PSMutationWarmRunspacePool
        $script:PSMutationRetiredRunspace.Clear()
    }

    It 'hands back the same shell until its lifetime is spent' {
        # The whole point of the change: creating a runspace and importing Pester into it cost
        # about 396 ms on every mutant, 27% of a measured 801s run over this repo's sibling.
        Close-PSMutationWarmRunspacePool
        $first = Get-PSMutationWarmShell -WorkerId 0
        $second = Get-PSMutationWarmShell -WorkerId 0
        [object]::ReferenceEquals($first, $second) | Should-BeTrue
    }

    It 'gives each worker its OWN shell' {
        # The isolation parallel evaluation rests on. One [PowerShell] instance cannot run two
        # pipelines: a second BeginInvoke on a busy one throws, so a shared shell would not be a
        # subtly wrong answer but a run that dies depending on scheduling.
        Close-PSMutationWarmRunspacePool
        $a = Get-PSMutationWarmShell -WorkerId 0
        $b = Get-PSMutationWarmShell -WorkerId 1
        [object]::ReferenceEquals($a, $b) | Should-BeFalse
    }

    It 'keeps a use count per worker rather than one for the pool' {
        # A shared counter would retire every worker's runspace on the total across all of them,
        # so an eight-worker run would rebuild eight times as often as it was told to -- and the
        # only symptom is a run that is quietly slower.
        Close-PSMutationWarmRunspacePool
        $null = Get-PSMutationWarmShell -WorkerId 0
        $null = Get-PSMutationWarmShell -WorkerId 0
        $null = Get-PSMutationWarmShell -WorkerId 1
        $script:PSMutationWarmUses[0] | Should-Be 2
        $script:PSMutationWarmUses[1] | Should-Be 1
    }

    It 'retires ONE worker without touching the others' {
        # What a timeout does: that worker's process is ended.
        # Discarding the pool instead would make every other worker pay a cold start for one
        # mutant's overrun.
        Close-PSMutationWarmRunspacePool
        $keep = Get-PSMutationWarmShell -WorkerId 0
        $null = Get-PSMutationWarmShell -WorkerId 1
        Close-PSMutationWarmRunspace -WorkerId 1
        $script:PSMutationWarmShell.ContainsKey(1) | Should-BeFalse
        [object]::ReferenceEquals($keep, (Get-PSMutationWarmShell -WorkerId 0)) | Should-BeTrue
    }

    It 'closes every worker when the run ends' {
        # The run's exit path. A long-lived host would otherwise keep a process per worker per completed run.
        Close-PSMutationWarmRunspacePool
        $null = Get-PSMutationWarmShell -WorkerId 0
        $null = Get-PSMutationWarmShell -WorkerId 1
        $null = Get-PSMutationWarmShell -WorkerId 2
        Close-PSMutationWarmRunspacePool
        $script:PSMutationWarmShell.Count | Should-Be 0
        $script:PSMutationWarmRunspace.Count | Should-Be 0
        $script:PSMutationWarmUses.Count | Should-Be 0
    }

    It 'serves exactly the lifetime, then rebuilds on the next ask' {
        # Asserted at BOTH ends of the boundary, and that is what makes it discriminating. A
        # version of this test that only checked "eventually a new one appears" passes whether the
        # comparison is -lt or -le, and whether the counter starts at 1 or 2 -- the mutation gate
        # said so, with three survivors on these four lines.
        Close-PSMutationWarmRunspacePool
        $n = 3
        $keep = $script:PSMutationWarmProcessLifetime
        try {
            $script:PSMutationWarmProcessLifetime = $n
            $shells = @(1..($n + 1) | ForEach-Object { Get-PSMutationWarmShell -WorkerId 0 })
        }
        finally { $script:PSMutationWarmProcessLifetime = $keep }
        # Use 1 and use N are the same runspace: it serves the whole lifetime.
        [object]::ReferenceEquals($shells[0], $shells[$n - 1]) | Should-BeTrue
        # Use N+1 is a different one: the lifetime is a ceiling, not a suggestion.
        [object]::ReferenceEquals($shells[0], $shells[$n]) | Should-BeFalse
    }

    It 'gives a run that asks for it a process that nothing else runs in, before it or after it' {
        # With the type names the last run found, PowerShell judges a mutant of a class by another class.
        $script:made = [System.Collections.Generic.List[string]]::new()
        Mock New-PSMutationWarmShell {
            $script:made.Add("$WorkerId")
            $script:PSMutationWarmProcess[$WorkerId] = 'worker'
            [pscustomobject]@{ Runspace = 'none' }
        }
        Mock Close-PSMutationWarmRunspace { $script:PSMutationWarmProcess.Remove($WorkerId) }
        Mock Test-PSMutationWorkerExited { $false }
        Mock Start-PSMutationNextProcess { }
        $id = 41
        try {
            $shared = Get-PSMutationWarmShell -WorkerId $id
            $own = Get-PSMutationWarmShell -WorkerId $id -OwnProcess -Keep
            # The one value that no lifetime can be above.
            $script:PSMutationWarmUses[$id] | Should-Be 0
            [object]::ReferenceEquals($shared, $own) | Should-BeFalse
            [object]::ReferenceEquals($own, (Get-PSMutationWarmShell -WorkerId $id -OwnProcess)) | Should-BeFalse
            # Not even for a run that asks to stay where it was.
            $after = Get-PSMutationWarmShell -WorkerId $id -Keep
            [object]::ReferenceEquals($after, (Get-PSMutationWarmShell -WorkerId $id)) | Should-BeTrue
            $script:made | Should-BeCollection @('41', '41', '41', '41')
            # Each of the two, and only these, is followed by another new process, whatever comes next.
            Should-Invoke Start-PSMutationNextProcess -Exactly 2 -ParameterFilter { $WorkerId -eq 41 }
            Should-Invoke Start-PSMutationNextProcess -Exactly 2
        }
        finally {
            foreach ($table in $script:PSMutationWarmShell, $script:PSMutationWarmRunspace, $script:PSMutationWarmUses, $script:PSMutationWarmProcess) { $table.Remove($id) }
        }
    }

    It 'is kept past its lifetime while mutants wait for a check in it' {
        # What they left behind would go with it, and the check would pass without having seen it.
        Close-PSMutationWarmRunspacePool
        $first = Get-PSMutationWarmShell -WorkerId 0
        $script:PSMutationWarmUses[0] = $script:PSMutationWarmProcessLifetime
        [object]::ReferenceEquals($first, (Get-PSMutationWarmShell -WorkerId 0 -Keep)) | Should-BeTrue
        [object]::ReferenceEquals($first, (Get-PSMutationWarmShell -WorkerId 0)) | Should-BeFalse
    }

    It 'parks the runspace it retires rather than dropping the reference' {
        # Without this the old runspace is merely unreferenced, and keeps its threads and handles here.
        $shell = Get-PSMutationWarmShell -WorkerId 0
        $runspace = $script:PSMutationWarmRunspace[0]
        Close-PSMutationWarmRunspace -WorkerId 0
        [object]::ReferenceEquals($script:PSMutationRetiredRunspace[-1].Shell, $shell) | Should-BeTrue
        [object]::ReferenceEquals($script:PSMutationRetiredRunspace[-1].Runspace, $runspace) | Should-BeTrue
    }

    It 'forgets a worker entirely when it closes, rather than leaving a null behind' {
        # A key whose value is $null still answers ContainsKey, so the close guard would fire
        # again and dispose $null -- and the getter would hand back nothing while believing it
        # had a shell. The counter goes with it: left set, it would retire the NEXT runspace
        # early, silently, since the only symptom is a little more rebuilding.
        Close-PSMutationWarmRunspacePool
        $null = Get-PSMutationWarmShell -WorkerId 0
        Close-PSMutationWarmRunspace -WorkerId 0
        $script:PSMutationWarmShell.ContainsKey(0) | Should-BeFalse
        $script:PSMutationWarmRunspace.ContainsKey(0) | Should-BeFalse
        $script:PSMutationWarmUses.ContainsKey(0) | Should-BeFalse
    }

    It 'is safe to close when nothing is open' {
        # Called from the run's finally, which runs even when the run threw before any mutant.
        Close-PSMutationWarmRunspace -WorkerId 0
        Close-PSMutationWarmRunspacePool
        $true | Should-BeTrue
    }

}

Describe 'the process started ahead of time for a worker' {
    # Without a process: who gets it, and what becomes of one that nobody used.
    BeforeEach {
        Close-PSMutationWarmRunspacePool
        $script:asked = [System.Collections.Generic.List[string]]::new()
        $script:removed = [System.Collections.Generic.List[string]]::new()
        Mock Start-PSMutationWorkerProcess {
            $script:asked.Add("$WorkerId $Ahead")
            [pscustomobject]@{ Name = "$WorkerId-$($script:asked.Count)"; Process = [pscustomobject]@{ HasExited = $false } }
        }
        Mock Remove-PSMutationWorkerProcess { $script:removed.Add($Worker.Name) }
    }
    AfterEach { $script:PSMutationNextProcess.Clear() }

    It 'is started once, and handed out once, to its own worker' {
        Start-PSMutationNextProcess -WorkerId 3
        Start-PSMutationNextProcess -WorkerId 3
        Start-PSMutationNextProcess -WorkerId 4
        $script:asked | Should-BeCollection @('3 True', '4 True')
        (Get-PSMutationNextProcess -WorkerId 4).Name | Should-Be '4-2'
        (Get-PSMutationNextProcess -WorkerId 3).Name | Should-Be '3-1'
        # A second worker in one process would share what the first left there. A process that is needed at
        # once does not prepare itself beside its own runspace.
        (Get-PSMutationNextProcess -WorkerId 3).Name | Should-Be '3-3'
        $script:asked[2] | Should-Be '3 False'
        $script:removed.Count | Should-Be 0
    }

    It 'is done without, with a warning, when the system refuses it' {
        # A run that goes well does not stop for a process that nobody waits for yet.
        Mock Start-PSMutationWorkerProcess { throw 'Access is denied.' } -ParameterFilter { $Ahead }
        Start-PSMutationNextProcess -WorkerId 3 -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should-Be 'The next process of worker 3 did not start ahead: Access is denied.'
        $script:PSMutationNextProcess.Count | Should-Be 0
        (Get-PSMutationNextProcess -WorkerId 3).Name | Should-Be '3-1'
    }

    It 'is replaced when it ended before it was needed' {
        # Opening a runspace on it would wait a minute for a pipe that is gone.
        Start-PSMutationNextProcess -WorkerId 3
        $script:PSMutationNextProcess[3].Process.HasExited = $true
        (Get-PSMutationNextProcess -WorkerId 3).Name | Should-Be '3-2'
        $script:removed | Should-BeCollection @('3-1')
    }

    It 'is ended with the run when no worker took it' {
        # The baseline's workers are closed by then, so nothing else knows of these.
        Start-PSMutationNextProcess -WorkerId 3
        Start-PSMutationNextProcess -WorkerId 4
        Close-PSMutationWarmRunspacePool
        $script:removed | Sort-Object | Should-BeCollection @('3-1', '4-2')
        $script:PSMutationNextProcess.Count | Should-Be 0
        # Stopped while its shell was made, so a worker has a process and no shell.
        $script:PSMutationWarmProcess[5] = [pscustomobject]@{ Name = 'starting' }
        Close-PSMutationWarmRunspacePool
        $script:removed[-1] | Should-Be 'starting'
        $script:PSMutationWarmProcess.Count | Should-Be 0
    }

    It 'ends for one worker without touching that of another, and does nothing when there is none' {
        Start-PSMutationNextProcess -WorkerId 3
        Start-PSMutationNextProcess -WorkerId 4
        Close-PSMutationNextProcess -WorkerId 3
        Close-PSMutationNextProcess -WorkerId 3
        $script:removed | Should-BeCollection @('3-1')
        @($script:PSMutationNextProcess.Keys) | Should-BeCollection @(4)
    }

    It 'gets a command that says when it is ready, which a process that is needed at once does not' {
        # Quick, and before the tests with real processes: there a worker waits a minute for one that says nothing.
        # The curly quote ends a string in PowerShell too.
        $curly = [char]0x2019
        Mock Get-PSMutationPesterPath { "/it's/O${curly}Brien/Pester.psd1" }
        $watch = "`$null = `$p.Handle; while (`$p -and -not `$p.HasExited) { Start-Sleep -Seconds 1 }"
        $plain = Get-PSMutationWorkerCommand
        $plain | Should-BeLikeString "`$p = Get-Process -Id $PID *"
        $plain.EndsWith($watch) | Should-BeTrue
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput((Get-PSMutationWorkerCommand -Ready "/a'b/ready"), [ref]$null, [ref]$errors)
        @($errors).Count | Should-Be 0
        # The process's own command, what it gets, and the watch after it.
        $call = $ast.EndBlock.Statements[2].PipelineElements[0]
        $call.CommandElements[0].Extent.Text | Should-BeLikeString '{*WriteAllText($ready,*}'
        $call.CommandElements[1].Value | Should-Be "/it's/O${curly}Brien/Pester.psd1"
        $call.CommandElements[2].Value | Should-Be "/a'b/ready"
        $ast.EndBlock.Statements[3].Extent.Text | Should-BeLikeString 'while (*'
    }

    It 'says that it is ready, also when Pester does not load' {
        # Its worker is not opened before that.
        foreach ($path in (Get-PSMutationPesterPath), (Join-Path $TestDrive 'no-such-pester.psd1')) {
            $ready = Join-Path $TestDrive "ready-$([guid]::NewGuid())"
            try { & (Get-PSMutationAheadScript) $path $ready 2>$null } catch { $script:why = "$_" }
            [System.IO.File]::Exists($ready) | Should-BeTrue
        }
        $script:why | Should-BeLikeString '*no-such-pester*'
    }

    It 'loads Pester and runs nothing with it' {
        # A test run there takes longer than many a mutant, which then waits for it.
        $commands = (Get-PSMutationAheadScript).Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
        @($commands | ForEach-Object { $_.GetCommandName() }) | Should-BeCollection @('Import-Module')
    }
}

Describe 'waiting for a worker process' {
    BeforeAll {
        $script:lives = [pscustomobject]@{ HasExited = $false }
        $script:gone = [pscustomobject]@{ HasExited = $true }
        # An unopened runspace: what it becomes when it is asked to open, and how often it was asked.
        function script:New-Opening([string]$Becomes, [string]$Reason) {
            $rs = [pscustomobject]@{ RunspaceStateInfo = [pscustomobject]@{ State = 'BeforeOpen'; Reason = [pscustomobject]@{ Message = $Reason } }; Becomes = $Becomes; Asked = 0 }
            $rs | Add-Member -MemberType ScriptMethod -Name OpenAsync -Value { $this.Asked++; $this.RunspaceStateInfo.State = $this.Becomes } -PassThru
        }
    }
    BeforeEach {
        # Ends a wait that never ends, after more sleeps than any test here needs.
        $script:slept = 0
        Mock Start-Sleep { if (++$script:slept -gt 50) { throw 'It never ends.' } }
        Mock Start-PSMutationThread { $Target.($Method.Name)() }
    }

    It 'ends when it holds, and looks again until then' {
        $script:looked = 0
        Wait-PSMutationWorkerStart -Process $script:lives -Value 3 -TimeoutMs 60000 -Until { param($n) ++$script:looked -ge $n } | Should-BeTrue
        $script:looked | Should-Be 3
        Should-Invoke Start-Sleep -Exactly 2 -ParameterFilter { $Milliseconds -eq 10 }
    }

    It 'ends when the process has ended, unless it holds already' {
        Wait-PSMutationWorkerStart -Process $script:gone -Value 0 -TimeoutMs 60000 -Until { $false } | Should-BeFalse
        Wait-PSMutationWorkerStart -Process $script:gone -Value 0 -TimeoutMs 60000 -Until { $true } | Should-BeTrue
        $script:slept | Should-Be 0
    }

    It 'ends when the time is over' {
        Wait-PSMutationWorkerStart -Process $script:lives -Value 0 -TimeoutMs 0 -Until { $false } | Should-BeFalse
        # The time that a start may take, when the caller gives none.
        $keep = $script:PSMutationWorkerOpenTimeoutMs
        $script:PSMutationWorkerOpenTimeoutMs = 0
        try { Wait-PSMutationWorkerStart -Process $script:lives -Value 0 -Until { $false } | Should-BeFalse }
        finally { $script:PSMutationWorkerOpenTimeoutMs = $keep }
        $script:slept | Should-Be 0
    }

    It 'opens the runspace of a process started ahead only when that is ready' {
        $ready = Join-Path $TestDrive 'says-ready'
        $worker = [pscustomobject]@{ Process = $script:gone; Ready = $ready }
        $early = New-Opening 'Opened'
        { Open-PSMutationWorkerRunspace -Runspace $early -Worker $worker } | Should-Throw -ExceptionMessage 'The process that was started ahead did not get ready.'
        $early.Asked | Should-Be 0
        Set-Content -LiteralPath $ready -Value ''
        $late = New-Opening 'Opened'
        Open-PSMutationWorkerRunspace -Runspace $late -Worker $worker
        $late.Asked | Should-Be 1
    }

    It 'opens the runspace of any other process at once, and says why when it does not open' {
        $worker = [pscustomobject]@{ Process = $script:lives; Ready = '' }
        $good = New-Opening 'Opened'
        Open-PSMutationWorkerRunspace -Runspace $good -Worker $worker
        $good.Asked | Should-Be 1
        { Open-PSMutationWorkerRunspace -Runspace (New-Opening 'Broken' 'The pipe is gone.') -Worker $worker } |
            Should-Throw -ExceptionMessage "The worker's runspace did not open, its state is Broken. The pipe is gone."
        # Its process ends while it opens: the answer never comes.
        $worker.Process = $script:gone
        { Open-PSMutationWorkerRunspace -Runspace (New-Opening 'Opening') -Worker $worker } |
            Should-Throw -ExceptionMessage "The worker's runspace did not open, its state is Opening. "
    }

    It 'waits for an answer as long as the process lives, and throws when it has ended without one' {
        $never = [System.Threading.Tasks.TaskCompletionSource[object]]::new().Task
        { Wait-PSMutationWorkerAnswer -Process $script:gone -Async $never } | Should-Throw -ExceptionMessage 'The worker process ended while its shell was being made.'
        # What came before the end counts.
        Wait-PSMutationWorkerAnswer -Process $script:gone -Async ([System.Threading.Tasks.Task]::CompletedTask) | Should-BeNull
        Mock Wait-PSMutationWorkerStart { $true }
        Wait-PSMutationWorkerAnswer -Process $script:lives -Async $never | Should-BeNull
        Should-Invoke Wait-PSMutationWorkerStart -Exactly 1 -ParameterFilter { $TimeoutMs -eq [int]::MaxValue }
    }

    It 'keeps looking while the runspace opens' {
        $rs = New-Opening 'Opening'
        Mock Start-Sleep { if (++$script:slept -eq 3) { $rs.RunspaceStateInfo.State = 'Opened' }; if ($script:slept -gt 50) { throw 'It never ends.' } }
        Open-PSMutationWorkerRunspace -Runspace $rs -Worker ([pscustomobject]@{ Process = $script:lives; Ready = '' })
        $script:slept | Should-Be 3
    }
}

Describe 'the child script the warm runspace runs' {
    It 'is valid PowerShell' {
        # The child contract is a here-string, so nothing lints or parse-checks the code every
        # mutant runs (issue #49). A typo in it surfaces at run time, in a child, as "the covering
        # tests produced no result". Parsing it here is the cheapest possible guard.
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput(
            (Get-PSMutationWarmPesterScript).ToString(), [ref]$null, [ref]$errors)
        @($errors).Count | Should-Be 0
    }

    # The substring check that used to sit here is gone, superseded by the AST assertion above.
    # It matched '*SkipRemainingOnFailure*' anywhere in the text, which stayed true after the
    # early-stop decision moved inside the script and became conditional -- so it would have
    # passed with the condition inverted. That is the weakness #49 is about: a string admits no
    # better assertion, and once the thing is real code there is no reason to settle for one.

    It 'sets the property when the configuration has it' {
        # Both arms of the guard, exercised against stand-ins rather than against a real old
        # Pester -- CI runs 6.1.0 and the compatibility gate runs 5.8.0, so no gate here loads a
        # Pester without the property and the false arm would otherwise never execute.
        #
        # Measured, not assumed: Pester 5.2.0 does NOT carry SkipRemainingOnFailure and 5.3.0
        # does, so the guard exists for 5.0.0 to 5.2.x and nothing else.
        $withIt = [pscustomobject]@{ SkipRemainingOnFailure = 'None' }
        if ($withIt.PSObject.Properties['SkipRemainingOnFailure']) { $withIt.SkipRemainingOnFailure = 'Run' }
        $withIt.SkipRemainingOnFailure | Should-Be 'Run'
    }

    It 'leaves a configuration without the property untouched' {
        $withoutIt = [pscustomobject]@{ Path = 'x' }
        if ($withoutIt.PSObject.Properties['SkipRemainingOnFailure']) { $withoutIt.SkipRemainingOnFailure = 'Run' }
        ($withoutIt.PSObject.Properties['SkipRemainingOnFailure']) | Should-BeNull
    }
}

Describe 'the child script every mutant runs' {
    It 'PARSES' {
        # THE point of #49. This text is handed to a runspace at run time, and as a here-string
        # nothing ever examined it: the analyzer saw a string literal, the parser saw nothing
        # until AddScript, and the tests could only match substrings. A typo failed no lint, no
        # parse and no test, and appeared on a consumer's machine mid-run.
        #
        # A real assertion, and cheap, unlike the substring checks it replaces. Written as a
        # scriptblock the parser already catches this when the file is dot-sourced -- so this
        # test is the guard against someone converting it back to a string.
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput(
            (Get-PSMutationWarmPesterScript).ToString(), [ref]$null, [ref]$errors)
        @($errors) | Should-BeCollection -Count 0
    }

    It 'actually RUNS, and answers with the verdict and the killers' -ForEach @(
        @{ All = $false; Because = 'the default path' }
        @{ All = $true; Because = 'the record-every-killer path' }
    ) {
        # Invoked in-process against a real fixture, which an opaque string never allowed and
        # which #49 named as the payoff for making it code. It is also what COVERS these lines:
        # the block otherwise executes only inside a child runspace, where the parent's coverage
        # cannot see it -- so before this test the file sat at 98.95% with the body untouched.
        #
        # A nested Invoke-Pester is safe here because the coverage gate sets
        # CodeCoverage.UseBreakpoints, which exists for exactly this hazard.
        $fixture = Join-Path $TestDrive "child-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        @'
Describe 'fixture' {
    It 'passes' { 1 | Should-Be 1 }
    It 'fails first' { 1 | Should-Be 2 }
    It 'fails second' { 1 | Should-Be 2 }
}
'@ | Set-Content -LiteralPath $fixture -Encoding utf8

        # The ORIGINAL block, not a copy made from its text: a re-created scriptblock has no
        # file association, so nothing it runs is attributed to the lines under test.
        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $All -sandboxRoot $TestDrive

        $out.Result | Should-Be 'Failed' -Because "a failing suite is what kills a mutant, on $Because"
        # The COUNT is the assertion, not merely that some killer came back. The fixture has two
        # failing tests, so the two modes differ observably -- 1 against 2 -- and that difference
        # is the only thing the guard inside the script controls. Asserting non-emptiness instead
        # left both of the guard's mutants alive: inverted or widened to -or, some killer still
        # comes back and every weaker assertion still passes.
        @($out.Killers).Count | Should-Be ($All ? 2 : 1)
        # The FIRST failing test is the one the early stop keeps, so it is present either way.
        ($out.Killers -join ' ') | Should-MatchString 'fails first'
        # And the second is exactly what the expensive mode buys.
        if ($All) { ($out.Killers -join ' ') | Should-MatchString 'fails second' }
        else { ($out.Killers -join ' ') | Should-NotMatchString 'fails second' }
        # Every test that reached a verdict, and no skipped one: the early stop leaves the second
        # failure unrun.
        $out.Ran | Should-Be ($All ? 3 : 2)
    }

    It 'runs the tests under the culture it is given' {
        # A worker process has the culture of the system, and a test about dates or numbers is then red there
        # and green in the user's own session.
        $fixture = Join-Path $TestDrive "culture-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        'Describe ''c'' { It ''is'' { "$([cultureinfo]::CurrentCulture.Name) $([cultureinfo]::CurrentUICulture.Name)" | Should-Be ''nl-NL fr-FR'' } }' |
            Set-Content -LiteralPath $fixture -Encoding utf8
        $was = [cultureinfo]::CurrentCulture, [cultureinfo]::CurrentUICulture
        try { $out = & (Get-PSMutationWarmPesterScript) -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive -culture 'nl-NL' -uiCulture 'fr-FR' }
        finally { [cultureinfo]::CurrentCulture, [cultureinfo]::CurrentUICulture = $was }
        $out.Result | Should-Be 'Passed'
    }

    It 'answers Passed with no killers when nothing notices' {
        # The survivor path, which is the one a wrong verdict flatters. Asserted separately
        # because the failing case above would pass just as well if Killers were always
        # populated from somewhere.
        $fixture = Join-Path $TestDrive "green-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        $left = "PSMutLeft$([System.Guid]::NewGuid().ToString('N'))"
        "Describe 'g' { It 'passes' { [Environment]::SetEnvironmentVariable('$left', '1'); `$global:$left = 1; 1 | Should-Be 1 } }" |
            Set-Content -LiteralPath $fixture -Encoding utf8

        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive
        $out.Result | Should-Be 'Passed'
        # What the fixture set is gone again.
        [System.Environment]::GetEnvironmentVariables().Contains($left) | Should-BeFalse
        Get-Variable $left -Scope Global -ErrorAction Ignore | Should-BeNull
        @($out.Killers) | Should-BeCollection -Count 0
        @($out.Errors) | Should-BeCollection -Count 0
        $out.Ran | Should-Be 1
    }

    It 'puts variables back after a run, and keeps them when the run loaded a module' {
        # A test that fails skips the lines that would have done it, and the next mutant then fails on
        # what is still set. Run in a runspace of its own: this one's globals are the suite's.
        $dir = Join-Path $TestDrive "state-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        $tag = "PSMut$([System.Guid]::NewGuid().ToString('N'))"
        "`$global:$($tag)Loaded = 1" | Set-Content -LiteralPath "$dir/$tag.psm1"
        # Two modules that every run loads again: one in the sandbox, and one whose file the test removes.
        New-Item -ItemType Directory -Path "$dir/box" | Out-Null
        '' | Set-Content -LiteralPath "$dir/box/$($tag)Own.psm1"
        $again = "Import-Module '$dir/box/$($tag)Own.psm1' -Global; '' > '$dir/$($tag)Gone.psm1'; Import-Module '$dir/$($tag)Gone.psm1' -Global; Remove-Item '$dir/$($tag)Gone.psm1'"
        # Read-only, as a test can make one.
        $body = "$again; Set-Variable $($tag)New 1 -Scope Global -Option ReadOnly; Set-Variable $($tag)Old 'changed' -Scope Global -Option ReadOnly -Force; Remove-Variable $($tag)Gone -Scope Global; " +
            "[Environment]::SetEnvironmentVariable('$($tag)New', '1'); [Environment]::SetEnvironmentVariable('$($tag)Old', 'BEFORE'); " +
            "[Environment]::CurrentDirectory = '$dir'"
        "Describe 'd' { It 'leaves' { $body; 1 | Should-Be 2 } }" | Set-Content -LiteralPath "$dir/leaves.Tests.ps1"
        # One that comes with PowerShell, which any command can load.
        "Describe 'd' { It 'leaves' { $body; Import-Module Microsoft.PowerShell.Archive -Global; 1 | Should-Be 2 } }" | Set-Content -LiteralPath "$dir/shipped.Tests.ps1"
        "Describe 'd' { It 'loads' { Import-Module '$dir/$tag.psm1' -Global; `$global:$($tag)Old = 'changed' } }" | Set-Content -LiteralPath "$dir/loads.Tests.ps1"
        $shell = [powershell]::Create()
        try {
            $seen = $shell.AddScript({
                param($Pester, $Child, $Dir, $Tag)
                Import-Module $Pester
                Set-Variable "$($Tag)Old", "$($Tag)Gone" 'before' -Scope Global
                # Lost when a variable is removed and made again, as the type of a preference variable is.
                Set-Variable "$($Tag)Old" -Description 'kept' -Scope Global
                Set-Variable 'q' 'q' -Scope Global
                [Environment]::SetEnvironmentVariable("$($Tag)Old", 'before')
                $run = [scriptblock]::Create($Child)
                $folder = [Environment]::CurrentDirectory
                $show = {
                    foreach ($n in 'New', 'Old', 'Gone', 'Loaded') { "$n=$(Get-Variable "$Tag$n" -Scope Global -ValueOnly -ErrorAction Ignore)" }
                    foreach ($n in 'New', 'Old') { "env$n=$([Environment]::GetEnvironmentVariable("$Tag$n"))" }
                    (Get-Variable "$($Tag)Old" -Scope Global).Description
                    # Not taken for $?, whose name is a pattern that fits it.
                    Get-Variable 'q' -Scope Global -ValueOnly
                    [Environment]::CurrentDirectory -eq $folder
                }
                # Once for the modules that PowerShell loads by itself on first use.
                foreach ($f in 'leaves', 'leaves', 'shipped', 'loads') {
                    $null = & $run -tests "$Dir/$f.Tests.ps1" -recordAllKillers $true -sandboxRoot "$Dir/box"
                    (& $show) -join ' '
                    Set-Variable "$($Tag)Old", "$($Tag)Gone" 'before' -Scope Global -Option None -Force
                    [Environment]::SetEnvironmentVariable("$($Tag)Old", 'before')
                    # Left by the first run where that one loaded a module, as it does on Windows.
                    Remove-Variable "$($Tag)New" -Scope Global -Force -ErrorAction Ignore
                    [Environment]::SetEnvironmentVariable("$($Tag)New", [NullString]::Value)
                }
                [Environment]::SetEnvironmentVariable("$($Tag)Old", [NullString]::Value)
                [Environment]::SetEnvironmentVariable("$($Tag)New", [NullString]::Value)
            }).AddArgument((Get-PSMutationPesterPath)).AddArgument((Get-PSMutationWarmPesterScript).ToString()).AddArgument($dir).AddArgument($tag).Invoke()
            "$($shell.Streams.Error)" | Should-Be ''
        }
        finally { $shell.Dispose() }
        $seen[2] | Should-Be $seen[1]
        # Which case it has counts too.
        $seen[1] | Should-BeString -CaseSensitive 'New= Old=before Gone=before Loaded= envNew= envOld=before kept q True'
        # What a module sets while it loads is not set again, so it stays.
        $seen[3] | Should-Be 'New= Old=changed Gone=before Loaded=1 envNew= envOld=before kept q True'
    }

    It 'says whether the run ended with another Pester than it began with' {
        # A mutant that removes every module does this, and the next mutant fails on the Pester that
        # PowerShell loads in its place.
        $fixture = Join-Path $TestDrive "swap-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        "Describe 'g' { It 'passes' { 1 | Should-Be 1 } }" | Set-Content -LiteralPath $fixture -Encoding utf8
        $script:bases = 'one', 'one'
        Mock Get-Command {
            $base, $script:bases = $script:bases
            [pscustomobject]@{ Module = [pscustomobject]@{ ModuleBase = $base } }
        } -ParameterFilter { $Name -eq 'Invoke-Pester' }
        (& (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive).PesterReplaced | Should-BeFalse
        $script:bases = 'one', 'two'
        (& (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive).PesterReplaced | Should-BeTrue
    }

    It 'names each test file that failed, by its path in the sandbox, even one with no failed test' {
        # Three ways a file kills a mutant, and only the first has a failed test to name it. The
        # passing file beside them is what shows that the list is of failures and not of files.
        $root = Join-Path $TestDrive "files-$([System.Guid]::NewGuid().ToString('N'))"
        $dir = (New-Item -ItemType Directory -Path (Join-Path $root 'tests') -Force).FullName
        $fixture = [ordered]@{
            'fails'    = "Describe 'd' { It 'x' { 1 | Should-Be 2 } }"
            'loads'    = "throw 'does not load'"
            'passes'   = "Describe 'd' { It 'x' { 1 | Should-Be 1 } }"
            'teardown' = "Describe 'd' { It 'x' { 1 | Should-Be 1 }; AfterAll { throw 'teardown' } }"
        }
        $tests = foreach ($n in $fixture.Keys) {
            $path = Join-Path $dir "$n.Tests.ps1"
            $fixture[$n] | Set-Content -LiteralPath $path -Encoding utf8
            $path
        }

        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests $tests -recordAllKillers $true -sandboxRoot $root

        ($out.FailedFile | Sort-Object) -join '|' | Should-Be 'tests/fails.Tests.ps1|tests/loads.Tests.ps1|tests/teardown.Tests.ps1'
        @($out.Killers).Count | Should-Be 1
    }

    It 'answers each error that Pester kept outside the tests, with its block or its file (#329)' {
        # A failed AfterAll fails no test, so this is all a run says about it. A block whose
        # BeforeAll and AfterAll both failed holds two errors, the AfterAll's first, and an AfterAll
        # at the top of the file keeps its error on the file.
        $name = "outside-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        $fixture = Join-Path $TestDrive $name
        "AfterAll { throw 'file teardown' }; Describe 'd' { BeforeAll { throw 'block setup' }; It 'x' { 1 | Should-Be 1 }; AfterAll { throw 'block teardown' } }" |
            Set-Content -LiteralPath $fixture -Encoding utf8

        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive

        (@($out.Errors | ForEach-Object { "$($_.Where): $($_.Message)" }) -join '|') |
            Should-Be "d: block teardown|d: block setup|${name}: file teardown"
    }

    It 'answers each failed test with the whole message of its first error (#329)' {
        # A suite that fails only in a worker passes when its file runs alone, so this message is
        # what the refusal can say. A test whose AfterEach fails too carries a second error, which is
        # left out.
        $fixture = Join-Path $TestDrive "killer-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        "Describe 'd' { It 'one' { throw ""first``nsecond"" }; Context 'c' { AfterEach { throw 'after' }; It 'two' { throw 'only' } } }" |
            Set-Content -LiteralPath $fixture -Encoding utf8

        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $true -sandboxRoot $TestDrive

        (@($out.KillerError | ForEach-Object { "$($_.Name)=$($_.Message)" }) -join '|') | Should-Be "d.one=first`nsecond|d.c.two=only"
    }

    It 'answers Passed having run NO test when a file''s discovery is ended (#251)' {
        # What a mutant that reaches `exit` while a test file loads looks like: Pester calls the
        # run Passed, and only the count says nothing was asked.
        $fixture = Join-Path $TestDrive "gone-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
        "exit 3; Describe 'g' { It 'passes' { 1 | Should-Be 1 } }" | Set-Content -LiteralPath $fixture -Encoding utf8

        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive
        $out.Result | Should-Be 'Passed'
        $out.Ran | Should-Be 0
    }

    It 'declares the parameters the runner binds by name' {
        # AddParameter binds by NAME, so a rename here fails at run time with a binding error
        # rather than at parse time. These are the contract between this file and the runner.
        $ast = [System.Management.Automation.Language.Parser]::ParseInput(
            (Get-PSMutationWarmPesterScript).ToString(), [ref]$null, [ref]$null)
        $params = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $params | Should-BeCollection @('tests', 'recordAllKillers', 'sandboxRoot', 'culture', 'uiCulture')
    }

    It 'keeps the early stop unless every killer is wanted' {
        # Asserted on the AST rather than on the text: the decision is now INSIDE the script, so
        # the string always mentions SkipRemainingOnFailure and a substring check would pass
        # whatever the condition said. What matters is that the assignment is guarded by the
        # parameter -- flip the guard and the expensive path becomes the only path.
        $ast = [System.Management.Automation.Language.Parser]::ParseInput(
            (Get-PSMutationWarmPesterScript).ToString(), [ref]$null, [ref]$null)
        $guarded = @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and
                    $n.Extent.Text -match 'SkipRemainingOnFailure'
                }, $true))
        $guarded | Should-BeCollection -Count 1
        $guarded[0].Clauses[0].Item1.Extent.Text | Should-MatchString 'recordAllKillers'
    }

    It 'asks Pester for no CI output of its own' {
        # A run that fails as a whole would otherwise reach the pull request as a Pester error
        # annotation, once per mutant, against a file that is not the consumer's.
        Mock Invoke-Pester { [pscustomobject]@{ Result = 'Passed'; PassedCount = 1; FailedCount = 0 } }
        $out = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $TestDrive
        $out.Result | Should-Be 'Passed'
        Should-Invoke Invoke-Pester -Exactly 1 -ParameterFilter { $Configuration.Output.CIFormat.Value -eq 'None' }
    }

    It 'hands Pester every test file as that path, not as a wildcard' {
        # Unescaped, b[1] reads as b1: the file is skipped without a word beside another one, and the
        # mutants only it catches survive.
        Mock Invoke-Pester { [pscustomobject]@{ Result = 'Passed'; PassedCount = 1; FailedCount = 0 } }
        $null = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @('/t/a.Tests.ps1', '/t/b[1].Tests.ps1') -recordAllKillers $false -sandboxRoot $TestDrive
        Should-Invoke Invoke-Pester -Exactly 1 -ParameterFilter {
            ($Configuration.Run.Path.Value -join '|') -eq '/t/a.Tests.ps1|/t/b`[1`].Tests.ps1'
        }
    }
}

Describe 'the child unloads the code under test before every run (#249)' {
    # The runspace is reused across mutants, and `Import-Module` without -Force returns a module
    # already loaded -- so a suite importing the code under test ran mutant 2 against mutant 1.
    # The child removes every module loaded from its OWN sandbox first, and nothing else.
    BeforeAll {
        function Import-ProbeModule {
            param([string]$Dir, [string]$Text = 'function Get-Probe { 1 }')
            $name = "PSMutProbe$([System.Guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            $path = Join-Path $Dir "$name.psm1"
            $Text | Set-Content -LiteralPath $path
            Import-Module $path -Global
            return $name
        }
        function Invoke-Child {
            param([string]$SandboxRoot)
            $fixture = Join-Path $TestDrive "unload-$([System.Guid]::NewGuid().ToString('N')).Tests.ps1"
            "Describe 'u' { It 'passes' { 1 | Should-Be 1 } }" | Set-Content -LiteralPath $fixture -Encoding utf8
            $null = & (Get-PSMutationWarmPesterScript) @sessionCulture -tests @($fixture) -recordAllKillers $false -sandboxRoot $SandboxRoot
        }
    }
    AfterEach { Get-Module PSMutProbe* | Remove-Module -Force }

    It 'removes a module loaded from the sandbox, and keeps one loaded from elsewhere' {
        $box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        $inside = Import-ProbeModule -Dir (Join-Path $box 'src')
        $outside = Import-ProbeModule -Dir (Join-Path $TestDrive "elsewhere-$([System.Guid]::NewGuid().ToString('N'))")
        Invoke-Child -SandboxRoot $box
        Should-BeNull -Actual (Get-Module $inside)
        Should-NotBeNull -Actual (Get-Module $outside)
    }

    It 'removes a module that says it is read-only' {
        $box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        $one = Import-ProbeModule -Dir $box -Text "`$ExecutionContext.SessionState.Module.AccessMode = 'ReadOnly'"
        Invoke-Child -SandboxRoot $box
        Should-BeNull -Actual (Get-Module $one)
    }

    It 'keeps a module from a SIBLING directory whose name merely starts the same' {
        # The root is matched with a separator after it: /tmp/box must not claim /tmp/box-2.
        $box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        $sibling = Import-ProbeModule -Dir "$box-2"
        Invoke-Child -SandboxRoot $box
        Should-NotBeNull -Actual (Get-Module $sibling)
    }

    It 'matches a root given with a trailing separator, and in another case' {
        # A Windows path can arrive with a different drive-letter case, and a root may or may
        # not end in a separator; neither may leave the code under test loaded.
        $box = Join-Path $TestDrive "box-$([System.Guid]::NewGuid().ToString('N'))"
        $one = Import-ProbeModule -Dir $box
        Invoke-Child -SandboxRoot ($box + [System.IO.Path]::DirectorySeparatorChar)
        Should-BeNull -Actual (Get-Module $one)
        $two = Import-ProbeModule -Dir $box
        Invoke-Child -SandboxRoot $box.ToUpperInvariant()
        Should-BeNull -Actual (Get-Module $two)
    }

    It 'passes over a module with no path, such as one made in memory' {
        $dynamic = "PSMutProbe$([System.Guid]::NewGuid().ToString('N'))"
        New-Module -Name $dynamic -ScriptBlock { function Get-InMemory { 1 } } | Import-Module -Global
        Invoke-Child -SandboxRoot (Join-Path $TestDrive 'any')
        Should-NotBeNull -Actual (Get-Module $dynamic)
    }
}

Describe 'the runspaces of ended workers' {
    BeforeAll {
        function Add-Parked {
            param([string]$State, $Log)
            $parked = [pscustomobject]@{ Shell = [pscustomobject]@{ Log = $Log }
                Runspace = [pscustomobject]@{ Log = $Log; RunspaceStateInfo = [pscustomobject]@{ State = $State } } }
            $parked.Shell | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.Log.Add('shell') }
            $parked.Runspace | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.Log.Add('runspace') }
            $script:PSMutationRetiredRunspace.Add($parked)
            return $parked
        }
    }
    AfterEach { $script:PSMutationRetiredRunspace.Clear() }

    It 'are cleared whenever a shell is handed out, and at the end of the run' {
        Mock New-PSMutationWarmShell { [pscustomobject]@{ Runspace = 'none' } }
        $log = [System.Collections.Generic.List[string]]::new()
        $null = Add-Parked -State 'Broken' -Log $log
        try {
            $null = Get-PSMutationWarmShell -WorkerId 10
            $log -join ',' | Should-Be 'shell,runspace'
        }
        finally { foreach ($table in $script:PSMutationWarmShell, $script:PSMutationWarmRunspace, $script:PSMutationWarmUses) { $table.Remove(10) } }
        $null = Add-Parked -State 'Broken' -Log $log
        Close-PSMutationWarmRunspacePool
        $log.Count | Should-Be 4
    }

    It 'are disposed too when they are closed' {
        $log = [System.Collections.Generic.List[string]]::new()
        $null = Add-Parked -State 'Closed' -Log $log
        Clear-PSMutationRetiredRunspace
        $log -join ',' | Should-Be 'shell,runspace'
    }

    It 'are left alone until they know that the process is gone, when <State>' -ForEach @(
        @{ State = 'Opened' }
        # One that did not answer in time when it was asked to close.
        @{ State = 'Closing' }
    ) {
        # Disposed before that, it waits for the process forever. Never disposed, it keeps its threads.
        $released = [System.Collections.Generic.List[string]]::new()
        $parked = Add-Parked -State $State -Log $released
        Clear-PSMutationRetiredRunspace
        $released.Count | Should-Be 0
        $script:PSMutationRetiredRunspace.Contains($parked) | Should-BeTrue
        $parked.Runspace.RunspaceStateInfo.State = 'Broken'
        Clear-PSMutationRetiredRunspace
        $released -join ',' | Should-Be 'shell,runspace'
        $script:PSMutationRetiredRunspace.Contains($parked) | Should-BeFalse
    }

    It 'are not added to by a worker that has none' {
        $before = $script:PSMutationRetiredRunspace.Count
        Close-PSMutationWarmRunspace -WorkerId 99
        $script:PSMutationRetiredRunspace.Count | Should-Be $before
    }
}

Describe 'Close-PSMutationIdleRunspace' {
    BeforeAll {
        # Says that it is closing for the first -Slow times it is asked, and then that it is closed.
        function New-FakeRunspace {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper.')]
            param([string]$Availability, [int]$Slow)
            $rs = [pscustomobject]@{ RunspaceAvailability = $Availability; Asked = 0; Looks = 0; Slow = $Slow }
            $rs | Add-Member -MemberType ScriptMethod -Name CloseAsync -Value { $this.Asked++ }
            $rs | Add-Member -MemberType ScriptProperty -Name RunspaceStateInfo -Value {
                $this.Looks++
                [pscustomobject]@{ State = $this.Looks -gt $this.Slow ? 'Closed' : 'Closing' }
            }
            return $rs
        }
    }

    It 'asks an idle one to close, and waits until it is' {
        $rs = New-FakeRunspace -Availability 'Available' -Slow 3
        Close-PSMutationIdleRunspace -Runspace $rs
        $rs.Asked | Should-Be 1
        $rs.Looks | Should-Be 4
    }

    It 'asks nothing of one in which something runs, which would not answer' {
        $rs = New-FakeRunspace -Availability 'Busy' -Slow 0
        Close-PSMutationIdleRunspace -Runspace $rs
        $rs.Asked | Should-Be 0
        $rs.Looks | Should-Be 0
    }

    It 'gives up on one that does not answer' {
        $rs = New-FakeRunspace -Availability 'Available' -Slow ([int]::MaxValue)
        $keep = $script:PSMutationWorkerEndWaitMs
        try {
            $script:PSMutationWorkerEndWaitMs = 30
            Close-PSMutationIdleRunspace -Runspace $rs
        }
        finally { $script:PSMutationWorkerEndWaitMs = $keep }
        $rs.Asked | Should-Be 1
    }
}

Describe 'Start-PSMutationWorkerProcess' {
    # An id of its own each time. A mutant can leave such a folder in the temp folder that later runs share, and
    # under a fixed id the unmutated tests then fail on it: every mutant since the last check runs again.
    BeforeEach { $script:id = Get-Random -Minimum 1000 }

    It 'starts the pwsh of this PowerShell, and leaves no folder behind when there is none' {
        Mock Get-PSMutationShellPath { throw "no pwsh in $Folder" }
        { Start-PSMutationWorkerProcess -WorkerId $script:id } | Should-Throw -ExceptionMessage "no pwsh in $PSHOME"
        @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter "psmut-worker-$PID-$($script:id)-*").Count | Should-Be 0
    }

    It 'names the folder and leaves none behind when the process does not start' {
        # As when the current folder is gone. A program that is not there fails the same call.
        Mock Get-PSMutationShellPath { Join-Path $TestDrive 'no-pwsh-here' }
        { Start-PSMutationWorkerProcess -WorkerId $script:id } |
            Should-Throw -ExceptionMessage "PSMutant could not start a PowerShell process in $((Get-Location -PSProvider FileSystem).ProviderPath)*" -FullyQualifiedErrorId 'PSMutationWorkerNotStarted*'
        @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter "psmut-worker-$PID-$($script:id)-*").Count | Should-Be 0
        $script:PSMutationStartedProcess.Count | Should-Be 0
    }

    It 'leaves a process that nobody took yet to the end of the run, also one that had not started' {
        # As when Ctrl-C comes between the start and the moment that somebody notes the process.
        $worker = Start-PSMutationWorkerProcess -WorkerId $script:id
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-worker-$PID-$($script:id)-0"
        $null = New-Item -ItemType Directory -Path $dir -Force
        $script:PSMutationStartedProcess.Add([pscustomobject]@{ Process = $null; ErrorFile = $null; Directory = $dir })
        try {
            Close-PSMutationWarmRunspacePool
            $worker.Process.WaitForExit(5000) | Should-BeTrue
            $script:PSMutationStartedProcess.Count | Should-Be 0
            # Windows does not remove a folder with an open file in it.
            $worker.ErrorFile.CanWrite | Should-BeFalse
            Remove-PSMutationDoneSandbox
            foreach ($d in $dir, $worker.Directory) { Test-Path -LiteralPath $d | Should-BeFalse }
        }
        finally { Stop-Process -InputObject $worker.Process -Force -ErrorAction Ignore }
    }
}

Describe 'Get-PSMutationWorkerEnvironment' {
    BeforeAll {
        $script:tempNames = 'TMPDIR', 'TMP', 'TEMP'
        $script:tempWas = @{}
        foreach ($n in $script:tempNames) { $script:tempWas[$n] = [System.Environment]::GetEnvironmentVariable($n) }
        function Set-TempVariable {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper.')]
            param($Values)
            foreach ($n in $script:tempNames) { [System.Environment]::SetEnvironmentVariable($n, $Values[$n] ?? [NullString]::Value) }
        }
    }
    AfterEach { Set-TempVariable $script:tempWas }

    It 'gives the temp folder on <System> as TMPDIR where that names it, and as what is set, and nothing else' -ForEach @(
        @{ System = 'Linux'; OnWindows = $false; Set = @{ TEMP = 'x' }; Given = 'TEMP,TMPDIR' }
        @{ System = 'Windows'; OnWindows = $true; Set = @{ TMP = 'x' }; Given = 'TMP' }
    ) {
        Set-TempVariable $Set
        $variables = Get-PSMutationWorkerEnvironment -Temp 'own' -OnWindows $OnWindows
        @($variables.Keys | Where-Object { $variables[$_] -eq 'own' } | Sort-Object) -join ',' | Should-Be $Given
        # The two that keep it from PowerShell's startup profile.
        $variables.Count | Should-Be ($Given.Split(',').Count + 2)
    }
}

Describe 'Get-PSMutationPipeAddress' {
    It 'is the file in the other temp folder on Unix, and the name on Windows' {
        Get-PSMutationPipeAddress -Name 'p' -Temp $TestDrive -OnWindows $false | Should-Be (Join-Path $TestDrive 'CoreFxPipe_p')
        Get-PSMutationPipeAddress -Name 'p' -Temp $TestDrive -OnWindows $true | Should-Be 'p'
    }
}

Describe 'Start-PSMutationStreamCopy' {
    It 'copies until the stream ends, and holds no thread of the pool while it waits' {
        # A worker lives as long as the run. On Windows a pool that is full of such waits starts everything
        # else late, so tests in a worker run out of time.
        $to = [System.IO.MemoryStream]::new()
        $server = [System.IO.Pipes.AnonymousPipeServerStream]::new([System.IO.Pipes.PipeDirection]::Out)
        $client = [System.IO.Pipes.AnonymousPipeClientStream]::new([System.IO.Pipes.PipeDirection]::In, $server.ClientSafePipeHandle)
        $copy = Start-PSMutationStreamCopy -From $client -To $to
        $copy.CreationOptions | Should-Be ([System.Threading.Tasks.TaskCreationOptions]::LongRunning)
        $server.Write([byte[]](1, 2, 3))
        $server.Flush()
        $copy.Wait(50) | Should-BeFalse
        $server.Dispose()
        Should-BeTrue -Actual $copy.Wait(10000)
        $to.ToArray() -join ' ' | Should-Be '1 2 3'
        $client.Dispose()
    }
}

Describe 'a worker in a process of its own (#256)' {
    # Real pwsh processes, about 1.3s each to start with Pester imported, so as few as prove the
    # point: this file covers Pester.ps1, and every mutant of it pays for them.
    AfterEach { Close-PSMutationWarmRunspacePool }

    Context 'a worker process whose start fails by accident' {
        # A worker's start can fail by accident: its process ends before its runspace opens, or lives
        # on without answering, or its runspace opens without a debugger -- when the worker's application private data arrives
        # after the message that opens the runspace, or never. No mutant is written until the shell
        # is ready, so the failure is not the mutant's doing, and the run starts another process.
        # Measured on CI runs with four workers: a null Debugger stopped the run, its process alive.
        BeforeAll {
            $script:realRunspace = ${function:New-PSMutationWorkerRunspace}
            $script:realStart = ${function:Wait-PSMutationWorkerStart}
            # A process that has ended, as the record of a worker that ended during its start.
            $script:ended = Start-Process -FilePath (Join-Path $PSHOME 'pwsh') -PassThru -NoNewWindow `
                -ArgumentList '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', 'exit'
            # On Windows 7.0 to 7.3 otherwise give no exit code.
            $null = $script:ended.Handle
            $null = $script:ended.WaitForExit(30000)
            function script:New-FailedStart {
                param([int]$WorkerId, [string]$Failure, [System.Diagnostics.Process]$Process = $script:ended)
                $script:PSMutationWarmProcess[$WorkerId] = [pscustomobject]@{
                    Process = $Process; PipeName = 'psmut-failed'; Directory = (Join-Path $TestDrive "psmut-worker-$PID-1-0")
                    ErrorFile = [System.IO.MemoryStream]::new(); ErrorCopy = [System.Threading.Tasks.Task]::CompletedTask
                }
                # A real one with two answers of its own, because it is released like a real one.
                $rs = [runspacefactory]::CreateRunspace()
                $rs | Add-Member -MemberType NoteProperty -Name Debugger -Value $null -Force
                $state = [pscustomobject]@{ State = ($Failure -eq 'Open' ? 'Broken' : 'Opened'); Reason = [pscustomobject]@{ Message = 'A remote session might have ended.' } }
                $rs | Add-Member -MemberType NoteProperty -Name RunspaceStateInfo -Value $state -Force
                $script:failedRunspace = $rs
                return $rs
            }
        }

        It 'stops after its attempts, says so, and leaves no process behind' {
            Mock New-PSMutationWorkerRunspace { New-FailedStart -WorkerId $WorkerId -Failure 'Debugger' }
            # Ends the test when nothing else stops the attempts, instead of waiting for a time limit.
            $script:warnings = 0
            Mock Write-Warning { if (++$script:warnings -gt 5) { throw 'It never stops starting workers.' } }
            { Get-PSMutationWarmShell -WorkerId 32 -WarningAction SilentlyContinue } |
                Should-Throw -ExceptionMessage "Worker 32 could not start 3 times in a row: The worker process opened its runspace without a debugger. Its process had ended with exit code 0 and wrote: nothing"
            Should-Invoke New-PSMutationWorkerRunspace -Exactly $script:PSMutationWorkerStartAttempts
            $script:PSMutationWarmProcess.ContainsKey(32) | Should-BeFalse
            $script:PSMutationWarmShell.ContainsKey(32) | Should-BeFalse
        }

        It 'starts another process when the first one ended <Name>' -ForEach @(
            @{ Name = 'before its runspace opened'; Failure = 'Open' }
            @{ Name = 'before it said what it can debug'; Failure = 'Debugger' }
        ) {
            $script:failedStarts = 1
            $script:failure = $Failure
            Mock New-PSMutationWorkerRunspace {
                if ($script:failedStarts-- -gt 0) { return New-FailedStart -WorkerId $WorkerId -Failure $script:failure }
                & $script:realRunspace -WorkerId $WorkerId
            }
            $shell = Get-PSMutationWarmShell -WorkerId 31 -WarningVariable warned -WarningAction SilentlyContinue
            "$warned" | Should-BeLikeString 'Worker 31 did not start, so another process is started: * Its process had ended with exit code 0 and wrote: nothing'
            # Parked to be released once its process is known to be gone, or it keeps its threads.
            @($script:PSMutationRetiredRunspace.Runspace | Where-Object { [object]::ReferenceEquals($_, $script:failedRunspace) }).Count | Should-Be 1
            Should-Invoke New-PSMutationWorkerRunspace -Exactly 2
            $script:PSMutationWarmProcess[31].Process.Id | Should-NotBe $script:ended.Id
            $shell.Commands.Clear()
            [void]$shell.AddScript('(Get-Module Pester | Select-Object -First 1).Name')
            @($shell.Invoke())[-1] | Should-Be 'Pester'
        }

        It 'starts another process, soon, when the first one ended before it made its pipe' {
            # Asking the runspace to open waits for that pipe, a minute or more.
            $script:failedStarts = 1
            Mock New-PSMutationWorkerRunspace {
                $rs = & $script:realRunspace -WorkerId $WorkerId
                if ($script:failedStarts-- -gt 0) {
                    $first = $script:PSMutationWarmProcess[$WorkerId].Process
                    Stop-Process -InputObject $first -Force
                    $null = $first.WaitForExit(5000)
                }
                $rs
            }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $shell = Get-PSMutationWarmShell -WorkerId 38 -WarningVariable warned -WarningAction SilentlyContinue
            $sw.Elapsed.TotalSeconds | Should-BeLessThan 30
            "$warned" | Should-BeLikeString "Worker 38 did not start, so another process is started: The worker's runspace did not open*"
            $shell.Commands.Clear()
            [void]$shell.AddScript('(Get-Module Pester | Select-Object -First 1).Name')
            @($shell.Invoke())[-1] | Should-Be 'Pester'
        }

        It 'starts another process when the system refused the first one' {
            $script:refusals = 1
            $script:realPath = Get-PSMutationShellPath -Folder $PSHOME
            Mock Get-PSMutationShellPath { $script:refusals-- -gt 0 ? (Join-Path $TestDrive 'no-pwsh-here') : $script:realPath }
            $shell = Get-PSMutationWarmShell -WorkerId 39 -WarningVariable warned -WarningAction SilentlyContinue
            "$warned" | Should-BeLikeString 'Worker 39 did not start, so another process is started: PSMutant could not start a PowerShell process in *It had no process.'
            $shell.Commands.Clear()
            [void]$shell.AddScript('(Get-Module Pester | Select-Object -First 1).Name')
            @($shell.Invoke())[-1] | Should-Be 'Pester'
        }

        It 'starts another process when the first one <Name> and lives on, and ends the first' -ForEach @(
            @{ Name = 'opened without a debugger'; Failure = 'Debugger'; Message = 'The worker process opened its runspace without a debugger. ' }
            @{ Name = 'did not open its runspace'; Failure = 'Open'; Message = '*A remote session might have ended.*' }
        ) {
            # A process that lives on, as the worker whose private data came too late, or as one that
            # is too starved to answer: its runspace gives up after a minute, as that of a worker that ended does.
            $script:failure = $Failure
            $script:live = Start-Process -FilePath (Join-Path $PSHOME 'pwsh') -PassThru -NoNewWindow `
                -ArgumentList '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 120'
            $script:failedStarts = 1
            Mock New-PSMutationWorkerRunspace {
                if ($script:failedStarts-- -gt 0) { return New-FailedStart -WorkerId $WorkerId -Failure $script:failure -Process $script:live }
                & $script:realRunspace -WorkerId $WorkerId
            }
            try {
                $shell = Get-PSMutationWarmShell -WorkerId 33 -WarningVariable warned -WarningAction SilentlyContinue
                "$warned" | Should-BeLikeString "Worker 33 did not start, so another process is started: ${Message}Its process was still running."
                Should-Invoke New-PSMutationWorkerRunspace -Exactly 2
                $script:PSMutationWarmProcess[33].Process.Id | Should-NotBe $script:live.Id
                Should-BeTrue -Actual $script:live.WaitForExit(5000)
                $shell.Commands.Clear()
                [void]$shell.AddScript('(Get-Module Pester | Select-Object -First 1).Name')
                @($shell.Invoke())[-1] | Should-Be 'Pester'
            }
            finally { Stop-Process -InputObject $script:live -Force -ErrorAction Ignore }
        }

        It 'starts another process when the first one ended while its <Name>, and never answered' -ForEach @(
            @{ Name = 'debugger was set'; Step = 'SetDebugMode'; Message = 'The worker process ended while its shell was being made. ' }
            @{ Name = 'Pester was loaded'; Step = 'Import'; Message = 'Could not import Pester into the mutant runspace: The worker process ended while its shell was being made. ' }
        ) {
            # The runspace does not always notice, and waited for the answer forever.
            $script:step = $Step
            $script:times = 1
            $script:realWait = ${function:Wait-PSMutationWorkerAnswer}
            Mock Wait-PSMutationWorkerAnswer {
                $now = ($Async -is [System.Threading.Tasks.Task]) ? 'SetDebugMode' : 'Import'
                if ($now -eq $script:step -and $script:times-- -gt 0) {
                    Stop-Process -InputObject $Process -Force
                    $null = $Process.WaitForExit(5000)
                    $Async = [System.Threading.Tasks.TaskCompletionSource[object]]::new().Task
                }
                & $script:realWait -Process $Process -Async $Async
            }
            $before = $script:PSMutationRetiredRunspace.Count
            $shell = Get-PSMutationWarmShell -WorkerId 35 -WarningVariable warned -WarningAction SilentlyContinue
            "$warned" | Should-BeLikeString "Worker 35 did not start, so another process is started: ${Message}Its process had ended*"
            $script:PSMutationRetiredRunspace.Count | Should-Be ($before + 1)
            $shell.Commands.Clear()
            [void]$shell.AddScript('(Get-Module Pester | Select-Object -First 1).Name')
            @($shell.Invoke())[-1] | Should-Be 'Pester'
        }

        It 'waits for a debugger that is there just after the runspace has opened' {
            # As PowerShell does: the runspace counts as opened a moment before its debugger is made.
            $script:real = $null
            Mock Wait-PSMutationWorkerStart {
                if ("$Until" -like '*Debugger*') {
                    $late = [pscustomobject]@{ Debugger = $null }
                    if (& $Until $late) { throw 'It did not look at the debugger.' }
                    $late.Debugger = 'here'
                    $script:real = "$(& $Until $late) $TimeoutMs"
                }
                & $script:realStart -Process $Process -Until $Until -Value $Value -TimeoutMs ($TimeoutMs ? $TimeoutMs : 60000)
            }
            $null = Get-PSMutationWarmShell -WorkerId 37
            $script:real | Should-Be 'True 2000'
        }

        It 'says what went wrong when a worker that lives cannot set its debugger' {
            $script:realThread = ${function:Start-PSMutationThread}
            Mock Start-PSMutationThread { & $script:realThread -Target $Target -Method $Method -Argument $Argument }
            Mock Start-PSMutationThread { [System.Threading.Tasks.Task]::FromException([System.InvalidOperationException]::new('No debugging here.')) } -ParameterFilter { $Method.Name -eq 'SetDebugMode' }
            # After the test that ends when nothing else stops the attempts. One attempt: each takes two seconds.
            $keep = $script:PSMutationWorkerStartAttempts
            $script:PSMutationWorkerStartAttempts = 1
            try { { Get-PSMutationWarmShell -WorkerId 36 -WarningAction SilentlyContinue } | Should-Throw -ExceptionMessage 'Worker 36 could not start 1 times in a row: *No debugging here.*Its process was still running.' }
            finally { $script:PSMutationWorkerStartAttempts = $keep }
        }
    }

    It 'runs in another process, with Pester, from the folder of the session; is reused, renewed on its own interval, and ended when replaced' {
        # One test rather than four, because each process costs every mutant of Pester.ps1.
        $com = [System.Environment]::GetEnvironmentVariable('COMPlus_MultiCoreJitMinNumCpus')
        $dotnet = [System.Environment]::GetEnvironmentVariable('DOTNET_MultiCoreJitMinNumCpus')
        # A folder that the process is not in, as after a `cd`.
        Push-Location $TestDrive
        try { $shell = Get-PSMutationWarmShell -WorkerId 20 }
        finally { Pop-Location }
        $first = $script:PSMutationWarmProcess[20].Process
        $shell.Commands.Clear()
        [void]$shell.AddScript('$PID; (Get-Module Pester | Select-Object -First 1).Name; $PWD.ProviderPath; $env:COMPlus_MultiCoreJitMinNumCpus; $env:DOTNET_MultiCoreJitMinNumCpus; ' +
            '[IO.Path]::GetTempPath(); (Get-PSDrive Temp).Root; New-Item -ItemType File -Path Temp:/left | Out-Null')
        $out = @($shell.Invoke())
        $out[0] | Should-NotBe $PID
        $out[0] | Should-Be $first.Id
        $out[1] | Should-Be 'Pester'
        # A runspace left alone starts in the user's home.
        $out[2] | Should-Be (Get-Item -LiteralPath $TestDrive).FullName
        # Without PowerShell's startup profile, which can abort every new process once it is damaged;
        # and the settings that say so stay out of the caller's environment.
        $out[3] | Should-Be 'FFFF'
        $out[4] | Should-Be 'FFFF'
        # A temp folder of its own, in the folder that goes when the worker is closed.
        $mine = $script:PSMutationWarmProcess[20]
        $temp = $mine.Temp
        Split-Path -Parent $temp | Should-Be $mine.Directory
        $out[5].TrimEnd('\', '/') | Should-Be $temp
        $out[6].TrimEnd('\', '/') | Should-Be $temp
        Test-Path -LiteralPath (Join-Path $temp 'left') | Should-BeTrue
        [System.IO.Path]::GetTempPath().TrimEnd('\', '/') | Should-NotBe $temp
        [System.Environment]::GetEnvironmentVariable('COMPlus_MultiCoreJitMinNumCpus') | Should-Be $com
        [System.Environment]::GetEnvironmentVariable('DOTNET_MultiCoreJitMinNumCpus') | Should-Be $dotnet
        Should-BeFalse -Actual (Test-PSMutationWorkerExited -WorkerId 20)
        # A breakpoint with an action fires there, as Pester's breakpoint coverage needs: a worker
        # process refuses Set-PSBreakpoint outright until its client allows remote debugging.
        $shell.Commands.Clear()
        [void]$shell.AddScript('$f = Join-Path ([IO.Path]::GetTempPath()) "psmut-bp-$([guid]::NewGuid().ToString(''N'')).ps1"; Set-Content $f ''1 | Out-Null''; $global:psmutHits = 0; $bp = Set-PSBreakpoint -Script $f -Line 1 -Action { $global:psmutHits++ }; . $f; Remove-PSBreakpoint $bp; Remove-Item $f; $global:psmutHits')
        @($shell.Invoke())[-1] | Should-Be 1
        [object]::ReferenceEquals($shell, (Get-PSMutationWarmShell -WorkerId 20)) | Should-BeTrue
        # Renewed on its interval: two uses are spent at two.
        $keep = $script:PSMutationWarmProcessLifetime
        try {
            $script:PSMutationWarmProcessLifetime = 2
            [object]::ReferenceEquals($shell, (Get-PSMutationWarmShell -WorkerId 20)) | Should-BeFalse
            # Its shell is not disposed yet, because that waits for the process to answer: on 7.0 and 7.1
            # that answer can stay away, and the run then hangs. A disposed shell throws here.
            [object]::ReferenceEquals($shell, $shell.AddScript('1')) | Should-BeTrue
            # Closed before its process was ended, and so for certain: left open, it can delay the end of PowerShell.
            "$($shell.Runspace.RunspaceStateInfo.State)" | Should-Be 'Closed'
        }
        finally { $script:PSMutationWarmProcessLifetime = $keep }
        Should-BeTrue -Actual $first.WaitForExit(5000)
        # A real runspace does learn that its process ended, and is disposed then: otherwise each worker
        # keeps threads and handles in this process.
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($script:PSMutationRetiredRunspace.Shell -contains $shell -and $sw.Elapsed.TotalSeconds -lt 10) {
            Start-Sleep -Milliseconds 20
            Clear-PSMutationRetiredRunspace
        }
        { $shell.AddScript('1') } | Should-Throw
    }

    It 'gets the process started ahead, which has loaded Pester, and only once that is done' {
        # A quote in the path, as in the folder of a user named O'Neil.
        $odd = Join-Path $TestDrive "it's.psm1"
        $seen = Join-Path $TestDrive "it's seen"
        # Slow, and it writes its file at the end: a worker that does not wait is there before that.
        Set-Content -LiteralPath $odd -Value "Start-Sleep -Seconds 3; Set-Content -LiteralPath '$($seen.Replace("'", "''"))' -Value `$PID; throw 'no Pester'"
        $script:asked = [System.Collections.Generic.Queue[string]]::new([string[]]@($odd, (Get-PSMutationPesterPath)))
        Mock Get-PSMutationPesterPath { $script:asked.Dequeue() }
        Start-PSMutationNextProcess -WorkerId 28
        $ahead = $script:PSMutationNextProcess[28].Process.Id
        $shell = Get-PSMutationWarmShell -WorkerId 28
        Get-Content -LiteralPath $seen | Should-Be "$ahead"
        # The error stopped the loading and not the process, and the worker runs in it like in any other.
        $shell.Commands.Clear()
        [void]$shell.AddScript('$PID; (Get-Module Pester).Name')
        $shell.Invoke() | Should-BeCollection @($ahead, 'Pester')
    }

    It 'gets another process, soon, when the one started ahead ends before it is ready' {
        # Opening a runspace on it waited for a minute, or forever.
        $odd = Join-Path $TestDrive 'ends.psm1'
        Set-Content -LiteralPath $odd -Value '[Environment]::Exit(3)'
        $script:asked = [System.Collections.Generic.Queue[string]]::new([string[]]@($odd, (Get-PSMutationPesterPath)))
        Mock Get-PSMutationPesterPath { $script:asked.Dequeue() }
        Start-PSMutationNextProcess -WorkerId 29
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $shell = Get-PSMutationWarmShell -WorkerId 29 -WarningVariable warned -WarningAction SilentlyContinue
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 30
        "$warned" | Should-BeLikeString '*did not get ready. Its process had ended with exit code 3 *'
        $shell.Commands.Clear()
        [void]$shell.AddScript('(Get-Module Pester).Name')
        $shell.Invoke() | Should-BeCollection @('Pester')
    }

    It 'ends a worker stuck in a blocking call at once, and parks its runspace' {
        # A stop request waits for a blocking .NET call to return; ending the process does not.
        $shell = Get-PSMutationWarmShell -WorkerId 22
        $proc = $script:PSMutationWarmProcess[22].Process
        $shell.Commands.Clear()
        [void]$shell.AddScript('[System.Threading.Thread]::Sleep(60000)')
        $null = $shell.BeginInvoke()
        Start-Sleep -Milliseconds 300
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Close-PSMutationWarmRunspace -WorkerId 22
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 1
        Should-BeTrue -Actual $proc.WaitForExit(5000)
        [object]::ReferenceEquals($script:PSMutationRetiredRunspace[-1].Shell, $shell) | Should-BeTrue
        foreach ($map in $script:PSMutationWarmShell, $script:PSMutationWarmRunspace, $script:PSMutationWarmUses, $script:PSMutationWarmProcess) {
            $map.ContainsKey(22) | Should-BeFalse
        }
    }

    It 'knows when its process died, and closes it without waiting on the dead runspace' {
        $shell = Get-PSMutationWarmShell -WorkerId 23
        $proc = $script:PSMutationWarmProcess[23].Process
        $shell.Commands.Clear()
        [void]$shell.AddScript('[System.Environment]::Exit(3)')
        $null = $shell.BeginInvoke()
        Should-BeTrue -Actual $proc.WaitForExit(10000)
        Should-BeTrue -Actual (Test-PSMutationWorkerExited -WorkerId 23)
        # Not handed out again, resumed and closed without waiting on its dead runspace.
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Resume-PSMutationWorkerBreakpoint -WorkerId 23
        Close-PSMutationWarmRunspace -WorkerId 23
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 1
        $script:PSMutationWarmShell.ContainsKey(23) | Should-BeFalse
        $script:PSMutationWarmProcess.ContainsKey(23) | Should-BeFalse
    }

    It 'is not handed out again once its process has died' {
        # Reuse is asked before the runner has discarded the worker, so the pool itself refuses.
        $shell = Get-PSMutationWarmShell -WorkerId 27
        $proc = $script:PSMutationWarmProcess[27].Process
        $proc.Kill()
        Should-BeTrue -Actual $proc.WaitForExit(5000)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $next = Get-PSMutationWarmShell -WorkerId 27
        [object]::ReferenceEquals($shell, $next) | Should-BeFalse
        $script:PSMutationWarmProcess[27].Process.Id | Should-NotBe $proc.Id
        $sw.Elapsed.TotalSeconds | Should-BeLessThan 10
    }

    It 'leaves no process behind when Pester will not import into it, and does not start another' {
        Mock Get-PSMutationPesterPath { Join-Path ([System.IO.Path]::GetTempPath()) 'no-such-pester.psd1' }
        Mock Remove-PSMutationShell { }
        { Get-PSMutationWarmShell -WorkerId 24 } | Should-Throw -ExceptionMessage '*Could not import Pester into the mutant runspace*'
        $script:PSMutationWarmProcess.ContainsKey(24) | Should-BeFalse
        # Parked: disposing it here would wait for that process.
        Should-Invoke Remove-PSMutationShell -Exactly 1
        # Its process lives, so the failure is the import's own, and a new process would fail the same way.
        Should-Invoke Get-PSMutationPesterPath -Exactly 1
    }

    It 'is resumed at a breakpoint that stops' {
        $shell = Get-PSMutationWarmShell -WorkerId 28
        $shell.Commands.Clear()
        [void]$shell.AddScript('$f = Join-Path ([IO.Path]::GetTempPath()) "psmut-bp-$([guid]::NewGuid().ToString(''N'')).ps1"; Set-Content $f ''1 | Out-Null''; $bp = Set-PSBreakpoint -Script $f -Line 1; . $f; Remove-PSBreakpoint $bp; Remove-Item $f; ''ran on''')
        $async = $shell.BeginInvoke()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $script:PSMutationWarmRunspace[28].Debugger.InBreakpoint -and $sw.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 50 }
        Should-BeTrue -Actual $script:PSMutationWarmRunspace[28].Debugger.InBreakpoint
        Resume-PSMutationWorkerBreakpoint -WorkerId 28
        Should-BeTrue -Actual $async.AsyncWaitHandle.WaitOne(10000)
        @($shell.EndInvoke($async))[-1] | Should-Be 'ran on'
        # And nothing for a worker that does not stand still, or is not there: a resume would throw.
        Resume-PSMutationWorkerBreakpoint -WorkerId 28
        Resume-PSMutationWorkerBreakpoint -WorkerId 98
    }

    It 'is not said to have exited before it has a process' {
        Should-BeFalse -Actual (Test-PSMutationWorkerExited -WorkerId 25)
    }
}

Describe 'the standard streams of a worker process (#309)' {
    # The child-process scenarios are Alexey Petrov's, from the report and from PR #311.
    AfterEach { Close-PSMutationWarmRunspacePool }

    It 'lets a child of a worker process read and write the streams it does not redirect, and the worker stays usable' {
        # One child, nothing redirected, all three streams at once: each pwsh started costs every
        # mutant of Pester.ps1. On 0.9.0 its read of the input read the remoting channel and never
        # ended, and each of its writes broke the runspace.
        $shell = Get-PSMutationWarmShell -WorkerId 30
        $shell.Commands.Clear()
        [void]$shell.AddScript({
                $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
                foreach ($a in '-NoLogo', '-NoProfile', '-NonInteractive', '-Command',
                    '$n = [Console]::In.ReadToEnd().Trim().Length; [Console]::Error.WriteLine("to the error output"); [Console]::Out.WriteLine("to the output"); exit (7 + $n)') {
                    $start.ArgumentList.Add($a)
                }
                $start.UseShellExecute = $false
                $child = [System.Diagnostics.Process]::Start($start)
                if (-not $child.WaitForExit(15000)) { $child.Kill(); return 'the child did not end' }
                $child.ExitCode
            }.ToString())
        $async = $shell.BeginInvoke()
        Should-BeTrue -Actual $async.AsyncWaitHandle.WaitOne(30000)
        # 7: nothing but whitespace was read, and both writes left the channel alone. Trimmed,
        # because a pwsh reading an empty redirected input is handed one newline -- measured with
        # /dev/null and with an empty file alike, with no worker involved.
        @($shell.EndInvoke($async))[-1] | Should-Be 7
        $shell.Commands.Clear()
        [void]$shell.AddScript('$PID')
        $shell.Invoke()[0] | Should-Be $script:PSMutationWarmProcess[30].Process.Id
        # Far more than a pipe holds: a test that writes this much must not wait for a reader, or its mutant
        # runs out of time and counts as killed.
        $shell.Commands.Clear()
        [void]$shell.AddScript('[Console]::Out.Write("o" * 300000); [Console]::Error.Write("e" * 300000); 1')
        $async = $shell.BeginInvoke()
        Should-BeTrue -Actual $async.AsyncWaitHandle.WaitOne(30000)
        $file = Join-Path $script:PSMutationWarmProcess[30].Directory 'stderr'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ((Get-Item -LiteralPath $file).Length -lt 200000 -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 20 }
        (Get-Item -LiteralPath $file).Length | Should-BeGreaterThan 200000
    }

    It 'leaves the environment of this process alone, also with workers of other runs starting beside it' {
        # Two runs in one process, as ForEach-Object -Parallel gives them. A temp folder that is set here and
        # put back is the worker's for a moment, and one run then puts back what it saw of the other.
        $source = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
        $before = [System.IO.Path]::GetTempPath()
        $folder = Join-Path $TestDrive 'where'
        $null = New-Item -ItemType Directory -Path $folder
        $body = {
            param($Source, $Folder)
            . (Join-Path $Source 'PSMutation.Pester.ps1')
            . (Join-Path $Source 'PSMutation.Sandbox.ps1')
            Set-Location -LiteralPath $Folder
            foreach ($id in 0..3) {
                $worker = Start-PSMutationWorkerProcess -WorkerId $id
                $script:PSMutationWarmProcess[$id] = $worker
                Split-Path -Parent $worker.Directory
            }
            foreach ($id in 0..3) { Close-PSMutationWorkerProcess -WorkerId $id }
            Remove-PSMutationDoneSandbox
        }
        $runs = foreach ($n in 1..2) {
            $shell = [powershell]::Create().AddScript($body.ToString()).AddArgument($source).AddArgument($folder)
            [pscustomobject]@{ Shell = $shell; Async = $shell.BeginInvoke() }
        }
        try {
            $seen = [System.Collections.Generic.HashSet[string]]::new()
            while ($runs.Async.IsCompleted -contains $false) { $null = $seen.Add([System.IO.Path]::GetTempPath()) }
            $null = $seen.Add([System.IO.Path]::GetTempPath())
            $parents = @(foreach ($run in $runs) { $run.Shell.EndInvoke($run.Async); $run.Shell.Streams.Error | Should-BeNull })
        }
        finally { $runs.Shell.Dispose() }
        @($seen) | Should-BeCollection @($before)
        # Each worker's folder is in the user's temp folder, and not in that of another worker.
        $parents.Count | Should-Be 8
        $parents | Select-Object -Unique | Should-Be $before.TrimEnd('\', '/')
    }

    It 'names what a worker process leaves on disk after this process, so a later sweep can reclaim it' {
        # The name says whose it is, and Clear-PSMutationStaleSandbox reclaims it once this process is gone.
        $null = Get-PSMutationWarmShell -WorkerId 31
        $worker = $script:PSMutationWarmProcess[31]
        Test-Path -LiteralPath $worker.Directory | Should-BeTrue
        Get-PSMutationSandboxOwnerId -Name (Split-Path -Leaf $worker.Directory) | Should-Be $PID
        # A test can leave a link to a file of the user's own in the temp folder, which keeps its read-only
        # mark. A plain Remove-Item -Force takes that away.
        $own = Join-Path $TestDrive 'own.txt'
        Set-Content -LiteralPath $own -Value 'mine'
        [System.IO.File]::SetAttributes($own, [System.IO.FileAttributes]::ReadOnly)
        New-Item -ItemType HardLink -Path (Join-Path $worker.Temp 'link.txt') -Value $own | Out-Null
        Close-PSMutationWarmRunspace -WorkerId 31
        # Ended, not waited for: closing kills and moves on, as the other process tests show.
        Should-BeTrue -Actual $worker.Process.WaitForExit(5000)
        # Known after its end too, for the message about a worker that did not start.
        $worker.Process.ExitCode | Should-NotBeNull
        # On Windows a process that is ending can still hold a file there, and then the end of the run
        # removes the directory.
        Remove-PSMutationDoneSandbox
        Test-Path -LiteralPath $worker.Directory | Should-BeFalse
        Get-Content -LiteralPath $own | Should-Be 'mine'
        [System.IO.File]::GetAttributes($own).HasFlag([System.IO.FileAttributes]::ReadOnly) | Should-BeTrue
        [System.IO.File]::SetAttributes($own, [System.IO.FileAttributes]::Normal)
    }

    It 'gives a renewed worker a pipe of its own, never the one it replaces' {
        $null = Get-PSMutationWarmShell -WorkerId 32
        $first = $script:PSMutationWarmProcess[32].PipeName
        Close-PSMutationWarmRunspace -WorkerId 32
        $null = Get-PSMutationWarmShell -WorkerId 32
        $script:PSMutationWarmProcess[32].PipeName | Should-NotBe $first
    }

    It 'ends a worker process by itself once the process that started it is gone' {
        # A run that is killed must not leave its workers behind. Asked of a pwsh of its own, which
        # starts a worker and is then killed.
        $probe = Join-Path $TestDrive 'orphan-probe.ps1'
        Set-Content -LiteralPath $probe -Value @'
param($Source, $Pester)
Import-Module $Pester
. $Source
$null = Get-PSMutationWarmShell -WorkerId 0
$script:PSMutationWarmProcess[0].Process.Id
Start-Sleep -Seconds 60
'@
        $source = Join-Path (Split-Path -Parent $PSScriptRoot) 'src' -AdditionalChildPath 'PSMutation.Pester.ps1'
        $pwsh = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
        $out = Join-Path $TestDrive 'orphan-probe.out'
        $parent = Start-Process -FilePath $pwsh -PassThru -NoNewWindow -RedirectStandardOutput $out `
            -ArgumentList '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $probe, '-Source', $source, '-Pester', (Get-PSMutationPesterPath)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (Get-Content -LiteralPath $out -ErrorAction Ignore) -and $sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 200 }
        $workerId = [int](Get-Content -LiteralPath $out | Select-Object -First 1)
        $worker = Get-Process -Id $workerId
        $parentId = $parent.Id
        Stop-Process -InputObject $parent -Force
        try { Should-BeTrue -Actual $worker.WaitForExit(15000) }
        finally {
            # Nobody is left to remove that worker's folder.
            Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter "psmut-worker-$parentId-*" -Directory | ForEach-Object { Remove-PSMutationFolder -Path $_.FullName }
        }
    }
}
