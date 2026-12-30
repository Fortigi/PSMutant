<#
.SYNOPSIS
    Config resolution for the mutation run: the "what did the user ask for, and what
    do we do when they didn't say" decisions.

.DESCRIPTION
    A config object in, a value out: pure, no side effects, nothing to sandbox.

    Every documented default is resolved here, so this is the one place to read for
    "what happens if the config omits this" -- the operator set excepted, which resolves
    in PSMutation.Operators.ps1 beside the vocabulary it names.
#>

# Default subtrees copied into the sandbox when the config does not name any. A neutral
# module convention; a consuming repo overrides it with `sandboxSubtrees`.
#
# The sandbox takes -Subtrees as a mandatory parameter rather than defaulting: it is
# mechanism, and holds no opinion about a repo's layout.
$script:PSMutationDefaultSubtrees = @('src', 'tests')

# Where the report goes when the config does not say. Documented optional and, until this
# existed, mandatory in practice: `Join-Path $root $null` returns the root itself, so an
# omitted key produced "unable to clear content ... because it is a directory" from the
# report writer -- after the whole run had already been done.
$script:PSMutationDefaultReportPath = 'reports/ps-mutation.json'

# The config format has ONE definition: schemas/v1/config.schema.json, which also ships to
# consumers. The key names, the threshold sub-keys and the type of every value are read
# from it rather than restated here -- a second copy in PowerShell would be a second place
# to edit when a key is added, and the copy that was forgotten is the one that decides.
#
# Cached because it is read once per run and parsing it per call would be pointless work.
$script:PSMutationConfigSchema = $null

function Get-PSMutationConfigSchemaPath {
    # Where the shipped schema lives, relative to this file: src/ and schemas/ are siblings
    # in the repo and in the published package alike.
    #
    # The version is in the PATH, not in the URL's git ref. A `$schema` URL pointing at a
    # branch means the document a consumer validates against changes under them the day a
    # v2 lands; a versioned directory means v2 is a NEW file and every existing pointer
    # keeps resolving to the format it was written for. A v2 goes in schemas/v2/ beside
    # this one rather than replacing it.
    [OutputType([string])]
    [CmdletBinding()]
    param()
    return (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'schemas' -AdditionalChildPath 'v1', 'config.schema.json')
}

function Get-PSMutationConfigSchema {
    <#
    .SYNOPSIS
        The config schema, as raw text.

    .DESCRIPTION
        Throws a message naming the missing path rather than skipping validation. A
        validator that quietly does nothing when its schema is absent is the failure this
        project is organised around: every config would pass, including the ones that empty
        the per-mutant timeout and score every mutant as killed.

        The package smoke test asserts the schema ships, so this should only ever fire for
        a partially copied module.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param()
    if ($null -eq $script:PSMutationConfigSchema) {
        $path = Get-PSMutationConfigSchemaPath
        if (-not (Test-Path $path)) {
            throw "The PSMutant config schema is missing from this installation: $path. The module cannot validate a config without it."
        }
        $script:PSMutationConfigSchema = Get-Content $path -Raw
    }
    return $script:PSMutationConfigSchema
}

function Get-PSMutationConfigKey {
    # Every key the config understands, from the schema. A key the schema does not describe
    # resolves to $null and weakens the run in silence: `thresholds.brake` leaves the break
    # gate unable to fail, and `mutat` for `mutate` surfaces as a denied path inside the
    # sandbox, in a message mentioning neither the config nor the key.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([string]$Section = 'config')
    $schema = Get-PSMutationConfigSchema | ConvertFrom-Json
    $node = $Section -eq 'thresholds' ? $schema.properties.thresholds : $schema
    return [string[]]@($node.properties.PSObject.Properties.Name)
}

function Get-PSMutationEditDistance {
    # Levenshtein distance between two strings.
    #
    # Exists only so a rejected key can say "did you mean 'break'?" rather than leaving the
    # reader to diff two lists by eye. The three typos this has to reach are a transposition
    # (brake/break, distance 2), a dropped letter (mutat/mutate, 1) and a wrong letter (1).
    [OutputType([int])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$From,
          [Parameter(Mandatory)] [AllowEmptyString()] [string]$To)
    $n = $From.Length
    $m = $To.Length
    # No empty-string guard, deliberately. The obvious `if ($n -eq 0) { return $m }` pair
    # reads like a necessary base case and is not one: with either length zero the loop
    # below simply does not run and the seeded row already holds the answer. Verified by
    # deleting both and re-running the table in Config.Tests.ps1 -- identical. They would
    # also have been two mutants nothing could ever kill.
    #
    # Two rows rather than a full matrix: only the previous row is ever read.
    $prev = [int[]](0..$m)
    # Sized from $prev rather than as ($m + 1). Same length, but written as a literal it is
    # a mutant nothing can kill: the row is a buffer, so an oversized one computes exactly
    # the same distances. Deriving the length removes the mutant instead of excusing it.
    $curr = [int[]]::new($prev.Length)
    for ($i = 1; $i -le $n; $i++) {
        $curr[0] = $i
        for ($j = 1; $j -le $m; $j++) {
            $cost = $From[$i - 1] -eq $To[$j - 1] ? 0 : 1
            $curr[$j] = [math]::Min([math]::Min($prev[$j] + 1, $curr[$j - 1] + 1), $prev[$j - 1] + $cost)
        }
        $prev = $curr.Clone()
    }
    return [int]$prev[$m]
}

function Get-PSMutationNearestName {
    # The valid name closest to a misspelling, or $null when nothing is close enough.
    #
    # Two edits is the cutoff because that is what a transposition costs; beyond it a
    # "did you mean" is a guess, and a wrong guess sends the reader off to change a key
    # that was never the problem.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name,
          [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Candidates)
    $best = $null
    $bestDistance = 3
    foreach ($c in $Candidates) {
        $d = Get-PSMutationEditDistance -From $Name.ToLowerInvariant() -To $c.ToLowerInvariant()
        if ($d -lt $bestDistance) {
            $bestDistance = $d
            $best = $c
        }
    }
    return $best
}

function Get-PSMutationUnknownKeyMessage {
    # The complaint about one unrecognised key, or $null when it is recognised.
    #
    # Returns the reason rather than throwing so the caller decides how to report, and so
    # the decision itself is a value a test can compare.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name,
          [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Known,
          [Parameter(Mandatory)] [string]$Where)
    # JSON has no comments; `_`-prefixed keys are how every config here explains itself.
    # `$schema` is exempt for a different reason: it points at the published config
    # schema, which is the format's definition. Rejecting the key would mean a config
    # cannot name the very schema it is written against.
    if ($Name.StartsWith('_') -or $Name -eq '$schema') { return $null }
    if ($Known -contains $Name) { return $null }
    # Named, because the list of valid keys does not say that this one was valid, nor what to do.
    if ($Name -eq 'killersFirst') {
        return "The $Where key 'killersFirst' no longer exists: it could count a surviving mutant as killed. Remove it. Every mutant now runs against its whole test files."
    }
    $near = Get-PSMutationNearestName -Name $Name -Candidates $Known
    $hint = $near ? " Did you mean '$near'?" : ''
    return "Unknown $Where key '$Name'.$hint Valid keys: $(($Known | Sort-Object) -join ', ')."
}

function Get-PSMutationNameFault {
    # The first complaint about an unrecognised NAME anywhere in a config, or $null.
    #
    # Keys, threshold sub-keys and operator names are one question asked three times, so
    # they answer in one place: a caller that checked two of the three would leave a whole
    # class of typo silently accepted, which is the failure this checking exists to stop.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg)
    foreach ($prop in $Cfg.PSObject.Properties) {
        $why = Get-PSMutationUnknownKeyMessage -Name $prop.Name -Known (Get-PSMutationConfigKey) -Where 'config'
        if ($why) { return $why }
    }
    foreach ($prop in $Cfg.thresholds.PSObject.Properties) {
        $why = Get-PSMutationUnknownKeyMessage -Name $prop.Name -Known (Get-PSMutationConfigKey -Section 'thresholds') -Where 'thresholds'
        if ($why) { return $why }
    }
    foreach ($op in @($Cfg.operators)) {
        if ($null -eq $op) { continue }
        $why = Get-PSMutationUnknownKeyMessage -Name $op -Known (Get-PSMutationKnownOperator) -Where 'operators'
        if ($why) { return $why }
    }
    return $null
}

function Get-PSMutationConfigTypeFault {
    <#
    .SYNOPSIS
        Why a config does not match the schema, or $null when it does.

    .DESCRIPTION
        The schema decides. Both of PowerShell's coercions fail OPEN -- a string where a
        number belongs makes the timeout arithmetic yield nothing, and any non-empty string
        is $true -- so an unchecked type does not error, it produces a confident wrong
        answer. The timeout is the worst of them: an expiry is scored as a KILL, so the run
        reports a number it never measured.

        The config is re-serialised because Test-Json validates TEXT while the caller holds
        an object. -Depth 10 against a format that nests three deep, so nothing is quietly
        truncated into validity.

    .PARAMETER Cfg
        The parsed config.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg)
    $schema = Get-PSMutationConfigSchema
    # The faults are found HERE, by a walk over the schema's own keywords (#289). Test-Json's
    # messages differ by PowerShell version: 7.6.7 writes none for a fault inside a nested object
    # or a list -- measured, a string in thresholds.break was refused with nothing after the colon,
    # and beside a missing key it was not mentioned at all. The walk says what 7.5 said, on every
    # version. PSComplexity checks its config the same way, for the same reason.
    $faults = @(Get-PSMutationSchemaFault -Value $Cfg -Schema ($schema | ConvertFrom-Json) -Pointer '')
    # Test-Json still has a vote, so a rule the walk does not model is refused rather than missed;
    # tests/Config.Tests.ps1 holds the two to the same verdicts.
    $json = $Cfg | ConvertTo-Json -Depth 10
    $ok = Test-Json -Json $json -Schema $schema -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if ($ok -and $faults.Count -eq 0) { return $null }
    # Its own words only when the walk found nothing to say, and every violation either way: the
    # first is not reliably the one the reader caused.
    if ($faults.Count -eq 0) {
        $faults = @($schemaErrors | ForEach-Object { $_.Exception.Message -replace '^The JSON is not valid with the schema: ', '' })
    }
    return "The config does not match the PSMutant config schema: $($faults -join '; ')"
}

function Get-PSMutationJsonType {
    # The JSON type of one value as ConvertFrom-Json produced it, named as a schema names it. Pure.
    # A whole number is 'integer' however it is held -- JSON's 2.0 is one, as Test-Json agrees --
    # and a date-shaped string, which ConvertFrom-Json turns into a [datetime], is a string.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowNull()] $Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string] -or $Value -is [datetime]) { return 'string' }
    if ($Value -is [bool]) { return 'boolean' }
    if ($Value -is [System.Collections.IList]) { return 'array' }
    if ($Value -is [System.Management.Automation.PSCustomObject]) { return 'object' }
    return ([math]::Truncate([double]$Value) -eq [double]$Value) ? 'integer' : 'number'
}

function Get-PSMutationSchemaPointer {
    # A JSON pointer one step deeper: '~' and '/' in a key escaped as ~0 and ~1. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Pointer, [Parameter(Mandatory)] [string]$Step)
    return "$Pointer/$($Step.Replace('~', '~0').Replace('/', '~1'))"
}

function Get-PSMutationSchemaValueFault {
    # The faults of one value against the keywords that judge a value of its own type: enum,
    # minLength, minimum and exclusiveMinimum. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] $Value,
        [Parameter(Mandatory)] $Schema,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Pointer,
        [Parameter(Mandatory)] [string]$Type
    )
    if ($Schema.PSObject.Properties['enum'] -and -not (@($Schema.enum) -ccontains $Value)) {
        "Value should match one of the values specified by the enum at '$Pointer'"
    }
    if ($Type -eq 'string' -and $Schema.PSObject.Properties['minLength'] -and "$Value".Length -lt $Schema.minLength) {
        "Value should be at least $($Schema.minLength) characters at '$Pointer'"
    }
    if ($Type -notin 'integer', 'number') { return }
    if ($Schema.PSObject.Properties['minimum'] -and $Value -lt $Schema.minimum) { "$Value should be at least $($Schema.minimum) at '$Pointer'" }
    if ($Schema.PSObject.Properties['exclusiveMinimum'] -and $Value -le $Schema.exclusiveMinimum) { "$Value should be greater than $($Schema.exclusiveMinimum) at '$Pointer'" }
}

