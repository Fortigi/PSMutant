# Patterns in mutate and tests, and pairing a file with its tests by name (#265).
#
# The covering suite for self-mutating src/PSMutation.Glob.ps1 -- self-contained and cheap: a small
# tree of empty files under a GUID-named temp directory. That the run prints the lines and reads the
# expanded lists is tests/EndToEnd.Tests.ps1.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'shared/Link.ps1')
    . (Join-Path $src 'PSMutation.Config.ps1')
    . (Join-Path $src 'PSMutation.Glob.ps1')

    $script:root = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-glob-$([System.Guid]::NewGuid().ToString('N'))"
    foreach ($f in 'src/a.ps1', 'src/b.ps1', 'src/B2.psm1', 'src/sub/c.ps1', 'src/sub/deep/d.ps1', 'src/notes.md',
        'tests/a.Tests.ps1', 'tests/sub.Tests.ps1', 'other/e.ps1') {
        $p = Join-Path $script:root $f
        New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null
        Set-Content -LiteralPath $p -Value '' -Encoding utf8
    }

    function script:Expand {
        param([string]$Pattern)
        return @(Expand-PSMutationGlob -Pattern $Pattern -Root $script:root)
    }
    function script:Config {
        param([string]$Json)
        return $Json | ConvertFrom-Json
    }
}

AfterAll { Remove-Item $script:root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Test-PSMutationGlob' {
    It 'reads <Value> as a pattern: <Expected>' -ForEach @(
        @{ Value = 'src/*.ps1'; Expected = $true }
        @{ Value = 'src/a?.ps1'; Expected = $true }
        @{ Value = 'src/a.ps1'; Expected = $false }
        @{ Value = ''; Expected = $false }
    ) {
        Test-PSMutationGlob -Value $Value | Should-Be $Expected
    }
}

Describe 'Expand-PSMutationGlob' {
    It 'matches <Pattern> as <Expected>' -ForEach @(
        @{ Pattern = 'src/*.ps1'; Expected = 'src/a.ps1,src/b.ps1' }
        @{ Pattern = 'src/?.ps1'; Expected = 'src/a.ps1,src/b.ps1' }
        @{ Pattern = 'src/**/*.ps1'; Expected = 'src/a.ps1,src/b.ps1,src/sub/c.ps1,src/sub/deep/d.ps1' }
        @{ Pattern = 'src/**'; Expected = 'src/a.ps1,src/b.ps1,src/B2.psm1,src/notes.md,src/sub/c.ps1,src/sub/deep/d.ps1' }
        @{ Pattern = '**/c.ps1'; Expected = 'src/sub/c.ps1' }
        @{ Pattern = 'SRC/*.PS1'; Expected = 'src/a.ps1,src/b.ps1' }
        @{ Pattern = 'src\*.psm1'; Expected = 'src/B2.psm1' }
        @{ Pattern = './src/sub/*'; Expected = 'src/sub/c.ps1,src/sub/deep/d.ps1' }
        @{ Pattern = 'nowhere/*.ps1'; Expected = '' }
        @{ Pattern = 'src/*.txt'; Expected = '' }
    ) {
        (Expand $Pattern) -join ',' | Should-Be $Expected
    }

    It 'returns an array for none and for one' {
        $none = Expand-PSMutationGlob -Pattern 'nowhere/*' -Root $script:root
        Should-BeTrue -Actual ($none -is [string[]])
        $one = Expand-PSMutationGlob -Pattern '**/d.ps1' -Root $script:root
        Should-BeTrue -Actual ($one -is [string[]])
    }

    It 'walks only the directory a pattern names' {
        @(Get-PSMutationGlobStart -Pattern 'src/sub/**/*.ps1' -Root $script:root) | Should-BeCollection @((Join-Path $script:root 'src/sub'))
        @(Get-PSMutationGlobStart -Pattern '*.ps1' -Root $script:root) | Should-BeCollection @($script:root)
        @(Get-PSMutationGlobStart -Pattern 'gone/x/*.ps1' -Root $script:root).Count | Should-Be 0
    }
}

