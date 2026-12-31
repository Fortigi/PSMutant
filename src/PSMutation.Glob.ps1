# Patterns in `mutate` and `tests` (#265), and pairing a file with its tests by name.
#
# Expanded ONCE, at start-up, into the plain file lists everything else already reads -- so the
# sandbox plan, the coverage mapping, a recheck and -ChangedFile see literal paths exactly as
# before, and the run prints what each pattern became. A pattern is a promise about files, and one
# that matches nothing is refused rather than read as an empty selection.
#
# The rules are PSComplexity's config `exclude` (Fortigi/PSComplexity#164), so the two modules read
# a pattern the same way: `*` and `?` stay inside one path segment, `**` spans any number of
# segments, and a pattern also matches everything below what it names. Matched without regard to
# case, as every other path comparison here is.

function Test-PSMutationGlob {
    # Whether a config entry is a pattern rather than a path.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Value)
    return $Value.Contains('*') -or $Value.Contains('?')
}

function Get-PSMutationGlobSegment {
    # A pattern's path segments, written with either separator, without empty or `.` segments.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Pattern)
    return [string[]]@($Pattern -split '[\\/]' | Where-Object { $_ -and $_ -ne '.' })
}

function ConvertTo-PSMutationGlobRegex {
    # One pattern as a regular expression over a path relative to the source root, `/`-separated.
    [OutputType([regex])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Pattern)
    $segments = @(Get-PSMutationGlobSegment -Pattern $Pattern)
    $body = ''
    for ($i = 0; $i -lt $segments.Count; $i++) {
        $last = $i -eq $segments.Count - 1
        if ($segments[$i] -eq '**') {
            $body += $last ? '.*' : '(?:[^/]+/)*'
            continue
        }
        $body += [regex]::Escape($segments[$i]).Replace('\*', '[^/]*').Replace('\?', '[^/]')
        if (-not $last) { $body += '/' }
    }
    $options = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    return [regex]::new("^$body(?:/.*)?$", $options)
}

