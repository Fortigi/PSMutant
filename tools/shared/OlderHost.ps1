# Running a gate on another PowerShell or another Pester than the one that starts it: getting that
# PowerShell, whether it ran at all, and a Pester that an older one can load.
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

function Get-GatePesterLegFault {
    # Why one leg of the Pester compatibility gate failed, or $null when it passed. The exit codes are the
    # child's own, and only one of the causes is about the module.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The module that is checked, for the message.
        [Parameter(Mandatory)] [string]$Module,
        [Parameter(Mandatory)] [string]$Version,
        [Parameter(Mandatory)] [int]$ExitCode,
        # Everything the child wrote.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [AllowEmptyString()] [object[]]$Output,
        # The child runs on the PowerShell that runs the gate.
        [string]$HostVersion = $PSVersionTable.PSVersion
    )
    # Before the exit code: a child that ended with 0 before its first line proved nothing either.
    $start = Get-GateHostStartFault -Version $HostVersion -ExitCode $ExitCode -Output $Output
    if ($start) { return "Pester ${Version}: $start" }
    switch ($ExitCode) {
        0 { return $null }
        2 { return "Pester ${Version}: unusable on this PowerShell; the gate could not run." }
        3 { return "Pester ${Version}: not installed; the gate could not run." }
        4 { return "Pester ${Version}: the gate's own fixture did not run, so nothing was proven. Not a module failure." }
    }
    return "Pester ${Version}: $Module does not work correctly under it (exit code $ExitCode)."
}

function Get-GateRuntimeArchive {
    # The official release archive of one PowerShell for this platform, as a URL and a file name.
    #
    # x64 only: the question is whether a PowerShell version runs the module, and the processor does not
    # change the answer for a module that is only PowerShell.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$PSVersion)
    $name = "powershell-$PSVersion-linux-x64.tar.gz"
    if ($IsWindows) { $name = "PowerShell-$PSVersion-win-x64.zip" }
    if ($IsMacOS) { $name = "powershell-$PSVersion-osx-x64.tar.gz" }
    return @{
        Name = $name
        Uri  = "https://github.com/PowerShell/PowerShell/releases/download/v$PSVersion/$name"
    }
}

function Install-GateRuntime {
    # The pwsh path of one version, downloaded and unpacked only if it is not there. It prints nothing:
    # the text would join the path it returns, and the caller would try to run the two together.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$PSVersion,
        # The folder that holds one folder for each version.
        [Parameter(Mandatory)] [string]$Root
    )
    $name = $IsWindows ? 'pwsh.exe' : 'pwsh'
    # In full, because .NET does not follow Set-Location.
    $Root = (Resolve-Path -LiteralPath $Root).ProviderPath
    $dir = Join-Path $Root $PSVersion
    $exe = Join-Path $dir $name
    if (Test-Path -LiteralPath $exe) { return $exe }

    # Unpacked beside its place and moved there when it is whole. A download that was cut off would
    # otherwise leave a pwsh without its libraries, which counts as installed ever after. Under a name of
    # its own, so that two runs at once do not write in each other's folder.
    $new = "$dir.$([guid]::NewGuid().ToString('N'))"
    $archive = Get-GateRuntimeArchive -PSVersion $PSVersion
    $file = "$new.$($archive.Name)"
    try {
        $null = [System.IO.Directory]::CreateDirectory($new)
        Invoke-WebRequest -Uri $archive.Uri -OutFile $file -UseBasicParsing
        if ($archive.Name.EndsWith('.zip')) {
            # .NET rather than Expand-Archive, which reads [ ] in the folder's name as a pattern, and rather
            # than an external unzip: some write the paths under lib/ as names with a backslash in them.
            [System.IO.Compression.ZipFile]::ExtractToDirectory($file, $new)
        }
        else {
            tar -xzf $file -C $new
            if ($LASTEXITCODE -ne 0) { throw "tar failed to unpack $($archive.Name) (exit $LASTEXITCODE)." }
            chmod +x (Join-Path $new $name)
        }
        if (-not (Test-Path -LiteralPath (Join-Path $new $name))) { throw "PowerShell $PSVersion unpacked without a $name." }
        # Another run may have put it there in the meantime.
        if (-not (Test-Path -LiteralPath $exe)) {
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            [System.IO.Directory]::Move($new, $dir)
        }
    }
    finally {
        foreach ($left in $new, $file) { if (Test-Path -LiteralPath $left) { Remove-Item -LiteralPath $left -Recurse -Force } }
    }
    return $exe
}
