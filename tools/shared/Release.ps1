# What a release says about itself: its part of the changelog, the notes the gallery gets from it, and a
# version that already shipped.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GateReleaseHeadline {
    # Pure: the bold opening sentence of each entry in a consumer block, as plain text.
    #
    # The gallery prints ReleaseNotes as text -- it keeps line breaks and renders no Markdown --
    # so the whole block arrived there as literal ** and backticks, broken mid-sentence where the
    # changelog wraps. Every entry opens with one bold sentence saying what changed, which is the
    # list a reader deciding whether to upgrade wants; the rest is on the GitHub release.
    #
    # An entry is a paragraph that OPENS bold. A paragraph that does not is the previous entry
    # continuing, and bold text later in a paragraph is emphasis, not a headline.
    [OutputType([string[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Notes)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($paragraph in (($Notes -replace "`r`n", "`n") -split '\n[ \t]*\n')) {
        $flat = ($paragraph -replace '\s+', ' ').Trim()
        if ($flat -notmatch '^\*\*(.+?)\*\*') { continue }
        # Plain text: a link keeps its words, code loses its backticks.
        $out.Add(($Matches[1] -replace '\[([^\]]+)\]\([^)]*\)', '$1' -replace '`', '').Trim())
    }
    return $out.ToArray()
}

function Get-GateStaleVersionFault {
    <#
    .SYNOPSIS
        The fault, if any, when main claims a version that has already shipped.
    #>
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ModuleVersion,
        [Parameter(Mandatory)] [bool]$IsPublished,
        [Parameter(Mandatory)] [bool]$HasUnreleasedContent
    )
    # The question that stays open after ModuleVersion, the newest heading and ReleaseNotes
    # all agree: HAS the version they agree on already shipped? It once had -- main stood at
    # 0.2.0 with 0.2.0 on the gallery and merged work sitting under [Unreleased], and every
    # gate passed. Two people installing "0.2.0", one from the gallery and one from a clone,
    # got different code with nothing in the repo able to tell them apart.
    #
    # BOTH conditions, because either alone is a normal state. Sitting on a published version
    # with nothing unreleased is exactly where a repo rests between releases; unreleased work
    # under a version not yet shipped is a release being prepared. Only the pair is wrong.
    if (-not $IsPublished) { return $null }
    if (-not $HasUnreleasedContent) { return $null }
    return ("ModuleVersion $ModuleVersion is already on the gallery, and CHANGELOG.md has " +
        "unreleased entries above it. Anyone installing $ModuleVersion gets different code " +
        "depending on whether they took it from the gallery or from this repository. Bump " +
        "ModuleVersion and give the entries their own heading.")
}

function Get-GateChangelogHeading {
    # Pure: every "## [Name]" heading with its line index, in file order.
    [OutputType([object[]])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog)
    $out = [System.Collections.Generic.List[object]]::new()
    $lines = $Changelog -split "`r?`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^##\s+\[([^\]]+)\]') {
            $out.Add([pscustomobject]@{ Name = $Matches[1]; Index = $i })
        }
    }
    # Without a comma in front: every caller wraps this in @( ), and an array inside that one would be
    # its only item.
    return $out.ToArray()
}

function Get-GateChangelogBody {
    # Pure: the body under one heading, or $null when that heading is absent.
    #
    # It says nothing about the order of the headings: Unreleased can never satisfy such a rule.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog,
        [Parameter(Mandatory)] [string]$Name
    )
    $lines = $Changelog -split "`r?`n"
    $headings = @(Get-GateChangelogHeading -Changelog $Changelog)
    $mine = @($headings | Where-Object { $_.Name -eq $Name })
    if ($mine.Count -eq 0) { return $null }
    $start = $mine[0].Index + 1
    $next = @($headings | Where-Object { $_.Index -gt $mine[0].Index })
    # No following heading means this section runs to the end of the file.
    $end = if ($next.Count -gt 0) { $next[0].Index - 1 } else { $lines.Count - 1 }
    if ($end -lt $start) { return '' }
    return ($lines[$start..$end] -join "`n").Trim()
}

function Test-GateUnreleasedEmpty {
    # True when Unreleased holds nothing but blank lines, or does not exist: the state between releases.
    # Anything else at release time usually means entries left under the wrong heading.
    [OutputType([bool])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Changelog)
    return [string]::IsNullOrWhiteSpace((Get-GateChangelogBody -Changelog $Changelog -Name 'Unreleased'))
}

