# Getting a PowerShell to check a module on, and reading one pinned value: tools/shared/OlderHost.ps1 and
# tools/shared/Versions.ps1. A mistake here either fails every leg or lets one check the wrong thing.

BeforeAll {
    $shared = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/shared'
    . (Join-Path $shared 'OlderHost.ps1')
    . (Join-Path $shared 'Versions.ps1')
}

Describe 'Install-GateRuntime' {
    BeforeAll {
        # A release archive with the two things that matter: the program, and a file in a folder below it.
        $script:exeName = $IsWindows ? 'pwsh.exe' : 'pwsh'
        $script:work = Join-Path ([System.IO.Path]::GetTempPath()) "runtime-$([guid]::NewGuid().ToString('N'))"
        $source = Join-Path $script:work 'source'
        $null = New-Item -ItemType Directory -Path (Join-Path $source 'lib')
        Set-Content -LiteralPath (Join-Path $source $script:exeName) -Value 'program'
        Set-Content -LiteralPath (Join-Path $source 'lib/part.txt') -Value 'part'
        $script:archive = Join-Path $script:work ($IsWindows ? 'made.zip' : 'made.tar.gz')
        if ($IsWindows) { Compress-Archive -Path (Join-Path $source '*') -DestinationPath $script:archive }
        else { tar -czf $script:archive -C $source . }
        Mock Invoke-WebRequest { $script:asked.Add([string]$Uri); Copy-Item -LiteralPath $script:serve -Destination $OutFile }
    }
    BeforeEach {
        $script:serve = $script:archive
        $script:asked = [System.Collections.Generic.List[string]]::new()
        # With brackets, which many commands read as a pattern.
        $script:root = Join-Path $script:work "[a] $([guid]::NewGuid().ToString('N'))"
        $null = [System.IO.Directory]::CreateDirectory($script:root)
    }
    AfterAll { Remove-Item -LiteralPath $script:work -Recurse -Force }

    It 'gives the path of the unpacked program, and downloads it once' {
        $exe = Install-GateRuntime -PSVersion '7.0.13' -Root $script:root
        $exe | Should-Be (Join-Path (Join-Path $script:root '7.0.13') $script:exeName)
        Test-Path -LiteralPath (Join-Path $script:root '7.0.13/lib/part.txt') | Should-BeTrue
        Install-GateRuntime -PSVersion '7.0.13' -Root $script:root | Should-Be $exe
        $script:asked.Count | Should-Be 1
        $script:asked[0] | Should-MatchString '^https://github\.com/PowerShell/PowerShell/releases/download/v7\.0\.13/powershell-7\.0\.13-'
        # The archive and the folder it was unpacked in are gone.
        @(Get-ChildItem -LiteralPath $script:root).Name | Should-BeCollection @('7.0.13')
    }

    It 'does not count a download that was cut off as installed' {
        # What it leaves may hold the program and miss a library, which shows only when that is needed.
        $script:serve = Join-Path $script:work 'broken'
        Set-Content -LiteralPath $script:serve -Value 'no archive'
        { Install-GateRuntime -PSVersion '7.0.13' -Root $script:root 2>$null } | Should-Throw
        @(Get-ChildItem -LiteralPath $script:root).Count | Should-Be 0
        # The next run gets it as if nothing had happened.
        $script:serve = $script:archive
        Test-Path -LiteralPath (Install-GateRuntime -PSVersion '7.0.13' -Root $script:root) | Should-BeTrue
    }
}

Describe 'Get-GatePin' {
    BeforeAll {
        # A name that no environment has, because a test may not write one.
        $script:name = "GATE_PIN_$([guid]::NewGuid().ToString('N'))"
        $script:pins = Join-Path ([System.IO.Path]::GetTempPath()) "$script:name.env"
        Set-Content -LiteralPath $script:pins -Value '# pins', "$script:name=1.2.3", 'PATH=not this'
    }
    AfterAll { Remove-Item -LiteralPath $script:pins }

    It 'reads the file when the environment does not say, and the environment first' {
        Get-GatePin -Name $script:name -Path $script:pins | Should-Be '1.2.3'
        Get-GatePin -Name 'PATH' -Path $script:pins | Should-Be $env:PATH
    }

    It 'throws for a value that is in neither, which an empty one would hide' {
        { Get-GatePin -Name "$($script:name)_2" -Path $script:pins } | Should-Throw -ExceptionMessage "$($script:name)_2 is set neither in the environment nor in *"
    }
}
