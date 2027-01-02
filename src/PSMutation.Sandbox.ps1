<#
.SYNOPSIS
    Sandbox isolation for the PowerShell mutation runner.

.DESCRIPTION
    Mutants must NEVER be written into tracked source -- not even transiently, so a
    hard kill (Ctrl-C / TaskStop) can't leave a mutated file staged in git. So instead
    of mutating the real file in place, the runner copies the source subtrees into a
    throwaway temp sandbox and mutates only the copy. The tests run from the sandbox
    too, so their $PSScriptRoot-relative dot-sources resolve to the sandboxed modules.
    On any exit -- clean or killed -- only a temp dir is dirty, and it's disposable.

    Each function stays tiny (well under the complexity ceiling) and side-effects are
    confined here.
#>

function New-PSMutationSandboxName {
    # A sandbox directory name no other local user can predict.
    #
    # Temp is world-writable, and a name built from the process id alone is guessable -- process ids
    # are small, visible, and a watcher can simply wait -- so another local user could create that
    # path FIRST, as a symlink to a directory they own, and the run would copy the source through
    # it. The sticky bit and fs.protected_symlinks=1 do not help: that guard only covers the FINAL
    # path component, and the planted symlink is an intermediate one.
    #
    # The process id stays in the name because the stale sweep identifies an owner by it. What makes
    # the name unguessable is the suffix, and it comes from a cryptographic RNG rather than
    # Get-Random or a GUID: those are about uniqueness, and the property needed here is that an
    # attacker cannot predict the next value. RandomNumberGenerator.Create() predates .NET Core 1.0,
    # so it costs nothing against this module's PowerShell 7.0 floor.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure factory: returns a string, changes no system state. New-PSMutationSandbox below is the one that creates something, and it does support ShouldProcess.')]
    [OutputType([string])]
    [CmdletBinding()]
    param()
    $bytes = [byte[]]::new(16)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return "psmut-sandbox-$PID-" + [System.BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
}

function Assert-PSMutationTempFolder {
    # Refuse a temp folder with a wildcard character in its path.
    #
    # Before anything reads that folder, the sweep of old sandboxes included: Get-ChildItem already
    # fails on an unclosed bracket, with an error that names no folder.
    #
    # Pester's TestDrive is made in that folder too, and PowerShell cannot read a file back from it
    # there: the tests fail on code that is right, and a worker process does not start.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if (-not [WildcardPattern]::ContainsWildcardCharacters($Path)) { return }
    throw ("PSMutant cannot run with the temp folder '$([System.IO.Path]::TrimEndingDirectorySeparator($Path))': its path has a " +
        'character that PowerShell reads as a wildcard ([ ] * or ?). Point TMP (Windows) or TMPDIR ' +
        '(Linux and macOS) at another folder and start PowerShell again.')
}

function Get-PSMutationExecutionPolicy {
    # The execution policy of this session.
    #
    # Under AllSigned the command that tells it can fail itself: the module that holds it has files of its
    # own, and PowerShell refuses those until their publisher is trusted. Every PowerShell has that module,
    # so one that does not load means AllSigned.
    [OutputType([string])]
    [CmdletBinding()]
    param()
    try { return [string](Get-ExecutionPolicy) }
    catch [System.Management.Automation.CommandNotFoundException] { return 'AllSigned' }
}

function Assert-PSMutationExecutionPolicy {
    # Refuse a session in which PowerShell runs only signed scripts.
    #
    # A mutant is a changed file, so its signature no longer fits and PowerShell does not load it. The
    # tests then fail whatever they check, and every mutant would count as killed. The check with the
    # unmutated tests cannot see it: the file it loads still has its right signature.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Policy)
    if ($Policy -ne 'AllSigned') { return }
    throw ("PSMutant cannot run under the execution policy 'AllSigned': a mutant is a changed script, so its " +
        'signature is no longer right and PowerShell refuses to load it. Every mutant would then look caught. ' +
        'Start PowerShell for this run with another policy: pwsh -ExecutionPolicy RemoteSigned. When a group ' +
        'policy sets it, run on a machine without that policy.')
}

function Assert-PSMutationSandboxPath {
    # Refuse a sandbox path that already exists, rather than clearing it.
    #
    # The old code removed whatever was there first. That is what made the attack above work: on a
    # sticky temp directory the removal of another user's entry FAILS, the failure is
    # non-terminating, and execution carried on to write through the entry that was left. Refusing
    # is both safer and simpler -- with an unguessable name a collision is not a case worth
    # recovering from, so an existing path means something is wrong and the run should say so
    # instead of clearing it.
    #
    # Checked again AFTER creation by the caller, because a check followed by a create is a race.
    # Nothing about this refusal depends on winning it: the name is unguessable, so an attacker
    # cannot aim at it, and the post-creation check catches the case where the path we ended up
    # with is not the directory we asked for.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    throw ("Refusing to use the mutation sandbox '$Path': something is already there. The name " +
        'carries 128 bits of randomness, so this is not an ordinary collision -- it is either a ' +
        'leftover nothing cleaned up, or another local user placing something where this run was ' +
        'about to write. Delete it if you recognise it; investigate if you do not.')
}

