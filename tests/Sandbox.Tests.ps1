# Unit tests for the sandbox isolation layer, and the covering suite for
# src/PSMutation.Sandbox.ps1 in psmutant.self.config.json.
#
# It exercises real temp side-effects, so every fixture uses a unique name to stay clear of any
# concurrent runner sandbox -- including the one the mutation run measuring THIS file is using.
# The sweep tests, which delete other processes' sandboxes by design, cannot meet that condition
# and live in SandboxSweep.Tests.ps1, which is deliberately mapped by nothing.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.Sandbox.ps1')
    $script:root = Split-Path -Parent $PSScriptRoot
}

Describe 'ConvertTo/From-PSMutationSandboxPath' {
    It 'maps a repo path into the sandbox preserving structure' {
        # Use a real temp root (not a hardcoded 'C:/...') so the .NET path math works on
        # Linux/macOS runners too - GetFullPath throws on a non-existent drive letter.
        $sbRoot = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        $sb = ConvertTo-PSMutationSandboxPath -Path (Join-Path $script:root 'src/x.ps1') `
            -RepoRoot $script:root -SandboxRoot $sbRoot
        ConvertFrom-PSMutationSandboxPath -Path $sb -SandboxRoot $sbRoot | Should-Be 'src/x.ps1'
    }

    It 'keeps a backslash that is part of a file name, on a platform where one can be' -Skip:$IsWindows {
        # Only the platform separator becomes '/'. On Linux 'a\b.ps1' is one file, not a folder.
        $sbRoot = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        # Concatenated: Join-Path would itself turn the backslash into a separator.
        ConvertFrom-PSMutationSandboxPath -Path ($sbRoot + '/src/a\b.ps1') -SandboxRoot $sbRoot | Should-Be 'src/a\b.ps1'
    }

    It 'refuses a config path that lands outside the sandbox' -ForEach @(
        @{ Rel = '../victim/Real.ps1'; What = 'one level up' }
        @{ Rel = '../../far/Real.ps1'; What = 'two levels up, out of temp entirely' }
        @{ Rel = '..'; What = 'the repo parent itself, whose way back is exactly ..' }
    ) {
        # The third case is the one that needs the middle arm of the guard. The other two are
        # caught by the StartsWith test, because '../victim/x' begins with '../' -- but '..'
        # alone does NOT begin with '../', so with only the first and third arms it escapes.
        # Without it, an -or in that condition can be flipped to -and and no test notices.
        # The caller WRITES to whatever this returns. A leading `..` survives the re-rooting,
        # so an escaped path is mutated where it lives -- in the directory the sandbox exists
        # to replace -- and the promise that a hard kill cannot leave a mutant in tracked
        # source then rests on a `finally` rather than on never touching a real file.
        $sbRoot = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        { ConvertTo-PSMutationSandboxPath -Path (Join-Path $script:root $Rel) `
                -RepoRoot $script:root -SandboxRoot $sbRoot } |
            Should-Throw -ExceptionMessage '*resolves outside the source root*'
    }

    It 'allows a path that contains .. but resolves back inside' {
        # The case that separates a real check from a string search for '..'.
        # `src/../src/x.ps1` IS `src/x.ps1`, and a config written that way was never
        # ambiguous -- refusing it would reject something correct.
        $sbRoot = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        $sb = ConvertTo-PSMutationSandboxPath -Path (Join-Path $script:root 'src/../src/x.ps1') `
            -RepoRoot $script:root -SandboxRoot $sbRoot
        ConvertFrom-PSMutationSandboxPath -Path $sb -SandboxRoot $sbRoot | Should-Be 'src/x.ps1'
    }

    It 'names the offending path and where it would have landed' {
        # The reader has to fix a config entry, so the message has to say which one -- and
        # the resolved target is what makes "outside" concrete rather than abstract.
        $sbRoot = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        { ConvertTo-PSMutationSandboxPath -Path (Join-Path $script:root '../shared/Util.ps1') `
                -RepoRoot $script:root -SandboxRoot $sbRoot } |
            Should-Throw -ExceptionMessage '*Util.ps1*mutated in place*-SourceRoot*'
    }
}