function Get-PSMutationSchemaKeyRule {
    # The schema one key of an object is judged by: its own, else the first pattern it matches,
    # else additionalProperties -- which may be a schema, a boolean, or absent. Pure. Matched
    # case-SENSITIVELY, as JSON keys are: an indexer into PSObject.Properties ignores case, and would
    # judge 'Mutate' by mutate's rule where the schema calls it unknown.
    [OutputType([object])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Schema, [Parameter(Mandatory)] [string]$Name)
    # PSMutant-Equivalent: 0 -> (-1): JSON property names are unique and -ceq is exact, so at most one property matches and its first and last are the same one.
    $own = @($Schema.properties.PSObject.Properties | Where-Object { $_.Name -ceq $Name })[0]
    if ($own) { return $own.Value }
    $pattern = @($Schema.patternProperties.PSObject.Properties | Where-Object { $Name -cmatch $_.Name })[0]
    if ($pattern) { return $pattern.Value }
    return $Schema.additionalProperties
}

function Get-PSMutationSchemaObjectFault {
    # The faults of one object: the required keys it lacks, then each of its keys in order --
    # judged by its own schema, a matching pattern's, or additionalProperties. Pure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Value,
        [Parameter(Mandatory)] $Schema,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Pointer
    )
    $names = @($Value.PSObject.Properties.Name)
    $missing = @(@($Schema.required) | Where-Object { $_ -and $names -cnotcontains $_ })
    if ($missing.Count -gt 0) {
        $list = @(foreach ($m in $missing) { '"' + $m + '"' }) -join ','
        "Required properties [$list] are not present at '$Pointer'"
    }
    foreach ($p in $Value.PSObject.Properties) {
        $at = Get-PSMutationSchemaPointer -Pointer $Pointer -Step $p.Name
        $rule = Get-PSMutationSchemaKeyRule -Schema $Schema -Name $p.Name
        if ($rule -is [bool]) {
            if (-not $rule) { "All values fail against the false schema at '$at'" }
            continue
        }
        if ($null -ne $rule) { Get-PSMutationSchemaFault -Value $p.Value -Schema $rule -Pointer $at }
    }
}

function Get-PSMutationSchemaFault {
    <#
    .SYNOPSIS
        Every way one value breaks one schema, worded as Test-Json words it on PowerShell 7.5. Pure.
    .DESCRIPTION
        Only the keywords the config schema uses: type, enum, minLength, minimum, exclusiveMinimum,
        items, minItems, required, properties, patternProperties and additionalProperties. A value
        of the wrong type is judged no further, as Test-Json does not judge it.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] $Value,
        [Parameter(Mandatory)] $Schema,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Pointer
    )
    $type = Get-PSMutationJsonType -Value $Value
    if ($Schema.PSObject.Properties['type']) {
        $allowed = @($Schema.type)
        if ($allowed -notcontains $type -and -not ($type -eq 'integer' -and $allowed -contains 'number')) {
            return "Value is `"$type`" but should be `"$($allowed -join ', ')`" at '$Pointer'"
        }
    }
    Get-PSMutationSchemaValueFault -Value $Value -Schema $Schema -Pointer $Pointer -Type $type
    if ($type -eq 'object') { Get-PSMutationSchemaObjectFault -Value $Value -Schema $Schema -Pointer $Pointer }
    if ($type -ne 'array') { return }
    if ($Schema.PSObject.Properties['minItems'] -and $Value.Count -lt $Schema.minItems) {
        "Value should have at least $($Schema.minItems) items at '$Pointer'"
    }
    if ($Schema.PSObject.Properties['items']) {
        for ($i = 0; $i -lt $Value.Count; $i++) { Get-PSMutationSchemaFault -Value $Value[$i] -Schema $Schema.items -Pointer "$Pointer/$i" }
    }
}

function Assert-PSMutationConfig {
    # Refuse a config that asks for something this module does not understand.
    #
    # An error rather than a warning, deliberately: a warning in a CI log is
    # indistinguishable from silence, and every failure here makes the gate WEAKER while
    # the run stays green -- the exact class of silent wrong answer this tool exists to
    # find in other people's code.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg)
    # The ORDER is the message quality. Each check below can also be reached by the schema,
    # which is deliberate -- the schema is what consumers validate against -- but the schema
    # answers in JSON-pointer terms, and these three answer in terms of what to go and do.
    #
    # 1. A misspelled key, reported as a misspelling with the nearest valid name. The schema
    #    would call it "property not allowed", which does not say `break` when you wrote
    #    `brake`.
    $why = Get-PSMutationNameFault -Cfg $Cfg
    if ($why) { throw $why }

    # 2. Missing or empty `mutate` / `tests`, reported as what the key is FOR. The schema's
    #    "required properties are not present" is true and teaches nothing.
    #
    #    Before the type check, because these are about the value being absent or empty
    #    rather than the wrong kind. An object in `mutate` still reaches the schema and is
    #    named as a type error, which is the better answer for that case.
    if (@($Cfg.mutate).Where({ $_ }).Count -eq 0) {
        throw "Config must set 'mutate' to a non-empty list of files to mutate."
    }
    # .Where({ $_ }) rather than a bare .Count: with no `tests` key at all, .PSObject
    # yields $null and @($null) is an array of ONE, so a plain count reads a missing map
    # as a populated one.
    #
    #    An empty map is enough under testsByConvention (#265), which fills it in by name.
    if (@($Cfg.tests.PSObject.Properties).Where({ $_ }).Count -eq 0 -and -not [bool]$Cfg.testsByConvention) {
        throw "Config must set 'tests' to a map of mutate file -> the test file(s) covering it, or {} with testsByConvention."
    }

    # 3. Everything about shape and type, decided by the schema alone.
    $why = Get-PSMutationConfigTypeFault -Cfg $Cfg
    if ($why) { throw $why }
}

function Get-PSMutationCoveredLinesOnly {
    # Whether to mutate only the lines the baseline actually executed.
    #
    # Defaults to TRUE, which is what the README promises and what every example sets.
    #
    # Resolved rather than cast at the call site, because `[bool]$null` is $false: an
    # omitted key would silently mean "mutate uncovered lines too", and every mutant on an
    # uncovered line is a guaranteed survivor. That reports a materially worse score than
    # the tool is designed to give, and measures coverage rather than test quality, which
    # is a separate gate.
    [OutputType([bool])]
    [CmdletBinding()]
    param($Cfg)
    if ($null -eq $Cfg.coveredLinesOnly) { return $true }
    return [bool]$Cfg.coveredLinesOnly
}

# The commands whose arguments are not mutated when a config says nothing (#263): logging only.
# Their text rarely tells anyone anything about the tests. Write-Warning, Write-Error and throw are
# NOT here: tests assert those messages, so their mutants are signal.
$script:PSMutationDefaultIgnoreCalls = @('Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Host', 'Write-Progress')

function Get-PSMutationIgnoreCall {
    # The commands whose arguments this run does not mutate: the config's list, or the logging
    # commands when it sets none. An empty list is an answer, not an absence -- `[]` mutates inside
    # every call -- which is why this tests for $null rather than for truth, unlike operators.
    #
    # Comma-wrapped so the empty list survives the return; both types declared for that wrap.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param($Cfg)
    if ($null -eq $Cfg.ignoreCalls) { return , [string[]]$script:PSMutationDefaultIgnoreCalls }
    return , [string[]]@($Cfg.ignoreCalls)
}

function Test-PSMutationBaselineNeeded {
    <#
    .SYNOPSIS
        Whether this run has to measure the baseline suite before it can answer.
    .DESCRIPTION
        An ordinary run always does: it needs a green suite to mutate against and a duration to
        size the per-mutant timeout from.

        -ListOnly evaluates nothing, so the only reason left to pay for a suite run is the
        COVERAGE the `coveredLinesOnly` filter needs. With that filter off, the preview is a
        parse and costs nothing. With it on, the filter is part of what the config would
        actually mutate, and a preview that skipped it would answer a different question than
        the run does -- confidently, and low.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$ListOnly,
        [Parameter(Mandatory)] [bool]$CoveredLinesOnly
    )
    return (-not $ListOnly) -or $CoveredLinesOnly
}

function Test-PSMutationCoverageNeeded {
    <#
    .SYNOPSIS
        Whether this run's baseline has to be instrumented for coverage.
    .DESCRIPTION
        Two runs do not need it.

        A run with `coveredLinesOnly` off never reads a covered line, so the tracer is pure
        surcharge -- measured here at +24% on the baseline suite.

        A RECHECK does not need it either, and that is the less obvious half. It evaluates the
        mutants a prior report listed as survivors, matched by (File, Id) -- and ids are assigned
        over the UNFILTERED candidate set, before coverage removes anything (#59). So an
        unfiltered selection is a superset of the filtered one and the intersection is identical.
        The recheck exists to narrow the loop, so the fixed setup is exactly what dominates the
        round where the developer is iterating fastest.

        ONE answer drives both the tracer and the filter, deliberately. They must never disagree:
        coverage without the filter is the waste this closes, and the filter without coverage
        selects NOTHING -- measured, a recheck in that state evaluates zero mutants and reports
        that none of the previous survivors are still alive.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$CoveredLinesOnly,
        [Parameter(Mandatory)] [bool]$Recheck,
        # Whether this run has any file to mutate at all. A -ChangedFile run over a pull request
        # that touched only documentation has none, and there is nothing for the tracer to
        # instrument -- Pester would be handed an empty coverage target.
        #
        # Deliberately NOT on Test-PSMutationBaselineNeeded, where it was written first by
        # mistake: the green gate still matters for such a run. A red suite must fail a
        # docs-only pull request exactly as it fails any other.
        [bool]$HasMutateFile = $true
    )
    if (-not $HasMutateFile) { return $false }
    return $CoveredLinesOnly -and -not $Recheck
}

