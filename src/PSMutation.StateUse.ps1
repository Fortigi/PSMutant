# Which state each piece of code READS: the variables and environment variables that something else
# can have set. A test that fails alone is only believed when nothing it reads differs from its place
# in the whole file (PSMutation.TestSelection.ps1), and this file says what it reads.
#
# From the syntax tree alone, so nothing runs. State read without naming it is not seen: a variable
# reached through Get-Variable, a value in a .NET static, a service.
#
# Pure, apart from parsing the files.

# Never the state of a test: names PowerShell fills in itself, and Pester's own.
$script:PSMutationAutomaticVariable = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('_', 'args', 'psitem', 'input', 'this', 'matches', 'null', 'true', 'false', 'pid', 'host', 'pwd',
        'executioncontext', 'psscriptroot', 'pscommandpath', 'psboundparameters', 'pscmdlet', 'myinvocation', 'testdrive'),
    [System.StringComparer]::Ordinal)

function Get-PSMutationStateName {
    # The one spelling of a variable's name as state: lower case and without its scope, because
    # $script:Cache and $cache can be the same variable. An environment variable keeps its case,
    # which matters outside Windows, and its prefix.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.VariablePath]$Path)
    $name = $Path.UserPath.Substring($Path.UserPath.IndexOf(':') + 1)
    if ($Path.DriveName -eq 'env') { return "env:$name" }
    return $name.ToLowerInvariant()
}

function Test-PSMutationStateOfTest {
    # True when a test can depend on the variable of this name. The recorder's own variables all start
    # with psmutant: they differ in every test, and writing out its whole record takes a second. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name)
    return -not $script:PSMutationAutomaticVariable.Contains($Name) -and -not $Name.StartsWith('psmutant')
}

function Get-PSMutationAssignedVariable {
    # The variables that an assignment to this target replaces whole. An assignment to a member or an
    # element changes a value that was there, so it replaces none.
    [OutputType([System.Management.Automation.Language.Ast])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Target)
    if ($Target -is [System.Management.Automation.Language.VariableExpressionAst]) { return $Target }
    if ($Target -is [System.Management.Automation.Language.AttributedExpressionAst]) { return Get-PSMutationAssignedVariable -Target $Target.Child }
    # Only a list has elements.
    foreach ($e in $Target.Elements) { Get-PSMutationAssignedVariable -Target $e }
}

function Get-PSMutationVariableWrite {
    <#
    .SYNOPSIS
        Where in one body a variable certainly holds what that body itself put there. Pure.
    .DESCRIPTION
        One { Name; Start; End } for each write: between those offsets, a read of the name finds this
        body's own value. After an assignment that is the rest of the block the assignment stands in,
        and no further: an assignment inside an `if` says nothing about the code after it. A foreach
        variable holds in its loop, and a parameter in its whole function.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Body)
    foreach ($a in $Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
        $block = $a.Parent
        # Only a plain `=`: `+=` reads the value first. An assignment inside an expression or a
        # condition has another parent, and is left out.
        if ($a.Operator -ne 'Equals' -or ($block -isnot [System.Management.Automation.Language.StatementBlockAst] -and
                $block -isnot [System.Management.Automation.Language.NamedBlockAst])) { continue }
        foreach ($v in (Get-PSMutationAssignedVariable -Target $a.Left)) {
            [pscustomobject]@{ Name = $v.VariablePath.UserPath; Start = $a.Extent.EndOffset; End = $block.Extent.EndOffset }
            # The target itself, which is no read.
            [pscustomobject]@{ Name = $v.VariablePath.UserPath; Start = $v.Extent.StartOffset; End = $v.Extent.EndOffset }
        }
    }
    foreach ($f in $Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)) {
        [pscustomobject]@{ Name = $f.Variable.VariablePath.UserPath; Start = $f.Body.Extent.StartOffset; End = $f.Body.Extent.EndOffset }
        [pscustomobject]@{ Name = $f.Variable.VariablePath.UserPath; Start = $f.Variable.Extent.StartOffset; End = $f.Variable.Extent.EndOffset }
    }
    foreach ($p in $Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParameterAst] }, $true)) {
        # The parent is the param() block, or the function itself for `function F($a)`.
        $owner = $p.Parent -is [System.Management.Automation.Language.ParamBlockAst] ? $p.Parent.Parent : $p.Parent
        [pscustomobject]@{ Name = $p.Name.VariablePath.UserPath; Start = $owner.Extent.StartOffset; End = $owner.Extent.EndOffset }
    }
}

function Test-PSMutationOutsideRead {
    # True when this use of a variable can find a value its own body did not put there. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.VariableExpressionAst]$Variable,
        # From Get-PSMutationVariableWrite, for the body the variable stands in.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Write
    )
    if (-not (Test-PSMutationStateOfTest -Name (Get-PSMutationStateName -Path $Variable.VariablePath))) { return $false }
    foreach ($w in $Write) {
        if ($w.Name -eq $Variable.VariablePath.UserPath -and
            $Variable.Extent.StartOffset -ge $w.Start -and $Variable.Extent.EndOffset -le $w.End) { return $false }
    }
    return $true
}