Describe 'New/Remove-PSMutationSandbox' {
    It 'copies only the requested subtrees into a fresh temp dir' {
        $srcDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-src-$PID-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $srcDir 'keep') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $srcDir 'skip') -Force | Out-Null
        'hi' | Set-Content (Join-Path $srcDir 'keep/file.txt')
        # The default name, which is the only kind that the removal accepts.
        $name = 'none'
        try {
            # A subtree the project does not have is left out without an error.
            $sb = New-PSMutationSandbox -RepoRoot $srcDir -Subtrees @('keep', 'absent') -ErrorAction Stop
            $name = Split-Path $sb -Leaf
            Test-Path (Join-Path $sb 'keep/file.txt') | Should-BeTrue
            Test-Path (Join-Path $sb 'skip')          | Should-BeFalse

            Remove-PSMutationSandbox -SandboxRoot $sb
            Test-Path $sb | Should-BeFalse
        }
        finally {
            Remove-Item $srcDir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item (Join-Path ([System.IO.Path]::GetTempPath()) $name) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'copies a source folder with [ ] in its path, and what a linked folder holds instead of the link' {
        # With the link itself in the sandbox, a mutant would be written into the real source.
        $base = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-src-$([System.Guid]::NewGuid().ToString('N'))"
        $repo = Join-Path $base 'p[1]'
        $kind = $IsWindows ? 'Junction' : 'SymbolicLink'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $base 'real'))
        [void][System.IO.Directory]::CreateDirectory((Join-Path $repo 'src'))
        [System.IO.File]::WriteAllText((Join-Path $base 'real/b.ps1'), 'b')
        New-Item -ItemType $kind -Path (Join-Path $base 'in') -Target (Join-Path $base 'real') | Out-Null
        [System.IO.Directory]::Move((Join-Path $base 'in'), (Join-Path $repo 'src/in'))
        New-Item -ItemType $kind -Path (Join-Path $base 'top') -Target (Join-Path $base 'real') | Out-Null
        [System.IO.Directory]::Move((Join-Path $base 'top'), (Join-Path $repo 'top'))
        $sb = $null
        try {
            $sb = New-PSMutationSandbox -RepoRoot $repo -Subtrees @('src', 'top') -Name "psmut-sandbox-test-$([System.Guid]::NewGuid().ToString('N'))"
            foreach ($folder in 'src/in', 'top') {
                Test-Path -LiteralPath (Join-Path $sb "$folder/b.ps1") | Should-BeTrue
                (Get-Item -LiteralPath (Join-Path $sb $folder)).LinkType | Should-BeNull
            }
        }
        finally {
            if ($sb) { Remove-Item -LiteralPath $sb -Recurse -Force -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'copies a file that is a link as an ordinary file, so that nothing written to the copy reaches the original' -Skip:$IsWindows {
        # Not on Windows, where an ordinary user can make no symbolic link.
        $base = Join-Path $TestDrive "filelink-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $base 'p/src'), (Join-Path $base 'p/data') | Out-Null
        $mine = Join-Path $base 'mine.ps1'
        $data = Join-Path $base 'p/data/d.ps1'
        foreach ($f in $mine, $data) { Set-Content -LiteralPath $f -Value 'original' -NoNewline }
        New-Item -ItemType SymbolicLink -Path (Join-Path $base 'p/src/out.ps1') -Target $mine | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $base 'p/src/in.ps1') -Target $data | Out-Null
        $mine, $data | ForEach-Object { (Get-Item -LiteralPath $_).IsReadOnly = $true }
        $sb = New-PSMutationSandbox -RepoRoot (Join-Path $base 'p') -Subtrees @('src')
        try {
            foreach ($f in 'src/out.ps1', 'src/in.ps1') {
                $copy = Join-Path $sb $f
                [System.IO.File]::ReadAllText($copy) | Should-Be 'original'
                (Get-Item -LiteralPath $copy).LinkType | Should-BeNull
                [System.IO.File]::WriteAllText($copy, 'mutant')
            }
        }
        finally { Remove-PSMutationSandbox -SandboxRoot $sb }
        foreach ($f in $mine, $data) {
            [System.IO.File]::ReadAllText($f) | Should-Be 'original'
            (Get-Item -LiteralPath $f).IsReadOnly | Should-BeTrue
        }
    }

    It 'REFUSES a path that already exists rather than clearing it' {
        # This replaces a test that asserted the opposite, and the reversal is the security fix.
        #
        # The old name was exactly "psmut-sandbox-$PID", so a killed run left a directory the next
        # run in the same shell would reuse -- and clearing it first was how merging was avoided.
        # Clearing is also what made the sandbox attackable: temp is world-writable, another local
        # user could create that predictable path first as a symlink, the removal of THEIR entry
        # fails on a sticky directory, the failure is non-terminating, and the copy then wrote the
        # source through the link. Reproduced end to end.
        #
        # With an unguessable name there is no reuse to design for, so the safe answer is available:
        # refuse. A path that exists under a 128-bit random name is not a collision.
        $srcDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-src-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $srcDir 'keep') -Force | Out-Null
        'current' | Set-Content (Join-Path $srcDir 'keep/file.txt')
        $name = "psmut-sandbox-test-$([System.Guid]::NewGuid().ToString('N'))"
        $occupied = Join-Path ([System.IO.Path]::GetTempPath()) $name
        try {
            New-Item -ItemType Directory -Path (Join-Path $occupied 'keep') -Force | Out-Null
            'left over from a killed run' | Set-Content (Join-Path $occupied 'keep/file.txt')

            # Asserted against the LAST line of the message, not the first. The message is four
            # string operands joined by '+', and PowerShell's failure mode for a broken join
            # quotes the left operand back at you: "Cannot convert value '<the whole first
            # string>' to type System.Int32". A wildcard matching text from operand one therefore
            # passes for a message that was never actually built -- measured, against the mutant
            # that turns that '+' into '-'. Text from the last operand can only appear if the
            # concatenation ran.
            { New-PSMutationSandbox -RepoRoot $srcDir -Subtrees @('keep') -Name $name } |
                Should-Throw -ExceptionMessage '*investigate if you do not*'
            # And it did not touch what was there, which is the half that matters when the thing
            # in the way belongs to somebody else.
            Get-Content (Join-Path $occupied 'keep/file.txt') | Should-Be 'left over from a killed run'
        }
        finally {
            Remove-Item $srcDir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item $occupied -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a temp folder with a wildcard character in its path, and names the folder' -ForEach @(
        @{ Temp = 't[1]' }
        @{ Temp = 't[1' }
        @{ Temp = 't*' }
        @{ Temp = 't?' }
    ) {
        # Anchored at the first word: the message is joined with `+`, and string minus string fails
        # with an error that quotes the text so far.
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) $Temp
        # With the separator that GetTempPath puts at the end, which the message leaves out.
        { Assert-PSMutationTempFolder -Path ($folder + [System.IO.Path]::DirectorySeparatorChar) } | Should-Throw -ExceptionMessage (
            "PSMutant cannot run with the temp folder '$([WildcardPattern]::Escape($folder))': its path has a character that PowerShell reads as a wildcard (``[ ``] ``* or ``?). " +
            'Point TMP (Windows) or TMPDIR (Linux and macOS) at another folder and start PowerShell again.')
    }

    It 'accepts a temp folder without one' {
        Assert-PSMutationTempFolder -Path ([System.IO.Path]::GetTempPath()) | Should-BeNull
    }

    It 'gives the execution policy of the session' {
        Mock Get-ExecutionPolicy { 'RemoteSigned' }
        Get-PSMutationExecutionPolicy | Should-Be 'RemoteSigned'
    }

    It 'takes a command that cannot be loaded for AllSigned, and hides no other error' {
        # What PowerShell throws when it finds the module of a command and refuses its files.
        Mock Get-ExecutionPolicy { throw [System.Management.Automation.CommandNotFoundException]::new('could not be loaded') }
        Get-PSMutationExecutionPolicy | Should-Be 'AllSigned'
        Mock Get-ExecutionPolicy { throw 'something else' }
        { Get-PSMutationExecutionPolicy } | Should-Throw -ExceptionMessage 'something else'
    }

    It 'refuses the execution policy AllSigned, and says how to start instead' {
        { Assert-PSMutationExecutionPolicy -Policy 'AllSigned' } | Should-Throw -ExceptionMessage (
            "PSMutant cannot run under the execution policy 'AllSigned': a mutant is a changed script, so its signature is no " +
            'longer right and PowerShell refuses to load it. Every mutant would then look caught. Start PowerShell for this run ' +
            'with another policy: pwsh -ExecutionPolicy RemoteSigned. When a group policy sets it, run on a machine without that policy.')
    }

    It 'accepts the execution policy <_>' -ForEach 'Unrestricted', 'RemoteSigned', 'Bypass', 'Undefined' {
        Assert-PSMutationExecutionPolicy -Policy $_ | Should-BeNull
    }

    It 'refuses a sandbox path that is a SYMLINK to somewhere else' {
        # The attack itself, as a test. Another local user cannot be simulated here, but the shape
        # they create can: a link where the sandbox is about to be, pointing at a directory they
        # own. Without the guard the source is copied through it.
        $srcDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-src-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $srcDir 'keep') -Force | Out-Null
        'secret' | Set-Content (Join-Path $srcDir 'keep/file.txt')
        $elsewhere = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-elsewhere-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $elsewhere -Force | Out-Null
        $name = "psmut-sandbox-test-$([System.Guid]::NewGuid().ToString('N'))"
        $link = Join-Path ([System.IO.Path]::GetTempPath()) $name
        try {
            New-Item -ItemType SymbolicLink -Path $link -Target $elsewhere -Force | Out-Null
            { New-PSMutationSandbox -RepoRoot $srcDir -Subtrees @('keep') -Name $name } |
                Should-Throw -ExceptionMessage '*already there*'
            @(Get-ChildItem $elsewhere -Recurse -File -ErrorAction SilentlyContinue).Count | Should-Be 0
        }
        finally {
            Remove-Item $link -Force -Recurse -ErrorAction SilentlyContinue
            Remove-Item $elsewhere -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item $srcDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'names a sandbox nobody can guess, and differently every time' {
        # The property the fix rests on. Two names from one process must differ, and both must
        # carry the process id the stale sweep identifies an owner by.
        $a = New-PSMutationSandboxName
        $b = New-PSMutationSandboxName
        $a | Should-NotBe $b
        $a | Should-MatchString "^psmut-sandbox-$PID-[0-9a-f]{32}$"
        Get-PSMutationSandboxOwnerId -Name $a | Should-Be $PID
    }

    It 'refuses a sandbox path that turns out not to be a real directory' {
        # Assert-PSMutationSandboxReal is the guard for the RACE, and it is tested directly
        # because that is the only way to reach it: Assert-PSMutationSandboxPath refuses an
        # existing path first, so through New-PSMutationSandbox this arm fires only when a path
        # is substituted between the check and the create. That window is real -- it is why the
        # check is repeated after creation -- and not something a test can schedule.
        $elsewhere = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-elsewhere-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $elsewhere -Force | Out-Null
        $link = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-link-$([System.Guid]::NewGuid().ToString('N'))"
        $file = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-file-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            New-Item -ItemType SymbolicLink -Path $link -Target $elsewhere -Force | Out-Null
            'not a directory' | Set-Content -LiteralPath $file
            { Assert-PSMutationSandboxReal -Path $link } | Should-Throw -ExceptionMessage '*not a directory this run created*'
            { Assert-PSMutationSandboxReal -Path $file } | Should-Throw -ExceptionMessage '*not a directory this run created*'
            # And it says which of the two it found, because the answers send you to different places.
            { Assert-PSMutationSandboxReal -Path $file } | Should-Throw -ExceptionMessage '*is a file*'
            # Anchored at the first word. The message is joined with `+`, and string minus string
            # fails with an error that QUOTES the text so far -- so an unanchored fragment matches
            # the conversion error and a `+ -> -` mutant survives it.
            { Assert-PSMutationSandboxReal -Path $file } |
                Should-Throw -ExceptionMessage "Refusing to use the mutation sandbox '*': it is a file, not a directory this run created. Writes would land outside the sandbox*"
            # The other arm of that same ternary: a link is named by its TYPE and its target, so
            # the message says where the writes would have gone. Asserting only 'not a directory
            # this run created' passes just as well when the link is described as a plain file,
            # which is the one description that sends the reader nowhere.
            # By its last part, because on macOS the temp folder is a link and the real path may be named.
            { Assert-PSMutationSandboxReal -Path $link } |
                Should-Throw -ExceptionMessage "*SymbolicLink to '*$(Split-Path -Leaf $elsewhere)'*"
        }
        finally {
            Remove-Item $link -Force -Recurse -ErrorAction SilentlyContinue
            Remove-Item $file -Force -ErrorAction SilentlyContinue
            Remove-Item $elsewhere -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'accepts the ordinary case: a plain directory it just made' {
        # The other half. A guard asserted only by what it rejects would pass just as well if it
        # rejected everything.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-real-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        # Called directly rather than wrapped: the assertion is that it returns, and a throw here
        # fails the test on its own with the real error rather than a wrapper's.
        try { Assert-PSMutationSandboxReal -Path $dir; $true | Should-BeTrue }
        finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'creates NOTHING under -WhatIf' {
        # ShouldProcess is declared, so -WhatIf must actually preview. Without an assertion here
        # the guard can be forced true and every -WhatIf run does the work it promised to describe
        # -- which for this command means copying a source tree into temp.
        $srcDir = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-src-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $srcDir 'keep') -Force | Out-Null
        'current' | Set-Content (Join-Path $srcDir 'keep/file.txt')
        $name = "psmut-sandbox-test-$([System.Guid]::NewGuid().ToString('N'))"
        try {
            New-PSMutationSandbox -RepoRoot $srcDir -Subtrees @('keep') -Name $name -WhatIf | Out-Null
            Should-BeFalse -Actual (Test-Path (Join-Path ([System.IO.Path]::GetTempPath()) $name))
        }
        finally {
            Remove-Item $srcDir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item (Join-Path ([System.IO.Path]::GetTempPath()) $name) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'does not REACH the removal under -WhatIf' {
        # Asserted by mocking Remove-Item rather than by checking the tree afterwards, and the
        # difference is not stylistic. -WhatIf propagates into nested cmdlets: with the outer
        # ShouldProcess forced true, the inner Remove-Item is ITSELF in WhatIf mode and still
        # deletes nothing, so a surviving tree proves only that PowerShell propagated the
        # preference. Measured -- the file-based version of this test passed against the mutant.
        # A mock has no WhatIf semantics, so reaching it is observable.
        Mock Remove-Item { }
        $dir = Join-Path $TestDrive "psmut-sandbox-1-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            Remove-PSMutationSandbox -SandboxRoot $dir -WhatIf
            Should-Invoke Remove-Item -Times 0
        }
        finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'Remove-PSMutationSandbox refuses a folder that is not named as a sandbox' {
        # It deletes everything below the path. Given the temp folder by mistake, it would empty that.
        $dir = Join-Path $TestDrive "mine-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        { Remove-PSMutationSandbox -SandboxRoot $dir } | Should-Throw -ExceptionMessage 'Refusing to remove *: its name is not that of a mutation sandbox.'
        Test-Path -LiteralPath $dir | Should-BeTrue
    }

    It 'leaves nothing behind when the copying is stopped' {
        # The caller has no name to remove then.
        $base = Join-Path $TestDrive "stop-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$base/src" -Force | Out-Null
        $name = New-PSMutationSandboxName
        $copy = Join-Path ([System.IO.Path]::GetTempPath()) $name
        $script:halfway = Join-Path $copy 'half.ps1'
        $script:copied = $false
        Mock Copy-Item {
            [System.IO.File]::WriteAllText($script:halfway, '1')
            $script:copied = [System.IO.File]::Exists($script:halfway)
            throw 'stopped here'
        }
        { New-PSMutationSandbox -RepoRoot $base -Subtrees @('src') -Name $name } | Should-Throw -ExceptionMessage 'stopped here'
        $script:copied | Should-BeTrue
        Test-Path -LiteralPath $copy | Should-BeFalse
    }

    It 'stops when a file can''t be copied, says which, and leaves no folder' {
        # A test that skips its check without the file passes, so going on gives wrong verdicts.
        $base = Join-Path $TestDrive "locked-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$base/src" -Force | Out-Null
        $name = "psmut-$([System.Guid]::NewGuid().ToString('N'))"
        Mock Copy-Item { Write-Error -Exception ([System.IO.IOException]::new("d.json is being used by another process.")) }
        { New-PSMutationSandbox -RepoRoot $base -Subtrees @('src') -Name $name } |
            Should-Throw -ExceptionMessage 'the project could not be copied to the sandbox, so nothing was tested: d.json is being used by another process.'
        Test-Path -LiteralPath (Join-Path ([System.IO.Path]::GetTempPath()) $name) | Should-BeFalse
    }

    It 'goes on past a link to nothing, and copies the files after it' -Skip:$IsWindows {
        # An editor can leave one behind. Making a link needs a right on Windows that a user may not have.
        $base = Join-Path $TestDrive "dead-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$base/src" -Force | Out-Null
        foreach ($to in 'gone.ps1', 'no/gone.ps1') { New-Item -ItemType SymbolicLink -Path "$base/src/$($to.Length)" -Target "$base/$to" -Force | Out-Null }
        Set-Content -LiteralPath "$base/src/z.ps1" -Value 'z'
        $sb = New-PSMutationSandbox -RepoRoot $base -Subtrees @('src')
        try { @(Get-ChildItem -LiteralPath "$sb/src" -Force).Name | Should-BeCollection @('z.ps1') }
        finally { Remove-PSMutationSandbox -SandboxRoot $sb }
    }

    It 'makes a read-only file writable in the copy, and leaves the original and a hidden mark alone' {
        # Windows refuses to write a mutant to a read-only file.
        $base = Join-Path $TestDrive "ro-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$base/src/deep" -Force | Out-Null
        foreach ($f in 'src/deep/a.ps1', 'src/.h.ps1') {
            Set-Content -LiteralPath "$base/$f" -Value $f
            [System.IO.File]::SetAttributes("$base/$f", [System.IO.FileAttributes]'ReadOnly, Hidden')
        }
        $sb = New-PSMutationSandbox -RepoRoot $base -Subtrees @('src')
        try {
            foreach ($f in 'src/deep/a.ps1', 'src/.h.ps1') {
                (Get-Item -LiteralPath "$base/$f" -Force).IsReadOnly | Should-BeTrue
                (Get-Item -LiteralPath "$sb/$f" -Force).IsReadOnly | Should-BeFalse
                Get-Content -LiteralPath "$sb/$f" | Should-Be $f
            }
            [System.IO.File]::GetAttributes("$sb/src/.h.ps1").HasFlag([System.IO.FileAttributes]::Hidden) | Should-BeTrue
        }
        finally {
            Remove-PSMutationSandbox -SandboxRoot $sb
            foreach ($f in 'src/deep/a.ps1', 'src/.h.ps1') { [System.IO.File]::SetAttributes("$base/$f", [System.IO.FileAttributes]::Normal) }
        }
    }

    It 'Remove-PSMutationSandbox is a no-op on a path that is already gone' {
        # Called from a finally block, so it runs even when the sandbox was never
        # created (an early throw). Throwing there would mask the original error.
        # Asserted as 'never reached the removal', not as 'the path is still absent' -- the
        # second is true however the function behaves, since Remove-Item on a missing path with
        # -ErrorAction SilentlyContinue is itself a silent no-op. That made the Test-Path guard
        # unfalsifiable from outside: measured, forcing it true left every assertion passing.
        Mock Remove-Item { }
        $gone = Join-Path $TestDrive "psmut-sandbox-1-$([System.Guid]::NewGuid().ToString('N'))"
        Remove-PSMutationSandbox -SandboxRoot $gone
        Should-Invoke Remove-Item -Times 0
        Should-BeFalse -Actual (Test-Path $gone)
    }
}

Describe 'Get-PSMutationSandboxOwnerId' {
    It 'reads the process id out of a runner sandbox name' {
        Get-PSMutationSandboxOwnerId -Name 'psmut-sandbox-1234' | Should-Be 1234
    }
    It 'reads the process id out of a legacy coverage file name' {
        # The TRANSITIONAL arm: older versions wrote psmut-coverage-<pid>.xml to temp and
        # nothing ever deleted it. It is the only reason that arm exists, and it was reachable
        # by no test -- so the regex, the [int] cast and the capture-group index were all free
        # to be wrong. The value is asserted, not just its presence: an index pointing at the
        # wrong group returns nothing, which a truthiness check cannot tell from a match.
        Get-PSMutationSandboxOwnerId -Name 'psmut-coverage-1234.xml' | Should-Be 1234
    }

    It 'reads the process id out of a worker process directory and its pipe (#309)' {
        # The worker id sits beside the process id; reading the wrong group would hand the sweep
        # a worker number as an owner, so both are asserted against a worker id that is not it.
        Get-PSMutationSandboxOwnerId -Name 'psmut-worker-1234-7-0a1b2c3d' | Should-Be 1234
        Get-PSMutationSandboxOwnerId -Name 'CoreFxPipe_psmut-worker-1234-7-0a1b2c3d' | Should-Be 1234
    }

    It 'returns nothing for a name the runner never produces' {
        # The runner only ever creates psmut-sandbox-<pid>. Anything else under that
        # prefix belongs to somebody else -- including this suite's own fixtures --
        # and must not be treated as a sandbox to reclaim.
        foreach ($n in 'psmut-sandbox-test-abc', 'psmut-sandbox-', 'psmut-sandbox-12ab', 'unrelated',
            'psmut-worker-1234', 'psmut-worker-1234-7-', 'Other_psmut-worker-1234-7-0a1b2c3d') {
            Should-BeNull -Actual (Get-PSMutationSandboxOwnerId -Name $n)
        }
    }
}

Describe 'Test-PSMutationSandboxAbandoned' {
    BeforeAll {
        # LastWriteTime is what the predicate reads. CreationTime is set to the distant past on
        # purpose: it is what NTFS tunneling hands a recreated name, and a predicate that went back
        # to reading it would reclaim every live sandbox below.
        function script:NewDir([string]$Name, [datetime]$Written = (Get-Date)) {
            [pscustomobject]@{ Name = $Name; LastWriteTime = $Written; CreationTime = [datetime]::MinValue }
        }
    }

    It 'leaves a directory alone when the name carries no process id' {
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-test-abc') | Should-BeFalse
    }

    It 'SPARES a directory holding our own process id, because a live sibling run may own it' {
        # This assertion is INVERTED from what it used to be, and the inversion is the fix. It
        # read "reclaims a directory already holding our own process id", on the argument that
        # such a directory was a leftover from an earlier process that happened to get this id
        # and that we were about to recreate the path anyway.
        #
        # The second half stopped being true when the sandbox name gained 128 bits of randomness:
        # a new run creates a DIFFERENT directory, so there is nothing to recreate. What the
        # carve-out still did was make this process's own live sandboxes reclaimable -- measured,
        # a sibling run's sandbox and the caller's own both read as abandoned, which is what
        # deletes a nested run's working files mid-flight.
        #
        # What is given up is reclaiming a crashed run's leftovers while the same process is
        # still alive. With the process alive there is no way to tell that from a live sibling,
        # and deleting a live run's files is worse than leaving a directory until the process
        # exits.
        Test-PSMutationSandboxAbandoned -Directory (NewDir "psmut-sandbox-$PID") |
            Should-BeFalse
    }

    It 'still reclaims a directory whose owner really is gone, same shape' {
        # The pairing: without it, a predicate that spared everything would satisfy the test
        # above. Same name shape, an owner id that no live process holds.
        Mock Get-Process { $null }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-424242') |
            Should-BeTrue
    }

    It 'reclaims a sandbox whose owning process is gone' {
        Mock Get-Process { $null }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242') | Should-BeTrue
    }

    It 'counts an owner that has ended as gone, also when it is still found' {
        # PowerShell 7.0 and 7.1 on Windows find a process for as long as anything holds a handle to it.
        $dir = [pscustomobject]@{ Name = 'psmut-coverage-4321.xml'; LastWriteTime = [datetime]'2026-01-02' }
        Mock Get-Process { [pscustomobject]@{ StartTime = [datetime]'2026-01-01'; HasExited = $true } }
        Test-PSMutationSandboxAbandoned -Directory $dir | Should-BeTrue
        Mock Get-Process { [pscustomobject]@{ StartTime = [datetime]'2026-01-01'; HasExited = $false } }
        Test-PSMutationSandboxAbandoned -Directory $dir | Should-BeFalse
    }

    It 'SPARES a sandbox whose owning process is still running' {
        # The bug: the sweep deleted this, so starting a second run pulled the first
        # run's source files out from under it and it failed later with a confusing
        # missing-file error.
        $dirCreated = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $dirCreated.AddMinutes(-5) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $dirCreated) |
            Should-BeFalse
    }

    It 'reclaims a sandbox whose id has been RECYCLED onto a newer process' {
        # The id is live, but that process started after the directory existed, so it
        # cannot be the owner. Without this, a recycled id leaks the directory forever.
        $dirCreated = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $dirCreated.AddDays(5) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $dirCreated) |
            Should-BeTrue
    }

    It 'SPARES a sandbox whose owner started at the very tick it was created' {
        # The boundary between the two cases above, and it is not academic: the sandbox is
        # created BY its owner, so creation can never precede the start, and equal is what a
        # coarse clock reports for the ordinary case. It must read as 'still running' -- with
        # the comparison relaxed to -ge, an equal pair reclaims the sandbox of a LIVE run and
        # pulls its source files out from under it, which is the bug the recycled-id arm was
        # added to fix, reintroduced from the other side.
        $dirCreated = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $dirCreated } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $dirCreated) |
            Should-BeFalse
    }

    It 'SPARES a live owner whose start reads a little LATER than its own file' {
        # The clock-granularity case: a file stamped at the last timer tick, written within the
        # first tick of its owner's life, reads as older than the owner that wrote it.
        $written = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $written.AddMilliseconds(15) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $written) |
            Should-BeFalse
    }

    It 'SPARES a live owner after the clock was set back while it ran' {
        # Seen: 37 seconds, on a busy machine. The run that was going on lost its files.
        $written = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $written.AddSeconds(37) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $written) | Should-BeFalse
        # And after an hour was repeated at the end of summer time.
        Mock Get-Process { [pscustomobject]@{ StartTime = $written.AddHours(1) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $written) | Should-BeFalse
    }

    It 'spares an owner that started exactly the slack after the last write, and reclaims one a tick later' {
        # Both sides of the boundary in one place, so neither the comparison nor the size of the
        # slack can move without this failing.
        $written = Get-Date
        Mock Get-Process { [pscustomobject]@{ StartTime = $written.AddDays(1) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $written) | Should-BeFalse
        Mock Get-Process { [pscustomobject]@{ StartTime = $written.AddDays(1).AddTicks(1) } }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242' $written) | Should-BeTrue
    }

    It 'spares a sandbox when the owner start time cannot be read' {
        # Protected/system processes fail on StartTime. Note the failure is
        # NON-terminating: the property yields $null rather than raising into a
        # catch, which is why the value is tested rather than the exception. An
        # earlier version of this test asserted the right answer while never
        # executing the fallback at all.
        $proc = New-Object psobject
        $proc | Add-Member ScriptProperty StartTime { throw 'Access is denied' }
        Mock Get-Process { $proc }
        Test-PSMutationSandboxAbandoned -Directory (NewDir 'psmut-sandbox-4242') | Should-BeFalse
    }

    It 'treats an unreadable start time as the distant past' {
        # Directly pins the fallback the case above relies on.
        Get-PSMutationProcessStart -Process ([pscustomobject]@{ StartTime = $null }) |
            Should-Be ([datetime]::MinValue)
    }

    It 'returns a readable start time unchanged' {
        $when = [datetime]'2026-01-02T03:04:05'
        Get-PSMutationProcessStart -Process ([pscustomobject]@{ StartTime = $when }) | Should-Be $when
    }
}

