# Which state each piece of code reads. Pure, so every fixture is a few lines of source.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    . (Join-Path $src 'PSMutation.StateUse.ps1')
    $script:dir = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:dir | Out-Null
    # The reads of a piece of source, as 'Kind Name State', in one line.
    function script:Reads { param([string]$Code, [switch]$Test)
        $path = Join-Path $script:dir "$([System.Guid]::NewGuid().ToString('N')).ps1"
        [System.IO.File]::WriteAllText($path, $Code)
        $script:file = Get-PSMutationFileRead -Path $path -Test:$Test
        return @($script:file.Read | ForEach-Object { "$($_.Kind) $($_.Name) $($_.State)" }) -join '|'
    }
}

Describe 'what a function reads from outside itself' {
    It '<Why>' -ForEach @(
        @{ Why = 'reads a variable that nothing in it sets'; Body = '$cache'; Expected = 'Function F cache' }
        @{ Why = 'names a script variable without its scope, in lower case'; Body = '$script:Cache'; Expected = 'Function F cache' }
        @{ Why = 'keeps the prefix and the case of an environment variable'; Body = '$env:MyVar'; Expected = 'Function F env:MyVar' }
        @{ Why = 'counts a name once'; Body = '$a; $a'; Expected = 'Function F a' }
        @{ Why = 'does not count what it assigned before'; Body = '$x = 1; $x'; Expected = '' }
        @{ Why = 'counts a read before the assignment'; Body = '$x; $x = 1'; Expected = 'Function F x' }
        @{ Why = 'counts a read in the assignment itself'; Body = '$x = $x'; Expected = 'Function F x' }
        @{ Why = 'counts a read after a block that may not have run'; Body = 'if ($true) { $x = 1; $x }; $x'; Expected = 'Function F x' }
        @{ Why = 'does not count what it assigned before in the same inner block'; Body = 'if ($true) { $x = 1; $x }'; Expected = '' }
        @{ Why = 'leaves an assignment in a condition out'; Body = 'if ($x = 1) { $x }'; Expected = 'Function F x' }
        @{ Why = 'does not take an assignment in a condition for one that always runs'; Body = 'if ($x = 1) { 2 }; $x'; Expected = 'Function F x' }
        @{ Why = 'knows += reads first'; Body = '$x += 1'; Expected = 'Function F x' }
        @{ Why = 'knows a member assignment changes what was there'; Body = '$x.Y = 1'; Expected = 'Function F x' }
        @{ Why = 'sees through a type and a list'; Body = '[int]$x, $y = 1, 2; $x; $y'; Expected = '' }
        @{ Why = 'knows a foreach variable in its loop'; Body = 'foreach ($i in 1..2) { $i }'; Expected = '' }
        @{ Why = 'counts a foreach variable outside its loop'; Body = 'foreach ($i in 1..2) { 3 }; $i'; Expected = 'Function F i' }
        @{ Why = 'counts what a foreach loops over'; Body = 'foreach ($i in $list) { 3 }'; Expected = 'Function F list' }
        @{ Why = 'knows a parameter in the whole function'; Body = 'param($p) if ($p) { $p }'; Expected = '' }
        @{ Why = 'leaves out what PowerShell fills in'; Body = '$_; $null; $PSScriptRoot; $args'; Expected = '' }
        @{ Why = 'gives an inner function its own reads'; Body = 'function G { $deep }'; Expected = 'Function G deep' }
    ) {
        Reads "function F { $Body }" | Should-Be $Expected
    }

    It 'knows a parameter written behind the name' {
        Reads 'function F($p) { $p; $q }' | Should-Be 'Function F q'
    }

    It 'does not take the parameter of an inner function for a variable of the outer one' {
        Reads 'function F { function G($p) { 1 }; $p }' | Should-Be 'Function F p'
    }

    It 'answers with a boolean for each kind of use' {
        $uses = { $null; $x; $y }.Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
        $write = @([pscustomobject]@{ Name = 'x'; Start = 0; End = [int]::MaxValue })
        Test-PSMutationOutsideRead -Variable $uses[0] -Write $write | Should-BeFalse
        Test-PSMutationOutsideRead -Variable $uses[1] -Write $write | Should-BeFalse
        Test-PSMutationOutsideRead -Variable $uses[2] -Write $write | Should-BeTrue
    }

    It 'does not take a write in one function for one in the next' {
        Reads 'function F { $x = 1 }; function G { $x }' | Should-Be 'Function G x'
    }

    It 'does not take the write of a file for one of its first function, which starts where it starts' {
        Reads "function F { `$x }`n`$x = 1" | Should-Be 'Function F x'
    }
}