function Test-PSMutationCommandNamed {
    # True for a call of a command with one of these names. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ast, [Parameter(Mandatory)] [string[]]$Name)
    return $Ast -is [System.Management.Automation.Language.CommandAst] -and $Ast.GetCommandName() -in $Name
}

# The Pester blocks whose script block runs as setup, before a test starts. What setup reads shows in
# what the test finds when it starts, so it is compared there.
$script:PSMutationSetupCommand = @('Describe', 'Context', 'InModuleScope', 'BeforeDiscovery', 'BeforeAll', 'BeforeEach', 'AfterAll', 'AfterEach')

# What Get-PSMutationReadOwner looks at on the way up.
$script:PSMutationOwnerType = @([System.Management.Automation.Language.TypeDefinitionAst], [System.Management.Automation.Language.FunctionDefinitionAst],
    [System.Management.Automation.Language.ScriptBlockExpressionAst], [System.Management.Automation.Language.CommandAst])

function Get-PSMutationDefinitionOwner {
    # The owner that this definition is, or nothing: a class, or a function that is no method. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast)
    if ($Ast -is [System.Management.Automation.Language.TypeDefinitionAst]) { return [pscustomobject]@{ Kind = 'Always'; Name = ''; Body = $Ast } }
    if ($Ast -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Ast.Parent -isnot [System.Management.Automation.Language.FunctionMemberAst]) {
        return [pscustomobject]@{ Kind = 'Function'; Name = $Ast.Name; Body = $Ast }
    }
}

function Get-PSMutationHandedKind {
    # What a script block makes of the setup code in it: 'Block' for a mock's, 'Always' when it goes to
    # any other command or value, and nothing when it runs as setup or is no script block. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast)
    if ($Ast -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return }
    $command = $Ast.Parent -is [System.Management.Automation.Language.CommandAst] ? $Ast.Parent.GetCommandName() : ''
    if ($command -in $script:PSMutationSetupCommand) { return }
    return $command -eq 'Mock' ? 'Block' : 'Always'
}

function Get-PSMutationDecidingAst {
    # This piece of code and what stands around it, from the inside out, but only the kinds that decide.
    [OutputType([System.Management.Automation.Language.Ast])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast)
    for ($a = $Ast; $a; $a = $a.Parent) { if ($a.GetType() -in $script:PSMutationOwnerType) { $a } }
}

function Get-PSMutationLooseOwner {
    # The owner of code outside every function, class and test: its whole file is the body. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Kind,
        # For 'Block': the Describe or Context, or $null for a mock outside all, which is there for every test.
        [Parameter(Mandatory)] [AllowNull()] $Block,
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast
    )
    $root = $Ast
    while ($root.Parent) { $root = $root.Parent }
    if ($Kind -ne 'Block') { return [pscustomobject]@{ Kind = $Kind; Name = ''; Body = $root } }
    if (-not $Block) { return [pscustomobject]@{ Kind = 'Always'; Name = ''; Body = $root } }
    return [pscustomobject]@{ Kind = 'Block'; Name = "$($Block.Extent.StartLineNumber)-$($Block.Extent.EndLineNumber)"; Body = $root }
}

function Get-PSMutationReadOwner {
    <#
    .SYNOPSIS
        What has to run for this piece of code to run: { Kind; Name; Body }. Pure.
    .DESCRIPTION
        'Function' and its name; 'Test' and the line of its It; 'Setup' for a test file's code outside
        any test. 'Block' for a mock that the setup of a Describe or Context makes, and the lines of
        that block: Pester takes the mock away where the block ends. Everything else is 'Always', read
        as code that any test can run, because nothing says which test does: the methods of a class,
        the loose code of a source file, and a script block that setup hands to any other command.

        The outermost It, because an It inside a test belongs to a Pester run of the test's own.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast, [Parameter(Mandatory)] [bool]$IsTest)
    $kind = $IsTest ? 'Setup' : 'Always'
    $it = $null
    $block = $null
    foreach ($a in Get-PSMutationDecidingAst -Ast $Ast) {
        $definition = Get-PSMutationDefinitionOwner -Ast $a
        if ($definition) { return $definition }
        if ($IsTest -and (Test-PSMutationCommandNamed -Ast $a -Name 'It')) { $it = $a }
        $handed = Get-PSMutationHandedKind -Ast $a
        if ($handed) { $kind = $handed; $block = $null }
        # The innermost block around the mock.
        if (Test-PSMutationCommandNamed -Ast $a -Name 'Describe', 'Context') { $block ??= $a }
    }
    if ($it) { return [pscustomobject]@{ Kind = 'Test'; Name = "$($it.Extent.StartLineNumber)"; Body = $it } }
    return Get-PSMutationLooseOwner -Kind $kind -Block $block -Ast $Ast
}