function Expand-PSMutationGlob {
    # The files under Root a pattern matches, relative to Root with `/`, sorted.
    #
    # Walked from the pattern's literal prefix -- `src/**/*.ps1` reads src/ and nothing else -- so a
    # pattern costs the tree it names rather than the whole repository.
    #
    # Comma-wrapped so none stays an empty array; both types declared for that wrap.
    [OutputType([string[]], [object[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Pattern,
        [Parameter(Mandatory)] [string]$Root
    )
    $regex = ConvertTo-PSMutationGlobRegex -Pattern $Pattern
    $found = foreach ($start in (Get-PSMutationGlobStart -Pattern $Pattern -Root $Root)) {
        foreach ($f in [System.IO.Directory]::EnumerateFiles($start, '*', [System.IO.SearchOption]::AllDirectories)) {
            $relative = [System.IO.Path]::GetRelativePath($Root, $f).Replace('\', '/')
            if ($regex.IsMatch($relative)) { $relative }
        }
    }
    # By case, because Src/a.ps1 and src/a.ps1 are two files on Linux and one would be left out in silence.
    return , [string[]]@($found | Sort-Object -Unique -CaseSensitive)
}

function Get-PSMutationGlobStart {
    # The directories a pattern's literal prefix names -- `src/sub` for `src/sub/**/*.ps1` --
    # found without regard to case, as the rest of the pattern is matched, so a pattern selects the
    # same files on every platform. Two directories differing only in case are both walked.
    [OutputType([string[]])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Pattern,
        [Parameter(Mandatory)] [string]$Root
    )
    $dirs = @($Root)
    foreach ($segment in (Get-PSMutationGlobSegment -Pattern $Pattern)) {
        if (Test-PSMutationGlob -Value $segment) { break }
        $dirs = @(foreach ($d in $dirs) {
                [System.IO.Directory]::EnumerateDirectories($d) | Where-Object { [System.IO.Path]::GetFileName($_) -eq $segment }
            })
    }
    return [string[]]$dirs
}

function Select-PSMutationNewFile {
    # The matched files that are not in the list yet, noted in Seen and First as they pass.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$File,
        # Every name in the list, as written.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]]$Seen,
        # The first name of each path when capitals do not count.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.Dictionary[string, string]]$First,
        [Parameter(Mandatory)] [string]$Root
    )
    foreach ($f in $File) {
        if (-not $Seen.Add($f)) { continue }
        # A listed path may spell a folder with other capitals than the disk has. That is one file on Windows.
        if ($First.TryAdd($f, $f) -or (Test-PSMutationCaseTwin -Path (Join-Path $Root $f) -Other (Join-Path $Root $First[$f]))) { $f }
    }
}

function Expand-PSMutationPathList {
    # A config list with every pattern replaced by the files it matches: [pscustomobject]@{ Files;
    # Faults; Expanded; Listed }, the last being how many of the files are paths. A path is kept as written, so the checks that already refuse a missing or
    # repeated file still answer for it. A file a pattern adds that the list already holds is not
    # added again; Expanded says what each pattern became, for the start-up lines.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Entry,
        [Parameter(Mandatory)] [string]$Root,
        # How the list is named in a fault: 'mutate', or "tests['src/a.ps1']".
        [Parameter(Mandatory)] [string]$Key
    )
    $files = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $first = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $faults = [System.Collections.Generic.List[string]]::new()
    $expanded = [System.Collections.Generic.List[object]]::new()
    $patterns = @(foreach ($e in $Entry) { if ($e -is [string] -and (Test-PSMutationGlob -Value $e)) { $e } })
    # Paths first, so a file both listed and matched keeps the place its explicit entry gives it.
    # Without case: what makes an entry a pattern is not a letter.
    foreach ($e in @($Entry | Where-Object { $_ -notin $patterns })) {
        $files.Add($e)
        $name = ConvertTo-PSMutationRootRelative -Path ([string]$e) -Root $Root
        [void]$seen.Add($name)
        [void]$first.TryAdd($name, $name)
    }
    $listed = $files.Count
    foreach ($e in $patterns) {
        # Assigned, not wrapped: the comma-wrapped return would nest inside @().
        $matched = Expand-PSMutationGlob -Pattern $e -Root $Root
        if ($matched.Count -eq 0) {
            $faults.Add("Config key '$Key' has the pattern '$e', which matches no file under $Root")
            continue
        }
        $expanded.Add([pscustomobject]@{ Pattern = $e; Files = $matched })
        $files.AddRange([string[]]@(Select-PSMutationNewFile -File $matched -Seen $seen -First $first -Root $Root))
    }
    return [pscustomobject]@{ Files = $files.ToArray(); Faults = $faults.ToArray(); Expanded = $expanded.ToArray(); Listed = $listed }
}

function Get-PSMutationLinkedTwin {
    # The files a pattern added to `mutate`, as Name and the Kept name of the same file, that are in the list already under another name, through a link.
    # A pattern also finds what is behind a link, so one that covers a folder and a link to it finds each file
    # twice. Kept is a listed path, then the name without a link in it, because equivalents and baselines use that.
    #
    # Only what a pattern added. A path listed twice is refused later, because its author can take one out.
    # Two files whose paths differ only in capitals are refused there too, so neither is left out here.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        # The names in `mutate`, relative to Root, the listed ones first.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$File,
        [Parameter(Mandatory)] [int]$Listed,
        [Parameter(Mandatory)] [string]$Root
    )
    $known = [System.Collections.Generic.Dictionary[string, object]]::new()
    $realRoot = Get-SharedRealPath -Path $Root -Known $known
    $real = [string[]]@(foreach ($f in $File) { Get-SharedRealPath -Path ([System.IO.Path]::GetFullPath($f, $realRoot)) -Known $known })
    $one = Get-PSMutationOneDrivePath -Real $real
    $all = @(for ($i = 0; $i -lt $File.Count; $i++) {
            $linked = $real[$i] -ne [System.IO.Path]::GetFullPath($File[$i], $realRoot)
            [pscustomobject]@{ Name = $File[$i]; Real = $one[$i]; Added = $i -ge $Listed; Linked = $linked }
        })
    $taken = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($f in @($all | Sort-Object -Property Added, Linked -Stable)) {
        if ($taken.TryAdd($f.Real, $f) -or -not $f.Added) { continue }
        $kept = $taken[$f.Real]
        if (-not (Test-PSMutationCaseTwin -Path $f.Real -Other $kept.Real)) { [pscustomobject]@{ Name = $f.Name; Kept = $kept.Name } }
    }
}

function Get-PSMutationLeftOutKeyFault {
    # The message for a `tests` key that uses the name of a file `mutate` has under another one, or nothing.
    #
    # Apart from the check for keys that name no file: that one does not know which name was left out, and
    # with -Quiet the line about it is not shown.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Key,
        # What Get-PSMutationLinkedTwin gave.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Twin,
        [Parameter(Mandatory)] [string]$Root
    )
    foreach ($k in $Key) {
        $name = ConvertTo-PSMutationRootRelative -Path $k -Root $Root
        foreach ($t in $Twin) {
            # A real folder can differ from the link only in capitals, and its key is then right.
            if ($t.Name -ne $name -or (Test-PSMutationCaseTwin -Path (Join-Path $Root $t.Name) -Other (Join-Path $Root $name))) { continue }
            return ("'tests' has the key '$k', but 'mutate' has that file as '$($t.Kept)'. A pattern found it under both paths, through a link. " +
                "Use '$($t.Kept)' as the key, or name '$($t.Name)' in 'mutate' itself.")
        }
    }
}

function Get-PSMutationConventionTest {
    # The test file a mutated file is paired with by name, `tests/<Name>.Tests.ps1`, relative to
    # Root -- or $null when that file is not there.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [string]$Root
    )
    $test = "tests/$([System.IO.Path]::GetFileNameWithoutExtension($File)).Tests.ps1"
    if ([System.IO.File]::Exists((Join-Path $Root $test))) { return $test }
    return $null
}