Describe 'who reads it, outside a function' {
    It '<Why>' -ForEach @(
        @{ Why = 'any test, for the loose code of a source file'; Test = $false; Code = '$loose'; Expected = 'Always  loose' }
        @{ Why = 'any test, for a method of a class'; Test = $false; Code = 'class C { [int] M() { return $script:n } }'; Expected = 'Always  n' }
        @{ Why = 'any test, for a class in a test file'; Test = $true; Code = 'class C { [int] M() { return $script:n } }'; Expected = 'Always  n' }
        @{ Why = 'the test, by the line of its It'; Test = $true; Code = "Describe 'd' {`n It 'a' { `$x }`n}"; Expected = 'Test 2 x' }
        @{ Why = 'the outer test, for one inside it'; Test = $true; Code = "It 'a' {`n It 'b' { `$x }`n}"; Expected = 'Test 1 x' }
        @{ Why = 'nobody, for setup'; Test = $true; Code = 'BeforeAll { $x }; Describe d { BeforeEach { $y }; Context c { $z } }'; Expected = '' }
        @{ Why = 'any test, for a mock outside every block'; Test = $true; Code = 'BeforeAll { Mock Get-X { $script:y } }'; Expected = 'Always  y' }
        @{ Why = 'the innermost block, for a mock in its setup'; Test = $true
            Code = "Describe d {`n Context c {`n BeforeAll { InModuleScope m { Mock Get-X { if (1) { `$script:y } } } }`n }`n}"; Expected = 'Block 2-4 y' }
        @{ Why = 'any test, for a mock in a script block that setup keeps'; Test = $true; Code = 'Describe d { BeforeAll { $script:b = { Mock Get-X { $y } } } }'; Expected = 'Always  y' }
        @{ Why = 'the block, for a script block inside its mock'; Test = $true; Code = 'Describe d { BeforeAll { Mock Get-X { Sort-Object { $y } } } }'; Expected = 'Block 1-1 y' }
        @{ Why = 'any test, for a script block of another command in a block'; Test = $true; Code = 'Describe d { BeforeAll { Set-Y { $y } } }'; Expected = 'Always  y' }
        @{ Why = 'any test, for a script block that setup keeps'; Test = $true; Code = 'BeforeAll { $script:b = { $later } }'; Expected = 'Always  later' }
        @{ Why = 'the function, for one defined in setup'; Test = $true; Code = 'BeforeAll { function script:H { $x } }'; Expected = 'Function script:H x' }
    ) {
        Reads $Code -Test:$Test | Should-Be $Expected
    }

    It 'lists the names spelled as global, and no others' {
        $null = Reads '$global:One = 1; $two; function F { $global:Three; $global:PSMutantRecorder.Point; $psmutantRun }'
        ($script:file.Global | Sort-Object) -join ',' | Should-Be 'one,three'
        # The recorder's own, which PSMutant's source names.
        @($script:file.Read.State) -join ',' | Should-Be 'two,three'
    }
}

Describe 'Get-PSMutationDecidingAst' {
    It 'gives only what decides who runs a piece of code, from the inside out' {
        # Everything else around it would be looked at for every variable of every file.
        $ast = [System.Management.Automation.Language.Parser]::ParseInput('function F { if (1) { Mock X { $y } } }', [ref]$null, [ref]$null)
        $variable = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
        @(Get-PSMutationDecidingAst -Ast $variable | ForEach-Object { $_.GetType().Name }) -join ',' |
            Should-Be 'ScriptBlockExpressionAst,CommandAst,FunctionDefinitionAst'
    }
}