function Assert-PSMutationSandboxReal {
    # Refuse a sandbox that is not the plain directory we just created.
    #
    # A reparse point here -- a symlink or a junction -- means writes land somewhere else, which is
    # the whole of the vulnerability this pair of guards closes. Checked after creation rather than
    # only before it, so a path substituted between the two is still caught.
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or $item.LinkType) {
        throw ("Refusing to use the mutation sandbox '$Path': it is a " +
            "$($item.LinkType ? "$($item.LinkType) to '$($item.Target -join ', ')'" : 'file'), " +
            'not a directory this run created. Writes would land outside the sandbox, which is the ' +
            'one thing the sandbox exists to prevent.')
    }
}

function Get-PSMutationCopyFault {
    # Why the copy of the project is not complete, naming the first file; empty when it is. Pure.
    #
    # A test that skips a check when its data file is missing passes without it, so a run that goes on without a
    # file another program keeps locked gives wrong verdicts. A link to nothing is no fault: there is nothing to
    # read in the project either.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Problem)
    foreach ($p in $Problem) {
        if ($p.Exception -is [System.IO.FileNotFoundException] -or $p.Exception -is [System.IO.DirectoryNotFoundException]) { continue }
        return "the project could not be copied to the sandbox, so nothing was tested: $($p.Exception.Message)"
    }
    return ''
}

function New-PSMutationSandbox {
    # Copy the source subtrees into a fresh temp dir; return its root path.
    #
    # -Subtrees is mandatory rather than defaulted. What to copy is a config decision,
    # and this file is mechanism: giving it an opinion about the repo's layout would put
    # the default here, where the resolver that owns it would have to reach across files
    # to read it.
    #
    # -Name defaults to an UNGUESSABLE name; see New-PSMutationSandboxName for why, and
    # Assert-PSMutationSandboxPath for why an existing path is refused rather than cleared.
    [OutputType([string])]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)] [string]$RepoRoot,
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [string]$Name = (New-PSMutationSandboxName)
    )
    $root = Join-Path ([System.IO.Path]::GetTempPath()) $Name
    if ($PSCmdlet.ShouldProcess($root, 'Create mutation sandbox')) {
        Assert-PSMutationSandboxPath -Path $root
        New-Item -ItemType Directory -Path $root | Out-Null
        Assert-PSMutationSandboxReal -Path $root
        $done = $false
        try {
            foreach ($s in $Subtrees) {
                $from = Join-Path $RepoRoot $s
                if (-not (Test-Path -LiteralPath $from)) { continue }
                Copy-Item -LiteralPath $from (Join-Path $root $s) -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable problem
                $fault = Get-PSMutationCopyFault -Problem @($problem)
                if ($fault) { throw $fault }
            }
            # A copy keeps the read-only mark of its original, and a mutant cannot be written to such a file.
            # Never the hidden mark: Pester does not run a hidden test file by its own path.
            foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -ReadOnly -Force) { $f.IsReadOnly = $false }
            $done = $true
        }
        # Stopped halfway, the caller never learns the name of this folder and cannot remove it. Never a
        # catch, which does not see a Ctrl-C.
        finally { if (-not $done) { Remove-PSMutationFolder -Path $root } }
    }
    return $root
}

