# Writing a file, and a file name as a URI: the covering suite for src/shared/Document.ps1.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant, as the file it
# tests is. Change it in both; PSComplexity compares them every week.

BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/shared/Document.ps1')

    $script:work = Join-Path ([System.IO.Path]::GetTempPath()) "document-$([System.Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:work -Force | Out-Null

    function Get-NestedDocument {
        # A document nested exactly $Levels deep, for the two depth assertions below.
        #
        # Get-, not New-, although it builds something: New- is a state-changing verb, so
        # PSUseShouldProcessForStateChangingFunctions asks for -WhatIf support a test helper has
        # no use for.
        param([int]$Levels)
        $root = [ordered]@{ a = $null }
        $node = $root
        foreach ($i in 1..$Levels) {
            $child = [ordered]@{ a = $null }
            $node['a'] = $child
            $node = $child
        }
        return $root
    }
}

AfterAll { Remove-Item $script:work -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'writing a document' {

    It 'creates the directory a report is asked for' {
        # reports/ on a fresh clone, or an artifacts directory a CI step has not made yet.
        $deep = Join-Path $script:work 'a/b/c/report.json'
        Save-SharedDocument -Path $deep -Document ([ordered]@{ x = 1 })
        Should-BeTrue -Actual (Test-Path -LiteralPath $deep)
    }

    It 'writes a report named without any directory at all' {
        # A bare filename has no parent, and asking for the parent yields an empty string.
        # Creating a directory from that throws, so the guard has to be a real test rather than
        # a formality -- and every other test here passes a full path, where it never fires.
        Push-Location $script:work
        try {
            Save-SharedDocument -Path 'bare.json' -Document ([ordered]@{ x = 1 })
            Should-BeTrue -Actual (Test-Path -LiteralPath (Join-Path $script:work 'bare.json'))
        }
        finally { Pop-Location }
    }

    It 'serialises a document nested as deeply as SARIF goes' {
        # Twelve levels is what a SARIF result needs. This is the deepest document the writer
        # must handle intact, and it is one level away from the case below -- a depth chosen a
        # little too small produces a valid file that quietly lost its tail.
        $p = Join-Path $script:work 'deep-ok.json'
        Save-SharedDocument -Path $p -Document (Get-NestedDocument -Levels 12)
        (Get-Content $p -Raw) | Should-NotMatchString 'System\.Collections'
    }

    It 'refuses to write a document ConvertTo-Json truncated' {
        # Silent truncation leaves a VALID JSON file that no longer matches its schema, with a
        # .NET type name where a value belongs. It shipped here once: every SARIF location read
        # "System.Collections.Specialized.OrderedDictionary". Raising the depth fixed that
        # document; this is what stops the next nested field reintroducing it.
        # Thirteen levels, not twenty: the boundary is where the assertion has to sit, because a
        # wildly over-deep document fails at any plausible setting and proves nothing about the
        # one this writer uses.
        { Save-SharedDocument -Path (Join-Path $script:work 'deep.json') -Document (Get-NestedDocument -Levels 13) } |
            Should-Throw -ExceptionMessage '*truncated*'
        Test-Path -LiteralPath (Join-Path $script:work 'deep.json') | Should-BeFalse
    }

    It 'writes a text that names a .NET type, which is no sign of truncation' {
        $p = Join-Path $script:work 'type-name.json'
        $reason = 'System.Object[] System.Collections.Hashtable System.Collections.Specialized.OrderedDictionary'
        Save-SharedDocument -Path $p -Document ([ordered]@{ reason = $reason })
        (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json).reason | Should-Be $reason
    }

    It 'ends the file with one line break' {
        $p = Join-Path $script:work 'ending.json'
        Save-SharedDocument -Path $p -Document 1
        [System.IO.File]::ReadAllText($p) | Should-Be "1$([System.Environment]::NewLine)"
    }
}

Describe 'writing a text' {

    It 'creates the directory it is written into, and writes the text exactly' {
        $p = Join-Path $script:work "txt-$([System.Guid]::NewGuid().ToString('N'))/deeper/s.md"
        Save-SharedText -Path $p -Text "a`nb`n"
        [System.IO.File]::ReadAllText($p) | Should-Be "a`nb`n"
    }

    It 'writes a bare file name into the current directory' {
        $dir = Join-Path $script:work "txt-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        Push-Location $dir
        try { Save-SharedText -Path 'bare.md' -Text 'x' }
        finally { Pop-Location }
        [System.IO.File]::ReadAllText((Join-Path $dir 'bare.md')) | Should-Be 'x'
    }

    It 'makes a new folder where PowerShell is, not where the process started' {
        # The name is this test's own, so nothing else can have made it in the process directory.
        $dir = Join-Path $script:work "txt-$([System.Guid]::NewGuid().ToString('N'))"
        $new = "new-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        Push-Location $dir
        try { Save-SharedText -Path "$new/s.md" -Text 'x' }
        finally { Pop-Location }
        [System.IO.File]::ReadAllText((Join-Path $dir "$new/s.md")) | Should-Be 'x'
        Test-Path -LiteralPath (Join-Path ([System.IO.Directory]::GetCurrentDirectory()) $new) | Should-BeFalse
    }

    It 'takes a path on a PowerShell drive, also into a new folder' {
        $dir = Join-Path $script:work "txt-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        New-PSDrive -Name SharedOut -PSProvider FileSystem -Root $dir | Out-Null
        try { Save-SharedText -Path 'SharedOut:/new/s.md' -Text 'x' }
        finally { Remove-PSDrive -Name SharedOut }
        [System.IO.File]::ReadAllText((Join-Path $dir 'new/s.md')) | Should-Be 'x'
    }

    It 'takes a name with wildcard characters as it is' {
        $p = Join-Path $script:work "txt-$([System.Guid]::NewGuid().ToString('N'))/[a]/s[1].md"
        Save-SharedText -Path $p -Text 'x'
        [System.IO.File]::ReadAllText($p) | Should-Be 'x'
    }
}

Describe 'a file name as a URI' {
    It 'writes <File> as the uri <Uri>' -ForEach @(
        @{ File = 'src/plain-1.0_a.ps1'; Uri = 'src/plain-1.0_a.ps1' }
        @{ File = '/tmp/a b.ps1'; Uri = '/tmp/a%20b.ps1' }
        @{ File = '//server/share/x.ps1'; Uri = 'file://server/share/x.ps1' }
        @{ File = 'src/c:/x.ps1'; Uri = 'src/c%3A/x.ps1' }
        @{ File = 'src//x.ps1'; Uri = 'src//x.ps1' }
    ) {
        Get-SharedSarifUri -File $File | Should-Be $Uri
    }

    It 'takes a letter and a colon for a drive only where there are drives' {
        Get-SharedSarifUri -File 'C:/a b/x.ps1' -HasDrive $true | Should-Be 'file:///C:/a%20b/x.ps1'
        # On Linux that is a folder with an unusual name, in a path that is not a full one.
        Get-SharedSarifUri -File 'C:/a b/x.ps1' -HasDrive $false | Should-Be 'C%3A/a%20b/x.ps1'
        Get-SharedSarifUri -File 'C:/x.ps1' | Should-Be ($IsWindows ? 'file:///C:/x.ps1' : 'C%3A/x.ps1')
    }
}