Describe 'Get-PSMutationWorkerPath' {
    It 'leaves worker 0 alone, because it mutates the primary sandbox itself' {
        # An identity rather than a special case: with one worker the whole re-rooting question
        # does not arise, which is what keeps a serial run byte-identical to what it was before
        # workers existed.
        $sb = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        Get-PSMutationWorkerPath -Path (Join-Path $sb 'src/a.ps1') -SandboxRoot $sb -WorkerRoot $sb |
            Should-Be (Join-Path $sb 'src/a.ps1')
    }

    It 'answers even when both roots are empty, which is what shows the two arms differ' {
        # The identity arm is not an optimisation of the other one. GetRelativePath THROWS on an
        # empty base, so with the guard forced away this input fails outright -- which is the only
        # thing that tells the two apart, since for a normalised path under a real root they
        # return the same string.
        Get-PSMutationWorkerPath -Path '/x/a.ps1' -SandboxRoot '' -WorkerRoot '' | Should-Be '/x/a.ps1'
    }

    It 'moves a path into another worker''s copy, structure preserved' {
        $sb = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        $w = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        Get-PSMutationWorkerPath -Path (Join-Path $sb 'src/a.ps1') -SandboxRoot $sb -WorkerRoot $w |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $w 'src/a.ps1')))
    }

    It 'refuses a path that escapes the worker sandbox, on the same terms as the primary one' {
        # Reused rather than string-replaced, so a worker path is refused for escaping on exactly
        # the terms the primary one is -- and so a root that is a prefix of an unrelated directory
        # beside it cannot be matched by accident.
        $sb = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        $w = Join-Path ([System.IO.Path]::GetTempPath()) "sb-$([System.Guid]::NewGuid().ToString('N'))"
        { Get-PSMutationWorkerPath -Path (Join-Path $sb '../outside.ps1') -SandboxRoot $sb -WorkerRoot $w } |
            Should-Throw -ExceptionMessage '*resolves outside the source root*'
    }
}