function New-PSMutationWorkerSandbox {
    <#
    .SYNOPSIS
        One extra sandbox copy per additional parallel worker.
    .DESCRIPTION
        Parallel evaluation needs isolation at the FILE, because a mutant is a file spliced in
        place: two workers sharing a sandbox would write over each other's mutant and score both
        against source neither of them chose. A copy per worker is the only isolation that holds,
        and it is cheap against what it buys -- measured on this repo's sibling, a full subtree
        copy is 0.09s against a 0.67s mean per mutant, so the whole pool's copies cost less than
        one mutant.

        Copied from the PRIMARY SANDBOX rather than from tracked source. The primary is what the
        candidate list, the covered lines and the baseline were all computed against, so cloning
        it is what makes a worker's copy the same bytes those decisions were made on. Re-copying
        the repo would re-read files that may have been edited since the run started.

        A count of zero returns nothing, which is the serial case and needs no branch at the
        call site.

        NO ShouldProcess of its own, deliberately. It wrapped each iteration in one at first, and
        that was a second gate over the same act: New-PSMutationSandbox below already supports
        ShouldProcess, and $WhatIfPreference propagates into it from whatever called this. The
        wrapper changed nothing a caller could observe and cost three mutants nothing could kill --
        the guard itself, and both halves of the "worker $($i + 1)" message no assertion reads.
    .OUTPUTS
        [string[]] the extra sandbox roots, one per additional worker.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'The sandbox it creates supports ShouldProcess and -WhatIf reaches it; a second gate over the same act is unobservable.')]
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [string[]]$Subtrees,
        [Parameter(Mandatory)] [int]$Count
    )
    $out = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Count; $i++) {
        $out.Add((New-PSMutationSandbox -RepoRoot $SandboxRoot -Subtrees $Subtrees))
    }
    # Comma-wrapped: an empty result would unroll to $null, and the caller counts it to learn how
    # many workers it has -- $null.Count is 0, so the count would still read right and the array
    # it was joined into would carry a $null root that no worker could ever mutate in.
    return , [string[]]@($out)
}

function New-PSMutationSpareSandbox {
    # The holder of the sandbox copies that Invoke-PSMutationLoop makes: the spare one that no test
    # runs in, and the one each replaced worker gets. Nothing is copied yet. Every copy is in Made, so
    # that the run's finally can remove them however the loop ended. State is what the spare one holds,
    # from Get-PSMutationFolderState.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns a new object, changes no state.')]
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param()
    return [pscustomobject]@{ Root = ''; State = $null; Made = [System.Collections.Generic.List[string]]::new() }
}

function Copy-PSMutationSpareSandbox {
    # One new sandbox copy of -From, recorded in the holder; its root path. Of everything in it, and not
    # only of the configured subtrees: a test file may need what another one left beside those.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Spare, [Parameter(Mandatory)] [string]$From)
    $root = New-PSMutationSandbox -RepoRoot $From -Subtrees @(Get-ChildItem -LiteralPath $From -Name -Force)
    $Spare.Made.Add($root)
    return $root
}

function Get-PSMutationFolderState {
    <#
    .SYNOPSIS
        What is in a folder: relative path -> length and time of last change, or 'folder'.
    .DESCRIPTION
        Two listings are compared for every mutant, so this reads no file. A copy keeps the time of the
        original, so a file that nothing touched is equal in every copy.

        A link is listed as one, and what is behind it is not listed at all.
    .OUTPUTS
        [Dictionary[string, string]] with case-sensitive keys.
    #>
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Root)
    $dir = [System.IO.DirectoryInfo]::new([System.IO.Path]::TrimEndingDirectorySeparator($Root))
    if ($dir.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint)) { throw "$Root is not there, or a link stands in for it." }
    $skip = $dir.FullName.Length + 1
    $state = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    # One folder at a time, because a listing of everything below goes into a link too, and what is behind
    # one is somebody else's: it would be taken for a file of the sandbox, and removed.
    $todo = [System.Collections.Generic.Queue[object]]::new()
    $todo.Enqueue($dir)
    while ($todo.Count -gt 0) {
        foreach ($e in $todo.Dequeue().EnumerateFileSystemInfos()) {
            # A link is neither: it never equals the file or folder it stands in for.
            $kind = $e.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint) ? 'link' :
                $e -is [System.IO.DirectoryInfo] ? 'folder' : "$($e.Length)|$($e.LastWriteTimeUtc.Ticks)"
            $state[$e.FullName.Substring($skip)] = $kind
            if ($kind -eq 'folder') { $todo.Enqueue($e) }
        }
    }
    return $state
}