Describe 'Get-PSMutationStateUse' {
    BeforeAll {
        function script:F { param([object[]]$Read, [string[]]$Global = @()) [pscustomobject]@{ Read = $Read; Global = $Global } }
        function script:Entry { param($Kind, $Name, $State) [pscustomobject]@{ Kind = $Kind; Name = $Name; State = $State } }
        $script:use = Get-PSMutationStateUse -Source @(
            (F @((Entry 'Function' 'Get-A' 'x'), (Entry 'Function' 'Get-A' 'y'), (Entry 'Always' '' 'z')) @('g'))
            (F @((Entry 'Function' 'Get-A' 'w'))) ) -Test @{ 'tests/a.Tests.ps1' = (F @((Entry 'Test' '3' 't'), (Entry 'Function' 'Helper' 'h'), (Entry 'Block' '2-5' 'b')) @('k')) }
    }
    It 'joins the reads of a function that stands in two files' {
        $script:use.Function['get-a'] -join ',' | Should-Be 'x,y,w'
        $script:use.Function['Helper'] -join ',' | Should-Be 'h'
    }
    It 'names a test by its file and line' {
        @($script:use.Test.Keys) -join ',' | Should-Be 'tests/a.Tests.ps1:3'
        $script:use.Test['tests/a.Tests.ps1:3'] -join ',' | Should-Be 't'
        $script:use.Block['tests/a.Tests.ps1:2-5'] -join ',' | Should-Be 'b'
    }
    It 'keeps apart what any test reads, and watches all of it' {
        $script:use.Always -join ',' | Should-Be 'z'
        ($script:use.Watch | Sort-Object) -join ',' | Should-Be 'b,h,t,w,x,y,z'
        ($script:use.Global | Sort-Object) -join ',' | Should-Be 'g,k'
    }
}

Describe 'Get-PSMutationRecordHook' {
    BeforeAll {
        # Runs hooked text with an It that runs its body, and says what the recorder was told.
        function script:Recorded { param([string]$Text)
            $log = [System.Collections.Generic.List[string]]::new()
            Set-Variable -Name PSMutantRecorder -Scope Global -Value @{ Enter = { param($Key) $log.Add("in $Key") }.GetNewClosure(); Leave = { $log.Add('out') }.GetNewClosure() }
            function It { try { & $args[1] 7 | ForEach-Object { $log.Add("$_") } } catch { $log.Add("$_") } }
            try { . ([scriptblock]::Create((Get-PSMutationRecordHook -Text $Text -Label "te'st.ps1"))) }
            finally { Remove-Variable -Name PSMutantRecorder -Scope Global }
            return $log -join '|'
        }
    }
    It '<Why>' -ForEach @(
        @{ Why = 'calls the recorder around a test'; Text = "It 'a' { 1 }"; Expected = "in te'st.ps1:1|1|out" }
        @{ Why = 'keeps a body without spaces whole'; Text = "It 'a' {1}"; Expected = "in te'st.ps1:1|1|out" }
        @{ Why = 'calls it when the test throws'; Text = "`nIt 'a' { throw 'x' }"; Expected = "in te'st.ps1:2|out|x" }
        @{ Why = 'leaves a param block first'; Text = "It 'a' { param(`$n) `$n }"; Expected = "in te'st.ps1:1|7|out" }
        @{ Why = 'leaves a test inside a test alone'; Text = "It 'a' { It 'b' { 2 } }"; Expected = "in te'st.ps1:1|2|out" }
        @{ Why = 'names each of two tests'; Text = "It 'a' { 1 }`nIt 'b' { 2 }"; Expected = "in te'st.ps1:1|1|out|in te'st.ps1:2|2|out" }
        @{ Why = 'leaves a test whose body is a variable alone'; Text = "`$b = { 3 }`nIt 'a' `$b"; Expected = '3' }
    ) {
        Recorded $Text | Should-Be $Expected
    }

    It 'puts the calls in the body, not in another script block of the same test' {
        Get-PSMutationRecordHook -Text 'It { 5 } { 1 }' -Label 'l' | Should-BeLikeString 'It { 5 } { & $global:*'
    }

    It 'moves no line, and changes nothing in a file without a test' {
        $text = "Describe 'd' {`n    It 'a' {`n        1`n    }`n}`n"
        $lines = (Get-PSMutationRecordHook -Text $text -Label 'l') -split "`n"
        $lines.Count | Should-Be ($text -split "`n").Count
        $lines[2] | Should-Be '        1'
        Get-PSMutationRecordHook -Text 'BeforeAll { 1 }' -Label 'l' | Should-Be 'BeforeAll { 1 }'
    }
}
