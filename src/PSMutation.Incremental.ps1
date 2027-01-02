# Reusing a previous run's verdicts for the files nothing has touched (#255).
#
# A mutant's verdict depends on three things: its file, the tests that run against it, and the other
# code those tests run. When all three are byte-identical to what the previous run saw, running the
# mutant again can only repeat its answer. So each mutate file gets a KEY -- a hash over the file, its
# covering test files, and every other source file its covering suite executed -- and the report
# records it. `-Incremental` re-computes the keys and reuses every verdict of a file whose key is
# unchanged.
#
# "Every other source file its covering suite executed" is MEASURED, once per covering suite, with
# Pester coverage over every non-test script in the sandbox, and recorded beside the key. A later run
# re-hashes the recorded files rather than measuring again: if none of them changed, the suite runs
# the same code, so it executes the same files. Measured on this repo's history, a key on the mutate
# file and its tests alone would reuse 78% of verdicts between merges -- and miss every change to a
# helper the tests also load, which is most of what a suite loads here. Keyed on all of src/ instead,
# reuse falls to 35-40%. The executed files sit between, and are the ones that can change a verdict.
#
# A script that is new since then is in no list, and a suite that loads every file of a folder runs it all the
# same. So the report also records the names of all scripts, and with a new one nothing is reused.
#
# A file that a suite READS is in no list either. So a change in one that is no script counts for every suite,
# and so does one in a script among the tests that no suite ran (Select-PSMutationUnshownFile).
#
# What the key cannot see, and the README says: another script that a test only reads as text, and an installed
# module, which is not in the sandbox. Change one of those and run without -Incremental.
#
# OPT-IN, and said out loud. A reused verdict is a claim this run did not check, so a run that
# reuses any prints how many before it starts, and the report marks each reused row and counts them.

function New-PSMutationIncrementalBasis {
    # What, besides the files, a verdict depends on. A previous report written under a different
    # basis is not reused at all: another PSMutant or Pester can decide differently, and the timeout
    # settings decide which mutants time out.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure: returns a new object, changes no state.')]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        # Empty-able: dot-sourced rather than imported, as this repo's own tests load it, the module
        # has no version to give -- and a basis is built on every run, incremental or not.
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ModuleVersion,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$PesterVersion,
        [Parameter(Mandatory)] [string]$PowerShellVersion,
        # { Factor; Floor }: the run's timeoutFactor and timeoutFloorSeconds.
        [Parameter(Mandatory)] $TimeoutRule,
        [Parameter(Mandatory)] [bool]$RecordAllKillers
    )
    return [ordered]@{
        psmutant = $ModuleVersion; pester = $PesterVersion; powershell = $PowerShellVersion
        timeoutFactor = [double]$TimeoutRule.Factor; timeoutFloorSeconds = [double]$TimeoutRule.Floor
        recordAllKillers = $RecordAllKillers
    }
}

function Get-PSMutationIncrementalBasisFault {
    # Why a previous report's verdicts cannot be reused under this run's basis, naming the first
    # difference; empty when they can. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The previous report's recorded basis, as read back from JSON.
        [Parameter(Mandatory)] [AllowNull()] $Prior,
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$Current
    )
    if ($null -eq $Prior) { return 'it records no incremental data' }
    foreach ($name in $Current.Keys) {
        $was = $Prior.$name
        if ("$was" -cne "$($Current[$name])") { return "its $name was '$was' and is '$($Current[$name])' now" }
    }
    return ''
}

function Get-PSMutationIncrementalKey {
    # The key of one mutate file: SHA256 over "path=hash" for the file, its covering tests and its
    # suite's other executed files, each once, in ordinal order. A file that is not there hashes as
    # 'missing', so deleting a helper changes the key rather than dropping out of it. Paths are the
    # repo-relative ones the report uses.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Path,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $lines = foreach ($p in @($Path | Sort-Object -Unique -CaseSensitive)) {
        $full = Join-Path $SandboxRoot $p
        $hash = [System.IO.File]::Exists($full) ? (Get-PSMutationSourceHash -Path $full) : 'missing'
        "$p=$hash"
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes((@($lines) -join "`n"))
        return [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Test-PSMutationScriptName {
    # Whether a file with this name is a script, whose use by a suite can be measured. The use of any other
    # file cannot. Pure.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name)
    return $Name -match '\.psm?1$'
}

function Select-PSMutationUnshownFile {
    # Those of these other files whose use by a suite nothing shows, so a change in one counts for every suite:
    #   * one that is no script;
    #   * a script beside or below the tests, other than a test file, in which no suite ran a command. A test can
    #     read it as text, or only load functions from it.
    #
    # Not every script that no suite ran. A run that mutates a few files leaves most of src/ and of the test files
    # in that list, and after an edit in any of them nothing would be reused. Pure.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        # { file; hash } rows.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Row,
        # The files that the suites ran, repo-relative.
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Ran,
        # The test files of the run, repo-relative.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$TestFile
    )
    $known = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Ran))
    # Without capitals, because the config may spell a folder otherwise on Windows.
    $folders = @($TestFile -replace '[^/]*$')
    $unshown = foreach ($r in $Row) {
        $name = $r.file
        if (-not (Test-PSMutationScriptName -Name $name)) { $r; continue }
        if ($known.Contains($name) -or $name -like '*.Tests.ps1') { continue }
        if ($folders.Where({ $name.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) }, 'First').Count -gt 0) { $r }
    }
    return , @($unshown)
}

