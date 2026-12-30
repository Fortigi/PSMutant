# PowerShell behaviour that has bitten here

- **`return , $array` preserves an empty result and breaks every caller that wraps or pipes it.**
  The idiom is right -- without the comma an empty collection unrolls to `$null`, and `null` and
  `[]` are different answers in JSON. What it costs is that `@(Get-Func)` yields a ONE-element
  array holding the array. Measured: `$r = Get-Func; $r.Count` is 2, while `@(Get-Func).Count` is 1.

  So a caller **assigns**, never wraps and never pipes. Both mistakes were made in one change: the
  report field would have serialised `perFile` as `[[...]]`, and an `AddRange` two functions away
  added the whole array as a single console line, which surfaced as "cannot bind Role because it is
  an empty string" at the very end of an otherwise successful run.

- **`@( )` around a `, $array` return is a foot-gun, and knowing about it is not enough.** It yields
  a one-element array holding the array, so `.Count` is 1 for an empty result. This is now the third
  place it has bitten -- the per-file scores, the console lines, and a merge refused with a blank
  reason because `@(Get-Fault).Count -gt 0` was true for no faults. The rule is: callers ASSIGN,
  never wrap and never pipe.

- **A scriptblock resolves an unbound variable in the scope that INVOKES it, walking the call
  stack -- not the scope that created it.** Measured before relying on it: a scriptblock built
  inside a function and invoked after that function returns reads `$null` for every local it
  names, with no error; invoked from a frame *below* its definer it reads the DEFINER's value.
  So `$provenance` works where it is, and would have silently recorded a null baseline duration
  and a null timeout had its definition moved into `Get-PSMutationRunContext` with its
  invocation left behind.

  The rule that follows: a scriptblock may only be built where every frame that invokes it is a
  descendant of the builder's. Anything else passes values as **data** -- a hashtable splatted at
  the call site binds at build time and is immune. `.GetNewClosure()` is not the fix here: it is
  the thing that breaks `$script:` lookups a few entries below.

- **`$null | ForEach-Object` runs its body ONCE, and `@( )` does not save you.** Measured all
  three forms: the pipeline iterates **1**, `@($null) | ForEach-Object` iterates **1** because
  `@($null)` has one element and that element is `$null`, and `foreach ($x in $null)` iterates
  **0**. The collector in `Invoke-PSMutationBaseline` was a pipeline, so the first run with the
  tracer OFF handed `GetFullPath` an empty string and died inside the baseline.

  It had been unreachable for as long as coverage was unconditional. That is the general shape:
  making something optional executes a path that was previously impossible, and the bug it finds
  is usually older than the change that found it.

- **A function returning an empty array yields `$null`, and `.Count` cannot tell you.** Measured:
  `return [string[]]@()` hands the caller `$null`; `return , [string[]]@()` hands back an array.
  **`$null.Count` is 0**, so every `(...).Count | Should-Be 0` passes for both answers and can
  never fail. That is how it shipped in #209 -- `Get-PSMutationFileWithNoCandidate` returned `$null`
  on the ordinary clean run, three lines below a comment promising an array, with coverage,
  self-mutation and the tests all green. Assert `-is [array]`, or `$null -eq` directly. Tracked in
  **#212**.

  A comma-wrapped function declares **both** types -- `[OutputType([string[]], [object[]])]`. `, $x`
  is statically an `Object[]` wrapper that PowerShell unrolls on return, so
  `PSUseOutputTypeCorrectly` contradicts a bare `[string[]]`. Rewriting the expression does not
  help; only the declaration does. Declaring `[object[]]` alone silences it and stops documenting
  what a caller actually receives, which is why both are named.

- **Four things mean something else on PowerShell 7.0 or 7.1, and all four stopped a run.** No test ran on
  those versions, so nothing showed it. Each has a form that means the same on every version, and `src/`
  uses that form; there is no branch on a version.
  - `$text.IndexOf("`n")` compares by culture, and does not find a line feed after a carriage return. On
    Windows 7.0 does find it, 7.1 does not.
    Search for the `[char]`.
  - A single process given to `Stop-Process -InputObject` is turned into a text first, and that throws for a
    process that has ended. Give it as a `[Process[]]`.
  - The keyword `default` in a `switch` has the token kind `Identifier` on 7.0. Look at its text.
  - `Write-Progress` throws on a console without a width, as in a container.
