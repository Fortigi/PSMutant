# The DESTRUCTIVE half of the sandbox tests: everything here calls
# Clear-PSMutationStaleSandbox for real, because the sweep is the thing under test.
#
# Split out of Sandbox.Tests.ps1 so that file can be a covering suite (#22). A
# self-mutation baseline runs its covering suites IN-PROCESS, sharing $PID with the sandbox
# the run is executing from -- and Test-PSMutationSandboxAbandoned treats its own process id
# as reclaimable, so the sweep deletes the live run's sandbox mid-baseline. Observed: the run
# dies with "Baseline suite is not green" before a single mutant is evaluated.
#
# THIS FILE MUST NOT BE NAMED IN psmutant.self.config.json, under `tests` or anywhere else.
# AllTests is the union of every file named there, so listing it as a covering suite for
# ANYTHING is enough to kill the run. It still runs in the ordinary suite, which is where its
# value is; what it cannot do is run inside a mutation gate.
#
# The underlying assumption -- that the current process cannot already own a sandbox -- is a
# separate question and stays open on #22.

# Unit tests for the sandbox isolation layer. NOT a self-mutation covering suite (it
# exercises real temp side-effects), so it uses unique sandbox names to stay clear of
# any concurrent runner sandbox.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    $script:root = Split-Path -Parent $PSScriptRoot
}

