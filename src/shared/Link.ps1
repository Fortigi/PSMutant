# Where a path really leads: every symbolic link and junction in it followed, as the system does it.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. It calls nothing outside its folder, and its
# names carry neither module's prefix.

function Get-SharedRealPath {
    # A full path, without `..` in it, with every link in it followed.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        # Answers already worked out, shared across a run: the files of one directory
        # ask the same question about it. A Dictionary, because it compares exactly.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, object]]$Known
    )
    $real = (Get-SharedPlace -Path $Path -Known $Known).Real
    # A file that is there cannot really be somewhere that is not. Then a link was read wrong here, and
    # passing over the file would hide it.
    if (-not (Test-SharedEntryExist -Path $real) -and (Test-SharedEntryExist -Path $Path)) {
        throw "Cannot tell where '$Path' really is. A link in it seems to lead to '$real', which is not there. Name the file by its real path."
    }
    return $real
}

function Get-SharedPlace {
    # Where a full path leads, one directory at a time from the top: Real, with every link followed, and
    # Named, with symbolic links followed and junctions kept.
    #
    # Both, because the systems read `..` in a symbolic link's target differently:
    #   * Linux and macOS follow the links in front of it first. `hop/../x` is beside what hop points to.
    #   * Windows takes `..` out of the text first. `hop\..\x` is beside hop itself. And it reads the
    #     target from the directory by the name it was reached under, in which a junction still stands
    #     and a symbolic link does not. So one link leads to two places when a junction leads to it too.
    # Without junctions Named and Real are the same, so only the reading of `..` needs a choice.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, object]]$Known,
        # Windows' reading. A parameter, so both are testable on either system.
        [bool]$ByText = $IsWindows
    )
    if ($Known[$Path]) { return $Known[$Path] }
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    # The top: a drive, a share or /.
    if (-not $parent) { return [pscustomobject]@{ Named = $Path; Real = $Path } }
    $directory = Get-SharedPlace -Path $parent -Known $Known -ByText $ByText
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name -in '', '.') { return $directory }
    if ($name -eq '..') {
        $above = [System.IO.Path]::GetDirectoryName($directory.Real) ?? $directory.Real
        return Get-SharedPlace -Path $above -Known $Known -ByText $ByText
    }
    $place = [pscustomobject]@{
        Named = [System.IO.Path]::Combine($directory.Named, $name)
        Real  = [System.IO.Path]::Combine($directory.Real, $name)
    }
    # Known before the link is followed, so links that lead round in a circle come back to a name
    # instead of going round for ever.
    $Known[$Path] = $place
    # By Named, because PowerShell 7.0 to 7.2 cannot look in a folder whose volume is named by its id.
    $link = Get-SharedLink -Path $place.Named
    if (-not $link) { return $place }
    $target = $ByText ? [System.IO.Path]::GetFullPath((Resolve-SharedVolumeTarget -Target $link.Target), $directory.Named) :
        [System.IO.Path]::Combine($directory.Named, $link.Target)
    $end = Get-SharedPlace -Path $target -Known $Known -ByText $ByText
    $Known[$Path] = [pscustomobject]@{ Named = $link.Junction ? $place.Named : $end.Named; Real = $end.Real }
    return $Known[$Path]
}

function Get-SharedLink {
    # A symbolic link or junction: Target, where it points as the link writes it, and Junction, which of
    # the two it is. Nothing for anything else.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $attributes = [int][System.IO.FileInfo]::new($Path).Attributes
    # -1 for a path that is not there, which has every flag set. A deleted file is an ordinary entry
    # in a list of changes, and asking Get-Item about it would be an error of its own.
    if ($attributes -eq -1 -or -not ($attributes -band [int][System.IO.FileAttributes]::ReparsePoint)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    # Target rather than .NET's ResolveLinkTarget, which PowerShell 7.0 and 7.1 do not have. Empty for
    # a reparse point that is no link, such as a file kept in the cloud.
    $target = [string]$item.Target
    if ($target) { return [pscustomobject]@{ Target = $target; Junction = $item.LinkType -eq 'Junction' } }
}

function Resolve-SharedVolumeTarget {
    # A link target on Windows as a path. One that names a volume by its id (mountvol shows them) comes from
    # Get-Item without the \\?\ in front, and so looks like a relative path. It gets its drive letter, because
    # that is how every other path names the volume; one without a letter keeps the id.
    # Only a real id counts: a relative target can lead to a folder that is called Volume{old}.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Target)
    if ($Target -notmatch '^(?:\\\\\?\\)?(Volume\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}\\)(.*)$') { return $Target }
    $volume, $rest = ('\\?\' + $Matches[1]), $Matches[2]
    $letter = Get-SharedVolumeLetter -Volume $volume
    return ($letter ? "$letter\" : $volume) + $rest
}

function Get-SharedVolumeLetter {
    # The drive letter (C:) of a volume id, or nothing for a volume without one.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Volume)
    try { $all = Get-CimInstance -ClassName Win32_Volume -Property DeviceID, DriveLetter -ErrorAction Stop }
    catch {
        throw "Cannot ask Windows which drive letter '$Volume' has. A link names that volume by its id. Name the project and the changed files by their real path, not through the link. Windows says: $($_.Exception.Message)"
    }
    foreach ($v in $all) {
        if ($v.DeviceID -eq $Volume) { return $v.DriveLetter }
    }
}

function Test-SharedEntryExist {
    # Whether a path leads to a file or a folder.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    return [System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)
}