function Get-PSMutationIncrementalSource {
    # Every script a covering suite can depend on, repo-relative and sorted: the mutated files and the
    # project's other ones, less what the tests removed from the sandbox since that list was made.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        # From Get-PSMutationOtherFileHash.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$OtherFiles,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $found = @(
        foreach ($f in $Mutate) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot }
        foreach ($f in $OtherFiles) { if (Test-PSMutationScriptName -Name $f.file) { $f.file } }
    )
    return [string[]]@($found | Where-Object { [System.IO.File]::Exists((Join-Path $SandboxRoot $_)) } | Sort-Object -CaseSensitive)
}

function Get-PSMutationUnseenSource {
    # Those of these source files whose use by a suite Pester does not show, so each counts as a dependency
    # of every suite. A change to one then runs mutants that did not need it, and never reuses a verdict
    # that no longer holds.
    #   * A hidden file, on Linux and macOS one whose name starts with a dot: Pester measures none.
    #   * One that defines a class or enum: a value of an enum, a base class or an attribute is no command.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        # Repo-relative.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Source,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $unseen = foreach ($s in $Source) {
        $full = Join-Path $SandboxRoot $s
        if (([System.IO.File]::GetAttributes($full) -band [System.IO.FileAttributes]::Hidden) -or
            (Test-PSMutationTypeDefinition -Path $full)) { $s }
    }
    return [string[]]@($unseen)
}

function Get-PSMutationSuiteDependency {
    <#
    .SYNOPSIS
        The source files one covering suite executed, repo-relative and sorted: what its mutate
        files' keys are built from.
    .DESCRIPTION
        One Pester run of the suite, unmutated, with coverage over every candidate source file. A
        file counts once any command in it ran. Breakpoints, as the baseline uses, for the reason it
        gives: the profiler tracer fails a test that touches a class. The suite's own test files are
        left out -- each key names them anyway.

        In a worker process, as the baseline runs. In this process a class of an earlier run can answer
        for the one in this sandbox, and a variable the tests do not define can be one of this module's.
        Either way the suite seems to run other files, and a file missing from the key leaves an old
        verdict standing when it changes.

        THROWS when the measurement cannot be trusted (#305): Pester returned nothing, threw, or the
        suite did not pass. An error a passing test provokes is not one of those. Each of those is a
        run that may have executed less than the suite does, and a dependency list short of a file is
        a key that later calls a changed verdict unchanged.

        What Pester writes, and the $LASTEXITCODE it sets, stay in that process. Either would fail a
        pwsh step on GitHub whose run had scored fine, for a measurement that only decides what the
        NEXT run may reuse.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Suite,
        # Repo-relative.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Source,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    if ($Source.Count -eq 0) { return [string[]]@() }
    $names = @(foreach ($s in $Suite) { ConvertFrom-PSMutationSandboxPath -Path $s -SandboxRoot $SandboxRoot }) -join ', '
    $ran = try {
        Get-PSMutationExecutedFile -TestPath $Suite -Source ([string[]]@(foreach ($s in $Source) { Join-Path $SandboxRoot $s })) -SandboxRoot $SandboxRoot
    }
    catch { throw "could not measure what $names runs: $($_.Exception.GetBaseException().Message)" }
    return [string[]]@(@(foreach ($f in $ran) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot }) | Sort-Object -Unique -CaseSensitive)
}