function Get-PSMutationFileRead {
    <#
    .SYNOPSIS
        Every outside read in one file: { Kind; Name; State } each once, and the file's $global: names.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [switch]$Test)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $writes = @{}
    $global = [System.Collections.Generic.HashSet[string]]::new()
    $read = foreach ($v in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
        $name = Get-PSMutationStateName -Path $v.VariablePath
        if ($v.VariablePath.IsGlobal -and (Test-PSMutationStateOfTest -Name $name)) { [void]$global.Add($name) }
        $owner = Get-PSMutationReadOwner -Ast $v -IsTest $Test.IsPresent
        # Nothing asks what setup reads.
        if ($owner.Kind -eq 'Setup') { continue }
        # Once per body, because it is asked about for every variable in it. The kind too: a file and
        # its first function can start at the same offset.
        $key = "$($owner.Kind):$($owner.Body.Extent.StartOffset)"
        $writes[$key] ??= @(Get-PSMutationVariableWrite -Body $owner.Body)
        if (Test-PSMutationOutsideRead -Variable $v -Write $writes[$key]) {
            [pscustomobject]@{ Kind = $owner.Kind; Name = $owner.Name; State = $name }
        }
    }
    return [pscustomobject]@{ Read = @($read | Sort-Object Kind, Name, State -Unique); Global = [string[]]@($global) }
}

function Get-PSMutationStateUse {
    <#
    .SYNOPSIS
        What the tests of one covering suite can read, by who reads it.
    .OUTPUTS
        @{ Function = @{ name = state[] }; Test = @{ 'file:line' = state[] }; Block = @{ 'file:first-last' = state[] };
           Always = state[]; Watch = state[]; Global = state[] }. Watch is every name in the other four.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        # Results of Get-PSMutationFileRead for the files that are no test file.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Source,
        # Test file, as a record names it -> its result.
        [Parameter(Mandatory)] [hashtable]$Test
    )
    $use = @{ Function = @{}; Test = @{}; Block = @{} }
    $always = [System.Collections.Generic.HashSet[string]]::new()
    $watch = [System.Collections.Generic.HashSet[string]]::new()
    $global = [System.Collections.Generic.HashSet[string]]::new()
    $files = @(foreach ($s in $Source) { @{ Label = ''; File = $s } }) + @(foreach ($t in $Test.Keys) { @{ Label = $t; File = $Test[$t] } })
    foreach ($f in $files) {
        foreach ($g in $f.File.Global) { [void]$global.Add($g) }
        foreach ($r in $f.File.Read) {
            [void]$watch.Add($r.State)
            if ($r.Kind -eq 'Always') { [void]$always.Add($r.State); continue }
            $key = $r.Kind -eq 'Function' ? $r.Name : "$($f.Label):$($r.Name)"
            $use[$r.Kind][$key] += [string[]]@($r.State)
        }
    }
    $use.Always = [string[]]@($always)
    $use.Watch = [string[]]@($watch)
    $use.Global = [string[]]@($global)
    return $use
}

function Get-PSMutationRecordHook {
    <#
    .SYNOPSIS
        A test file's text with a call to the recorder at the start and the end of every test. Pure.
    .DESCRIPTION
        On the line the test's body starts and ends on, so no line number moves. After a param()
        block, which has to stay first. In a `finally`, because a test ends by throwing as often as
        not. An It with no script block of its own, or one inside another test, is left as it is.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Text,
        # The file as the records name it.
        [Parameter(Mandatory)] [string]$Label
    )
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
    $edits = foreach ($it in $ast.FindAll({ param($n) Test-PSMutationCommandNamed -Ast $n -Name 'It' }, $true)) {
        # An It inside another test has that test as its owner.
        if ((Get-PSMutationReadOwner -Ast $it -IsTest $true).Body -ne $it) { continue }
        foreach ($block in @($it.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -Last 1)) {
            $param = $block.ScriptBlock.ParamBlock
            $key = "$($Label):$($it.Extent.StartLineNumber)".Replace("'", "''")
            [pscustomobject]@{ Offset = $param ? $param.Extent.EndOffset : $block.Extent.StartOffset + 1
                Text = " & `$global:PSMutantRecorder.Enter '$key'; try {" }
            [pscustomobject]@{ Offset = $block.Extent.EndOffset - 1; Text = '} finally { & $global:PSMutantRecorder.Leave } ' }
        }
    }
    foreach ($e in @($edits | Sort-Object Offset -Descending)) { $Text = $Text.Insert($e.Offset, $e.Text) }
    return $Text
}