function Get-PSMutationFolderChange {
    <#
    .SYNOPSIS
        What to remove from a folder, and what to copy into it, to make it as it was. Pure.
    .DESCRIPTION
        Remove holds only the TOP of what is new: a file below a new folder goes with it.

        Whole is $false when a folder is gone or something else stands in for it, such as a link. Nothing
        may then be removed or copied: a path below that folder can lead out of the sandbox.
    .OUTPUTS
        [pscustomobject] with Remove, Copy and Whole.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Collections.IDictionary]$Was, [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary]$Now)
    $remove = foreach ($p in $Now.Keys) {
        $parent = [System.IO.Path]::GetDirectoryName($p)
        if (-not $Was.ContainsKey($p) -and ($parent -eq '' -or $Was.ContainsKey($parent))) { $p }
    }
    $differs = @(foreach ($p in $Was.Keys) { if ($Was[$p] -ne $Now[$p]) { $p } })
    return [pscustomobject]@{
        Remove = [string[]]@($remove); Copy = [string[]]$differs
        Whole = @($differs | Where-Object { $Was[$_] -in 'folder', 'link' }).Count -eq 0
    }
}

function Restore-PSMutationSandbox {
    <#
    .SYNOPSIS
        Make one worker's sandbox copy equal to the spare one again. True when it is.
    .DESCRIPTION
        A test that fails skips its own last lines, so what it would have removed there is still in the
        copy, and could fail the tests of a later mutant. $false when something cannot be put back, such
        as a file that a program still holds open on Windows.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$SandboxRoot, [Parameter(Mandatory)] $Spare)
    try {
        $change = Get-PSMutationFolderChange -Was $Spare.State -Now (Get-PSMutationFolderState -Root $SandboxRoot)
        if (-not $change.Whole) { return $false }
        # Removed before it is copied, also when it is there: writing to a link writes through it.
        foreach ($p in $change.Remove + $change.Copy) {
            $full = Join-Path $SandboxRoot $p
            # Neither follows a link, so what a link points at stays.
            if ([System.IO.Directory]::Exists($full)) { [System.IO.Directory]::Delete($full, $true) } else { [System.IO.File]::Delete($full) }
        }
        foreach ($p in $change.Copy) { [System.IO.File]::Copy((Join-Path $Spare.Root $p), (Join-Path $SandboxRoot $p)) }
        return $true
    }
    catch {
        Write-Verbose "The sandbox $SandboxRoot could not be put back: $($_.Exception.Message)"
        return $false
    }
}

function Test-PSMutationBehindLink {
    <#
    .SYNOPSIS
        Whether a path in a sandbox leads through a link, so that a write to it can land elsewhere.
    .DESCRIPTION
        A test can put a link where a file or folder of the sandbox was, and fail before it puts that
        back. A hard link counts too: a write to it changes the other file.

        Asked from the path up to the sandbox itself, because a link above that, such as the temp folder
        of macOS, is there before any test runs. $false for a path that is in no sandbox. The folder of a
        worker process is none, though the sweep knows its owner too.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $linked = $false
    for ($p = $Path; $p; $p = Split-Path $p -Parent) {
        if ((Get-Item -LiteralPath $p -Force -ErrorAction Ignore).LinkType) { $linked = $true }
        $name = Split-Path $p -Leaf
        if ($name -like 'psmut-sandbox-*' -and $null -ne (Get-PSMutationSandboxOwnerId -Name $name)) { return $linked }
    }
    return $false
}

