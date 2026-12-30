# What a release says about itself: the headlines of its notes, and a version that already shipped.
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