function Get-PSMutationInputFault {
    <#
    .SYNOPSIS
        The first reason this run's ARGUMENTS are refused, or empty when they are not.
    .DESCRIPTION
        Five refusals in one place, in a deliberate order, for the reason the sibling module
        sequences its scan faults together: written as separate guards at the call site they can
        only be read one at a time, and the order between them -- which is a decision -- is
        wherever somebody happened to put them.

        The order:

        1. **-SourceRoot**, because every other answer is relative to it. A root that is a file
           makes every config path resolve against a file, so reporting a mode conflict first
           would send the reader to argue about switches while the root is the actual fault.
        2. **Mode conflicts**, because they need nothing from the filesystem.
        3. **An empty -ChangedFile**, because it says the caller's diff produced nothing, which is
           only worth saying once the run is otherwise coherent.
        4. **A -ChangedFile name damaged on its way here**, before the keys of -ChangedLine, because a
           key that differs only from the damaged spelling is itself right.
        5. **-ChangedLine**, last because it is the narrowest: it refines the files of steps 3 and 4, so
           its keys are worth checking only against a list that holds some.

        Asked of `-ChangedFileBound` rather than of the value: an omitted -ChangedFile is a
        whole-tree run and an empty one is a broken pipeline, and `$null` and `@()` are
        indistinguishable once bound to `[string[]]`.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$SourceRoot,
        [Parameter(Mandatory)] [bool]$ListOnly,
        [Parameter(Mandatory)] [bool]$Recheck,
        [Parameter(Mandatory)] [bool]$UpdateBaseline,
        [Parameter(Mandatory)] [bool]$MergeIntoBaseline,
        [Parameter(Mandatory)] [bool]$Changed,
        [bool]$Resume,
        [bool]$Incremental,
        [AllowEmptyString()] [AllowEmptyCollection()] [string[]]$ChangedFile = @(),
        # The changed lines per file; $null when -ChangedLine was not given.
        [hashtable]$ChangedLine = $null
    )
    $fault = Get-PSMutationSourceRootFault -SourceRoot $SourceRoot
    if ($fault) { return $fault }
    $fault = Get-PSMutationModeFault -ListOnly $ListOnly -Recheck $Recheck `
        -UpdateBaseline $UpdateBaseline -MergeIntoBaseline $MergeIntoBaseline -Changed $Changed -Resume $Resume -Incremental $Incremental
    if ($fault) { return $fault }
    $fault = $Changed ? (Get-PSMutationChangedFileFault -ChangedFile $ChangedFile) : ''
    if ($fault) { return $fault }
    $fault = Get-PSMutationDamagedNameFault -ChangedFile $ChangedFile -SourceRoot $SourceRoot
    if ($fault) { return $fault }
    return Get-PSMutationChangedLineFault -ChangedLine $ChangedLine -Changed $Changed -ChangedFile $ChangedFile -SourceRoot $SourceRoot
}

function Get-PSMutationSourceRootFault {
    <#
    .SYNOPSIS
        The message refusing a -SourceRoot that is not a directory, or empty.
    .DESCRIPTION
        Every path in a config is resolved against this, so a -SourceRoot pointing at a FILE
        resolves each of them against a file and the run measures nothing it was asked about.

        It was already refused, but by the sandbox check several steps later, whose message names
        a temp directory the reader has never seen. That is the misdiagnosis this module exists to
        end, one layer down: the fault is real, and the message sends you to look at the wrong
        thing.

        Pipeline binding is what turns it from a typo into a likely mistake. Piping FILES binds
        -ConfigFile by value AND -SourceRoot from the same object's FullName, so
        `Get-ChildItem *.json | Invoke-PSMutation` silently points the root at the config file.
        Measured; the message below names that case because it is the one a caller will hit.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$SourceRoot)
    if (-not (Test-Path -LiteralPath $SourceRoot)) {
        return "-SourceRoot '$SourceRoot' does not exist. Every path in the config is resolved " +
            'against it, so a root that is not there measures nothing.'
    }
    if (Test-Path -LiteralPath $SourceRoot -PathType Leaf) {
        return "-SourceRoot '$SourceRoot' is a file, not a directory. Every path in the config is " +
            'resolved against it, so nothing the config names would be found. If you piped files ' +
            'in, note that a file object binds BOTH -ConfigFile and -SourceRoot -- pipe the ' +
            'directory instead, or pass -SourceRoot explicitly.'
    }
    return ''
}

function Get-PSMutationModeFault {
    <#
    .SYNOPSIS
        The message refusing a combination of switches that name two different runs, or empty.
    .DESCRIPTION
        -ListOnly evaluates no mutants, so every switch that acts on verdicts is a request it
        cannot honour. Refused rather than ignored: a caller that asked for a baseline update and
        got a preview would read the exit code as a run that updated nothing, which is the
        silence this module exists to remove.

        Named separately rather than through parameter sets. A set would report "cannot be
        resolved using the specified named parameters", which says nothing about which pair is
        the problem or why the two do not go together.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$ListOnly,
        [Parameter(Mandatory)] [bool]$Recheck,
        [Parameter(Mandatory)] [bool]$UpdateBaseline,
        [Parameter(Mandatory)] [bool]$MergeIntoBaseline,
        [bool]$Changed,
        [bool]$Resume,
        [bool]$Incremental
    )
    # -Incremental first (#255): it reads the previous FULL report and writes the next one, so a
    # run that reads another report, scopes itself or evaluates nothing is a different run.
    $reusing = Get-PSMutationConflictName -When $Incremental -Against @(
        @{ Name = '-RecheckFrom'; On = $Recheck }
        @{ Name = '-ResumeFrom'; On = $Resume }
        @{ Name = '-MergeIntoBaseline'; On = $MergeIntoBaseline }
        @{ Name = '-ChangedFile'; On = $Changed }
        @{ Name = '-ListOnly'; On = $ListOnly })
    if ($reusing) {
        return "-Incremental reuses the previous full report's verdicts and writes the next one, so it cannot be combined with $reusing. " +
            'Drop -Incremental, or the other switch.'
    }
    # -ChangedFile first, because its conflicts hold whether or not -ListOnly is present, and
    # -ListOnly WITH -ChangedFile is the one combination here that is not a conflict at all:
    # previewing what a pull request would mutate is the cheapest use either has.
    #
    # A scoped run measures part of the tree. Folding its survivors into a whole-project baseline
    # would record "no survivors" for every file the run never looked at, which is the baseline
    # quietly forgetting debt rather than the run finding none. And a scoped resume of a
    # whole-tree partial is not a thing: the partial's rows cover files this run would not touch.
    $scoped = Get-PSMutationConflictName -When $Changed -Against @(
        @{ Name = '-RecheckFrom'; On = $Recheck }
        @{ Name = '-ResumeFrom'; On = $Resume }
        @{ Name = '-UpdateBaseline'; On = $UpdateBaseline }
        @{ Name = '-MergeIntoBaseline'; On = $MergeIntoBaseline })
    if ($scoped) {
        return "-ChangedFile scopes the run to part of the tree, so it cannot be combined with $scoped. " +
            'Run the whole tree for a project-wide answer, or drop -ChangedFile.'
    }
    # -RecheckFrom and -ResumeFrom each name a PRIOR REPORT to read, and they read different
    # kinds for different purposes -- one re-runs recorded survivors, the other continues an
    # interrupted run. -MergeIntoBaseline belongs to the recheck, so it goes with it.
    $resumed = Get-PSMutationConflictName -When $Resume -Against @(
        @{ Name = '-RecheckFrom'; On = $Recheck }
        @{ Name = '-MergeIntoBaseline'; On = $MergeIntoBaseline })
    if ($resumed) {
        return "-ResumeFrom continues an interrupted run, so it cannot be combined with $resumed. " +
            'Those name a different prior report and a different kind of run.'
    }
    $with = Get-PSMutationConflictName -When $ListOnly -Against @(
        @{ Name = '-RecheckFrom'; On = $Recheck }
        @{ Name = '-ResumeFrom'; On = $Resume }
        @{ Name = '-UpdateBaseline'; On = $UpdateBaseline }
        @{ Name = '-MergeIntoBaseline'; On = $MergeIntoBaseline })
    if (-not $with) { return '' }
    return "-ListOnly evaluates no mutants, so it cannot be combined with $with. " +
        'Drop -ListOnly to run, or drop the other switch to preview the mutant set.'
}

function Get-PSMutationConflictName {
    <#
    .SYNOPSIS
        The switches that conflict with one that is present, joined for a message. Pure.
    .DESCRIPTION
        Extracted because the complexity gate said so, and it earned its keep immediately: the
        three lists below were nine `if`s and adding -ResumeFrom would have made twelve, against
        a ceiling of fifteen. As data they are one loop, and the ORDER of the message is the
        order of the array rather than whatever a hashtable enumerates -- which is why this takes
        an ordered list and not a map.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [bool]$When,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Against
    )
    if (-not $When) { return '' }
    return (@($Against | Where-Object { $_.On } | ForEach-Object { $_.Name }) -join ' or ')
}

function Get-PSMutationChangedFileFault {
    <#
    .SYNOPSIS
        The message refusing an EMPTY -ChangedFile list, or empty when there is nothing to refuse.
    .DESCRIPTION
        The one guard that earns its place, and it is about the caller's pipeline rather than
        their code. `git diff --name-only` against a ref that was never fetched prints nothing
        and exits 0. Taken at face value that is a confident pass over zero mutants -- a green
        per-PR gate that measured nothing, which is precisely the failure this module exists to
        make impossible.

        It is deliberately NOT the same situation as a list that holds files, none of which are
        in `mutate`. That is an ordinary pull request touching documentation or tests, and it
        passes and says so. Only one of the two indicates a broken pipeline, and a gate that
        conflated them would either fail every docs-only change or pass every broken one.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    # AllowEmptyString as well as AllowEmptyCollection: a shell that emitted blank lines binds
    # @('', '') here, and PowerShell's own refusal -- "Cannot bind argument because it is an
    # empty string" -- says nothing about diffs or pipelines. Binding it lets the message below
    # do the explaining, which is the whole point of this function.
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile)
    if (@($ChangedFile | Where-Object { $_ }).Count -gt 0) { return '' }
    return ('-ChangedFile was given an empty list. A diff that produced no files is more often a ' +
        'broken pipeline than a pull request that changed nothing -- `git diff --name-only` against ' +
        'a ref that was never fetched prints nothing and exits 0 -- so this is refused rather than ' +
        'read as a pass over zero mutants. Omit -ChangedFile to mutate everything in `mutate`.')
}

function Get-PSMutationDamagedNameFault {
    <#
    .SYNOPSIS
        The message refusing a -ChangedFile entry whose name was damaged on its way here, or empty.
    .DESCRIPTION
        With core.quotepath off, git prints a name outside ASCII as plain UTF-8, and a console with
        another code page turns that into different characters. The result names no file, which
        reads as a file outside `mutate`: a pass over a file nothing looked at. A plain ASCII
        console writes a ? for every byte instead, and a Japanese one can take the dot before the
        extension along with the byte in front of it.

        Only an entry holding such characters is refused, and only when no such file exists, in the
        source root or anywhere else in the repository. A missing file is otherwise ordinary, because the diff lists deleted files too, and
        a name git quoted is ASCII and cannot be damaged this way. So with git's own default a
        deleted file passes whatever its name.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # $null when -ChangedFile was omitted, which names nothing to check.
        [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile = @(),
        [Parameter(Mandatory)] [string]$SourceRoot
    )
    $base = (Get-PSMutationChangedRoot -SourceRoot (Resolve-Path -LiteralPath $SourceRoot).ProviderPath).Base
    foreach ($f in $ChangedFile) {
        # Case-sensitive, with the extension in both cases. Ignoring case, a plain k or i matches a
        # character in this range too, and an ordinary deleted file would be called damaged.
        if ($f -cnotmatch '[?\u0080-\uFFFF].*[pP][sS][mM]?1"?$') { continue }
        if (Test-PSMutationChangedFile -Name (Resolve-PSMutationChangedName -Path $f -Base $base) -Base $base) { continue }
        return ("-ChangedFile names '{0}', and there is no such file under '{1}'. Its name holds " +
            'a ? or characters outside ASCII, which a console with another code page changes on the way here, ' +
            'so the file that did change would pass unchecked. Let git escape such names, with ' +
            '`git -c core.quotepath=on diff --name-only`; a file the change deleted then passes too.') -f $f, $base[-1]
    }
    return ''
}

function Select-PSMutationScopedMutateFile {
    <#
    .SYNOPSIS
        The mutate files a scoped run should actually mutate: the intersection with what changed.
    .DESCRIPTION
        Matched on the real path both sides resolve to, so a caller may name a file however they
        like -- repo-relative, absolute, through a link, or with the other platform's separators --
        and still hit the same entry the config named.

        A changed file that is not in `mutate` is dropped without comment. That is the ordinary
        case: a pull request touches tests, documentation and source together, and only the last
        is this module's business.

        The exception is a mutate file on another drive than the changed one, with the same name and
        content: see Test-PSMutationOtherDriveTwin. It is mutated whole, also with -ChangedLine.
    #>
    # BOTH types, and the second is the price of the comma-wrap: `, $x` is statically an
    # Object[] wrapper that PowerShell unrolls on return, so PSUseOutputTypeCorrectly
    # contradicts a bare [string[]]. Declaring only [object[]] would satisfy the analyzer
    # and stop documenting what a caller actually receives.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile,
        [Parameter(Mandatory)] [string]$SourceRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $wanted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    # NO blank guard. A blank names the directory it is read against, and no mutate file is ever a
    # directory, so it adds a key that matches nothing. A guard here would be a branch whose two
    # arms produce identical output, which is the shape this repo deletes rather than tests: its
    # mutants survive because nothing can tell it from its own absence.
    $from = Get-PSMutationChangedRoot -SourceRoot $SourceRoot
    foreach ($f in $ChangedFile) {
        foreach ($key in ConvertTo-PSMutationChangedKey -Path $f @from) { [void]$wanted.Add($key) }
    }
    $keyOf = @{}
    foreach ($m in $Mutate) { $keyOf[$m] = Get-PSMutationMutateKey -File $m -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot -Known $from.Known }
    $fault = Get-PSMutationOtherDriveFault -ChangedFile $ChangedFile -Base $from.Base -Key @($keyOf.Values)
    if ($fault) { throw $fault }
    # ORDER FROM $Mutate, not from $ChangedFile. The config's order is what every other run
    # reports in, and a scoped report that listed files in diff order would sort differently
    # from a full one over the same repository.
    # COMMA-WRAPPED. A function returning an empty collection unrolls it to NOTHING, so a scope
    # that matched no mutate file would hand the caller $null rather than an empty array -- and
    # `$null | ForEach-Object` runs its body once with $_ = $null. That is the docs-only pull
    # request, which is the case this whole mode has to get right. The caller ASSIGNS this; it
    # must never wrap it in @( ) again.
    $scoped = [string[]]@(foreach ($m in $Mutate) {
            if ($wanted.Contains($keyOf[$m]) -or (Test-PSMutationOtherDriveTwin -Key $keyOf[$m] -Changed @($wanted))) { $m }
        })
    return , $scoped
}

function Test-PSMutationOtherDriveTwin {
    <#
    .SYNOPSIS
        Whether a changed file can be this mutate file, reached through another drive or network share.
    .DESCRIPTION
        A folder in the project can be a link to a drive made with subst, and that drive can be the
        project itself. The file then has two real paths, and nothing in them says that they are one
        file. Without this the changed file matches nothing in `mutate`, and the run passes unchecked.

        The same name and the same content is not proof either. But two files that differ are never one,
        and a file taken in wrongly is only mutated without need.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        # The real path of the mutate file.
        [Parameter(Mandatory)] [string]$Key,
        # The real paths the changed names can mean.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Changed
    )
    if (-not [System.IO.File]::Exists($Key)) { return $false }
    foreach ($path in $Changed) {
        if ([System.IO.Path]::GetFileName($path) -ne [System.IO.Path]::GetFileName($Key)) { continue }
        # On one drive a file has one real path, so there another path is another file.
        if ((Get-PSMutationPathRoot -Path $path) -eq (Get-PSMutationPathRoot -Path $Key)) { continue }
        if (-not [System.IO.File]::Exists($path)) { continue }
        # Stop: a file that cannot be read would otherwise count as another one, and pass unchecked.
        if ((Get-FileHash -LiteralPath $path -ErrorAction Stop).Hash -eq (Get-FileHash -LiteralPath $Key -ErrorAction Stop).Hash) { return $true }
    }
    return $false
}

function Get-PSMutationStamp {
    # When a file or folder was made and last written, as one text. On two drives, two that are the same
    # file or folder agree on it. So does a copy made by a tool that keeps both times, such as robocopy; most copies do not.
    # Empty for what is not there, because Windows throws for a network share it cannot reach.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if (-not (Test-PSMutationEntryExist -Path $Path)) { return '' }
    return "$([System.IO.File]::GetCreationTimeUtc($Path).Ticks) $([System.IO.File]::GetLastWriteTimeUtc($Path).Ticks)"
}

function Get-PSMutationOneDrivePath {
    # The real paths, with for a file that is in the list through two drives the first path both times. A
    # drive made with subst can be the project itself, and nothing in the paths says so.
    #
    # Comma-wrapped so none stays an empty array; both types declared for that wrap.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Real)
    $first = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $one = foreach ($path in $Real) {
        $key = "$(Get-PSMutationStamp -Path $path) $([System.IO.Path]::GetFileName($path))"
        # The content too, because a file left out wrongly would never be mutated.
        if ($first.TryAdd($key, $path) -or -not (Test-PSMutationOtherDriveTwin -Key $path -Changed $first[$key])) { $path } else { $first[$key] }
    }
    return , [string[]]@($one)
}

function Get-PSMutationEntryName {
    # The names of the files and folders in a folder, as the disk spells them. None for a folder that is not there.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Folder)
    if (-not [System.IO.Directory]::Exists($Folder)) { return }
    foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($Folder)) { [System.IO.Path]::GetFileName($entry) }
}

function Test-PSMutationCaseTwin {
    # Whether two full paths that differ only in capitals are two files. Asked of the disk and not of the
    # system: a folder on Windows can tell capitals apart too, and one on Linux need not.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$Other)
    # Up to the top and without it: c:\ and C:\ are one drive.
    while ($folder = [System.IO.Path]::GetDirectoryName($Path)) {
        $mine, $theirs = [System.IO.Path]::GetFileName($Path), [System.IO.Path]::GetFileName($Other)
        if ($mine -cne $theirs) {
            $names = @(Get-PSMutationEntryName -Folder $folder)
            if ($names -ccontains $mine -and $names -ccontains $theirs) { return $true }
        }
        $Path, $Other = $folder, [System.IO.Path]::GetDirectoryName($Other)
    }
    return $false
}

function Get-PSMutationOtherDriveFault {
    <#
    .SYNOPSIS
        The message refusing a changed PowerShell file on a drive or network share the project is not
        on, or empty.
    .DESCRIPTION
        A drive made with subst, a mapped drive and \\server\share can all be the folder the project is
        in, and nothing in the names says so. Such a file matches nothing in `mutate` and does exist, so
        the run would pass over it without a word. Names as git prints them are relative and never get
        here.

        The project is also on the drive of any file `mutate` reaches through a link, so a full path
        there is compared as usual.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile,
        # The directories the names are read against.
        [Parameter(Mandatory)] [string[]]$Base,
        # The real paths of the files in `mutate`.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Key
    )
    $own = @(foreach ($path in $Base + $Key) { Get-PSMutationPathRoot -Path $path })
    foreach ($f in $ChangedFile) {
        # A relative name is read against directories that are on a drive in $own, so only a full path gets past that.
        foreach ($full in Get-PSMutationChangedCandidate -Name (Resolve-PSMutationChangedName -Path $f -Base $Base) -Base $Base) {
            if ($full -notmatch '\.psm?1$' -or (Get-PSMutationPathRoot -Path $full) -in $own) { continue }
            # A deleted file has nothing to check, and the output lists it.
            if (-not [System.IO.File]::Exists($full)) { continue }
            return ("-ChangedFile names '{0}', which starts with another drive or network share than the project in '{1}'. Both can " +
                'be the same folder, and the file would then pass unchecked. Name it relative to the repository, as ' +
                '`git diff --name-only` does, or through the same drive as -SourceRoot. Leave it out if it belongs to another project.') -f $f, $Base[0]
        }
    }
    return ''
}

function Get-PSMutationPathRoot {
    # The drive or network share a full path is on.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    return [System.IO.Path]::GetPathRoot($Path)
}

function ConvertFrom-PSMutationGitPath {
    <#
    .SYNOPSIS
        A path as git printed it, back to the name on disk. One git did not quote is unchanged. Pure.
    .DESCRIPTION
        git quotes a name holding a double quote, a backslash, a control character or, unless
        core.quotepath is off, anything outside ASCII, and writes the last as the octal value of each
        UTF-8 byte: "src/caf\303\251.ps1". Left as it is, that matches no entry of `mutate`, which
        reads as an ordinary documentation change -- a pass over a file nothing looked at.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([AllowEmptyString()] [string]$Path)
    if ($Path -notmatch '^"(.*)"$') { return $Path }
    # Only the escapes git writes, so a backslash in a Windows path that a caller quoted is left
    # alone. A whole run of them at once, because one character can be several escaped bytes.
    return $Matches[1] -creplace '(?:\\(?:[0-7]{3}|[abtnvfr"\\]))+', {
        $bytes = [System.Text.Encoding]::GetEncoding('iso-8859-1').GetBytes([regex]::Unescape($_.Value))
        [System.Text.Encoding]::UTF8.GetString($bytes)
    }
}

function Get-PSMutationChangedRoot {
    <#
    .SYNOPSIS
        What the names in -ChangedFile and -ChangedLine are read against, to splat: `Base`, the
        directories, and `Known`, the real paths worked out so far.
    .DESCRIPTION
        First -SourceRoot, as `git diff --relative` prints a name there. Then every directory at or
        above it that holds .git, because git prints a name relative to that one otherwise, whichever
        directory it ran in. .git is a directory in a clone and a FILE in a worktree or a submodule,
        so either counts. All of them and not the nearest: in a submodule the nearest is the
        submodule's own, and the list can come from the repository around it.

        Then the same for the real path of -SourceRoot. Reached through a link, the directories
        above it are those of the link, and the repository can be somewhere else entirely.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    # A full path: a relative one has no parents to walk.
    param([Parameter(Mandatory)] [string]$SourceRoot)
    $known = [System.Collections.Generic.Dictionary[string, object]]::new()
    $base = [System.Collections.Generic.List[string]]::new()
    foreach ($root in $SourceRoot, (Get-PSMutationRealPath -Path $SourceRoot -Known $known)) {
        $base.Add($root)
        $current = $root
        while ($current) {
            if (Test-Path -LiteralPath (Join-Path $current '.git')) { $base.Add($current) }
            $current = [System.IO.Path]::GetDirectoryName($current)
        }
    }
    return @{ Base = [string[]]@($base | Select-Object -Unique); Known = $known }
}

function Get-PSMutationLink {
    # A symbolic link or junction: Target, where it points as the link writes it, and Junction, which of
    # the two it is. Nothing for anything else.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $attributes = [int][System.IO.FileInfo]::new($Path).Attributes
    # -1 for a path that is not there, which has every flag set. A deleted file is an ordinary entry
    # in a diff, and asking Get-Item about it would be an error of its own.
    if ($attributes -eq -1 -or -not ($attributes -band [int][System.IO.FileAttributes]::ReparsePoint)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    # Target rather than .NET's ResolveLinkTarget, which PowerShell 7.0 and 7.1 do not have. Empty for
    # a reparse point that is no link, such as a file kept in the cloud.
    $target = [string]$item.Target
    if ($target) { return [pscustomobject]@{ Target = $target; Junction = $item.LinkType -eq 'Junction' } }
}

function Get-PSMutationRealPath {
    # A full path, without `..` in it, with every link in it followed.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        # Answers already worked out, shared across a list: the files of one directory ask the same
        # question about it. A Dictionary, because it compares exactly.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, object]]$Known
    )
    $real = (Get-PSMutationPlace -Path $Path -Known $Known).Real
    # A file that is there cannot really be somewhere that is not. Then a link was read wrong here, and
    # passing over the file would hide it.
    if (-not (Test-PSMutationEntryExist -Path $real) -and (Test-PSMutationEntryExist -Path $Path)) {
        throw "Cannot tell where '$Path' really is. A link in it seems to lead to '$real', which is not there. Name the file by its real path."
    }
    return $real
}

function Resolve-PSMutationVolumeTarget {
    # A link target on Windows as a path. One that names a volume by its id (mountvol shows them) comes from
    # Get-Item without the \\?\ in front, and so looks like a relative path. It gets its drive letter, because
    # that is how every other path names the volume; one without a letter keeps the id.
    # Only a real id counts: a relative target can lead to a folder that is called Volume{old}.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Target)
    if ($Target -notmatch '^(?:\\\\\?\\)?(Volume\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}\\)(.*)$') { return $Target }
    $volume, $rest = ('\\?\' + $Matches[1]), $Matches[2]
    $letter = Get-PSMutationVolumeLetter -Volume $volume
    return ($letter ? "$letter\" : $volume) + $rest
}

function Get-PSMutationVolumeLetter {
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

function Get-PSMutationPlace {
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
    $directory = Get-PSMutationPlace -Path $parent -Known $Known -ByText $ByText
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name -in '', '.') { return $directory }
    if ($name -eq '..') {
        $above = [System.IO.Path]::GetDirectoryName($directory.Real) ?? $directory.Real
        return Get-PSMutationPlace -Path $above -Known $Known -ByText $ByText
    }
    $place = [pscustomobject]@{
        Named = [System.IO.Path]::Combine($directory.Named, $name)
        Real  = [System.IO.Path]::Combine($directory.Real, $name)
    }
    # Known before the link is followed, so links that lead round in a circle come back to a name
    # instead of going round for ever.
    $Known[$Path] = $place
    # By Named, because PowerShell 7.0 to 7.2 cannot look in a folder whose volume is named by its id.
    $link = Get-PSMutationLink -Path $place.Named
    if (-not $link) { return $place }
    $target = $ByText ? [System.IO.Path]::GetFullPath((Resolve-PSMutationVolumeTarget -Target $link.Target), $directory.Named) :
        [System.IO.Path]::Combine($directory.Named, $link.Target)
    $end = Get-PSMutationPlace -Path $target -Known $Known -ByText $ByText
    $Known[$Path] = [pscustomobject]@{ Named = $link.Junction ? $place.Named : $end.Named; Real = $end.Real }
    return $Known[$Path]
}

function Test-PSMutationEntryExist {
    # Whether a path leads to a file or a folder.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    return [System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)
}

function Get-PSMutationChangedCandidate {
    # The full paths one name can mean, one for each directory it is read against. Pure.
    #
    # All of them rather than the likeliest, because pkg/a.ps1 can be a.ps1 in the package or a file
    # in a folder of the package that is named pkg too. Choosing wrong would leave out the file that
    # changed; keeping both at worst mutates a file that did not.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name,
        [Parameter(Mandatory)] [string[]]$Base
    )
    # Windows reads a slash as its own separator; Linux does not read a backslash as one.
    foreach ($b in $Base) { [System.IO.Path]::GetFullPath($Name.Replace('\', '/'), $b) }
}

function Test-PSMutationChangedFile {
    # Whether a name is a file on disk, read against any of the directories.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name,
        [Parameter(Mandatory)] [string[]]$Base
    )
    foreach ($path in Get-PSMutationChangedCandidate -Name $Name -Base $Base) {
        if ([System.IO.File]::Exists($path)) { return $true }
    }
    return $false
}

function Resolve-PSMutationChangedName {
    <#
    .SYNOPSIS
        The name one -ChangedFile entry or -ChangedLine key gives, without the quotes around it.
    .DESCRIPTION
        Quotes can be git's or the caller's. In "src\test.ps1" git means a tab and a caller on
        Windows means a folder, so the disk says which it was. A name that is there in neither
        reading is read as git means it, because git is what lists deleted files.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [AllowEmptyString()] [string]$Path,
        [Parameter(Mandatory)] [string[]]$Base
    )
    $git = ConvertFrom-PSMutationGitPath -Path $Path
    $asWritten = $Path -replace '^"(.*)"$', '$1'
    if (-not (Test-PSMutationChangedFile -Name $git -Base $Base) -and
        (Test-PSMutationChangedFile -Name $asWritten -Base $Base)) { return $asWritten }
    return $git
}

function ConvertTo-PSMutationChangedKey {
    # The real paths a -ChangedFile entry or a -ChangedLine key can name. One resolution for both, so
    # a key and the entry it refines share a path exactly when they name the same file, however each
    # was spelled.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [AllowEmptyString()] [string]$Path,
        [Parameter(Mandatory)] [string[]]$Base,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, object]]$Known
    )
    $name = Resolve-PSMutationChangedName -Path $Path -Base $Base
    foreach ($full in Get-PSMutationChangedCandidate -Name $name -Base $Base) { Get-PSMutationRealPath -Path $full -Known $Known }
}

function Get-PSMutationMutateKey {
    # The real path of the source file a sandbox path was copied from: what a changed file is matched
    # by. Real, because git gives the real name of a file that `mutate` reaches through a link.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [string]$SourceRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, object]]$Known
    )
    $relative = ConvertFrom-PSMutationSandboxPath -Path $File -SandboxRoot $SandboxRoot
    return Get-PSMutationRealPath -Path ([System.IO.Path]::GetFullPath($relative, $SourceRoot)) -Known $Known
}

function Get-PSMutationMissingNameText {
    <#
    .SYNOPSIS
        The text naming the -ChangedFile entries that are no file on disk, or none when all are.
    .DESCRIPTION
        Said and not refused, because a diff lists deleted files too. It is the only sign of a name
        that was damaged in a way nothing here recognises, and of a submodule, which git lists as its
        folder: both match nothing in `mutate`, and the run passes over the files behind them.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # $null on a whole-tree run, which names nothing.
        [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile,
        [Parameter(Mandatory)] [string]$SourceRoot
    )
    $base = (Get-PSMutationChangedRoot -SourceRoot $SourceRoot).Base
    $missing = @(foreach ($f in $ChangedFile) {
            if ($f -and -not (Test-PSMutationChangedFile -Name (Resolve-PSMutationChangedName -Path $f -Base $base) -Base $base)) { $f }
        })
    if ($missing.Count -eq 0) { return }
    return "  -ChangedFile names no file on disk, so nothing is checked, for: $($missing -join ', '). " +
        'That is right for a deleted file, and not for a submodule, which git lists as its folder.'
}

function Get-PSMutationChangedName {
    # The -ChangedFile entries as the files are named on disk, because a reader of the report looks
    # them up there. Nothing for a whole-tree run, which must record $null.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile,
        [Parameter(Mandatory)] [string]$SourceRoot
    )
    $base = (Get-PSMutationChangedRoot -SourceRoot $SourceRoot).Base
    foreach ($f in $ChangedFile) { Resolve-PSMutationChangedName -Path $f -Base $base }
}

function Get-PSMutationChangedLineFault {
    <#
    .SYNOPSIS
        The message refusing a -ChangedLine map, or empty when there is nothing to refuse.
    .DESCRIPTION
        -ChangedLine REFINES -ChangedFile and never replaces it, so three things are refused, in
        this order:

        1. **-ChangedLine without -ChangedFile.** The map names no file of its own; read as one,
           it would make the keys the scope, and a caller who forgot -ChangedFile would get a
           different run than the one the two together describe.
        2. **A key no -ChangedFile entry names.** Dropped quietly, the lines of that file would be
           left out of a scope that seems to include them, and the run would pass over them.
        3. **A line number that is not a whole number from 1 up.** A candidate is kept when a
           changed line lies inside its range, so a 0, a negative number or a text such as '3-5'
           selects nothing -- a gate that measured less than it was asked to, and said nothing.

        The keys are compared with the -ChangedFile entries by the real paths both resolve to, so the
        answer is the one the selection gives later, when there is a sandbox.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [hashtable]$ChangedLine,
        [Parameter(Mandatory)] [bool]$Changed,
        # $null when -ChangedFile was omitted, which is the case the first refusal is about.
        [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$ChangedFile = @(),
        [Parameter(Mandatory)] [string]$SourceRoot
    )
    if ($null -eq $ChangedLine) { return '' }
    if (-not $Changed) {
        return ('-ChangedLine was given without -ChangedFile. It narrows the files -ChangedFile names ' +
            'to some of their lines and names no file of its own, so pass the same files to ' +
            '-ChangedFile, or drop -ChangedLine to mutate the changed files whole.')
    }
    $named = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $from = Get-PSMutationChangedRoot -SourceRoot (Resolve-Path -LiteralPath $SourceRoot).ProviderPath
    foreach ($f in $ChangedFile) {
        foreach ($path in ConvertTo-PSMutationChangedKey -Path $f @from) { [void]$named.Add($path) }
    }
    foreach ($key in $ChangedLine.Keys) {
        if (-not $named.Overlaps([string[]]@(ConvertTo-PSMutationChangedKey -Path $key @from))) {
            return ("-ChangedLine names '{0}', which is not in -ChangedFile. Each key must name a file " +
                '-ChangedFile names too: a key that matched no file would leave its lines out of the ' +
                'run without a word. Add the file to -ChangedFile, or drop the key.') -f $key
        }
        $fault = Get-PSMutationLineNumberFault -File $key -Value $ChangedLine[$key]
        if ($fault) { return $fault }
    }
    return ''
}

function Get-PSMutationLineNumberFault {
    <#
    .SYNOPSIS
        The message refusing the first line number of one -ChangedLine entry that is not a whole
        number from 1 up, or empty. An empty list is accepted: the file changed, and no line of it
        is left to mutate.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [AllowNull()] $Value
    )
    foreach ($n in @($Value)) {
        if (-not (Test-PSMutationLineNumber -Value $n)) {
            return ("-ChangedLine gives '{0}' as a line of '{1}'. A line number is a whole number from 1 " +
                'up, as a diff counts them, and anything else would select no mutant while the run ' +
                'reads as a measurement of the change.') -f "$n", $File
        }
    }
    return ''
}

function Test-PSMutationLineNumber {
    # True for a whole number from 1 up, however it is held. Text and [double] too: lines taken
    # from a diff with a pattern are text, and '12' names line 12 as plainly as 12 does. Read as
    # [int] here because the selection holds it as one: -as gives $null for a number beyond that, so
    # it is refused by name rather than as a conversion error after the sandbox was built.
    [OutputType([bool])]
    [CmdletBinding()]
    param([AllowNull()] $Value)
    return "$Value" -match '^[0-9]+$' -and ("$Value" -as [int]) -ge 1
}

function ConvertTo-PSMutationScopedChangedLine {
    <#
    .SYNOPSIS
        The -ChangedLine map resolved for the selection: sandbox path -> set of line numbers.
    .DESCRIPTION
        Only for the mutate files this run scoped to, and keyed by their own spelling, so the
        selection looks a file up by the very string it enumerates. Two keys naming one file
        join their lines.
    #>
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        [Parameter(Mandatory)] [hashtable]$ChangedLine,
        [Parameter(Mandatory)] [string]$SourceRoot,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $byPath = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.HashSet[int]]]::new(
        [System.StringComparer]::OrdinalIgnoreCase)
    $from = Get-PSMutationChangedRoot -SourceRoot $SourceRoot
    foreach ($key in $ChangedLine.Keys) {
        foreach ($path in ConvertTo-PSMutationChangedKey -Path $key @from) {
            if (-not $byPath.ContainsKey($path)) { $byPath[$path] = [System.Collections.Generic.HashSet[int]]::new() }
            foreach ($n in @($ChangedLine[$key])) { [void]$byPath[$path].Add([int]$n) }
        }
    }
    $scoped = @{}
    foreach ($m in $Mutate) {
        $file = Get-PSMutationMutateKey -File $m -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot -Known $from.Known
        if ($byPath.ContainsKey($file)) { $scoped[$m] = $byPath[$file] }
    }
    return $scoped
}

function ConvertTo-PSMutationChangedLineRecord {
    <#
    .SYNOPSIS
        The resolved changed lines as the report records them: file -> sorted line numbers.
    .DESCRIPTION
        In the order of `mutate`, as every other per-file list in the report is, and named the
        way the mutant rows name the files, because that is the spelling a reader can find.
    #>
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$ChangedLines,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        [Parameter(Mandatory)] [hashtable]$ConfigByPath
    )
    $record = [ordered]@{}
    foreach ($m in $Mutate) {
        if ($ChangedLines.ContainsKey($m)) { $record[$ConfigByPath[$m]] = [int[]]@($ChangedLines[$m] | Sort-Object) }
    }
    return $record
}

function Get-PSMutationScopedRunText {
    <#
    .SYNOPSIS
        The notice a scoped run prints before its loop: what it measured, and where it reports.
    .DESCRIPTION
        Said on every scoped run, because a passing gate is otherwise silent about the fact that it
        measured part of the tree. With -ChangedLine it also says how many of those files were
        limited to their changed lines, since the rest were mutated whole.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$ChangedCount,
        [Parameter(Mandatory)] [int]$InScopeCount,
        # The resolved line filter, one entry per in-scope file it limits; $null without
        # -ChangedLine. The map rather than its count, because $null.Count is 0 and would say
        # "0 limited" on a run that limited nothing because it was never asked to.
        [hashtable]$ChangedLines,
        [Parameter(Mandatory)] [string]$ReportLeaf
    )
    $lines = ($null -ne $ChangedLines) ? (", {0} of those limited to their changed lines" -f $ChangedLines.Count) : ''
    return ("  SCOPED run: {0} changed file(s) given, {1} of them in mutate{2}. The score covers those only, and the report goes to {3}." -f `
            $ChangedCount, $InScopeCount, $lines, $ReportLeaf)
}