Describe 'Copy-PSMutationSpareSandbox' {
    It 'copies everything in the given root, and records every copy for the caller to remove' {
        $from = Join-Path $TestDrive "from-$([System.Guid]::NewGuid().ToString('N'))"
        foreach ($d in 'src', 'other') {
            New-Item -ItemType Directory -Path (Join-Path $from $d) -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $from "$d/a.ps1") -Value $d
        }
        # A hidden one too: the tests of another worker may read it.
        $hidden = New-Item -ItemType File -Path (Join-Path $from '.settings')
        $hidden.Attributes = $hidden.Attributes -bor [System.IO.FileAttributes]::Hidden
        $spare = New-PSMutationSpareSandbox
        $spare.Root | Should-Be ''
        $spare.Made.Count | Should-Be 0
        $one = Copy-PSMutationSpareSandbox -Spare $spare -From $from
        $two = Copy-PSMutationSpareSandbox -Spare $spare -From $one
        try {
            @($spare.Made) | Should-BeCollection @($one, $two)
            $two | Should-NotBe $one
            Get-Content -LiteralPath (Join-Path $two 'src/a.ps1') | Should-Be 'src'
            # Beside the configured folders, where a test file may have made what another one needs.
            Test-Path -LiteralPath (Join-Path $two 'other/a.ps1') | Should-BeTrue
            Test-Path -LiteralPath (Join-Path $two '.settings') | Should-BeTrue
        }
        finally { foreach ($d in $spare.Made) { Remove-PSMutationSandbox -SandboxRoot $d } }
    }
}

