# What a test run left behind in its process: reading it, and judging the difference.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. Its names carry neither module's prefix.

function Get-GateProcessState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '',
        Justification = 'The literal @{} is case-INSENSITIVE, which is the one property this map must not have. On Linux PATH and Path are two different variables and the literal would silently merge them into one entry, so a change to either would compare equal.')]
    param()
    $snap = [hashtable]::new(0, [StringComparer]::Ordinal)
    # Keyed by the path you would type, so the failure message names something the reader can go
    # and look at. A second kind of state, if one ever earns its place, is a second key prefix
    # here rather than a second comparison someone has to remember to invert correctly.
    foreach ($item in Get-ChildItem env:) { $snap["env:$($item.Name)"] = [string]$item.Value }
    return $snap
}

function Get-GateProcessStateFault {
    # Why a suite run must be treated as having leaked, or $null when it has not.
    #
    # A test file can only change how a LATER file behaves if what it changed outlives it. So
    # comparing the process before and against after asks the question that matters: did the
    # suite leave anything behind. That is the precondition for order-dependence, and it is
    # direction-blind -- it fires on the file that leaks rather than on the file that happens
    # to read, which is the half a reversed run can miss.
    #
    # Keys are named and values are NEVER printed. An environment variable holds tokens as
    # often as it holds flags, and a gate that quotes one into a public build log has turned a
    # tidiness check into a disclosure.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        # Process state as key -> value, keyed by the path you would type: environment variables
        # arrive as 'env:NAME'. One map rather than a parameter per kind of state, so a new kind
        # is a new key at the call site and not a new comparison here to keep in step.
        [Parameter(Mandatory)] [AllowEmptyCollection()] [hashtable]$Before,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [hashtable]$After
    )
    $added = @($After.Keys | Where-Object { -not $Before.ContainsKey($_) } | Sort-Object)
    $removed = @($Before.Keys | Where-Object { -not $After.ContainsKey($_) } | Sort-Object)
    # Compare with -cne: on Linux two variables differing only in case are two variables, and a
    # case-insensitive compare would call a genuine change no change at all.
    $changed = @($Before.Keys |
            Where-Object { $After.ContainsKey($_) -and [string]$Before[$_] -cne [string]$After[$_] } |
            Sort-Object)

    $parts = @()
    foreach ($set in @(@{ N = 'added'; V = $added }, @{ N = 'removed'; V = $removed },
            @{ N = 'changed'; V = $changed })) {
        if ($set.V.Count -gt 0) { $parts += "$($set.N): $($set.V -join ', ')" }
    }
    if ($parts.Count -eq 0) { return $null }

    return ('The suite changed process state it did not create -- ' + ($parts -join '; ') +
        '. A test file that leaves the process different from how it found it decides what every ' +
        'file after it sees, so the answer starts depending on the order. Restore it where you ' +
        'change it. (Values are withheld: an environment variable can hold a token.)')
}