function Get-PSMutationScopedReportPath {
    <#
    .SYNOPSIS
        Where a -ChangedFile run writes, which is never the project report.
    .DESCRIPTION
        The convention -RecheckFrom established, for the same reason: this run measured part of
        the tree, and a number over part of it must not land in the file a dashboard reads as
        the project's. Idempotent, so a scoped run seeded from a scoped path does not grow a
        second suffix.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ReportPath)
    $dir = Split-Path $ReportPath -Parent
    $name = [System.IO.Path]::GetFileNameWithoutExtension($ReportPath)
    $ext = [System.IO.Path]::GetExtension($ReportPath)
    if ($name.EndsWith('.changed')) { return (Join-Path $dir "$name$ext") }
    return (Join-Path $dir "$name.changed$ext")
}

function Get-PSMutationRecordEveryKiller {
    <#
    .SYNOPSIS
        Whether to record EVERY test that kills a mutant, rather than only the first.
    #>
    # Default FALSE, and that direction is the whole point. Recording every killer means
    # forfeiting SkipRemainingOnFailure, which stops a mutant's suite at the first failure --
    # measured over this repo's Operators.ps1, 118 mutants all killed: 50s with the early stop and
    # 73s without, a ~46% increase that lands on killed mutants, which are nearly all of them.
    # Both runs produced the same 118 verdicts, so the flag buys data rather than accuracy.
    #
    # So the expensive data is opt-in. What it buys is the only honest answer to "which of my
    # tests never kill anything": with the early stop, a test that WOULD have killed but was
    # skipped looks exactly like one that cannot kill at all, and acting on that reading means
    # deleting a test that works. That analysis is an occasional audit, not something a gate
    # needs on every run, so it should not be a standing tax on every consumer's wall clock.
    [OutputType([bool])]
    [CmdletBinding()]
    param($Cfg)
    # No absent-key guard, unlike Get-PSMutationCoveredLinesOnly beside it, and the asymmetry is
    # the point: that one defaults TRUE, so it needs a branch to tell "absent" from "false". This
    # one defaults false and [bool]$null is already false, so a guard here would be a branch whose
    # two arms return the same value -- which self-mutation duly reported as a survivor.
    return [bool]$Cfg.recordAllKillers
}