function Get-PSMutationWorkerPath {
    <#
    .SYNOPSIS
        A sandbox path as it appears inside one worker's own copy. Pure.
    .DESCRIPTION
        Worker 0 mutates the primary sandbox itself, so its answer is the path unchanged. That
        is an identity rather than a special case: with one worker the whole re-rooting question
        does not arise, which is what keeps a serial run byte-identical to what it was before
        workers existed.

        The two arms are NOT interchangeable, which is easy to miss because for a normalised path
        under a real root they return the same string. [System.IO.Path]::GetRelativePath throws on
        an empty base, so an empty pair of roots is the input that tells them apart -- and it is
        what the test pins, since a mutant forcing the guard away survives everything else.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$SandboxRoot,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$WorkerRoot
    )
    if ($WorkerRoot -eq $SandboxRoot) { return $Path }
    # ConvertTo-PSMutationSandboxPath rather than a string replace, so a worker path is refused
    # for escaping its own sandbox on exactly the terms the primary one is. A string replace
    # would also match a root that is a prefix of an unrelated directory beside it.
    return ConvertTo-PSMutationSandboxPath -Path $Path -RepoRoot $SandboxRoot -SandboxRoot $WorkerRoot
}

function ConvertTo-PSMutationSandboxPath {
    # Map a repo path to its position inside the sandbox (structure is preserved). Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$RepoRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $rel = [System.IO.Path]::GetRelativePath($RepoRoot, [System.IO.Path]::GetFullPath($Path))
    $mapped = [System.IO.Path]::GetFullPath((Join-Path $SandboxRoot $rel))

    # Refuse a path that lands OUTSIDE the sandbox, because the caller writes to whatever
    # comes back. A leading `..` survives the round trip above, so a config naming a file
    # above the source root gets mutated where it lives -- and the promise that a hard kill
    # cannot leave a mutant in tracked source then rests entirely on the `finally` that
    # restores it, rather than on the mutant never touching a real file at all.
    #
    # Asked as a relative path rather than by string-matching for '..', because a path may
    # contain '..' and still resolve inside: `src/../src/a.ps1` is `src/a.ps1`, and refusing
    # that would reject a config that was never ambiguous.
    $back = [System.IO.Path]::GetRelativePath($SandboxRoot, $mapped)
    if ([System.IO.Path]::IsPathRooted($back) -or $back -eq '..' -or
        $back.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::Ordinal)) {
        throw ("Config path '$Path' resolves outside the source root, to '$mapped'. Every path " +
            "in a config is copied into a temp sandbox and mutated there; one that escapes would " +
            "be mutated in place, in the directory the sandbox exists to replace. Use a path " +
            "inside '$RepoRoot', or point -SourceRoot at the directory that contains them all.")
    }
    return $mapped
}

function ConvertFrom-PSMutationSandboxPath {
    # Inverse of ConvertTo -- sandbox path back to a repo-relative display path. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    # The PLATFORM separator, not a literal backslash. On Linux a backslash is an ordinary
    # character in a file name, and rewriting it named a different file; there the replace is
    # a no-op, which is also why no Linux run could ever tell `-replace '\\'` from no replace.
    $rel = [System.IO.Path]::GetRelativePath($SandboxRoot, [System.IO.Path]::GetFullPath($Path))
    return $rel.Replace([System.IO.Path]::DirectorySeparatorChar, '/')
}

function Remove-PSMutationLink {
    <#
    .SYNOPSIS
        Remove what is at -Path when it is a link, hard or symbolic or a junction. Leave anything else.
    .DESCRIPTION
        A test can leave one in place of a file or folder of the sandbox. A hard link to the original in
        the repository has the same length and time, so nothing else sees it, and a write to it puts the
        mutant in the user's own source.

        What the link leads to keeps its content and its attributes.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Removes only a link in the throwaway sandbox; what it leads to stays.')]
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        # Whether this system refuses to delete a read-only file. A parameter, so a test can ask for both.
        [bool]$KeepsReadOnly = $IsWindows
    )
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Ignore
    if (-not $item.LinkType) { return }
    # A hard link only: a symbolic one would be opened there, and what it leads to deleted.
    if ($KeepsReadOnly -and $item.IsReadOnly -and $item.LinkType -eq 'HardLink') { Remove-PSMutationReadOnlyHardLink -Path $Path }
    # The link itself, of a file or a folder; this does not follow it.
    else { $item.Delete() }
}