Describe 'ConvertTo-PSMutationGlobRegex' {
    It 'keeps * and ? inside a segment, and lets ** span them' {
        $one = ConvertTo-PSMutationGlobRegex -Pattern 'a/*/c'
        $one.IsMatch('a/b/c') | Should-BeTrue
        $one.IsMatch('a/b/x/c') | Should-BeFalse
        $one.IsMatch('a/b/c/below') | Should-BeTrue
        (ConvertTo-PSMutationGlobRegex -Pattern 'a/**/c').IsMatch('a/b/x/c') | Should-BeTrue
        (ConvertTo-PSMutationGlobRegex -Pattern 'a/**/c').IsMatch('a/c') | Should-BeTrue
        # A ** in the middle spans whole segments only.
        (ConvertTo-PSMutationGlobRegex -Pattern 'a/**/c').IsMatch('a/bc') | Should-BeFalse
        (ConvertTo-PSMutationGlobRegex -Pattern 'a?').IsMatch('a/') | Should-BeFalse
        (ConvertTo-PSMutationGlobRegex -Pattern 'a.b').IsMatch('axb') | Should-BeFalse
    }
}

Describe 'Expand-PSMutationPathList' {
    It 'keeps paths as written, adds what patterns match, and adds none twice' {
        $r = Expand-PSMutationPathList -Entry @('src/sub/c.ps1', 'src/*.ps1', './src/b.ps1', 'src/**/*.ps1') -Root $script:root -Key 'mutate'
        $r.Files | Should-BeCollection @('src/sub/c.ps1', './src/b.ps1', 'src/a.ps1', 'src/sub/deep/d.ps1')
        $r.Faults.Count | Should-Be 0
        @($r.Expanded.Pattern) | Should-BeCollection @('src/*.ps1', 'src/**/*.ps1')
        $r.Expanded[0].Files | Should-BeCollection @('src/a.ps1', 'src/b.ps1')
    }

    It 'names each pattern that matches nothing, and still expands the rest' {
        $r = Expand-PSMutationPathList -Entry @('src/*.ps1', 'gone/*.ps1', 'x/??.ps1') -Root $script:root -Key "tests['src/a.ps1']"
        $r.Files | Should-BeCollection @('src/a.ps1', 'src/b.ps1')
        $r.Faults | Should-BeCollection @(
            "Config key 'tests['src/a.ps1']' has the pattern 'gone/*.ps1', which matches no file under $script:root"
            "Config key 'tests['src/a.ps1']' has the pattern 'x/??.ps1', which matches no file under $script:root"
        )
    }

    It 'keeps an entry that is not a string for the schema to refuse' {
        (Expand-PSMutationPathList -Entry @(1, 'src/a.ps1') -Root $script:root -Key 'mutate').Files.Count | Should-Be 2
    }

    It 'gives empty lists for an empty one' {
        $r = Expand-PSMutationPathList -Entry @() -Root $script:root -Key 'mutate'
        $r.Files.Count | Should-Be 0
        $r.Expanded.Count | Should-Be 0
    }
}

Describe 'Get-PSMutationConventionTest' {
    It 'pairs a file with tests/<Name>.Tests.ps1, from any directory, and nothing when that is not there' {
        Get-PSMutationConventionTest -File 'src/a.ps1' -Root $script:root | Should-Be 'tests/a.Tests.ps1'
        Get-PSMutationConventionTest -File 'src/deep/sub.psm1' -Root $script:root | Should-Be 'tests/sub.Tests.ps1'
        Get-PSMutationConventionTest -File 'src/b.ps1' -Root $script:root | Should-BeNull
    }
}