function Resolve-PSMutationConfigPattern {
    # The config with its patterns expanded and, under testsByConvention, its missing tests
    # entries filled in by name: [pscustomobject]@{ Cfg; Lines }. Lines say what each pattern and
    # each pairing became, for the run to print. Throws, naming every pattern that matched nothing.
    #
    # A copy, not an edit: the parsed config is the caller's, and a recheck reads it again.
    [OutputType([pscustomobject])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Cfg,
        [Parameter(Mandatory)] [string]$Root
    )
    # Shallow: every value this changes is replaced whole, never edited in place.
    $copy = [pscustomobject]@{}
    foreach ($p in $Cfg.PSObject.Properties) { $copy | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    $lines = [System.Collections.Generic.List[string]]::new()
    $faults = [System.Collections.Generic.List[string]]::new()
    $mutate = Expand-PSMutationPathList -Entry @($Cfg.mutate) -Root $Root -Key 'mutate'
    $faults.AddRange([string[]]$mutate.Faults)
    foreach ($x in $mutate.Expanded) { $lines.Add("  mutate '$($x.Pattern)' -> $($x.Files -join ', ')") }
    # One spelling for every mutated file, the one the mutant rows use. Survivor baseline entries,
    # equivalence declarations and the scope of a -ChangedFile run are all compared with these
    # names, so a `./src/a.ps1` kept as written matches none of them: the baseline reports a file
    # that left `mutate`, and a scoped run passes over a declaration that went stale.
    #
    # A foreach STATEMENT: a pipeline over an empty list runs its body once, with $null.
    $names = [string[]]@(foreach ($f in $mutate.Files) { ConvertTo-PSMutationRootRelative -Path $f -Root $Root })
    $twins = @(Get-PSMutationLinkedTwin -File $names -Listed $mutate.Listed -Root $Root)
    if ($twins) { $lines.Add("  mutate leaves out, as another path to a file it already has: $($twins.Name -join ', ')") }
    $copy.mutate = [string[]]@(foreach ($n in $names) { if ($n -cnotin $twins.Name) { $n } })
    $tests = [ordered]@{}
    foreach ($p in @($Cfg.tests.PSObject.Properties | Where-Object { $_ })) {
        $list = Expand-PSMutationPathList -Entry @($p.Value) -Root $Root -Key "tests['$($p.Name)']"
        $faults.AddRange([string[]]$list.Faults)
        foreach ($x in $list.Expanded) { $lines.Add("  tests['$($p.Name)'] '$($x.Pattern)' -> $($x.Files -join ', ')") }
        $tests[$p.Name] = [string[]]$list.Files
    }
    if ($faults.Count -gt 0) { throw (($faults -join '; ') + '. A pattern is a claim about files; one that matches none is a typo or a moved directory.') }
    $fault = Get-PSMutationLeftOutKeyFault -Key @($tests.Keys) -Twin $twins -Root $Root
    if ($fault) { throw $fault }
    if ([bool]$Cfg.testsByConvention) { $lines.AddRange([string[]]@(Add-PSMutationConventionTest -Tests $tests -Mutate $copy.mutate -Root $Root)) }
    $copy | Add-Member -NotePropertyName tests -NotePropertyValue ([pscustomobject]$tests) -Force
    return [pscustomobject]@{ Cfg = $copy; Lines = $lines.ToArray() }
}

function Add-PSMutationConventionTest {
    # Fill in, by name, the tests entry of every mutated file that has none and whose
    # tests/<Name>.Tests.ps1 is there, returning a line per pair made. An explicit entry wins.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary]$Tests,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Mutate,
        [Parameter(Mandatory)] [string]$Root
    )
    foreach ($file in $Mutate) {
        if (Test-PSMutationTestsEntry -Tests $Tests -File $file -Root $Root) { continue }
        $test = Get-PSMutationConventionTest -File $file -Root $Root
        if ($null -eq $test) { continue }
        $Tests[$file] = [string[]]@($test)
        "  $file -> $test (by name)"
    }
}

function Test-PSMutationTestsEntry {
    # Whether the tests map already has an entry for a file, spelt as the config spells it or not.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary]$Tests,
        [Parameter(Mandatory)] [string]$File,
        [Parameter(Mandatory)] [string]$Root
    )
    $want = ConvertTo-PSMutationRootRelative -Path $File -Root $Root
    foreach ($k in $Tests.Keys) { if ((ConvertTo-PSMutationRootRelative -Path $k -Root $Root) -eq $want) { return $true } }
    return $false
}

function ConvertTo-PSMutationRootRelative {
    # A config path as the one spelling a pattern's matches use: relative to Root, with `/`.
    # `src/a.ps1`, `./src/a.ps1` and `src\a.ps1` are one file.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Root
    )
    return [System.IO.Path]::GetRelativePath($Root, [System.IO.Path]::GetFullPath((Join-Path $Root $Path.Replace('\', '/')))).Replace('\', '/')
}
