# Where a path really leads: the covering suite for src/shared/Link.ps1.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant, as the file it
# tests is. Change it in both; PSComplexity compares them every week.
#
# Windows and Linux can each build only half of these trees, so what the other system would answer is
# passed in or mocked.

BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/shared/Link.ps1')

    $script:work = [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) "link-$([System.Guid]::NewGuid().ToString('N'))"))
    New-Item -ItemType Directory -Path $script:work -Force | Out-Null
    # On macOS the temp folder is itself reached through a link, and the answers below hold none.
    if (-not $IsWindows) { $script:work = sh -c 'cd "$1" && pwd -P' sh $script:work }

    function script:NewDir {
        param([string]$Relative)
        $p = Join-Path $script:work $Relative
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        return $p
    }
    function script:NewTree {
        # A fresh directory holding the files named, each by a path with forward slashes.
        param([string[]]$File)
        $root = NewDir "tree-$([System.Guid]::NewGuid().ToString('N'))"
        foreach ($f in $File) {
            $full = [System.IO.Path]::Combine($root, $f)
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($full))
            [System.IO.File]::WriteAllText($full, 'function Get-It { 1 }')
        }
        return $root
    }
    function script:LinkTo {
        # A link to a directory. A junction on Windows, which needs no rights a symbolic link does.
        param([string]$Path, [string]$Target)
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $Path -Target $Target | Out-Null
    }
    function script:NewKnown { return , [System.Collections.Generic.Dictionary[string, object]]::new() }
}

AfterAll { Remove-Item $script:work -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'the real path of a file' {
    BeforeAll {
        $script:links = NewTree 'src/a.ps1', 'src/sub/b.ps1', 'other/x.ps1', 'other/deep/y.ps1'
        LinkTo (Join-Path $script:links 'lnk') (Join-Path $script:links 'src')
        LinkTo (Join-Path $script:links 'src/out') (Join-Path $script:links 'other')
        LinkTo (Join-Path $script:links 'twice') (Join-Path $script:links 'lnk')
        function script:Real { param([string]$Path) return Get-SharedRealPath -Path (Join-Path $script:links $Path) -Known (NewKnown) }
    }

    It 'sees <Path> as <Expected>' -ForEach @(
        @{ Path = 'src/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = 'lnk/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = 'lnk/sub/b.ps1'; Expected = 'src/sub/b.ps1' }
        @{ Path = 'twice/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = 'lnk/out/deep/y.ps1'; Expected = 'other/deep/y.ps1' }
        @{ Path = 'lnk/gone.ps1'; Expected = 'src/gone.ps1' }
        @{ Path = 'nowhere/gone.ps1'; Expected = 'nowhere/gone.ps1' }
    ) {
        Real $Path | Should-Be (Join-Path $script:links $Expected)
    }

    It 'keeps the top of a path' {
        $top = [System.IO.Path]::GetPathRoot($script:work)
        Get-SharedRealPath -Path $top -Known (NewKnown) | Should-Be $top
    }

    It 'steps back from where a link leads, not from where it stands' {
        # Only where .. is not read as text. As text, src/out/../a.ps1 is src/a.ps1. Through the link it is a.ps1 beside other.
        $sep = [System.IO.Path]::DirectorySeparatorChar
        (Get-SharedPlace -ByText $false -Path (@($script:links, 'src', 'out', '..', 'src', '.', 'a.ps1') -join $sep) -Known (NewKnown)).Real |
            Should-Be (Join-Path $script:links 'src/a.ps1')
        $top = [System.IO.Path]::GetPathRoot($script:work)
        (Get-SharedPlace -ByText $false -Path "$top..${sep}gone-$([System.Guid]::Empty)" -Known (NewKnown)).Real | Should-Be "${top}gone-$([System.Guid]::Empty)"
    }

    It 'follows a relative link from where the link is, and a link to a file' -Skip:$IsWindows {
        # out/up is reached through a link, so .. is the parent of what the link points to.
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'other/up') -Target '../src/./sub/' | Out-Null
        Real 'src/out/up/b.ps1' | Should-Be (Join-Path $script:links 'src/sub/b.ps1')
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'other/z.ps1') -Target '../lnk/out/../src/a.ps1' | Out-Null
        Real 'other/z.ps1' | Should-Be (Join-Path $script:links 'src/a.ps1')
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'other/top') -Target "/..$($script:links)/src" | Out-Null
        Real 'other/top/a.ps1' | Should-Be (Join-Path $script:links 'src/a.ps1')
    }

    It 'names what a link to nothing points to, and ends where links lead round in a circle' -Skip:$IsWindows {
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'broken') -Target 'gone' | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'one') -Target 'two' | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:links 'two') -Target 'one' | Out-Null
        Real 'broken/a.ps1' | Should-Be (Join-Path $script:links 'gone/a.ps1')
        Real 'one' | Should-Be (Join-Path $script:links 'one')
    }

    It 'remembers what it worked out' {
        $known = NewKnown
        $path = Join-Path $script:links 'lnk/a.ps1'
        [void](Get-SharedRealPath -Path $path -Known $known)
        $known[(Join-Path $script:links 'lnk')].Real | Should-Be (Join-Path $script:links 'src')
        $known[$path] = [pscustomobject]@{ Real = $script:links }
        Get-SharedRealPath -Path $path -Known $known | Should-Be $script:links
    }

    It 'finds no link, and no error, for what is not one or is not there, without asking for an item' {
        # An item costs more than its attributes, and this is asked about every folder of every changed file.
        Mock Get-Item { throw 'asked' }
        Get-SharedLink -Path (Join-Path $script:links 'src') -ErrorAction Stop | Should-BeNull
        Get-SharedLink -Path (Join-Path $script:links 'gone') -ErrorAction Stop | Should-BeNull
        { Get-SharedLink -Path (Join-Path $script:links 'lnk') } | Should-Throw -ExceptionMessage 'asked'
    }

    It 'finds a hidden link too' {
        # A name with a dot is hidden by itself on Linux only.
        $hidden = Join-Path $script:links '.hid'
        LinkTo $hidden (Join-Path $script:links 'src')
        if ($IsWindows) { (Get-Item -LiteralPath $hidden -Force).Attributes += 'Hidden' }
        { Get-Item -LiteralPath $hidden -ErrorAction Stop } | Should-Throw
        (Get-SharedLink -Path $hidden -ErrorAction Stop).Target | Should-Be (Join-Path $script:links 'src')
    }

    It 'tells a <Type> from the other kind of link, and gives where it points' -ForEach @(
        @{ Type = 'Junction'; Junction = $true }
        @{ Type = 'SymbolicLink'; Junction = $false }
    ) {
        Mock Get-Item { [pscustomobject]@{ Target = 'there'; LinkType = $Type } }
        $link = Get-SharedLink -Path (Join-Path $script:links 'lnk')
        $link.Target | Should-Be 'there'
        $link.Junction | Should-Be $Junction
    }

    It 'finds no link in a reparse point that leads nowhere, such as a file kept in the cloud' {
        Mock Get-Item { [pscustomobject]@{ Target = $null; LinkType = $null } }
        Get-SharedLink -Path (Join-Path $script:links 'lnk') | Should-BeNull
    }
}