Describe 'Restore-PSMutationSandbox' {
    # What a test left behind when a mutant made it fail before its own clean-up.
    BeforeEach {
        $tag = [System.Guid]::NewGuid().ToString('N')
        $script:rSpare = New-PSMutationSpareSandbox
        $script:rSpare.Root = Join-Path $TestDrive "spare-$tag"
        $script:rBox = Join-Path $TestDrive "box-$tag"
        New-Item -ItemType Directory -Path (Join-Path $script:rSpare.Root 'src/sub') -Force | Out-Null
        foreach ($f in 'src/a.ps1', 'src/b.ps1', 'src/sub/c.ps1') { Set-Content -LiteralPath (Join-Path $script:rSpare.Root $f) -Value $f }
        Copy-Item -LiteralPath $script:rSpare.Root -Destination $script:rBox -Recurse
        $script:rSpare.State = Get-PSMutationFolderState -Root $script:rSpare.Root
        function BoxFile { ((Get-ChildItem -LiteralPath $script:rBox -Recurse -Name -Force) -replace '\\', '/' | Sort-Object) -join ' ' }
    }

    It 'removes what is new, puts back what changed or is gone, and leaves the rest alone' {
        Set-Content -LiteralPath (Join-Path $script:rBox 'src/a.ps1') -Value 'a mutant'
        Remove-Item -LiteralPath (Join-Path $script:rBox 'src/sub/c.ps1')
        New-Item -ItemType Directory -Path (Join-Path $script:rBox 'new/deep') -Force | Out-Null
        foreach ($f in 'new/deep/x.txt', 'src/data.txt', 'top.txt') { Set-Content -LiteralPath (Join-Path $script:rBox $f) -Value 'x' }
        Restore-PSMutationSandbox -SandboxRoot $script:rBox -Spare $script:rSpare | Should-BeTrue
        BoxFile | Should-Be 'src src/a.ps1 src/b.ps1 src/sub src/sub/c.ps1'
        foreach ($f in 'src/a.ps1', 'src/sub/c.ps1') { Get-Content -LiteralPath "$($script:rBox)/$f" | Should-Be $f }
        # Equal to the spare one in every detail, or each later mutant would copy it again.
        (Get-PSMutationFolderChange -Was $script:rSpare.State -Now (Get-PSMutationFolderState -Root "$($script:rBox)/")).Copy | Should-BeCollection @()
    }

    It 'sees a file whose text has the same length, by the time of its last change' {
        $f = Join-Path $script:rBox 'src/a.ps1'
        $text = [System.IO.File]::ReadAllText($f)
        [System.IO.File]::WriteAllText($f, $text.ToUpperInvariant())
        [System.IO.File]::SetLastWriteTimeUtc($f, [datetime]::UtcNow.AddMinutes(1))
        Restore-PSMutationSandbox -SandboxRoot $script:rBox -Spare $script:rSpare | Should-BeTrue
        [System.IO.File]::ReadAllText($f) | Should-BeString -CaseSensitive $text
    }

    It 'removes a link and a link in place of a file, and nothing they point at' -Skip:$IsWindows {
        # Windows lets an ordinary user make no symbolic link.
        $mine = Join-Path $TestDrive "mine-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $mine | Out-Null
        Set-Content -LiteralPath (Join-Path $mine 'keep.txt') -Value 'mine'
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:rBox 'src/link') -Target $mine | Out-Null
        Remove-Item -LiteralPath (Join-Path $script:rBox 'src/a.ps1')
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:rBox 'src/a.ps1') -Target (Join-Path $mine 'keep.txt') | Out-Null
        (Get-PSMutationFolderState -Root $script:rBox)['src/link'] | Should-Be 'link'
        Restore-PSMutationSandbox -SandboxRoot $script:rBox -Spare $script:rSpare | Should-BeTrue
        BoxFile | Should-Be 'src src/a.ps1 src/b.ps1 src/sub src/sub/c.ps1'
        Get-Content -LiteralPath (Join-Path $mine 'keep.txt') | Should-Be 'mine'
        Get-Content -LiteralPath (Join-Path $script:rBox 'src/a.ps1') | Should-Be 'src/a.ps1'
    }

    It 'says no when a folder is gone, or something cannot be put back' {
        Remove-Item -LiteralPath (Join-Path $script:rBox 'src/sub') -Recurse
        Restore-PSMutationSandbox -SandboxRoot $script:rBox -Spare $script:rSpare | Should-BeFalse
        # The folder is not made again: the worker gets another copy.
        BoxFile | Should-Be 'src src/a.ps1 src/b.ps1'
        Restore-PSMutationSandbox -SandboxRoot (Join-Path $TestDrive 'not-there') -Spare $script:rSpare | Should-BeFalse
    }
}