function Read-PSMutationIncrementalPrior {
    # The previous report's incremental data, as lookups: Files (path -> { key; dependsOn }) and
    # Rows ("path|id" -> row). Reason says why there is nothing to reuse; empty when there is.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ReportPath,
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$Basis,
        # Every script there is now that is not a mapped test file, repo-relative.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Source,
        # From Get-PSMutationOtherFileHash.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$OtherFiles,
        # The test files of this run, repo-relative.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$TestFile
    )
    $none = { param($Why) [pscustomobject]@{ Files = @{}; Rows = @{}; Reason = $Why } }
    if (-not [System.IO.File]::Exists($ReportPath)) { return & $none 'there is no previous report there' }
    $doc = Get-Content -LiteralPath $ReportPath -Raw | ConvertFrom-Json
    # A partial, recheck or scoped report is not a measurement of every mutant, and a report whose
    # rows were decided under another basis may not answer for this run.
    if ($doc.mode) { return & $none "that report is a '$($doc.mode)' run, not a full one" }
    $fault = Get-PSMutationIncrementalBasisFault -Prior $doc.incremental.basis -Current $Basis
    if ($fault) { return & $none $fault }
    # A development build has the version of the release it became, so the basis cannot tell them apart.
    $fault = Get-PSMutationSingleRunFault -Report $doc
    if ($fault) { return & $none $fault }
    $fault = Get-PSMutationNewSourceFault -Prior (@($doc.otherFiles.file) + @($doc.sourceHashes.PSObject.Properties.Name)) -Source $Source
    if ($fault) { return & $none $fault }
    # What no suite's list can name counts for all of them. Both lists by what that run measured.
    $ran = [string[]]@(foreach ($p in $doc.incremental.files.PSObject.Properties) { $p.Value.dependsOn })
    $was = Select-PSMutationUnshownFile -Row $doc.otherFiles -Ran $ran -TestFile $TestFile
    $now = Select-PSMutationUnshownFile -Row $OtherFiles -Ran $ran -TestFile $TestFile
    $fault = Get-PSMutationOtherFileFault -Prior $was -Current $now -CurrentTests @{}
    if ($fault.Count -gt 0) { return & $none ($fault -join '; ') }
    $files = @{}
    foreach ($p in $doc.incremental.files.PSObject.Properties) { $files[$p.Name] = $p.Value }
    $rows = @{}
    foreach ($m in @($doc.mutants)) { $rows["$($m.File)|$($m.Id)"] = $m }
    return [pscustomobject]@{ Files = $files; Rows = $rows; Reason = '' }
}

function Get-PSMutationNewSourceFault {
    # Why a script that is new since the previous report stops it from being reused; empty without one. Pure.
    #
    # Every suite, because which one loads a file that it finds by itself, in a folder, cannot be told from
    # the lists. One that is gone needs nothing here: a suite that ran something in it has it in its list.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The names that report recorded. A report without them makes every script new.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [AllowEmptyString()] [string[]]$Prior,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Source
    )
    # Exactly, because names that differ only in capitals are two files on Linux.
    $known = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Prior))
    $new = [string[]]@(foreach ($s in $Source) { if (-not $known.Contains($s)) { $s } })
    if ($new.Count -eq 0) { return '' }
    return "these scripts are new, and a test can load a file without naming it: $(Join-PSMutationCappedList -Item $new)"
}

function Select-PSMutationReusedRow {
    # The previous rows for one file's candidates, marked Reused -- or $null when any candidate has
    # no previous row describing the same mutant, and the file then runs in full. Pure. A candidate
    # set that changed with the key unchanged means the CONFIG changed -- operators, ignoreCalls,
    # coverage -- and the ids no longer name the same mutants; one mismatch is enough to say so.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [hashtable]$Rows
    )
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $Candidates) {
        $row = $Rows["$File|$($c.Id)"]
        if ($null -eq $row -or $row.Description -cne $c.Description -or $row.Line -ne $c.Line -or $row.Operator -cne $c.Operator) { return $null }
        $copy = $row.PSObject.Copy()
        $copy | Add-Member -NotePropertyName Reused -NotePropertyValue $true -Force
        $out.Add($copy)
    }
    return , $out.ToArray()
}