function Get-PSMutationSurvivorBaselinePath {
    <#
    .SYNOPSIS
        The accepted-survivor baseline this config asks for, or $null when it asks for none.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg, [Parameter(Mandatory)] [string]$SourceRoot)
    # ITS PRESENCE IS THE SWITCH. There is no separate enable flag, because two settings that can
    # disagree are two somebody has to reconcile -- and the disagreement is silent in the direction
    # that matters: a path with the feature off is a baseline nobody enforces.
    #
    # A path in the CONFIG, and the file itself kept out of it. A config is a declaration of
    # intent; a baseline is recorded state. A tool that rewrites its own config makes the user's
    # hand-authored file something the machine edits, and then nobody can tell which lines a
    # person meant. Naming the path rather than fixing it also lets a monorepo keep one per
    # package.
    if ([string]::IsNullOrWhiteSpace($Cfg.survivorBaseline)) { return $null }
    $raw = [string]$Cfg.survivorBaseline
    $fault = Get-PSMutationPathFault -Value $raw -Key 'survivorBaseline'
    if ($fault) { throw $fault }
    # Resolved exactly as reportPath is, honouring a ROOTED path as given: Join-Path concatenates
    # rather than letting a rooted right-hand side win, so an absolute path would otherwise be
    # silently rewritten to sit inside the source tree.
    if ([System.IO.Path]::IsPathRooted($raw)) { return [System.IO.Path]::GetFullPath($raw) }
    return [System.IO.Path]::GetFullPath((Join-Path $SourceRoot $raw))
}