Describe 'a link that a test left in place of a folder or file of the sandbox' {
    # What it points at is somebody else's. It must never be listed, removed or written.
    BeforeAll {
        # An ordinary user on Windows can make a junction, and no symbolic link.
        $script:folderLink = $IsWindows ? 'Junction' : 'SymbolicLink'
        function script:OutsideText {
            @(Get-ChildItem -LiteralPath $script:outside -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.Name)=$(Get-Content -LiteralPath $_.FullName)" }) -join ' '
        }
    }
    BeforeEach {
        $tag = [System.Guid]::NewGuid().ToString('N')
        $script:outside = Join-Path $TestDrive "outside-$tag"
        $script:lBox = Join-Path $TestDrive "psmut-sandbox-1-$tag"
        $script:lSpare = New-PSMutationSpareSandbox
        $script:lSpare.Root = Join-Path $TestDrive "spare-$tag"
        # Outside holds names the sandbox has too, at each depth, and names it has not.
        foreach ($d in "$($script:lSpare.Root)/tests/data/sub", "$($script:outside)/data/sub", "$($script:outside)/sub") { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        foreach ($f in 'tests/data/own.txt', 'tests/data/sub/own.txt', 'tests/a.txt') { Set-Content -LiteralPath (Join-Path $script:lSpare.Root $f) -Value 'fixture' }
        foreach ($f in 'own.txt', 'keep.txt', 'sub/own.txt', 'sub/deep.txt', 'data/own.txt', 'data/keep.txt', 'data/sub/deep.txt') {
            Set-Content -LiteralPath (Join-Path $script:outside $f) -Value 'mine'
        }
        Copy-Item -LiteralPath $script:lSpare.Root -Destination $script:lBox -Recurse
        $script:lSpare.State = Get-PSMutationFolderState -Root $script:lSpare.Root
        $script:before = OutsideText
    }

    It 'leaves everything behind a link at <At> alone, and asks for a new copy' -ForEach @(
        @{ At = 'tests/data' }, @{ At = 'tests/data/sub' }, @{ At = 'tests' }
    ) {
        $full = Join-Path $script:lBox $At
        Remove-Item -LiteralPath $full -Recurse
        New-Item -ItemType $script:folderLink -Path $full -Target $script:outside | Out-Null
        # New, and still there after: nothing at all is touched in a copy that is given up.
        Set-Content -LiteralPath (Join-Path $script:lBox 'new.txt') -Value 'x'
        @((Get-PSMutationFolderState -Root $script:lBox).Keys | Where-Object { $_ -like '*keep*' -or $_ -like '*deep*' }) | Should-BeCollection @()
        Restore-PSMutationSandbox -SandboxRoot $script:lBox -Spare $script:lSpare | Should-BeFalse
        Test-Path -LiteralPath (Join-Path $script:lBox 'new.txt') | Should-BeTrue
        OutsideText | Should-Be $script:before
        # And removing the copy that was given up does not go through the link either.
        Remove-PSMutationSandbox -SandboxRoot $script:lBox
        Test-Path -LiteralPath $script:lBox | Should-BeFalse
        OutsideText | Should-Be $script:before
    }

    It 'leaves everything alone behind a link in place of the sandbox itself' {
        Remove-Item -LiteralPath $script:lBox -Recurse
        New-Item -ItemType $script:folderLink -Path $script:lBox -Target $script:outside | Out-Null
        # Also when the folder behind it would pass for the sandbox.
        { Get-PSMutationFolderState -Root $script:lBox } | Should-Throw -ExceptionMessage "$($script:lBox) is not there, or a link stands in for it."
        Restore-PSMutationSandbox -SandboxRoot $script:lBox -Spare $script:lSpare | Should-BeFalse
        Remove-PSMutationSandbox -SandboxRoot $script:lBox
        OutsideText | Should-Be $script:before
    }

    It 'puts a file back that a <Kind> took the place of, and leaves the other file alone' -ForEach @(
        # An ordinary user on Windows can make no symbolic link.
        if (-not $IsWindows) { @{ Kind = 'SymbolicLink' } }
        @{ Kind = 'HardLink' }
    ) {
        $full = Join-Path $script:lBox 'tests/data/own.txt'
        Remove-Item -LiteralPath $full
        # Another length than the fixture's, so that it is seen whatever its time is.
        $other = Join-Path $script:outside 'own.txt'
        New-Item -ItemType $Kind -Path $full -Target $other | Out-Null
        Test-PSMutationBehindLink -Path $full | Should-BeTrue
        Restore-PSMutationSandbox -SandboxRoot $script:lBox -Spare $script:lSpare | Should-BeTrue
        Get-Content -LiteralPath $full | Should-Be 'fixture'
        OutsideText | Should-Be $script:before
        Test-PSMutationBehindLink -Path $full | Should-BeFalse
    }

    It 'knows a path behind a link in the sandbox, and does not count a link above it' {
        $real = Join-Path $TestDrive "real-$([System.Guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path "$real/psmut-sandbox-1-ab/src"
        Set-Content -LiteralPath "$real/psmut-sandbox-1-ab/src/a.ps1" -Value 'x'
        New-Item -ItemType $script:folderLink -Path "$real-link" -Target $real | Out-Null
        Test-PSMutationBehindLink -Path "$real-link/psmut-sandbox-1-ab/src/a.ps1" | Should-BeFalse
        # In no sandbox at all.
        Test-PSMutationBehindLink -Path (Join-Path "$real-link" 'psmut-sandbox-1-ab.txt') | Should-BeFalse
        # The folder of a worker, which holds the temp folder of the tests, is not one either.
        $null = New-Item -ItemType Directory -Path "$real/psmut-worker-1-0-ab"
        New-Item -ItemType $script:folderLink -Path "$real/psmut-worker-1-0-ab/linked" -Target $script:outside | Out-Null
        Test-PSMutationBehindLink -Path "$real/psmut-worker-1-0-ab/linked/own.txt" | Should-BeFalse
        New-Item -ItemType $script:folderLink -Path "$real/psmut-sandbox-1-ab/linked" -Target $script:outside | Out-Null
        Test-PSMutationBehindLink -Path "$real/psmut-sandbox-1-ab/linked/sub/own.txt" | Should-BeTrue
        # Hidden, on Linux and macOS by its name.
        New-Item -ItemType $script:folderLink -Path "$real/psmut-sandbox-1-ab/.linked" -Target $script:outside | Out-Null
        Test-PSMutationBehindLink -Path "$real/psmut-sandbox-1-ab/.linked/own.txt" | Should-BeTrue
        # A file that is gone is not behind a link: writing it has to fail, and stop the run.
        Test-PSMutationBehindLink -Path "$real/psmut-sandbox-1-ab/gone/a.ps1" | Should-BeFalse
    }
}

Describe 'removing a sandbox that holds a link to a file of the user' {
    # Remove-Item -Force clears the marks of what it deletes, and those of a link are the file's own.
    BeforeAll {
        $script:readOnly = [System.IO.FileAttributes]::ReadOnly
        # The file itself is asked, because on Windows a listing can still show the mark it had.
        function script:MarksOf([string]$Path) {
            $mode = if ($IsMacOS) { stat -f %Lp $Path } elseif (-not $IsWindows) { stat -c %a $Path }
            "$([System.IO.File]::GetAttributes($Path))$mode"
        }
    }
    BeforeEach {
        $tag = [System.Guid]::NewGuid().ToString('N')
        $script:mine = Join-Path $TestDrive "mine-$tag"
        $script:mBox = Join-Path $TestDrive "psmut-sandbox-1-$tag"
        New-Item -ItemType Directory -Path $script:mine, "$($script:mBox)/src" | Out-Null
        $script:mFile = Join-Path $script:mine 'a.ps1'
        Set-Content -LiteralPath $script:mFile -Value 'mine'
        $script:mName = Join-Path $script:mBox 'src/a.ps1'
    }
    AfterEach { [System.IO.File]::SetAttributes($script:mFile, [System.IO.FileAttributes]::Normal) }

    It 'leaves a <Marks> file as it is behind a <Kind>, and removes the sandbox' -ForEach @(
        @{ Kind = 'HardLink'; Marks = 'ReadOnly' }
        @{ Kind = 'HardLink'; Marks = 'ReadOnly, Hidden' }
        @{ Kind = 'HardLink'; Marks = 'Hidden, System' }
        # A name with a dot is hidden by itself on Linux.
        @{ Kind = 'HardLink'; Marks = 'ReadOnly, Hidden'; Leaf = '.a.ps1' }
        # An ordinary user on Windows can make no symbolic link.
        if (-not $IsWindows) { @{ Kind = 'SymbolicLink'; Marks = 'ReadOnly' } }
    ) {
        if ($Leaf) { $script:mName = Join-Path (Split-Path -Parent $script:mName) $Leaf }
        New-Item -ItemType $Kind -Path $script:mName -Target $script:mFile | Out-Null
        [System.IO.File]::SetAttributes($script:mFile, [System.IO.FileAttributes]$Marks)
        # Only the owner may not write: putting back "read-only" would take it from the group too.
        if (-not $IsWindows -and $Marks -like 'ReadOnly*') { chmod 464 $script:mFile }
        $before = MarksOf $script:mFile
        # A read-only file of the sandbox itself is no reason to stop.
        Set-Content -LiteralPath "$($script:mBox)/src/own.ps1" -Value 'own'
        [System.IO.File]::SetAttributes("$($script:mBox)/src/own.ps1", $script:readOnly)
        Remove-PSMutationSandbox -SandboxRoot $script:mBox
        Test-Path -LiteralPath $script:mBox | Should-BeFalse
        MarksOf $script:mFile | Should-Be $before
        Get-Content -LiteralPath $script:mFile | Should-Be 'mine'
    }

    It 'goes through no link to a folder, whether in the sandbox or in place of it' {
        $kind = $IsWindows ? 'Junction' : 'SymbolicLink'
        New-Item -ItemType HardLink -Path (Join-Path $script:mine 'second.ps1') -Target $script:mFile | Out-Null
        [System.IO.File]::SetAttributes($script:mFile, $script:readOnly)
        $before = MarksOf $script:mFile
        New-Item -ItemType $kind -Path "$($script:mBox)/src/linked" -Target $script:mine | Out-Null
        Remove-PSMutationSandbox -SandboxRoot $script:mBox
        New-Item -ItemType $kind -Path $script:mBox -Target $script:mine | Out-Null
        Remove-PSMutationSandbox -SandboxRoot $script:mBox
        Test-Path -LiteralPath $script:mBox | Should-BeFalse
        (Get-ChildItem -LiteralPath $script:mine -Name | Sort-Object) -join ' ' | Should-Be 'a.ps1 second.ps1'
        MarksOf $script:mFile | Should-Be $before
    }

    It 'asks only about a file that can be a link with something to lose' {
        # Asked of every file, it takes seconds for a large project.
        foreach ($f in 'plain.ps1', 'marked.ps1') { Set-Content -LiteralPath "$($script:mBox)/src/$f" -Value 'x' }
        [System.IO.File]::SetAttributes("$($script:mBox)/src/marked.ps1", $script:readOnly)
        Mock Remove-PSMutationLink { }
        Remove-PSMutationFolder -Path $script:mBox
        Should-Invoke Remove-PSMutationLink -Exactly 2
        Should-Invoke Remove-PSMutationLink -Exactly 1 -ParameterFilter { $Path -eq $script:mBox }
        Should-Invoke Remove-PSMutationLink -Exactly 1 -ParameterFilter { $Path -like '*marked.ps1' }
    }

    It 'leaves the folder when a link in it cannot be removed' {
        # Going on would clear the mark after all.
        New-Item -ItemType HardLink -Path $script:mName -Target $script:mFile | Out-Null
        [System.IO.File]::SetAttributes($script:mFile, $script:readOnly)
        Mock Remove-PSMutationLink { if ($Path -like '*.ps1') { throw 'in use' } }
        $said = Remove-PSMutationFolder -Path $script:mBox -Verbose 4>&1
        "$said" | Should-Be "$($script:mBox) stays, because a link in it could not be removed: in use"
        Test-Path -LiteralPath $script:mName | Should-BeTrue
        [System.IO.File]::GetAttributes($script:mFile).HasFlag($script:readOnly) | Should-BeTrue
    }

    It 'deletes one name of a read-only file, and the file stays read-only' {
        New-Item -ItemType HardLink -Path $script:mName -Target $script:mFile | Out-Null
        [System.IO.File]::SetAttributes($script:mFile, $script:readOnly)
        $before = MarksOf $script:mFile
        Remove-PSMutationReadOnlyHardLink -Path $script:mName
        Test-Path -LiteralPath $script:mName | Should-BeFalse
        Get-Content -LiteralPath $script:mFile | Should-Be 'mine'
        MarksOf $script:mFile | Should-Be $before
    }

    It 'removes a link that is hidden too' {
        # On Linux and macOS by its name.
        $name = Join-Path (Split-Path -Parent $script:mName) '.hidden'
        New-Item -ItemType HardLink -Path $name -Target $script:mFile | Out-Null
        Remove-PSMutationLink -Path $name
        [System.IO.File]::Exists($name) | Should-BeFalse
        Get-Content -LiteralPath $script:mFile | Should-Be 'mine'
    }

    It 'takes that way for a read-only hard link only, and only where a plain delete is refused' {
        Mock Remove-PSMutationReadOnlyHardLink { }
        New-Item -ItemType HardLink -Path $script:mName -Target $script:mFile | Out-Null
        [System.IO.File]::SetAttributes($script:mFile, $script:readOnly)
        Remove-PSMutationLink -Path $script:mName -KeepsReadOnly $true
        Should-Invoke Remove-PSMutationReadOnlyHardLink -Exactly 1 -ParameterFilter { $Path -eq $script:mName }
        [System.IO.File]::SetAttributes($script:mFile, [System.IO.FileAttributes]::Normal)
        Remove-PSMutationLink -Path $script:mName -KeepsReadOnly $true
        Test-Path -LiteralPath $script:mName | Should-BeFalse
        if (-not $IsWindows) {
            # Opened to be deleted, a symbolic link would take the file it leads to with it.
            [System.IO.File]::SetAttributes($script:mFile, $script:readOnly)
            New-Item -ItemType SymbolicLink -Path $script:mName -Target $script:mFile | Out-Null
            $link = Get-Item -LiteralPath $script:mName
            $link | Add-Member -NotePropertyName IsReadOnly -NotePropertyValue $true -Force
            Mock Get-Item { $link }
            Remove-PSMutationLink -Path $script:mName -KeepsReadOnly $true
            Test-Path -LiteralPath $script:mFile | Should-BeTrue
        }
        Should-Invoke Remove-PSMutationReadOnlyHardLink -Exactly 1
    }
}

Describe 'Get-PSMutationFolderChange' {
    It 'removes only the top of what is new, and repairs no folder' {
        $was = @{ 'src' = 'folder'; 'a' = '1|1'; 'b' = '1|1' }
        $new = Join-Path 'new' 'x'
        $change = Get-PSMutationFolderChange -Was $was -Now @{ 'src' = 'folder'; 'a' = '1|2'; 'new' = 'folder'; $new = '1|1' }
        $change.Remove | Should-BeCollection @('new')
        $change.Copy | Should-BeCollection @('a', 'b') -IgnoreOrder
        $change.Whole | Should-BeTrue
        (Get-PSMutationFolderChange -Was $was -Now @{ 'src' = 'link'; 'a' = '1|1'; 'b' = '1|1' }).Whole | Should-BeFalse
        (Get-PSMutationFolderChange -Was @{ 'l' = 'link' } -Now @{}).Whole | Should-BeFalse
    }
}

Describe 'New-PSMutationWorkerSandbox' {
    BeforeAll {
        $script:pRoot = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-primary-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:pRoot 'src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:pRoot 'src/a.ps1') -Value 'original'
        $script:made = @()
    }
    AfterAll {
        foreach ($m in $script:made) { Remove-Item $m -Recurse -Force -ErrorAction SilentlyContinue }
        Remove-Item $script:pRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'creates through the sandbox factory, so -WhatIf still reaches it' {
        # There is no ShouldProcess of its own: a second gate over the same act is unobservable,
        # and New-PSMutationSandbox already has one. What has to stay true is that this goes
        # THROUGH that function rather than copying by hand, or the guards on the sandbox name
        # and the reparse-point check would be bypassed for every worker past the first.
        Mock New-PSMutationSandbox { 'stand-in' }
        # ASSIGNED, never piped: the return is comma-wrapped so an empty result survives, and a
        # pipeline hands the wrapper along as one object rather than unrolling it.
        $made = New-PSMutationWorkerSandbox -SandboxRoot $script:pRoot -Subtrees @('src') -Count 3
        $made | Should-BeCollection @('stand-in', 'stand-in', 'stand-in')
        Should-Invoke New-PSMutationSandbox -Exactly 3 -ParameterFilter { $RepoRoot -eq $script:pRoot }
    }

    It 'copies nothing for a serial run' {
        # Worker 0 mutates the primary sandbox, so one worker means nothing extra is copied --
        # and the caller needs no branch to say so.
        $r = New-PSMutationWorkerSandbox -SandboxRoot $script:pRoot -Subtrees @('src') -Count 0
        @($r).Count | Should-Be 0
        # An ARRAY, not $null. The caller counts it to learn how many workers it has, and $null
        # would still count 0 while joining a null root into the pool that no worker can mutate in.
        $r -is [array] | Should-BeTrue
    }

    It 'clones the PRIMARY SANDBOX, once per extra worker' {
        # Cloned from the sandbox rather than from tracked source: the primary is what the
        # candidate list, the covered lines and the baseline were all computed against, so a
        # worker's copy is the same bytes those decisions were made on. Re-copying the repo would
        # re-read files that may have been edited since the run started.
        $r = New-PSMutationWorkerSandbox -SandboxRoot $script:pRoot -Subtrees @('src') -Count 2
        $script:made += @($r)
        @($r).Count | Should-Be 2
        $r[0] | Should-NotBe $r[1]
        foreach ($w in $r) {
            Get-Content -LiteralPath (Join-Path $w 'src/a.ps1') -Raw | Should-MatchString 'original'
        }
    }
}

Describe 'Get-PSMutationCopyFault' {
    It 'passes over what is not there, and names the first file that is' {
        $dead = [pscustomobject]@{ Exception = [System.IO.FileNotFoundException]::new('dead') }
        $gone = [pscustomobject]@{ Exception = [System.IO.DirectoryNotFoundException]::new('gone') }
        $held = [pscustomobject]@{ Exception = [System.UnauthorizedAccessException]::new('held') }
        Get-PSMutationCopyFault -Problem @() | Should-Be ''
        Get-PSMutationCopyFault -Problem @($dead, $gone) | Should-Be ''
        Get-PSMutationCopyFault -Problem @($dead, $gone, $held) | Should-BeLikeString '*nothing was tested: held'
    }
}