function Get-GateConsumerNotes {
    <#
    .SYNOPSIS
        Pure: the "### For consumers" block out of a changelog section, or $null when the
        section does not have one.

    .DESCRIPTION
        CHANGELOG.md is written for a maintainer: its entries carry issue numbers and the argument for a
        decision. A gallery page shows an issue link as text that points nowhere, and it can never be
        corrected. So each version has a block written for whoever decides on the upgrade: what changed
        for them, what breaks, what to do about it.

    .PARAMETER Section
        The body of one version's changelog section.

    .OUTPUTS
        [string] the block, without its heading, or $null when there is none.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Notes is a mass noun and names the manifest field these become. A singular "ConsumerNote" would name something that does not exist.')]
    [OutputType([string])]
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Section)

    $lines = $Section -split "`r?`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^###\s+For consumers\s*$') { $start = $i; break }
    }
    if ($start -lt 0) { return $null }

    $body = [System.Collections.Generic.List[string]]::new()
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        # Any following heading of the same level or higher ends the block. Without this the
        # block would swallow the maintainer sections beneath it, which is the failure this
        # whole separation exists to prevent.
        if ($lines[$i] -match '^#{1,3}\s') { break }
        $body.Add($lines[$i])
    }
    return ($body -join "`n").Trim()
}

function Get-GateGalleryNotes {
    <#
    .SYNOPSIS
        Pure: the gallery's ReleaseNotes for a version -- the module and version, one line per
        consumer entry, and a link to the GitHub release.

    .DESCRIPTION
        Throws when the block does not open with a bold sentence: its first entry would be
        missing from the list, on a page that cannot be corrected afterwards.

        The link is there because this field is read where a browser may not be --
        `Find-Module | Select ReleaseNotes` in a console -- and the list has to stand alone
        there while still leading somewhere complete. publish.yml creates that release from the
        same CHANGELOG section once the gallery has accepted the version.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'ReleaseNotes is the name of the manifest field this produces. A singular "GalleryNote" would name something that does not exist.')]
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # The name of the module, which the notes open with.
        [Parameter(Mandatory)] [string]$Module,
        # The consumer block of the changelog.
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Notes,
        [Parameter(Mandatory)] [string]$Version,
        [AllowEmptyString()] [string]$ReleaseUrl
    )
    if (-not $Notes.TrimStart().StartsWith('**')) {
        throw ("The '### For consumers' block under $Version does not open with a bold sentence. " +
            'Each entry opens with one, saying what changed: the gallery lists those sentences and nothing else.')
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.AddRange([string[]]@("$Module $Version", ''))
    foreach ($headline in (Get-GateReleaseHeadline -Notes $Notes)) { $lines.Add("- $headline") }
    if (-not [string]::IsNullOrWhiteSpace($ReleaseUrl)) { $lines.AddRange([string[]]@('', "Full release notes: $ReleaseUrl")) }
    return $lines -join "`n"
}

function Get-GateRewrittenManifest {
    # Pure: the manifest's text with only its ReleaseNotes value replaced. The caller decides whether to
    # save it.
    #
    # Not Update-ModuleManifest: that makes a new file from the data it parsed, so the layout goes, a
    # "Generated on <today>" line changes on every run, and every comment that says why a setting is what
    # it is disappears.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ManifestText,
        [Parameter(Mandatory)] [string]$Notes
    )
    # PowerShell writes a quote inside a single-quoted string as two. Without this an apostrophe ends
    # the string, and the manifest cannot be read at all.
    $literal = "'" + ($Notes -replace "'", "''") + "'"
    # The value that is there may hold doubled quotes too, so the pattern reads them as content. One that
    # stops at the first quote before a line break ends inside such a value, and leaves the rest behind.
    # Written as an unrolled loop, which does not slow down on a long value.
    $pattern = "(ReleaseNotes\s*=\s*)'[^']*(?:''[^']*)*'"
    if ($ManifestText -notmatch $pattern) {
        throw 'Manifest has no single-quoted ReleaseNotes value to replace.'
    }
    return [regex]::Replace($ManifestText, $pattern, { param($m) $m.Groups[1].Value + $literal }, 1)
}