function Get-PSMutationRunDeadlineBudget {
    <#
    .SYNOPSIS
        The wall-clock budget for the WHOLE run, beyond which it is hung rather than slow.
    #>
    [OutputType([int])]
    [CmdletBinding()]
    param(
        $Cfg,
        [Parameter(Mandatory)] [int]$CandidateCount,
        # The longest any mutant of this run may take.
        [Parameter(Mandatory)] [int]$TimeoutSeconds,
        [Parameter(Mandatory)] [double]$BaselineSeconds,
        # Mandatory for the reason it is on Get-PSMutationTimeout: this bound and that budget are
        # two halves of one arithmetic, and a default on either would let them describe different
        # runs.
        [Parameter(Mandatory)] [int]$Workers
    )
    # Every MUTANT is bounded and the RUN is not, which is a gap that only shows up as patience.
    # Observed: a run suspended overnight -- 875 minutes elapsed against 333 seconds of CPU --
    # with a zero-byte report, a sandbox its live pid kept the sweep from ever reclaiming, and no
    # output to tell a hang from progress. The honest response to both is to wait, so the cost is
    # measured in hours.
    #
    # Derived rather than configured by default, because the true upper bound is already implied
    # by numbers the run has: its baseline plus one per-mutant budget for every mutant. What only the
    # run itself can know -- its checks with unmutated tests, more runs of a mutant, new workers -- the
    # loop adds as it happens. Anything past that is not slow, it is stuck.
    #
    # The x2 is for per-mutant overhead outside the bounded child -- reading and splicing the
    # file, restoring it, the progress line -- and for the baseline being measured once on a warm
    # machine. It is deliberately loose: this exists to end an overnight hang, not to trim a run
    # that is merely having a bad day, and a bound that fires on a slow-but-working run would be
    # switched off within a week.
    # DIVIDED by the worker count, because N mutants running at once is N times less wall clock
    # for the same work. Left undivided the bound would grow with the very thing that makes a run
    # shorter -- the per-mutant budget already carries a factor of Workers -- so a parallel run
    # would be allowed N^2 times the patience of the serial one it replaced, which is a bound
    # that has stopped bounding anything.
    #
    # Plus one budget per mutant that is NOT divided: a mutant that runs out of time runs once more,
    # alone, so more workers do not shorten it. Without it a run on many workers would be stopped as
    # hung when a few mutants in a hundred run out of time.
    $derived = [int]([math]::Ceiling($BaselineSeconds) + ($CandidateCount * $TimeoutSeconds * (2 / $Workers + 1)))
    # An explicit setting wins, including a deliberately small one, so a caller who knows their
    # run's shape can tighten it. Zero disables the bound: a consumer running in a harness that
    # already kills wedged jobs should be able to say so rather than tune a number they do not
    # care about.
    if ($null -ne $Cfg.runTimeoutSeconds) { return [int]$Cfg.runTimeoutSeconds }
    return $derived
}

function Get-PSMutationPathFault {
    <#
    .SYNOPSIS
        The fault, if any, in a raw config path -- before anything tries to use it.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] $Value,
        [Parameter(Mandatory)] [string]$Key
    )
    # Every other config value got a resolver; paths did not, so each failed in its own place
    # and its own way -- a missing one as "unable to clear content of a directory", a bracketed
    # one as "the path is empty", neither naming the key that caused it. This answers for the
    # value BEFORE it reaches Join-Path, Pester or the filesystem.
    if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) {
        return "Config key '$Key' is empty. Give it a path relative to the source root."
    }
    if ($Value -isnot [string]) {
        return "Config key '$Key' must be a string path, not $($Value.GetType().Name)."
    }
    # Wildcard metacharacters. PowerShell's providers -- and Pester's Run.Path and
    # CodeCoverage.Path -- expand these, so `sr[c]` is a character class that matches nothing:
    # Pester finds no files and the run fails somewhere far away with a message naming neither
    # the key nor the cause. Refused here, where both can be named.
    $meta = '[', ']', '*', '?'
    $found = @($meta | Where-Object { $Value.Contains($_) })
    if ($found.Count -gt 0) {
        return ("Config key '$Key' contains $($found -join ' and ') in '$Value'. PowerShell " +
            'treats those as wildcards when resolving a path, so the file this names is not the ' +
            'file that gets used -- and a class that matches nothing fails much later, naming ' +
            'neither this key nor the reason. Rename the file or directory.')
    }
    return $null
}

function Test-PSMutationPathOutsideRoot {
    <#
    .SYNOPSIS
        Whether a path resolves outside the root it is supposed to sit under.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Root
    )
    # Asked as a relative path rather than by string-matching for '..', because a path may
    # contain '..' and still resolve inside: `src/../src` is `src`, and refusing that would
    # reject a config that was never ambiguous.
    # An ALREADY-ROOTED path is taken as it stands. Joining it onto the root instead produces
    # nonsense that differs by platform: on Linux `Join-Path /tmp/anchor /tmp/elsewhere/x.ps1`
    # yields /tmp/anchor/tmp/elsewhere/x.ps1, which then relativises to something INSIDE the
    # root -- so an absolute config path pointing anywhere on the machine reported itself as
    # safe. Windows masked it, because Join-Path there produced a path that failed differently.
    $full = if ([System.IO.Path]::IsPathRooted($Path)) { [System.IO.Path]::GetFullPath($Path) }
    else { [System.IO.Path]::GetFullPath((Join-Path $Root $Path)) }
    $back = [System.IO.Path]::GetRelativePath($Root, $full)
    # Ordinal: the rules of a language skip invisible characters, and a folder named .. plus one of those
    # would count as outside. -eq skips none.
    return [System.IO.Path]::IsPathRooted($back) -or $back -eq '..' -or
        $back.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::Ordinal)
}

function Resolve-PSMutationOutputPath {
    <#
    .SYNOPSIS
        An output path from the config, made absolute: rooted as given, otherwise under the source root.
    .DESCRIPTION
        Shared by every file a run writes for someone else to read -- the report and the SARIF
        log -- so the two cannot come to disagree about what `../shared/x` or `/var/x` means.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Raw, [Parameter(Mandatory)] [string]$SourceRoot)
    # No escape check: an output is not a mutation target, and writing one to a shared
    # artifacts directory above the source root is a reasonable thing to ask for.
    #
    # An ABSOLUTE path is honoured as given. PowerShell's Join-Path CONCATENATES rather than
    # letting a rooted right-hand side win, so a blind join turns `/var/artifacts/r.json` into
    # `<SourceRoot>/var/artifacts/r.json` -- the report written somewhere the caller did not ask
    # for, with no error, and INSIDE the tree this module otherwise takes care never to write to.
    #
    # `../shared/r.json` already worked and still does; it was only the rooted form that was
    # silently rewritten. The same guard, and the same reason, that any path-mapping layer needs
    # module -- which carries a comment about GetFullPath quietly using the working directory when
    # nobody checks.
    if ([System.IO.Path]::IsPathRooted($Raw)) { return [System.IO.Path]::GetFullPath($Raw) }
    return [System.IO.Path]::GetFullPath((Join-Path $SourceRoot $Raw))
}

function Get-PSMutationReportPath {
    <#
    .SYNOPSIS
        Where the report is written, resolved, with the documented default applied.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg, [Parameter(Mandatory)] [string]$SourceRoot)
    $raw = [string]$Cfg.reportPath
    # Absence is meaningful here and means "use the default", so this tests for the empty
    # value rather than truthiness -- and the default is applied BEFORE the fault check, so an
    # omitted key is not reported as an empty one.
    if ([string]::IsNullOrWhiteSpace($raw)) { $raw = $script:PSMutationDefaultReportPath }
    $fault = Get-PSMutationPathFault -Value $raw -Key 'reportPath'
    if ($fault) { throw $fault }
    return Resolve-PSMutationOutputPath -Raw $raw -SourceRoot $SourceRoot
}

function Get-PSMutationOptionalOutputPath {
    <#
    .SYNOPSIS
        Where an opt-in output -- the SARIF log, the mutation testing report -- is written, or
        $null when the config asks for none.
    .DESCRIPTION
        Opt-in, unlike the report: absent means none. Both are files a pipeline UPLOADS or
        publishes, and one appearing unasked would be published by nobody and committed by
        accident. -Key names the config key, which is also the key a refusal names.

        A -ChangedFile run writes the `.changed` sibling, for the reason the report does and one
        more. Its survivors are those of a few files; uploaded as the project's log, every alert
        in every other file would read as FIXED, because a code-scanning service closes what a
        new analysis no longer reports. A scoped log under the configured name is the upload
        step quietly closing every finding it did not look at.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [string]$Key,
        [Parameter(Mandatory)] [string]$SourceRoot,
        [bool]$Scoped
    )
    # The key's PRESENCE is the switch, so an explicit null or empty string is "off" exactly as
    # an omitted key is. A blank that went on to the fault check would refuse a config the
    # schema accepts.
    $raw = [string]$Cfg.$Key
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $fault = Get-PSMutationPathFault -Value $raw -Key $Key
    if ($fault) { throw $fault }
    $path = Resolve-PSMutationOutputPath -Raw $raw -SourceRoot $SourceRoot
    return $Scoped ? (Get-PSMutationScopedReportPath -ReportPath $path) : $path
}

function Get-PSMutationMissingSandboxPath {
    <#
    .SYNOPSIS
        Config paths that did not survive into the sandbox, with what to do about it.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Paths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Subtrees
    )
    # Asked BEFORE the baseline, because afterwards it is unanswerable. A mutate or tests file
    # that is not in the sandbox makes Pester report a coverage path it cannot resolve, the
    # baseline comes back not-green, and the run says "Baseline suite is not green - fix the
    # tests before mutating." The suite is green. The message is an affirmatively false
    # statement that sends the reader to debug the wrong files.
    #
    # The cause is almost always the same and is worth naming rather than leaving to be
    # deduced: sandboxSubtrees decides what gets copied, and it defaults to this module's own
    # layout, so a repo laid out any other way copies nothing the config points at.
    $missing = @($Paths | Where-Object { -not (Test-Path -LiteralPath $_) })
    if ($missing.Count -eq 0) { return $null }
    return ("These config paths do not exist inside the sandbox: $($missing -join ', '). " +
        "Only these subtrees are copied into it: $($Subtrees -join ', '). A path outside them " +
        'is never copied, so the baseline runs against files that are not there and reports ' +
        'itself not green -- which is not what went wrong. Add the directory to ' +
        "'sandboxSubtrees', or point -SourceRoot at the directory that contains them all.")
}

