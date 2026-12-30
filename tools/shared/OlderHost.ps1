# Running a gate on another PowerShell than the one that starts it: whether that one ran at all, and a
# Pester that an older one can load.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GateHostStartFault {
    # Why a child proved nothing about the version it was meant to be, or $null when it ran as that version.
    # The child writes "STARTED <version>" first: without that line it crashed before it ran our code, and
    # the folder a runtime is in says which version it should be, not which one it is.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [int]$ExitCode,
        # Everything the child wrote.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [AllowEmptyString()] [object[]]$Output
    )
    $started = @(@($Output) -match '^STARTED ')
    if (-not $started) {
        return "that PowerShell never started (exit code $ExitCode), so nothing was proven about this module. On Linux this is usually a missing system library the old runtime needs."
    }
    if ("$($started[0])" -cne "STARTED $Version") {
        return "another version ran ($($started[0])), so nothing was proven. Delete the downloaded runtimes and run again."
    }
    return $null
}

function Copy-GatePesterForOlderHost {
    # A copy of an installed Pester that PowerShell 7.0 to 7.3 can load. Returns its manifest's path.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ModuleBase,
        [Parameter(Mandatory)] [string]$Destination
    )
    Copy-Item -LiteralPath $ModuleBase -Destination $Destination -Recurse
    $build = @{}
    foreach ($name in 'net8.0', 'net462') {
        $build[$name] = Join-Path $Destination "bin/$name/Pester.dll"
        if (-not (Test-Path -LiteralPath $build[$name])) {
            throw "Pester at $ModuleBase has no $name build, so the tests cannot run on PowerShell 7.0 to 7.3 in this way. Look at which builds that version ships."
        }
    }
    Copy-Item -LiteralPath $build['net462'] -Destination $build['net8.0'] -Force
    return (Join-Path $Destination 'Pester.psd1')
}