function Get-PSMutationIncrementalState {
    <#
    .SYNOPSIS
        What an incremental run reuses, what it evaluates, what it records, and what it says --
        the same shape whether or not the run is incremental, so the caller needs no branch.
    .DESCRIPTION
        For each mutate file: its key from the previous report's recorded dependencies, re-hashed
        now. A file whose key matches, and whose every candidate matches a previous row, reuses
        those rows. Every other file is evaluated, and its suite's dependencies are measured so its
        key can be recorded for the next run.
    #>
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$Incremental,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$Plan,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        # The project's other files, from Get-PSMutationOtherFileHash.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$OtherFiles,
        [Parameter(Mandatory)] [string]$ReportPath,
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary]$Basis
    )
    if (-not $Incremental) {
        return [pscustomobject]@{ Candidates = $Candidates; Reused = @(); Record = $null; Lines = @() }
    }
    $source = Get-PSMutationIncrementalSource -Mutate $Plan.Mutate -OtherFiles $OtherFiles -SandboxRoot $SandboxRoot
    $prior = Read-PSMutationIncrementalPrior -ReportPath $ReportPath -Basis $Basis -Source $source -OtherFiles $OtherFiles `
        -TestFile ([string[]]@(foreach ($f in $Plan.TestFiles) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot }))
    $unseen = Get-PSMutationUnseenSource -Source $source -SandboxRoot $SandboxRoot
    $files = [ordered]@{}
    $reused = [System.Collections.Generic.List[object]]::new()
    $evaluate = [System.Collections.Generic.List[object]]::new()
    # Covering suite -> the files it executed, so a suite several files share is measured once.
    $measured = @{}
    $reusedFiles = 0
    foreach ($f in $Plan.Mutate) {
        $rel = ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot
        $mine = @($Candidates | Where-Object { $_.File -eq $f })
        $hit = Get-PSMutationIncrementalReuse -File $f -Candidates $mine -Plan $Plan -SandboxRoot $SandboxRoot -Prior $prior
        if ($hit) {
            foreach ($r in $hit.Rows) { $reused.Add($r) }
            $files[$rel] = $hit.Entry
            $reusedFiles++
            continue
        }
        foreach ($c in $mine) { $evaluate.Add($c) }
        # No entry at all for a file whose suite could not be measured: with no key recorded, the
        # next run has nothing to match and evaluates it, which is the safe answer.
        $entry = Get-PSMutationIncrementalEntry -File $f -Plan $Plan -SandboxRoot $SandboxRoot -Source $source -Unseen @($unseen) -Measured $measured
        if ($entry) { $files[$rel] = $entry }
    }
    # A mutant starts in a process that measured nothing.
    Close-PSMutationWarmRunspace -WorkerId 0
    return [pscustomobject]@{
        Candidates = $evaluate.ToArray(); Reused = $reused.ToArray()
        Record     = [ordered]@{ basis = $Basis; files = $files }
        Lines      = @(@(Get-PSMutationIncrementalLine -ReportPath $ReportPath -Reason $prior.Reason `
                    -Reused $reused.Count -ReusedFiles $reusedFiles -Evaluate $evaluate.Count) +
            @(Get-PSMutationUnmeasuredLine -Measured $measured))
    }
}

function Get-PSMutationUnmeasuredLine {
    # One warning per covering suite whose dependencies could not be measured (#305), sorted so two
    # runs print them alike. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable]$Measured)
    # No `if ($m.Fault)`: a measured suite's Fault is $null, and Sort-Object passes no $null on, so
    # the guard was a branch nothing could tell from its absence. The test keeps a measured suite
    # beside the failed ones to pin exactly that.
    $faults = foreach ($m in $Measured.Values) { $m.Fault }
    foreach ($f in @($faults | Sort-Object -Unique)) {
        New-PSMutationLine -Role 'Warn' -Text "  INCREMENTAL: $f. The files it covers get no key, so the next run evaluates them in full."
    }
}

function Get-PSMutationCoveringSuitePath {
    # One mutate file's covering tests: Suite as the plan names them, and Relative each test file,
    # repo-relative, also those of a folder.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$File, [Parameter(Mandatory)] [hashtable]$Plan, [Parameter(Mandatory)] [string]$SandboxRoot)
    # Assigned, not wrapped in @(): the suite comes back comma-protected, and @() around the call
    # nested it, so the [string[]] cast joined a two-file suite into ONE path with a space in it.
    # Dependency measurement then failed on a path that does not exist, and the sandbox's own
    # random name ended up inside the key -- so a file mapped to two test files was never reused.
    $suite = Get-PSMutationCoveringSuite -File $File -TestsByFile $Plan.TestsByFile -AllTests $Plan.AllTests
    return [pscustomobject]@{
        Suite = $suite
        Relative = [string[]]@(foreach ($t in $suite) {
                foreach ($f in $Plan.FilesByTest[$t]) { ConvertFrom-PSMutationSandboxPath -Path $f -SandboxRoot $SandboxRoot }
            })
    }
}