function Assert-PSMutationVisibleTest {
    # Refuse test files that are named themselves and are hidden. Pester runs a hidden file as part of its
    # folder and refuses to open it by its own path; its error names no config key.
    [OutputType([void])]
    [CmdletBinding()]
    param(
        # Sandbox paths, as the plan holds them. A copy keeps the hidden mark.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Tests,
        [Parameter(Mandatory)] [string]$SandboxRoot
    )
    $hidden = @(foreach ($t in $Tests) {
            # Not a folder: a hidden one is searched like any other. And nothing for a path that is gone.
            foreach ($item in Get-Item -LiteralPath $t -Force -ErrorAction Ignore) {
                if (-not $item.PSIsContainer -and $item.Attributes.HasFlag([System.IO.FileAttributes]::Hidden)) {
                    ConvertFrom-PSMutationSandboxPath -Path $t -SandboxRoot $SandboxRoot
                }
            }
        })
    if ($hidden.Count -eq 0) { return }
    throw ("'tests' names hidden test files: $($hidden -join ', '). Pester does not open a hidden file by its " +
        'own path. Name the folder it is in instead, or make the file visible.')
}

function Get-PSMutationDuplicateMutateFault {
    <#
    .SYNOPSIS
        The fault, if any, when the same file reaches the mutate list more than once.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The mutate list as the config names it.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Name,
        # The real path in the project of each, in the same order.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Real
    )
    # Asked on the REAL paths, not the raw config strings: `src/a.ps1`, `src/../src/a.ps1` and
    # `link/a.ps1` can be the same file and double the run just as surely, and a validator
    # comparing strings would pass the last two. Case-insensitively, because Windows would
    # otherwise let `SRC/a.ps1` through and Linux would not -- a config that fails on one
    # platform and not the other is worse than one that fails on both.
    $first = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $dupes = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Real.Count; $i++) {
        # Both names, because through a link they need not look alike.
        if ($first.TryAdd($Real[$i], $i)) { continue }
        $other = $first[$Real[$i]]
        if (Test-PSMutationCaseTwin -Path $Real[$i] -Other $Real[$other]) {
            return ("'mutate' has $($Name[$other]) and $($Name[$i]), two files whose paths differ only in capitals. PSMutant compares " +
                'paths without looking at capitals, so it would mix up their results. Rename one, or name the one to mutate ' +
                'by its path and not by a pattern, which finds both.')
        }
        $dupes.Add("$($Name[$other]) and $($Name[$i])")
    }
    if ($dupes.Count -eq 0) { return $null }
    # Every mutant is generated twice, so `total`, `killed` and `survived` in the report -- a
    # published contract -- are all doubled, the run costs twice what it should, and (File, Id)
    # stops identifying one mutant, which is what a recheck dedupes on.
    return ("The 'mutate' list names the same file more than once: " +
        "$($dupes -join ', '). Every mutant in it would be generated " +
        'and evaluated twice, doubling the run and the counts the report publishes, and ' +
        '(File, Id) would no longer identify one mutant -- which is what -RecheckFrom matches on.')
}

function Get-PSMutationUnmappedMutateFile {
    <#
    .SYNOPSIS
        Mutate files with no tests entry, which fall back to running the whole suite.
    #>
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$MutateFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [hashtable]$TestsByFile
    )
    # The fallback is correct -- the whole suite is slower and never less thorough, so the
    # score cannot be wrong because of it. What it is not, is visible. Adding a file to
    # `mutate` and forgetting its `tests` entry is a config change with no error, no warning
    # and a per-mutant cost measured at 74% on a four-mutant fixture; on a several-hundred
    # mutant run it is the difference between minutes and tens of minutes.
    return [string[]]@($MutateFiles | Where-Object { -not $TestsByFile.ContainsKey($_) })
}

function Get-PSMutationOrphanTestsFault {
    <#
    .SYNOPSIS
        The fault, if any, when a `tests` key names no file in `mutate`.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The keys as written, for the message. Same length as Resolved and in the same order:
        # the one caller builds both in lockstep from a single walk of the tests map, so an
        # index valid in one is valid in the other.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Raw,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowEmptyString()] [string[]]$Resolved,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate
    )
    # A key in `tests` IS a mutate file -- the map answers "which tests cover this one". A key that
    # matches nothing is accepted today and does three wrong things quietly: its test files still
    # join the baseline's set, its entry covers no mutant, and whichever file it was MEANT to name
    # has no entry at all, so every one of that file's mutants falls back to running the whole
    # suite. None of it fails. It makes the run slower while the score stays believable.
    #
    # Resolved and case-insensitive, for the reasons on the duplicate check above: `src/a.ps1` and
    # `src/../src/a.ps1` are one file, and a config that fails on one platform but not the other
    # is worse than one that fails on both.
    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $Mutate) { [void]$known.Add($m) }

    $orphans = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Resolved.Count; $i++) {
        if ($known.Contains($Resolved[$i])) { continue }
        # The raw spelling, because that is the text the reader has to go and edit.
        #
        # No length guard on $Raw. The obvious defensive `if ($i -lt $Raw.Count)` was written
        # first and removed: the two lists are built together from one walk, so the else branch
        # cannot be reached, and it was a pair of mutants nothing could ever kill -- the same
        # call Get-PSMutationEditDistance makes about its empty-string base cases. If the lists
        # ever do drift, an index error naming this line is a better answer than a message
        # quietly built from the wrong column.
        $orphans.Add($Raw[$i])
    }
    if ($orphans.Count -eq 0) { return $null }

    # A `_`-prefixed key earns its own sentence. Those ARE comments at the top level -- JSON has
    # none of its own and every config here relies on them -- so somebody who has just written
    # `_comment` beside `mutate` has no reason to expect the rule to change one level down.
    $comment = ''
    if (@($orphans | Where-Object { $_.StartsWith('_') }).Count -gt 0) {
        $comment = " A '_'-prefixed key is a comment only at the TOP level of a config; inside " +
        "'tests' every key is a path, so the note is looked for as a file."
    }
    return ("These 'tests' keys name no file in 'mutate': $(($orphans | Sort-Object -Unique) -join ', '). " +
        'A key there is the mutate file whose covering tests it lists, so one that matches nothing ' +
        'covers nothing -- while its test files still join the baseline suite, and whichever file ' +
        'it was meant to name falls back to running your WHOLE suite for every one of its mutants.' +
        $comment)
}