Describe 'ConvertTo-PSMutationRootRelative' {
    It 'spells <Path> as <Expected>' -ForEach @(
        @{ Path = 'src/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = './src/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = 'src\a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = 'src/../src/a.ps1'; Expected = 'src/a.ps1' }
        @{ Path = '.hidden/a.ps1'; Expected = '.hidden/a.ps1' }
    ) {
        ConvertTo-PSMutationRootRelative -Path $Path -Root $script:root | Should-Be $Expected
    }
}

Describe 'Resolve-PSMutationConfigPattern' {
    It 'expands mutate and every tests list, and says what each pattern became' {
        $cfg = Config '{ "mutate": ["src/*.ps1"], "tests": { "src/a.ps1": ["tests/*.Tests.ps1"], "src/b.ps1": "tests/a.Tests.ps1" }, "workers": 2 }'
        $r = Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:root
        $r.Cfg.mutate | Should-BeCollection @('src/a.ps1', 'src/b.ps1')
        $r.Cfg.tests.'src/a.ps1' | Should-BeCollection @('tests/a.Tests.ps1', 'tests/sub.Tests.ps1')
        $r.Cfg.tests.'src/b.ps1' | Should-BeCollection @('tests/a.Tests.ps1')
        $r.Cfg.workers | Should-Be 2
        $r.Lines | Should-BeCollection @(
            "  mutate 'src/*.ps1' -> src/a.ps1, src/b.ps1"
            "  tests['src/a.ps1'] 'tests/*.Tests.ps1' -> tests/a.Tests.ps1, tests/sub.Tests.ps1"
        )
        # The caller's object is left as it was.
        $cfg.mutate | Should-BeCollection @('src/*.ps1')
    }

    It 'says nothing for a config with no pattern' {
        $r = Resolve-PSMutationConfigPattern -Cfg (Config '{ "mutate": "src/a.ps1", "tests": { "src/a.ps1": ["tests/a.Tests.ps1"] } }') -Root $script:root
        $r.Lines.Count | Should-Be 0
        $r.Cfg.mutate | Should-BeCollection @('src/a.ps1')
    }

    It 'names every mutate file the way the results do, however the config spells it' {
        # What a baseline entry, a declaration in the code and a scoped run are compared with.
        $cfg = Config '{ "mutate": ["./src/a.ps1", "src\\b.ps1", "src/sub/../sub/c.ps1"], "tests": {} }'
        $r = Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:root
        ($r.Cfg.mutate -join ' ') | Should-Be 'src/a.ps1 src/b.ps1 src/sub/c.ps1'
    }

    It 'refuses every pattern that matches nothing, in mutate and in tests, at once' {
        $cfg = Config '{ "mutate": ["gone/*.ps1"], "tests": { "src/a.ps1": ["none/*.ps1"] } }'
        { Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:root } |
            Should-Throw -ExceptionMessage "Config key 'mutate' has the pattern 'gone/*.ps1'*; Config key 'tests*' has the pattern 'none/*.ps1'*. A pattern is a claim about files*"
    }

    It 'pairs by name only when asked, and never over an explicit entry' {
        $json = '{ "mutate": ["src/*.ps1", "src/sub/*.ps1"], "tests": { "./src/b.ps1": ["tests/sub.Tests.ps1"] }, "testsByConvention": BY }'
        $off = Resolve-PSMutationConfigPattern -Cfg (Config $json.Replace('BY', 'false')) -Root $script:root
        @($off.Cfg.tests.PSObject.Properties.Name) | Should-BeCollection @('./src/b.ps1')
        $on = Resolve-PSMutationConfigPattern -Cfg (Config $json.Replace('BY', 'true')) -Root $script:root
        # a pairs by name; b keeps its entry; c has no tests/c.Tests.ps1, so it stays unmapped.
        @($on.Cfg.tests.PSObject.Properties.Name) | Should-BeCollection @('./src/b.ps1', 'src/a.ps1')
        $on.Cfg.tests.'src/a.ps1' | Should-BeCollection @('tests/a.Tests.ps1')
        $on.Lines[-1] | Should-Be '  src/a.ps1 -> tests/a.Tests.ps1 (by name)'
    }

    It 'refuses one pattern that matches nothing' {
        { Resolve-PSMutationConfigPattern -Cfg (Config '{ "mutate": ["src/*.ps1", "gone/*.ps1"], "tests": {} }') -Root $script:root } |
            Should-Throw -ExceptionMessage "Config key 'mutate' has the pattern 'gone/*.ps1'*"
    }

    It 'keeps an explicit entry even where a test by name exists' {
        $r = Resolve-PSMutationConfigPattern -Cfg (Config '{ "mutate": ["src/a.ps1"], "tests": { "src/a.ps1": ["tests/sub.Tests.ps1"] }, "testsByConvention": true }') -Root $script:root
        $r.Cfg.tests.'src/a.ps1' | Should-BeCollection @('tests/sub.Tests.ps1')
        $r.Lines.Count | Should-Be 0
    }

    It 'pairs by name with no tests map at all' {
        $r = Resolve-PSMutationConfigPattern -Cfg (Config '{ "mutate": ["src/a.ps1"], "tests": {}, "testsByConvention": true }') -Root $script:root
        $r.Cfg.tests.'src/a.ps1' | Should-BeCollection @('tests/a.Tests.ps1')
    }
}

Describe 'Test-PSMutationTestsEntry' {
    It 'finds an entry however the config spells the file' {
        $tests = [ordered]@{ './src/a.ps1' = @('t') }
        Test-PSMutationTestsEntry -Tests $tests -File 'src/a.ps1' -Root $script:root | Should-BeTrue
        Test-PSMutationTestsEntry -Tests $tests -File 'src/b.ps1' -Root $script:root | Should-BeFalse
        Test-PSMutationTestsEntry -Tests ([ordered]@{}) -File 'src/a.ps1' -Root $script:root | Should-BeFalse
    }
}

Describe 'a pattern in mutate that finds a file twice, through a folder link' {
    BeforeAll {
        $script:twin = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'twin'))
        New-Item -ItemType Directory -Path (Join-Path $script:twin 'src') -Force | Out-Null
        foreach ($f in 'a.ps1', 'b.ps1') { Set-Content -LiteralPath (Join-Path $script:twin "src/$f") -Value '1' }
        # Sorted before and after src.
        foreach ($l in 'link', 'zlink') {
            New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $script:twin $l) -Target (Join-Path $script:twin 'src') | Out-Null
        }
        function script:Resolved {
            param([string[]]$Mutate, [string]$Root = $script:twin)
            Resolve-PSMutationConfigPattern -Cfg ([pscustomobject]@{ mutate = $Mutate; tests = [pscustomobject]@{} }) -Root $Root
        }
    }

    It 'keeps the name without a link in it, and says what it left out' {
        $r = Resolved -Mutate '**/*.ps1'
        $r.Cfg.mutate | Should-BeCollection @('src/a.ps1', 'src/b.ps1')
        $r.Lines[-1] | Should-Be '  mutate leaves out, as another path to a file it already has: link/a.ps1, link/b.ps1, zlink/a.ps1, zlink/b.ps1'
    }

    It 'keeps a path that is listed, also one through a link' {
        (Resolved -Mutate 'src/*.ps1', 'link/b.ps1').Cfg.mutate | Should-BeCollection @('link/b.ps1', 'src/a.ps1')
    }

    It 'keeps the first of two links when nothing names the file itself' {
        $r = Resolved -Mutate 'link/*.ps1', 'zlink/*.ps1'
        $r.Cfg.mutate | Should-BeCollection @('link/a.ps1', 'link/b.ps1')
    }

    It 'leaves a path that is listed twice for the check that refuses it' {
        (Resolved -Mutate 'src/a.ps1', 'link/a.ps1').Cfg.mutate | Should-BeCollection @('src/a.ps1', 'link/a.ps1')
    }

    It 'leaves nothing out and says nothing without a link, also in a project reached through one' {
        $r = Resolved -Mutate '*.ps1' -Root (Join-Path $script:twin 'link')
        $r.Cfg.mutate | Should-BeCollection @('a.ps1', 'b.ps1')
        $r.Lines.Count | Should-Be 1
    }

    It 'says under which path the file was taken when a tests key uses the other' {
        $cfg = [pscustomobject]@{ mutate = '**/*.ps1'; tests = [pscustomobject]@{ './link/a.ps1' = @('t.ps1') } }
        { Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:twin } | Should-Throw -ExceptionMessage (
            "'tests' has the key './link/a.ps1', but 'mutate' has that file as 'src/a.ps1'.*Use 'src/a.ps1' as the key, or name 'link/a.ps1' in 'mutate' itself.")
        $cfg.tests = [pscustomobject]@{ 'src/a.ps1' = @('t.ps1') }
        (Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:twin).Cfg.tests.'src/a.ps1' | Should-BeCollection @('t.ps1')
    }

    It 'takes a tests key for a real folder that differs from the link only in capitals' {
        $key = @{ Key = 'LINK/a.ps1'; Twin = [pscustomobject]@{ Name = 'link/a.ps1'; Kept = 'src/a.ps1' }; Root = $script:twin }
        # Mocked, because an ordinary folder on Windows cannot hold both.
        Mock Get-PSMutationEntryName { 'link', 'LINK' }
        Should-BeFalsy -Actual (Get-PSMutationLeftOutKeyFault @key)
        Mock Get-PSMutationEntryName { 'link' }
        Get-PSMutationLeftOutKeyFault @key | Should-BeLikeString "'tests' has the key 'LINK/a.ps1', but 'mutate' has that file as 'src/a.ps1'.*"
    }

    It 'takes a file once that a pattern finds through two drives' {
        # A hard link is one file under two paths, as a file on a drive made with subst is.
        $root = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'drives'))
        New-Item -ItemType Directory -Path (Join-Path $root 'src'), (Join-Path $root 'sub') | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'src/a.ps1') -Value '1'
        New-Item -ItemType HardLink -Path (Join-Path $root 'sub/a.ps1') -Target (Join-Path $root 'src/a.ps1') | Out-Null
        Mock Get-PSMutationPathRoot { $Path -like '*sub*' ? 'X:' : 'C:' }
        (Resolved -Mutate '**/*.ps1' -Root $root).Cfg.mutate | Should-BeCollection @('src/a.ps1')
    }
}