Describe 'a link that names a volume by its id' {
    # Any junction can be made that way, and a mounted folder always is. Windows only.
    It 'turns <Target> into <Path>' -ForEach @(
        @{ Target = 'Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src\a'; Path = 'D:\src\a' }
        @{ Target = 'Volume{0123abcd-0000-11AA-8f00-0123456789ab}\'; Path = 'D:\' }
        @{ Target = '\\?\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src'; Path = 'D:\src' }
        # No letter: only its id names it.
        @{ Target = 'Volume{99999999-0000-11AA-8f00-0123456789ab}\src'; Path = '\\?\Volume{99999999-0000-11AA-8f00-0123456789ab}\src' }
        @{ Target = 'C:\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src'; Path = 'C:\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src' }
        @{ Target = '..\src'; Path = '..\src' }
        # A folder of that name, which a relative target can lead to.
        @{ Target = 'Volume{old}\src'; Path = 'Volume{old}\src' }
        @{ Target = 'Volume{0123abcd-0000-11AA-0123456789ab}\src'; Path = 'Volume{0123abcd-0000-11AA-0123456789ab}\src' }
    ) {
        Mock Get-SharedVolumeLetter { $Volume -eq '\\?\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\' ? 'D:' : $null }
        Resolve-SharedVolumeTarget -Target $Target | Should-Be $Path
    }

    It 'asks Windows for the letter' {
        # Not a command on Linux, so there is nothing to mock without this.
        Set-Item -Path function:Get-CimInstance -Value { }
        Mock Get-CimInstance {
            [pscustomobject]@{ DeviceID = '\\?\Volume{0}\'; DriveLetter = 'C:' }
            [pscustomobject]@{ DeviceID = '\\?\Volume{1}\'; DriveLetter = 'D:' }
            [pscustomobject]@{ DeviceID = '\\?\Volume{2}\'; DriveLetter = $null }
        }
        Get-SharedVolumeLetter -Volume '\\?\Volume{1}\' | Should-Be 'D:'
        Get-SharedVolumeLetter -Volume '\\?\Volume{2}\' | Should-BeFalsy
        Get-SharedVolumeLetter -Volume '\\?\Volume{3}\' | Should-BeFalsy
    }

    It 'says what it asked, and what to do, when Windows gives no answer' {
        Set-Item -Path function:Get-CimInstance -Value {
            [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)] $Question)
            Write-Error "Access denied ($Question)"
        }
        # An error that does not stop by itself would otherwise pass for a volume without a letter. Not
        # through Should-Throw, which makes every error stop.
        $ErrorActionPreference = 'Continue'
        $said = try { Get-SharedVolumeLetter -Volume '\\?\Volume{1}\' } catch { $_.Exception.Message }
        $said | Should-BeLikeString 'Cannot ask Windows which drive letter ''\\`?\Volume{1}\'' has.*Name the project and the changed files by their real path*Access denied*'
    }

    It 'follows one <Case> on this disk' -Skip:(-not $IsWindows) -ForEach @(@{ Case = 'by its letter' }, @{ Case = 'without a letter' }) {
        $root = NewDir "id-$([System.Guid]::NewGuid().ToString('N'))"
        $folder = Join-Path $root 'inner'
        New-Item -ItemType Directory -Path $folder | Out-Null
        'x' | Set-Content -LiteralPath (Join-Path $folder 'a.ps1')
        $drive = $root.Substring(0, 2)
        $id = (Get-CimInstance -ClassName Win32_Volume | Where-Object DriveLetter -EQ $drive).DeviceID
        New-Item -ItemType Junction -Path (Join-Path $root 'plain') -Target $folder | Out-Null
        cmd /c mklink /J (Join-Path $root 'byId') "$id$($root.Substring(3))" | Out-Null
        if ($Case -eq 'without a letter') { Mock Get-SharedVolumeLetter { } }
        # Through a second link behind the id, so a folder named by an id can be looked in too.
        $named = [System.IO.Path]::Combine($root, 'byId', 'plain', 'a.ps1')
        [System.IO.File]::ReadAllText($named).Trim() | Should-Be 'x'
        Get-SharedRealPath -Path $named -Known (NewKnown) | Should-Be (Join-Path $folder 'a.ps1')
        $behind = [System.IO.Path]::Combine($root, 'byId', 'inner', 'a.ps1')
        Get-SharedRealPath -Path $behind -Known (NewKnown) |
            Should-Be ($Case -eq 'by its letter' ? (Join-Path $folder 'a.ps1') : "$id$($folder.Substring(3))\a.ps1")
    }
}

Describe 'a link that was read wrong' {
    BeforeAll {
        $script:wrongLink = Join-Path $script:work "wrong-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:wrongLink | Out-Null
        Mock Get-SharedPlace { [pscustomobject]@{ Real = "$Path-elsewhere" } }
    }

    It 'refuses a file that is there and seems to lead to nothing' {
        { Get-SharedRealPath -Path $script:wrongLink -Known (NewKnown) } |
            Should-Throw -ExceptionMessage "Cannot tell where '$($script:wrongLink)' really is.*seems to lead to '$($script:wrongLink)-elsewhere'*"
    }

    It 'takes a deleted file, which is nowhere under either name' {
        Get-SharedRealPath -Path "$($script:wrongLink)-gone" -Known (NewKnown) | Should-Be "$($script:wrongLink)-gone-elsewhere"
    }
}

Describe 'a link whose target has .. in it' {
    # Each system reads one its own way. The same links for both blocks below; J marks a junction, which
    # only Windows has.
    BeforeAll {
        $script:linked = [ordered]@{
            'hop'         = @{ Target = 'real/deep' }
            'hopJ'        = @{ Target = '*/real/deep'; J = $true }
            'pkg'         = @{ Target = 'hop/../x' }
            'pkgJ'        = @{ Target = 'hopJ/../x' }
            'far/a/b/up'  = @{ Target = '../x' }
            'near/S'      = @{ Target = '*/far/a/b' }
            'near/J'      = @{ Target = '*/far/a/b'; J = $true }
            'near/JJ'     = @{ Target = '*/near/J'; J = $true }
            'near/SJ'     = @{ Target = 'J' }
            'near/chain'  = @{ Target = 'J/up' }
            'near/toUp'   = @{ Target = '*/near/J/up'; J = $true }
            'far/a/b/sub' = @{ Target = 'in' }
            'far/a/b/in/up' = @{ Target = '../x' }
        }
        $script:linkedFolder = 'real/deep', 'real/x', 'x', 'far/a/b/in', 'far/a/b/x', 'far/a/x', 'near/x'
    }

    Context 'by the rule of either system' {
        BeforeAll {
            # A full path that is not there, so only the mocked links are links.
            $script:ruleRoot = Join-Path $script:work 'rule'
            Mock Get-SharedLink {
                $name = [System.IO.Path]::GetRelativePath($script:ruleRoot, $Path).Replace('\', '/')
                # A link in a folder is also there under the name of a junction to that folder.
                foreach ($junction in 'near/JJ/', 'near/J/') {
                    if ($name.StartsWith($junction)) { $name = 'far/a/b/' + $name.Substring($junction.Length) }
                }
                $link = $script:linked[$name]
                if ($link) { [pscustomobject]@{ Target = $link.Target.Replace('*', $script:ruleRoot); Junction = [bool]$link.J } }
            }
            function script:Place {
                param([string]$Path, [bool]$ByText)
                $full = [System.IO.Path]::GetFullPath((Join-Path $script:ruleRoot $Path))
                $real = (Get-SharedPlace -Path $full -Known (NewKnown) -ByText $ByText).Real
                return [System.IO.Path]::GetRelativePath($script:ruleRoot, $real).Replace('\', '/')
            }
        }

        It 'sees <Path> as <Text> where .. is read as text' -ForEach @(
            @{ Path = 'pkg/a.ps1'; Text = 'x/a.ps1' }
            @{ Path = 'pkgJ/a.ps1'; Text = 'x/a.ps1' }
            # The same link, reached through a symbolic link and through a junction.
            @{ Path = 'near/S/up/a.ps1'; Text = 'far/a/x/a.ps1' }
            @{ Path = 'near/J/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/JJ/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/SJ/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/chain/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/toUp/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/J/sub/up/a.ps1'; Text = 'far/a/b/x/a.ps1' }
        ) {
            Place $Path $true | Should-Be $Text
        }

        It 'sees <Path> as <Followed> where the links are followed first' -ForEach @(
            @{ Path = 'pkg/a.ps1'; Followed = 'real/x/a.ps1' }
            @{ Path = 'near/S/up/a.ps1'; Followed = 'far/a/x/a.ps1' }
        ) {
            Place $Path $false | Should-Be $Followed
        }
    }

    Context 'on this disk' {
        BeforeDiscovery {
            # Windows makes a symbolic link only for an administrator or in developer mode. cmd hides the message
            # when it cannot: hidden by PowerShell, it is an error that stops this file on 7.0 and 7.1.
            $probe = Join-Path ([System.IO.Path]::GetTempPath()) "cxlink-$([System.Guid]::NewGuid().ToString('N'))"
            if ($IsWindows) { cmd /c "mklink /D ""$probe"" . >nul 2>&1" }
            $canLink = -not $IsWindows -or (Test-Path -LiteralPath $probe)
            if ($IsWindows -and $canLink) { [System.IO.Directory]::Delete($probe) }
        }

        BeforeAll {
            $script:disk = NewDir "disk-$([System.Guid]::NewGuid().ToString('N'))"
            foreach ($folder in $script:linkedFolder) {
                [void][System.IO.Directory]::CreateDirectory((Join-Path $script:disk $folder))
                [System.IO.File]::WriteAllText(([System.IO.Path]::Combine($script:disk, $folder, 'a.ps1')), $folder)
            }
            foreach ($name in $script:linked.Keys) {
                $link = $script:linked[$name]
                $path = [System.IO.Path]::GetFullPath((Join-Path $script:disk $name))
                $target = $link.Target.Replace('*', $script:disk)
                if ($link.J) { LinkTo $path ([System.IO.Path]::GetFullPath($target)) }
                # Not New-Item, which on Windows looks for a relative target in the current directory to
                # tell whether it is a folder.
                elseif ($IsWindows) { cmd /c mklink /D $path $target.Replace('/', '\') | Out-Null }
                else { New-Item -ItemType SymbolicLink -Path $path -Target $target | Out-Null }
            }
        }

        It 'finds the file the system opens for <_>' -Skip:(-not $canLink) -ForEach @(
            'pkg', 'pkgJ', 'near/S/up', 'near/J/up', 'near/JJ/up', 'near/SJ/up', 'near/chain', 'near/toUp', 'near/J/sub/up'
        ) {
            $named = [System.IO.Path]::GetFullPath(([System.IO.Path]::Combine($script:disk, $_, 'a.ps1')))
            $folder = [System.IO.File]::ReadAllText($named)
            Get-SharedRealPath -Path $named -Known (NewKnown) | Should-Be ([System.IO.Path]::GetFullPath(([System.IO.Path]::Combine($script:disk, $folder, 'a.ps1'))))
        }
    }
}