function Remove-PSMutationReadOnlyHardLink {
    # Remove one name of a read-only file that has more, and leave the file read-only.
    #
    # Windows deletes no read-only file, and the mark belongs to the file and so to all of its names. The
    # other names cannot be asked for, so the mark goes back through this one: the file is opened to be
    # deleted when it is closed, which is refused while it is read-only, and marked again before that.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Removes only a link in the throwaway sandbox; the file it leads to stays.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $was = [System.IO.File]::GetAttributes($Path)
    [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
    try {
        $open = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            [System.IO.FileShare]'ReadWrite, Delete', [System.Environment]::SystemPageSize, [System.IO.FileOptions]::DeleteOnClose)
    }
    finally { [System.IO.File]::SetAttributes($Path, $was) }
    $open.Dispose()
}

function Remove-PSMutationFolder {
    # Delete a folder or file of this module in temp as far as that goes, and nothing a link in it leads to.
    #
    # The links go first and one by one. Remove-Item -Force clears the read-only, hidden and system marks of
    # what it deletes, and those of a link are the marks of the user's own file, on Linux too. When a link
    # cannot be removed the folder stays: a leftover is harmless.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called only inside the ShouldProcess of its callers.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    try {
        # Itself first, or the listing below is of what it leads to.
        Remove-PSMutationLink -Path $Path
        $marked = [System.IO.FileAttributes]'ReparsePoint, ReadOnly, Hidden, System'
        foreach ($e in @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction Ignore)) {
            # Asked of these only, because it takes longer. The marks come from the file itself: a listing on
            # Windows can show the ones it had before they were changed through another name.
            if ([System.IO.File]::GetAttributes($e.FullName) -band $marked) { Remove-PSMutationLink -Path $e.FullName }
        }
    }
    catch {
        Write-Verbose "$Path stays, because a link in it could not be removed: $($_.Exception.Message)"
        return
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

# The sandboxes and worker folders this process is done with, for the end of the run and for its next run to
# remove what is still there. On Windows a test that was cut off can hold a file open for longer than its run.
# The sweep cannot find them: this process is alive, and only this list tells them from the sandbox of a run
# beside this one.
$script:PSMutationDoneSandbox = [System.Collections.Generic.HashSet[string]]::new()

# How often the end of a run tries to remove what is still there, and the pause between two times. Together two
# seconds: a process that was just ended lets go of its files well within that, and what stays longer waits for
# the next run.
$script:PSMutationRemoveAttempts = 20
$script:PSMutationRemovePauseMs = 100

function Remove-PSMutationDoneSandbox {
    # Try again to remove every folder this process is done with that is still there.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Removes only folders whose removal Remove-PSMutationSandbox was allowed.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([int]$Attempts = $script:PSMutationRemoveAttempts)
    for ($i = 1; $i -le $Attempts; $i++) {
        $left = [string[]]@($script:PSMutationDoneSandbox | Where-Object { Test-Path -LiteralPath $_ })
        $script:PSMutationDoneSandbox.Clear()
        if (-not $left) { return }
        foreach ($d in $left) { Remove-PSMutationSandbox -SandboxRoot $d }
        if ($i -lt $Attempts) { Start-Sleep -Milliseconds $script:PSMutationRemovePauseMs }
    }
}

function Remove-PSMutationSandbox {
    # Delete a sandbox. Best-effort -- a leftover temp dir is harmless, never tracked.
    #
    # Only a folder with the name of one. This deletes everything below the path it is given, so a
    # caller's mistake about which path it holds must not reach a folder that is somebody else's.
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param([Parameter(Mandatory)] [string]$SandboxRoot)
    if ($null -eq (Get-PSMutationSandboxOwnerId -Name (Split-Path $SandboxRoot -Leaf))) {
        throw "Refusing to remove $SandboxRoot`: its name is not that of a mutation sandbox."
    }
    if ($PSCmdlet.ShouldProcess($SandboxRoot, 'Remove mutation sandbox')) {
        if (Test-Path -LiteralPath $SandboxRoot) { Remove-PSMutationFolder -Path $SandboxRoot }
        [void]$script:PSMutationDoneSandbox.Add($SandboxRoot)
    }
}

function Get-PSMutationSandboxOwnerId {
    # The process id encoded in a sandbox directory name, or $null when the name is
    # not one the runner produces. New-PSMutationSandbox names them
    # "psmut-sandbox-<pid>-<random>"; anything else in temp is somebody else's and is left alone.
    #
    # The random suffix is OPTIONAL in this pattern, and that is not laxity: sandboxes created
    # before the name was randomised are called "psmut-sandbox-<pid>" and still need reclaiming.
    # Refusing to recognise them would orphan every one of them permanently the moment this
    # version ships. The suffix is what makes a name unguessable when it is WRITTEN; reading one
    # is a different question.
    [OutputType([int])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name)
    if ($Name -match '^psmut-sandbox-(\d+)(-[0-9a-f]+)?$') { return [int]$Matches[1] }
    # Pester's coverage XML as older versions left it in temp, "psmut-coverage-<pid>.xml". The file
    # now lives inside the sandbox and goes with it, so this arm is TRANSITIONAL: it exists to
    # reclaim what earlier versions left behind, and can be deleted once no machine plausibly still
    # has any.
    if ($Name -match '^psmut-coverage-(\d+)\.xml$') { return [int]$Matches[1] }
    # A worker process's directory (#309), "psmut-worker-<pid>-<worker>-<random>". Closing a worker removes
    # it, but a process that a test started can hold a file there open, and a run can be killed before it
    # closes anything. With CoreFxPipe_ in front it is the socket file that older versions left beside it.
    if ($Name -match '^(CoreFxPipe_)?psmut-worker-(\d+)-\d+-[0-9a-f]+$') { return [int]$Matches[2] }
    return          # emits nothing, so the caller's variable is $null
}

function Test-PSMutationSandboxAbandoned {
    # True when a sandbox can be deleted: its owning process is gone. A sandbox whose
    # owner is still ALIVE belongs to a concurrent run and must be left alone, or two
    # runs on one machine delete each other's working files mid-flight.
    [OutputType([bool])]
    [CmdletBinding()]
    # No -CurrentProcessId parameter any more. It existed only for the carve-out that compared a
    # sandbox's owner against our own id, and with that gone nothing read it -- lint said so. A
    # seam kept for a future caller that nothing exercises is the shape this repo refuses
    # elsewhere; #1 can add one that does something when it needs one.
    param([Parameter(Mandatory)] $Directory)
    $owner = Get-PSMutationSandboxOwnerId -Name $Directory.Name
    if ($null -eq $owner) { return $false }
    # NO CARVE-OUT FOR OUR OWN ID. A directory holding our id looks like a leftover from a previous
    # process that happened to get it, but the name carries 128 bits of randomness, so a new run
    # creates a different directory rather than recreating this one. All a carve-out would do is
    # make this process's OWN live sandboxes reclaimable. Measured: with one, a sibling run's
    # sandbox and the caller's own both read as abandoned.
    #
    # Falling through instead answers correctly for both. Our process is alive, so Get-Process
    # finds it, and it started BEFORE the sandbox it created -- so the recycled-id test below
    # says "not abandoned" and the directory is left alone.
    #
    # What is given up is reclaiming a crashed run's leftovers while the same process still runs.
    # That is the right trade: with the process alive there is no way to tell a dead run's
    # directory from a live sibling's, and deleting a live run's working files is worse than
    # leaving one directory until the process exits. This is clause 4 of "Process, state and
    # concurrency" narrowing from "one run per process" toward "one run per RUN".
    $proc = Get-Process -Id $owner -ErrorAction SilentlyContinue
    # HasExited, because 7.0 and 7.1 on Windows also return a process that has ended, for as long as
    # anything holds a handle to it.
    if (-not $proc -or $proc.HasExited) { return $true }
    # The id is live but may have been RECYCLED onto an unrelated process. A process
    # that started after the sandbox was last written cannot be the one that wrote it, so the
    # sandbox is abandoned despite the id being in use.
    #
    # LastWriteTime, not CreationTime. On NTFS a file created under a name deleted in the same
    # directory moments earlier INHERITS the old file's creation time (tunneling), so a live
    # owner's freshly written file can carry a stamp from before its owner existed. Tunneling
    # leaves the write time alone, and an owner always writes after it starts.
    #
    # And a slack of a day, because a live owner can read as started AFTER its own file. The system clock
    # can be set back while it runs, both times are local and jump back an hour when summer time ends,
    # and a file stamp is coarser than a start time. Taking such an owner for another process deletes
    # the files of a run that is still going. The other mistake costs disk space only: a leftover
    # whose id was in use again within the day stays for as long as that process lives.
    return (Get-PSMutationProcessStart -Process $proc) -gt $Directory.LastWriteTime.Add($script:PSMutationClockSlack)
}

# How far a process start may follow a file's write time and still be taken for its owner. More than any
# correction of a clock that is roughly right, a wrong time zone included.
$script:PSMutationClockSlack = [timespan]::FromDays(1)

function Get-PSMutationProcessStart {
    # StartTime is not readable for every process -- protected/system ones fail. That
    # failure is NON-TERMINATING in PowerShell: the property yields $null instead of
    # raising, so a try/catch around it never runs (coverage proved the catch was
    # unreachable, which is why there isn't one). Testing the value is the whole
    # contract. An unreadable start time becomes a time far in the past, which reads
    # as "cannot prove this sandbox is stale" and so keeps it, rather than risking a
    # live run's files.
    [OutputType([datetime])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Process)
    $start = $Process.StartTime
    if ($null -eq $start) { return [datetime]::MinValue }
    return $start
}

function Remove-PSMutationStaleItem {
    # Remove one swept item, tolerating a CONCURRENT sweep that removed it first (#267).
    #
    # Every run sweeps at startup, and so does every covering run of the sweep's own tests -- three
    # at once under `workers: 3`. Two sweeps list the same leftover and both remove it, and the
    # loser's Remove-Item does not fail quietly: "An object at the specified path ... does not
    # exist" is a TERMINATING PSArgumentException, which -ErrorAction SilentlyContinue does not
    # contain. A run died at startup for it, and a mutant was scored Killed by it.
    #
    # Tolerated only when the item is GONE, because that is the outcome the sweep wanted. One that
    # is still there failed for some other reason and is re-thrown, exactly as before.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called only from Clear-PSMutationStaleSandbox, inside its ShouldProcess.')]
    [OutputType([void])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    try { Remove-PSMutationFolder -Path $Path }
    catch { if (Test-Path -LiteralPath $Path) { throw } }
}

function Clear-PSMutationStaleSandbox {
    # Sweep sandboxes left by a previously killed run (belt-and-braces at startup),
    # WITHOUT touching one that a concurrent run is using.
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param()
    if ($PSCmdlet.ShouldProcess('temp', 'Clear stale mutation sandboxes')) {
        Remove-PSMutationDoneSandbox -Attempts 1
        # Directories AND files. The coverage XML older versions left in temp is a file, and a
        # sweep restricted to directories is what let 67 of them pile up on the machine this was
        # found on. Both shapes are named after the process that made them, so one ownership test
        # answers for both -- Test-PSMutationSandboxAbandoned reads Name and LastWriteTime, which a
        # FileInfo carries exactly as a DirectoryInfo does.
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Directory -Filter 'psmut-sandbox-*' -ErrorAction SilentlyContinue) +
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -File -Filter 'psmut-coverage-*.xml' -ErrorAction SilentlyContinue) +
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter '*psmut-worker-*' -ErrorAction SilentlyContinue) |
            # A reparse point is skipped rather than swept. Temp is world-writable, so anyone can
            # leave a symlink named like a sandbox; recursively removing one asks the sweep to
            # follow a path an attacker chose. Nothing this module creates is ever a link, so
            # skipping costs nothing and removes the sweep as a deletion primitive.
            Where-Object { -not $_.LinkType } |
            Where-Object { Test-PSMutationSandboxAbandoned -Directory $_ } |
            ForEach-Object { Remove-PSMutationStaleItem -Path $_.FullName }
    }
}