Describe 'paths that differ only in capitals' {
    BeforeAll {
        $script:caps = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'caps'))
        New-Item -ItemType Directory -Path (Join-Path $script:caps 'src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:caps 'src/a.ps1') -Value '1'
        function script:Expanded {
            param([string[]]$Entry)
            [string[]](Expand-PSMutationPathList -Entry $Entry -Root $script:caps -Key 'mutate').Files
        }
    }

    It 'are one file when the disk has one' {
        Expanded -Entry 'SRC/a.ps1', 'src/*.ps1' | Should-BeCollection @('SRC/a.ps1')
    }

    # Linux only: on Windows and macOS a folder holds one of the two.
    It 'are two files when the disk has two, and none is left out' -Skip:(-not $IsLinux) {
        New-Item -ItemType Directory -Path (Join-Path $script:caps 'Two'), (Join-Path $script:caps 'two') | Out-Null
        foreach ($f in 'Two/a.ps1', 'two/a.ps1') { Set-Content -LiteralPath (Join-Path $script:caps $f) -Value '1' }
        Expanded -Entry 'two/*.ps1', 'Two/a.*' | Should-BeCollection @('two/a.ps1', 'Two/a.ps1') -IgnoreOrder
        Expanded -Entry 'Two/a.ps1', 'two/*.ps1' | Should-BeCollection @('Two/a.ps1', 'two/a.ps1')
        # Kept both, also when one of them is found through a link.
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:caps 'way') -Target (Join-Path $script:caps 'Two') | Out-Null
        $cfg = [pscustomobject]@{ mutate = @('two/a.ps1', 'way/*.ps1'); tests = [pscustomobject]@{} }
        (Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:caps).Cfg.mutate | Should-BeCollection @('two/a.ps1', 'way/a.ps1')
        # The link and what it leads to differ only in capitals. Only the link's name goes.
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:caps 'SRC') -Target (Join-Path $script:caps 'src') | Out-Null
        $cfg.mutate = 'src/*.ps1'
        (Resolve-PSMutationConfigPattern -Cfg $cfg -Root $script:caps).Cfg.mutate | Should-BeCollection @('src/a.ps1')
    }
}