function Get-PSMutationSandboxPlan {
    # Translate the config's source-relative mutate/tests into sandbox absolute paths.
    #
    # Pure string work, and the last piece of config resolution that was still sitting
    # in the orchestrator rather than here.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'SourceRoot and SandboxRoot are used inside the $toSb closure, which the analyzer does not track.')]
    [OutputType([hashtable])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Cfg, [Parameter(Mandatory)] [string]$SourceRoot, [Parameter(Mandatory)] [string]$SandboxRoot)
    $toSb = { param($p) ConvertTo-PSMutationSandboxPath -Path (Join-Path $SourceRoot $p) -RepoRoot $SourceRoot -SandboxRoot $SandboxRoot }
    $mutate = @($Cfg.mutate | ForEach-Object { & $toSb $_ })
    # Here rather than in Assert-PSMutationConfig, which sees config STRINGS: two spellings of
    # one path are only equal once resolved, and this is the first place that is true. The orphan
    # check below is here for the same reason and needs the resolved mutate list, so both now
    # happen before the tests map is walked.
    $known = [System.Collections.Generic.Dictionary[string, object]]::new()
    $real = @(foreach ($m in $mutate) { Get-PSMutationMutateKey -File $m -SourceRoot $SourceRoot -SandboxRoot $SandboxRoot -Known $known })
    $dupe = Get-PSMutationDuplicateMutateFault -Name @($Cfg.mutate) -Real (Get-PSMutationOneDrivePath -Real $real)
    if ($dupe) { throw $dupe }
    # The inverse of the mapping just done, built HERE because this is the only place holding both
    # spellings at once. A scoped run needs its files named the way the resolved config names them --
    # equivalence declarations are keyed that way, and a sandbox path matches none of them.
    # Rebuilding it later would be a second implementation of $toSb, and the duplicate check above
    # is what guarantees the keys are unique.
    $byPath = @{}
    for ($i = 0; $i -lt $mutate.Count; $i++) { $byPath[$mutate[$i]] = @($Cfg.mutate)[$i] }

    $byFile = @{}
    $all = [System.Collections.Generic.List[string]]::new()
    $rawKeys = [System.Collections.Generic.List[string]]::new()
    $mappedKeys = [System.Collections.Generic.List[string]]::new()
    foreach ($prop in $Cfg.tests.PSObject.Properties) {
        $vals = @($prop.Value | ForEach-Object { & $toSb $_ })
        $key = & $toSb $prop.Name
        $rawKeys.Add($prop.Name)
        $mappedKeys.Add($key)
        $byFile[$key] = $vals
        $vals | ForEach-Object { $all.Add($_) }
    }
    $orphan = Get-PSMutationOrphanTestsFault -Raw $rawKeys.ToArray() `
        -Resolved $mappedKeys.ToArray() -Mutate $mutate
    if ($orphan) { throw $orphan }
    return @{
        Mutate       = $mutate
        TestsByFile  = $byFile
        AllTests     = $all.ToArray()
        ConfigByPath = $byPath
    }
}

function Get-PSMutationSubtree {
    # Which source subtrees get copied into the sandbox. A consuming repo overrides
    # this to match its own layout; unset means the module's own convention.
    [OutputType([string[]])]
    [CmdletBinding()]
    param($Cfg, [Parameter(Mandatory)] [string]$SourceRoot)
    $subtrees = if ($Cfg.sandboxSubtrees) { [string[]]@($Cfg.sandboxSubtrees) }
    else { [string[]]$script:PSMutationDefaultSubtrees }
    foreach ($t in $subtrees) {
        $fault = Get-PSMutationPathFault -Value $t -Key 'sandboxSubtrees'
        if ($fault) { throw $fault }
        # The one path family that reached the filesystem unchecked. `..` in a subtree makes
        # New-PSMutationSandbox copy from outside the source root INTO the sandbox, and the
        # sweep that reclaims sandboxes keys on a name it no longer recognises -- so the copy
        # is left behind, holding whatever was above the root.
        if (Test-PSMutationPathOutsideRoot -Path $t -Root $SourceRoot) {
            throw ("Config key 'sandboxSubtrees' names '$t', which resolves outside the source " +
                'root. Subtrees are copied into a temp sandbox by relative position, so one that ' +
                'escapes copies from outside the root and is not reclaimed by the sweep. Name a ' +
                'directory inside the source root, or point -SourceRoot at the directory that ' +
                'contains them all.')
        }
        $above = Get-PSMutationLinkAboveFault -Subtree $t -SourceRoot $SourceRoot
        if ($above) { throw $above }
    }
    return $subtrees
}

function Get-PSMutationSubstPath {
    # A path on a drive made with subst as the path of the folder behind it. Any other path as it is.
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path, [string]$Command = 'subst.exe')
    # A small Windows image can be without the command. The path then stays as it is.
    if ($Path -notmatch '^([a-z]:)\\(.*)$' -or -not (Get-Command -Name $Command -ErrorAction Ignore)) { return $Path }
    $drive, $rest = $Matches[1], $Matches[2]
    # It lists each drive as `X:\: => C:\folder`, and one for a network share as `X:\: => UNC\server\share`.
    foreach ($line in & $Command) {
        if ($line -match '^([a-z]:)\\: => (.+)$' -and $Matches[1] -eq $drive) {
            return ($Matches[2] -replace '^UNC\\', '\\').TrimEnd('\') + "\$rest"
        }
    }
    return $Path
}

function Get-PSMutationLinkAboveFault {
    <#
    .SYNOPSIS
        The message refusing a subtree that is a link to the top of a drive or volume, or to the project or a folder
        above it, or empty.
    .DESCRIPTION
        What a link leads to is copied, so such a one copies a whole drive to the temp folder without a word.

        Only a link. The project itself may be the top of a drive, as in a container, and `.` is then an
        ordinary subtree. And only the subtree itself, not the links below it: a package manager may put a
        link to the project in there, and those projects work.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Subtree, [Parameter(Mandatory)] [string]$SourceRoot)
    $known = [System.Collections.Generic.Dictionary[string, object]]::new()
    $root = Get-PSMutationRealPath -Path ([System.IO.Path]::GetFullPath($SourceRoot)) -Known $known
    $named = [System.IO.Path]::GetFullPath($Subtree, $root)
    $real = Get-PSMutationRealPath -Path $named -Known $known
    if ($real -eq [System.IO.Path]::TrimEndingDirectorySeparator($named)) { return '' }
    # A drive letter, or the id of a volume without one. The top of a network share is as likely an ordinary folder.
    $wide = $real -match '^(?:[a-z]:|\\\\\?\\Volume\{[^\\]+\})\\?$' -or -not (Test-PSMutationPathOutsideRoot -Path $root -Root $real)
    # Through a drive made with subst, a folder above the project has a path of its own.
    for ($folder = $root; $folder -and -not $wide; $folder = [System.IO.Path]::GetDirectoryName($folder)) {
        $wide = (Get-PSMutationPathRoot -Path $folder) -ne (Get-PSMutationPathRoot -Path $real) -and
        (Get-PSMutationStamp -Path $folder) -eq (Get-PSMutationStamp -Path $real)
    }
    # The other way round, the project is on such a drive, and the folders above the drive's own are not in its path.
    if (-not $wide) {
        $behind = Get-PSMutationRealPath -Path (Get-PSMutationSubstPath -Path $root) -Known $known
        $wide = -not (Test-PSMutationPathOutsideRoot -Path $behind -Root $real)
    }
    if (-not $wide) { return '' }
    return ("Config key 'sandboxSubtrees' names '$Subtree', a link to '$real'. That is the top of a drive, or holds the " +
        'project itself, and everything in it would be copied to the temp folder. Let the link lead to the folder ' +
        'the tests need, or name that folder.')
}

function Get-PSMutationScoreBand {
    # The bands the console summary colours the score by: at or above High is green, at or
    # above Low is yellow, below Low is red.
    #
    # Resolved here, with defaults, because in PowerShell any number `-ge $null` is $true.
    # Compare a raw config value and a config with no thresholds -- or the entirely
    # reasonable `{"thresholds":{"break":80}}` -- makes the first branch always win and
    # prints EVERY score green, `Mutation score: 0%  (0 killed / 42)` included, in a run
    # that exits 0. The smallest possible instance of the failure this tool exists to
    # prevent, in front of the person least able to spot it: a new adopter whose thresholds
    # are not tuned yet.
    #
    # Tested with `$null -ne`, not for truthiness like the resolvers above. A band of 0 is a
    # meaningful setting -- "never colour this red" -- and 0 is falsy, so a truthiness test
    # would silently substitute the default for it.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param($Cfg)
    $high = $null -ne $Cfg.thresholds.high ? $Cfg.thresholds.high : 85
    $low = $null -ne $Cfg.thresholds.low ? $Cfg.thresholds.low : 70
    return @{ High = [double]$high; Low = [double]$low }
}

# The most mutants that can be in flight at once. WaitHandle.WaitAny -- which is how the scheduler
# blocks until something finishes -- throws above 64 handles, so this is the framework's number and
# not a tuning choice. Named rather than inlined because Get-PSMutationWorkerCount clamps to it and
# a test pins it: a literal in both places is a limit that can drift apart from the thing enforcing
# it.
$script:PSMutationMaxWorkers = 64

function Get-PSMutationWorkerCount {
    <#
    .SYNOPSIS
        How many mutants this run may evaluate at once.
    .DESCRIPTION
        Absent means ONE, and that is a decision rather than a missing default. Parallel
        evaluation runs the consumer's covering suite N times CONCURRENTLY, each in its own
        sandbox copy; file isolation is complete, but a suite that binds a fixed port, writes an
        absolute temp path or leans on any other machine-wide resource is not parallel-safe, and
        turning it on by default would fail such a gate for a reason that is not about the tests'
        quality. So it is opted into, per config, by someone who can look at their own suite.

        The condition for changing that default, recorded now so it is not re-argued from
        memory: evidence from real consumer suites that a pool of workers reproduces the serial
        report. This repo's own suite is one data point and the wrong kind -- it is written by
        the people who wrote the scheduler.

        ZERO means "this machine", resolved as ProcessorCount - 1, leaving a core for the host
        that is orchestrating them. Zero rather than a string, because a config is validated
        against a JSON schema and a type union spends a `oneOf` -- which reports a failure in
        every branch -- to express what one sentinel expresses exactly. Zero has no other
        possible meaning here: a run with no workers evaluates nothing.

        SIXTY-FOUR IS A HARD CEILING, and it is the framework's rather than a taste. The scheduler
        blocks on `WaitHandle.WaitAny`, which throws above 64 handles -- measured: 70 gives "The
        number of WaitHandles must be less than or equal to 64." So on a 128-core machine
        `workers: 0` would resolve to 127 and the run would die at the first wait, on the largest
        machine anybody pointed it at.

        Clamped rather than refused, unlike most numbers here, because the worker count does not
        change the ANSWER -- a parallel run and a serial one produce identical reports, which
        tests/EndToEnd.Tests.ps1 asserts. Refusing would fail a run over a number that is merely
        optimistic, and would fail "this machine" for owning a big one.
    .OUTPUTS
        [int] between 1 and 64.
    #>
    [OutputType([int])]
    [CmdletBinding()]
    param(
        $Cfg,
        # Injected so the decision is testable without asking what machine the test is on. A run
        # never passes it; a test always does.
        [int]$ProcessorCount = [Environment]::ProcessorCount
    )
    if ($null -eq $Cfg.workers) { return 1 }
    $want = ([int]$Cfg.workers -eq 0) ? ($ProcessorCount - 1) : [int]$Cfg.workers
    # Floored at 1 rather than refused: a single-core machine asking for "this machine" wants a
    # run, not an error about its own hardware. Capped at the WaitAny ceiling above it.
    return [int][math]::Max(1, [math]::Min($want, $script:PSMutationMaxWorkers))
}

function Get-PSMutationWorkerSandboxCount {
    <#
    .SYNOPSIS
        How many EXTRA sandbox copies a run needs -- one per worker past the first.
    .DESCRIPTION
        Capped at the mutant count, because a sandbox no mutant can be dispatched into is a full
        subtree copy paid for nothing. That matters most on the runs parallelism is for: a
        -RecheckFrom over two surviving mutants on a 24-core machine would otherwise copy the
        tree 23 times to leave 21 workers idle.

        The cap is NOT applied to the per-mutant timeout, deliberately. That budget is sized on
        what the config asked for, which is the concurrency the machine may actually see; sizing
        it on the smaller number would be a second answer to "how many workers", and the two
        would differ on exactly the short runs where a wrong budget is cheapest to ship.
    #>
    [OutputType([int])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Workers,
        [Parameter(Mandatory)] [int]$CandidateCount
    )
    return [int][math]::Max(0, [math]::Min($Workers, $CandidateCount) - 1)
}

function Get-PSMutationTimeoutByFile {
    # Each mutate file's own per-mutant deadline (#253): the same rule as the run-wide one --
    # factor, floor, and the refusal below it -- applied to the time its covering suite took in
    # the unmutated check rather than to the whole baseline. A mutant runs only its file's suite,
    # without coverage, so the whole baseline overstated it by as much as the suite is large, and
    # a mutant looping forever burned minutes before it was cut off.
    #
    # NOT times the workers (#310). The run-wide deadline scales by them because the baseline is
    # measured alone; these seconds are not. Assert-PSMutationWorkerGreen runs each suite in every
    # worker at once and takes the slowest copy, so the contention the factor of workers stands in
    # for is already in them. Scaled again, a deadline grew with the square of the load: measured
    # on a consumer's run with 32 workers, a mutant that hung waited 5.6 hours -- 4 x 32 times a
    # suite of about 2.6 minutes -- where 4 times it is about 10 minutes.
    [OutputType([hashtable])]
    [CmdletBinding()]
    param(
        $Cfg,
        [Parameter(Mandatory)] [hashtable]$FileSeconds
    )
    $out = @{}
    foreach ($f in $FileSeconds.Keys) {
        $out[$f] = Get-PSMutationTimeout -Cfg $Cfg -BaselineSeconds $FileSeconds[$f] -Workers 1
    }
    return $out
}

function Get-PSMutationLargestTimeout {
    # The largest deadline any mutant was given, which is what the report's
    # durations.perMutantTimeoutSeconds means (schema v3). The run-wide deadline when no file was
    # measured, because then that is the one every mutant got.
    [OutputType([int])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$TimeoutByFile,
        [Parameter(Mandatory)] [int]$Fallback
    )
    if ($TimeoutByFile.Count -eq 0) { return $Fallback }
    return [int]($TimeoutByFile.Values | Measure-Object -Maximum).Maximum
}

function Get-PSMutationTimeoutRule {
    # The config's timeoutFactor and timeoutFloorSeconds, or 4 and 15: { Factor; Floor }. One place,
    # because a verdict is reused only when it was given under the rule this run uses.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param($Cfg)
    return [pscustomobject]@{
        Factor = $Cfg.timeoutFactor ? $Cfg.timeoutFactor : 4
        Floor  = $Cfg.timeoutFloorSeconds ? $Cfg.timeoutFloorSeconds : 15
    }
}

function Get-PSMutationTimeout {
    # Per-mutant timeout in whole seconds.
    #
    # A mutant should never take much longer than the baseline suite, so the budget
    # is max(floor, baseline x factor). The floor matters for fast suites: a baseline
    # of 0.2s would otherwise give a 0-second budget and kill every mutant on time
    # rather than on behaviour, scoring 100% against tests that never ran. The factor
    # matters for slow ones. A mutant that runs past this is cut off and runs once more, alone; past
    # it again, it is counted Killed -- which is the right answer for a non-terminating loop.
    [OutputType([int])]
    [CmdletBinding()]
    param(
        $Cfg,
        [Parameter(Mandatory)] [double]$BaselineSeconds,
        # How many mutants will be sharing this machine. MANDATORY rather than defaulted to 1:
        # a default is a second answer to a question the caller already knows, and the caller
        # that forgot it would get a budget sized for a machine it does not have.
        [Parameter(Mandatory)] [int]$Workers
    )
    $rule = Get-PSMutationTimeoutRule -Cfg $Cfg
    $factor = $rule.Factor
    $floor = $rule.Floor
    # x Workers, and the asymmetry is the whole argument. The baseline is measured ONCE, ALONE,
    # with the machine to itself; N mutants sharing it are slower for reasons that have nothing
    # to do with the fault injected in them. A mutant that overruns is scored KILLED, so a budget
    # sized for a solo run turns ordinary contention into kills -- and the score goes UP. A repo
    # adopting parallelism to make the gate affordable would watch its score improve and have no
    # way to tell that from having written better tests.
    #
    # The error in the other direction is that a genuinely non-terminating mutant takes N times
    # longer to cut off, bounded by the run deadline, which is patience rather than a wrong
    # answer. Between a slow truth and a fast flattering lie this module takes the slow truth.
    #
    # The FLOOR is not scaled. It exists for suites so fast that the factor gives a near-zero
    # budget, and a fast suite is still fast under contention.
    $budget = [int][math]::Max($floor, $BaselineSeconds * $factor * $Workers)

    # Refuse a budget the unmutated suite could not itself meet. Below that line every
    # mutant expires on the clock rather than on behaviour, and an expiry is scored as a
    # KILL -- so the run comes back 100% over tests that never finished. That is the
    # failure the floor above exists to prevent, and nothing was bounding the result.
    #
    # An error rather than a clamp. Clamping would run to completion under a budget the
    # config did not ask for and cannot be seen in the report; the two configs that reach
    # here are a floor and factor that are both tiny, and neither is a thing anyone means.
    $least = [math]::Max(1, $BaselineSeconds)
    if ($budget -lt $least) {
        throw ("Per-mutant timeout resolves to ${budget}s, which is below the " +
            "$([math]::Round($BaselineSeconds, 1))s the unmutated suite took. Every mutant would " +
            "expire on the clock rather than on behaviour, and an expiry is scored as a kill -- " +
            "the run would report a perfect score over tests that never finished. Raise " +
            "'timeoutFloorSeconds' (currently $floor) or 'timeoutFactor' (currently $factor).")
    }
    return $budget
}