function Get-PSMutationIncrementalReuse {
    # One mutate file's previous rows and record, when its key -- re-hashed now from the files the
    # previous report recorded -- is unchanged and every candidate matches a row; $null otherwise.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [hashtable]$Plan,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] $Prior
    )
    $rel = ConvertFrom-PSMutationSandboxPath -Path $File -SandboxRoot $SandboxRoot
    # No guard for a file the previous report never keyed: its key is then compared with $null,
    # which no hash equals, and the self-mutation gate showed a guard here changed nothing.
    $was = $Prior.Files[$rel]
    # Filtered: an empty list read back from JSON can be $null, and @($null) is one path.
    $deps = [string[]]@($was.dependsOn | Where-Object { $_ })
    $suite = Get-PSMutationCoveringSuitePath -File $File -Plan $Plan -SandboxRoot $SandboxRoot
    if ((Get-PSMutationIncrementalKey -Path (@($rel) + $suite.Relative + $deps) -SandboxRoot $SandboxRoot) -ne $was.key) { return $null }
    $rows = Select-PSMutationReusedRow -Candidates $Candidates -File $rel -Rows $Prior.Rows
    if ($null -eq $rows) { return $null }
    return [pscustomobject]@{ Rows = $rows; Entry = [ordered]@{ key = $was.key; dependsOn = $deps } }
}

function Get-PSMutationIncrementalEntry {
    # The record of one mutate file this run evaluates: its key over what its covering suite
    # executes now, measured once per suite into -Measured, and those files. A file is not its own
    # dependency -- the key names it already.
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [hashtable]$Plan,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Source,
        # The sources every suite depends on, from Get-PSMutationUnseenSource.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Unseen,
        [Parameter(Mandatory)] [hashtable]$Measured
    )
    $rel = ConvertFrom-PSMutationSandboxPath -Path $File -SandboxRoot $SandboxRoot
    $suite = Get-PSMutationCoveringSuitePath -File $File -Plan $Plan -SandboxRoot $SandboxRoot
    $suiteKey = $suite.Suite -join "`n"
    if (-not $Measured.ContainsKey($suiteKey)) {
        # Caught here, not in the measurement: it is this function that decides what an
        # unmeasured suite means, and the answer is no key -- the next run evaluates the file.
        try { $Measured[$suiteKey] = @{ Files = @(Get-PSMutationSuiteDependency -Suite $suite.Suite -Source $Source -SandboxRoot $SandboxRoot) } }
        catch { $Measured[$suiteKey] = @{ Fault = $_.Exception.Message } }
    }
    if ($Measured[$suiteKey].Fault) { return $null }
    $deps = [string[]]@(@($Measured[$suiteKey].Files) + $Unseen | Sort-Object -Unique -CaseSensitive | Where-Object { $_ -cne $rel })
    return [ordered]@{ key = (Get-PSMutationIncrementalKey -Path (@($rel) + $suite.Relative + $deps) -SandboxRoot $SandboxRoot); dependsOn = $deps }
}

function Get-PSMutationIncrementalLine {
    # What an incremental run says before it starts. Pure.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ReportPath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Reason,
        [Parameter(Mandatory)] [int]$Reused,
        [Parameter(Mandatory)] [int]$ReusedFiles,
        [Parameter(Mandatory)] [int]$Evaluate
    )
    $from = Split-Path $ReportPath -Leaf
    if ($Reason) {
        return New-PSMutationLine -Role 'Muted' -Text ("  INCREMENTAL: nothing reused from {0}, because {1}. Evaluating all {2} mutant(s), and recording what the next run needs." -f $from, $Reason, $Evaluate)
    }
    return New-PSMutationLine -Role 'Muted' -Text ("  INCREMENTAL from {0}: {1} verdict(s) reused from {2} unchanged file(s), not re-run; {3} mutant(s) to evaluate." -f $from, $Reused, $ReusedFiles, $Evaluate)
}

function Join-PSMutationIncrementalRow {
    # The reused rows and this run's rows together, in candidate order -- the order one run over
    # everything would have recorded them in. Pure. With nothing reused, the rows as they came.
    [OutputType([object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Candidates,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Reused,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Results,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    if ($Reused.Count -eq 0) { return , $Results }
    $byKey = @{}
    foreach ($r in @($Reused) + @($Results)) { $byKey["$($r.File)|$($r.Id)"] = $r }
    $out = foreach ($c in $Candidates) { $byKey["$(ConvertFrom-PSMutationSandboxPath -Path $c.File -SandboxRoot $SandboxRoot)|$($c.Id)"] }
    return , @($out)
}