Describe 'Clear-PSMutationStaleSandbox' {
    It 'sweeps a sandbox left behind by a killed run' {
        # Runs at startup, which is why a killed run does not accumulate temp dirs
        # forever. The name must carry a dead process id, because that is the only
        # shape the runner creates and the only one the sweep now reclaims.
        do { $deadId = Get-Random -Minimum 100000 -Maximum 999999 }
        until (-not (Get-Process -Id $deadId -ErrorAction SilentlyContinue))

        $stale = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-sandbox-$deadId"
        New-Item -ItemType Directory -Path $stale -Force | Out-Null
        'junk' | Set-Content (Join-Path $stale 'leftover.txt')
        try {
            Clear-PSMutationStaleSandbox
            Test-Path $stale | Should-BeFalse
        }
        finally { Remove-Item $stale -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'leaves a link alone, though its name is that of a sandbox left behind' {
        # Anyone can put a link in temp, and following one is a deletion somebody else chose.
        do { $deadId = Get-Random -Minimum 100000 -Maximum 999999 }
        until (-not (Get-Process -Id $deadId -ErrorAction SilentlyContinue))
        $temp = [System.IO.Path]::GetTempPath()
        $link, $folder = foreach ($n in 1, 2) { Join-Path $temp "psmut-sandbox-$deadId-$([System.Guid]::NewGuid().ToString('N'))" }
        New-Item -ItemType Directory -Path $folder | Out-Null
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $link -Target $TestDrive | Out-Null
        try {
            Clear-PSMutationStaleSandbox
            Test-Path -LiteralPath $link | Should-BeTrue
            Test-Path -LiteralPath $folder | Should-BeFalse
        }
        finally { foreach ($d in $link, $folder) { if (Test-Path -LiteralPath $d) { [System.IO.Directory]::Delete($d) } } }
    }

    It 'leaves a file named as a sandbox alone, and a folder named as an old coverage file' {
        # PSMutant makes neither, so they are somebody else's.
        do { $deadId = Get-Random -Minimum 100000 -Maximum 999999 }
        until (-not (Get-Process -Id $deadId -ErrorAction SilentlyContinue))
        $temp = [System.IO.Path]::GetTempPath()
        $file, $folder, $old = foreach ($n in "sandbox-$deadId-f11e", "coverage-$deadId.xml", "sandbox-$deadId-01d") { Join-Path $temp "psmut-$n" }
        New-Item -ItemType Directory -Path $folder, $old | Out-Null
        New-Item -ItemType File -Path $file | Out-Null
        try {
            Clear-PSMutationStaleSandbox
            Test-Path -LiteralPath $file | Should-BeTrue
            Test-Path -LiteralPath $folder | Should-BeTrue
            Test-Path -LiteralPath $old | Should-BeFalse
        }
        finally { Remove-Item -LiteralPath $file, $folder, $old -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'spares a live process''s sandbox while reclaiming a dead one in the same sweep' {
        # THE test for issue #2, and the one thing nothing asserted: that the sweep APPLIES
        # its filter. Deleting the `Where-Object { Test-PSMutationSandboxAbandoned ... }`
        # stage from Clear-PSMutationStaleSandbox reverts the module to the #2 bug -- a
        # concurrent run's files pulled out from under it -- and before this test the entire
        # 246-test suite still passed.
        #
        # It needs a REAL second process, because the predicate resolves ownership from the
        # process id in the directory name and treats OUR id as reclaimable by design. A
        # sandbox named for our own $PID is therefore one the sweep is entitled to delete,
        # which is why the predicate test above cannot stand in for this.
        #
        # The pairing is the point: spared AND reclaimed in one sweep is what proves a
        # filter rather than an inert pipeline stage.
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 30' -PassThru
        do { $deadId = Get-Random -Minimum 100000 -Maximum 999999 }
        until (-not (Get-Process -Id $deadId -ErrorAction SilentlyContinue))

        $temp = [System.IO.Path]::GetTempPath()
        $live = Join-Path $temp "psmut-sandbox-$($proc.Id)"
        $dead = Join-Path $temp "psmut-sandbox-$deadId"
        try {
            # Created AFTER the process started, so the recycled-id rule (a process that
            # began after its sandbox cannot own it) does not fire and the owner reads live.
            New-Item -ItemType Directory -Path $live -Force | Out-Null
            New-Item -ItemType Directory -Path $dead -Force | Out-Null
            'in use' | Set-Content (Join-Path $live 'live.txt')

            Clear-PSMutationStaleSandbox

            Test-Path $live | Should-BeTrue
            Test-Path $dead | Should-BeFalse
        }
        finally {
            if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
            Remove-Item $live, $dead -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'treats a foreign live owner as not abandoned' {
        # A PREDICATE test, not an end-to-end one -- it never calls the sweep. The test
        # below does that, and had to be written because this one's old title claimed to.
        # Our own id stands in for "a live process", since it is by definition running.
        # The random suffix is the shape the runner produces, and here it is load-bearing for a
        # second reason: several mutants of this file's source run THIS file at once, in separate
        # runspaces of one process, so a fixture named for $PID alone is a fixture they share --
        # and the first one's cleanup deletes it out from under the others. The suffix makes it
        # per-run, which is what the pid used to mean.
        $live = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-sandbox-$PID-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $live -Force | Out-Null
        'in use' | Set-Content (Join-Path $live 'live.txt')
        try {
            # CurrentProcessId is deliberately something else, so $PID reads as a
            # foreign, live owner rather than as our own reclaimable leftover.
            Test-PSMutationSandboxAbandoned -Directory (Get-Item $live) | Should-BeFalse
        }
        finally { Remove-Item $live -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'the sweep reclaims the coverage files older versions left in temp' {
    # Transitional, and deliberately so. The coverage XML now lives inside the sandbox and goes
    # with it, but every machine that ran an earlier version still has "psmut-coverage-<pid>.xml"
    # files that nothing could ever match: the sweep looked only at DIRECTORIES named
    # psmut-sandbox-*. Refusing to recognise them would orphan them permanently.
    It 'reads the process id out of a legacy coverage file name' {
        Get-PSMutationSandboxOwnerId -Name 'psmut-coverage-4321.xml' | Should-Be 4321
    }

    It 'still ignores a name the runner never produced' {
        # The other half: the parser widening must not start claiming other people's files.
        Get-PSMutationSandboxOwnerId -Name 'psmut-coverage-notapid.xml' | Should-BeNull
        Get-PSMutationSandboxOwnerId -Name 'coverage-4321.xml' | Should-BeNull
        Get-PSMutationSandboxOwnerId -Name 'psmut-coverage-4321.txt' | Should-BeNull
    }

    It 'sweeps an abandoned coverage FILE, not just directories' {
        # The sweep used to take -Directory only, which is why these accumulated. A file left by a
        # process that is gone is reclaimable on exactly the same terms as a sandbox.
        $temp = [System.IO.Path]::GetTempPath()
        # A dead id CHOSEN rather than fixed, so two runs of this file cannot name the same file.
        # 999002 was a constant, and a constant is a name every worker writes and every worker's
        # cleanup deletes.
        do { $dead = Get-Random -Minimum 100000 -Maximum 999999 }
        until (-not (Get-Process -Id $dead -ErrorAction SilentlyContinue))
        $orphan = Join-Path $temp "psmut-coverage-$dead.xml"
        '<coverage/>' | Set-Content -LiteralPath $orphan -Encoding utf8
        try {
            Clear-PSMutationStaleSandbox
            Test-Path -LiteralPath $orphan | Should-BeFalse
        }
        finally { Remove-Item -LiteralPath $orphan -Force -ErrorAction SilentlyContinue }
    }

    It 'SPARES a coverage file whose owning process is still alive' {
        # A REAL second process, for the reason the sandbox version of this test gives: the
        # predicate resolves ownership from the id in the name and treats OUR id as reclaimable by
        # design, so a file named for $PID is one the sweep is entitled to delete.
        #
        # The first draft hard-coded id 1 as "something alive". That is true on Linux and false on
        # Windows, where 1 is not a normal process -- the sweep then found no owner, called the
        # file abandoned, deleted it, and the assertion failed on the Windows leg only. Exactly the
        # platform-assumption failure this repo's guidance warns about, and it cost a red CI run.
        $proc = Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 30' -PassThru
        # Let the owner age past a timer tick before its file is written. Written at once, the
        # file's stamp and the process's start time are within one tick of each other and the
        # test measures the clock rather than the sweep -- which is how it flaked on Windows.
        Start-Sleep -Milliseconds 1100
        $temp = [System.IO.Path]::GetTempPath()
        $live = Join-Path $temp "psmut-coverage-$($proc.Id).xml"
        try {
            '<coverage/>' | Set-Content -LiteralPath $live -Encoding utf8
            Clear-PSMutationStaleSandbox
            Test-Path -LiteralPath $live | Should-BeTrue
        }
        finally {
            Remove-Item -LiteralPath $live -Force -ErrorAction SilentlyContinue
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Clear-PSMutationStaleSandbox under -WhatIf' {
    It 'does not REACH the removal' {
        # Asserted by mocking Remove-Item rather than by checking temp afterwards. -WhatIf
        # propagates into nested cmdlets: with the outer ShouldProcess forced true, the inner
        # Remove-Item is itself in WhatIf mode and still deletes nothing, so "the directory
        # survived" proves only that PowerShell propagated the preference. A mock has no WhatIf
        # semantics, so reaching it is observable.
        #
        # This is the mutant that appeared the moment this file became a covering suite: while it
        # was mapped to nothing, its tests could cover the guard but never kill anything.
        Mock Remove-Item { }
        $dead = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-sandbox-424242-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dead -Force | Out-Null
        try {
            Clear-PSMutationStaleSandbox -WhatIf
            Should-Invoke Remove-Item -Times 0
        }
        finally { Remove-Item -LiteralPath $dead -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'DOES reach it without -WhatIf, so the test above is not vacuous' {
        # The pairing. Without it, a sweep that never removed anything at all would satisfy the
        # assertion above -- and this suite's whole subject is a function that deletes things.
        Mock Remove-Item { }
        $dead = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-sandbox-424242-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dead -Force | Out-Null
        try {
            Clear-PSMutationStaleSandbox
            # LiteralPath, as the sweep passes it since #267. Filtering on the wrong parameter name
            # reports zero calls and reads exactly like a sweep that removed nothing.
            Should-Invoke Remove-Item -Times 1 -ParameterFilter { $LiteralPath -eq $dead }
        }
        finally { Remove-Item -LiteralPath $dead -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'two sweeps at once (#267)' {
    # Every run sweeps at startup, and under `workers: 3` so does every covering run of this file.
    # Two sweeps list the same leftover and both remove it; the loser's Remove-Item THROWS --
    # "does not exist" is terminating, so -ErrorAction SilentlyContinue does not contain it.
    It 'tolerates a removal that throws because another sweep already removed the item' {
        $gone = Join-Path $TestDrive "raced-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $gone | Out-Null
        # The other sweep wins between the listing and this removal: the item is deleted, and THIS
        # Remove-Item then fails the way the real one does.
        Mock Remove-Item {
            [System.IO.Directory]::Delete($LiteralPath, $true)
            throw [System.Management.Automation.PSArgumentException]::new("An object at the specified path $LiteralPath does not exist.")
        }
        Remove-PSMutationStaleItem -Path $gone
        Test-Path -LiteralPath $gone | Should-BeFalse
        Should-Invoke Remove-Item -Exactly 1
    }

    It 'still throws when the removal failed and the item is still there' {
        # Only "somebody else removed it" is the outcome the sweep wanted. Anything else is a
        # failure, and was one before this change.
        $kept = Join-Path $TestDrive "kept-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $kept | Out-Null
        Mock Remove-Item { throw 'locked' }
        { Remove-PSMutationStaleItem -Path $kept } | Should-Throw -ExceptionMessage 'locked'
        Test-Path -LiteralPath $kept | Should-BeTrue
    }

    It 'removes an item that is simply there' {
        $plain = Join-Path $TestDrive "plain-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $plain 'inner') -Force | Out-Null
        Remove-PSMutationStaleItem -Path $plain
        Test-Path -LiteralPath $plain | Should-BeFalse
    }
}

Describe 'a sandbox that could not be removed when its run ended' {
    # On Windows a test that was cut off can still hold a file open. The sweep spares the folder, because
    # its owner is this very process.
    It 'is removed by the next run in the same process, and a sandbox still in use is not' {
        $temp = [System.IO.Path]::GetTempPath()
        $left, $busy = foreach ($n in 1, 2) { Join-Path $temp "psmut-sandbox-$PID-$([System.Guid]::NewGuid().ToString('N'))" }
        New-Item -ItemType Directory -Path $left, $busy | Out-Null
        try {
            Mock Remove-PSMutationFolder { }
            Remove-PSMutationSandbox -SandboxRoot $left
            Clear-PSMutationStaleSandbox
            # Still held, so it was tried, and is tried again.
            Should-Invoke Remove-PSMutationFolder -Exactly 2 -ParameterFilter { $Path -eq $left }
            Mock Remove-PSMutationFolder { [System.IO.Directory]::Delete($Path, $true) } -ParameterFilter { $Path -eq $left }
            Clear-PSMutationStaleSandbox
            Test-Path -LiteralPath $left | Should-BeFalse
            Test-Path -LiteralPath $busy | Should-BeTrue
            # Forgotten once it is gone.
            Clear-PSMutationStaleSandbox
            Should-Invoke Remove-PSMutationFolder -Exactly 3 -ParameterFilter { $Path -eq $left }
            Should-NotInvoke Remove-PSMutationFolder -ParameterFilter { $Path -eq $busy }
        }
        finally { foreach ($d in $left, $busy) { if (Test-Path -LiteralPath $d) { [System.IO.Directory]::Delete($d, $true) } } }
    }

    It 'is tried again at the end of the run until it is gone, and no longer than two seconds' {
        $left = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-worker-$PID-1-$(Get-Random)"
        New-Item -ItemType Directory -Path $left | Out-Null
        try {
            Mock Start-Sleep { }
            Mock Remove-PSMutationFolder { }
            Remove-PSMutationSandbox -SandboxRoot $left
            Remove-PSMutationDoneSandbox
            # Once by the removal itself. No pause after the last time: nothing follows it.
            Should-Invoke Remove-PSMutationFolder -Exactly 21 -ParameterFilter { $Path -eq $left }
            Should-Invoke Start-Sleep -Exactly 19 -ParameterFilter { $Milliseconds -eq 100 }
            Mock Remove-PSMutationFolder { [System.IO.Directory]::Delete($Path, $true) } -ParameterFilter { $Path -eq $left }
            Remove-PSMutationDoneSandbox
            Test-Path -LiteralPath $left | Should-BeFalse
            # Gone after the first time, so there is one more pause and no further try.
            Should-Invoke Remove-PSMutationFolder -Exactly 22 -ParameterFilter { $Path -eq $left }
            Should-Invoke Start-Sleep -Exactly 20
        }
        finally { if (Test-Path -LiteralPath $left) { [System.IO.Directory]::Delete($left, $true) } }
    }
}
