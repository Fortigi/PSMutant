# Mutation operators and forced conditions

## Forcing a decision: what a `switch` clause actually needs

`ConditionForcing` reaches `if`/`elseif`, the ternary, and every `switch` clause. Getting the
`switch` right took two attempts and the wrong reasoning was recorded in an issue before it was
checked, so the conclusion is written here.

**A clause condition is its own extent, so forcing it is an ordinary offset splice.** Both #46 and
the follow-up I filed claimed a value clause needed a "syntax rewrite" and new machinery. It does
not: `1 { 'one' }` becomes `{ $true } { 'one' }` by replacing the extent of `1`, exactly as every
other operator replaces an extent.

**Force to a SCRIPT BLOCK, never to a bare `$true`.** This is the part that is easy to get wrong and
was got wrong first. PowerShell matches a clause with `$_ -eq <clause>`, so a bare `$true` spliced
over `1` does not mean "always match" -- measured, it stops matching `x = 1` and starts matching
`x = $true`. That is a value substitution with murky semantics, as likely to be equivalent as
informative. Wrapping it makes the clause a CONDITION, which is what forcing means everywhere else:

```
switch ($x) { 1 { 'one' } 'a' { 'letter' } default { 'none' } }
  baseline          x=1 one    x='a' letter      x=99 none
  1 -> { $true }    x=1 one    x='a' one letter  x=99 one     <- shadows, and falls through
  1 -> { $false }   x=1 none   x='a' letter      x=99 none
```

The shadowing case is the fault worth catching, and it is why `New-PSMutationForcedCandidate` takes
the forced spellings as a PARAMETER rather than assuming `$true`/`$false`.

**`default` IS reached, and getting there meant disproving this file.** This section used to say
the clause was out of scope because it sits outside `Clauses` with no condition to force, so
removing it would be statement removal -- an operator this module does not have. The first half is
true and the conclusion does not follow. `default` is an ordinary TOKEN, and splicing over it is
the same offset replacement as everything else: `{ $false }` gives a switch whose fallback is dead,
`{ $true }` one that fires when it should not.

That makes **twice** on this one operator that "this needs new machinery" was written into an issue
*and* into this file before anyone spent ten minutes trying it -- first a value clause, said to need
a syntax rewrite, then `default`, said to need statement removal. Both were an extent splice. The
general rule is the one already here about `ReferenceEqualityComparer`: **a claim about what the
framework cannot do is checkable in ten seconds, so check it before designing around it.**

The keyword is located by POSITION -- the window between a switch's last clause body and its own
default block -- rather than by searching that text for the word. A block comment in the gap can
contain it, and a nested switch has a `default` of its own, which the window excludes because an
inner default sits inside a clause body.

**Get the tokens lazily, and let the linter pick the design.** Two spellings were measured and both
were wrong before the third.

Filtering the token stream at the top of the candidate function cost **24%** of ConditionForcing's
whole analysis time over 235 files -- because MOST FILES CONTAIN NO `switch`, and every one of them
paid a full scan for nothing.

Threading the tokens down from the parse in `Get-PSMutationCandidate` is free at run time, and is
what the second attempt did. It also needs a `-Tokens` parameter on **all eleven** operator
functions, because they are dispatched uniformly by name -- nine of which never read it.
PSScriptAnalyzer reports that as nine `PSReviewUnusedParameter` findings, correctly, and excluding
the rule to keep the design would have muted a check doing exactly its job.

So the tokens are re-derived inside the one function that wants them, only for a file that holds a
switch WITH a default -- ten of those 235 files. Interleaved CPU time over three pairs: **6269ms
against 6267ms**, with the sign flipping between pairs. An extra parse on 4% of files is free, a
dead parameter on ten functions is not, and the lint gate is what made the difference visible.

Walk to the ROOT before tokenising. Only a root extent's offsets are file offsets; tokenising a
subtree's text yields offsets relative to that fragment, which splices at the wrong place and
**still parses**, so nothing downstream would catch it.

The same shape at a much larger scale was #174: each operator used to call `FindAll` with its
own scriptblock predicate, so the default set walked every file **six times** -- 1.55M predicate
invocations over 259k nodes. One indexing pass now visits every node once and the operators read
from it; a new operator should do the same rather than walking the tree again.

**Measure reach on a consumer, not on this repo.** Neither this module's source nor the one it gates
contains a single ternary, and between them they hold exactly one `switch` -- so neither is any use
for judging whether an operator matters. A 238-file consumer holds 2137 `if` statements, 18 `switch`
statements, 59 value clauses against 3 script-block ones. The value clauses are where nearly every
switch decision lives, and measuring that is what turned this from a leftover into the substantive
half.

## Operators, and the vacuous 100%

The default set mutates **expressions**: `BinaryOperator`, `BooleanLiteral`,
`NumberLiteral`, `NegationRemoval`. Code whose logic lives in *structure* produces zero
mutants under it and therefore scores a **vacuous 100%** — a phase guard
(`if ($SyncUsers) { ... }`) or a reference-fallback chain
(`if ($Ref.Value) { return ... }`) contains no comparison, no literal and no negation.

Twelve operators are **opt-in**, and this repo turns ten of them on for itself:

| Operator | Reaches |
|---|---|
| `ConditionalBoundary` | off-by-one: `-gt`↔`-ge`, `-lt`↔`-le`. `BinaryOperator` maps `-gt` to `-le` — a negation, not a boundary shift — so it can never produce a fencepost |
| `ConditionForcing` | an `if`/`elseif` condition forced to `$true` and to `$false`. The one that reaches bare guards |
| `ReturnValue` | `return <expr>` → `return $null`, for a result nothing asserts on |
| `StringLiteral` | quoted string → `''`. Still off here: high-volume, low-signal |
| `ComparisonOperator` | `-like`, `-match`, `-contains`, `-in`, `-is` negated, and the `-c`/`-i` spellings of `-eq`…`-le` -- which `BinaryOperator` never reached, its map being keyed by the bare spelling (#258) |
| `CaseSensitivity` | `-ceq` → `-eq`, `-ieq` → `-ceq`. Bare → `-c` is deliberately absent: on a number it is an equivalent |
| `BitwiseOperator` | `-band`↔`-bor`, `-bxor` → `-bor`, `-shl`↔`-shr` |
| `StringOperatorRemoval` | `$a -replace ...`, `-split`, `-join` → `$a`. Not a `-join` that is the whole of a `$(...)` in a string: measured here, 22 of 52 `-join` mutants survived and nearly all were message punctuation |
| `NumberBoundary` | an integer to `N-1` and `0`, a fractional number to `N+1`, `N-1` and `0` -- `NumberLiteral` only ever tried `N+1`, and a boundary check is often caught by one of the three and not the others (#260). A negative result is bracketed, because `-0` spliced to `--1` does not parse |
| `ArithmeticOperator` | `%` → `*`, the compound assignments, and `++`↔`--`. Not in a `for` iterator, where the flip is a guaranteed hang; `NumberLiteral` and `BinaryOperator` still reach it, as they always have, so the exclusion is this operator's own rather than the shared loop zone |
| `PipelineStageRemoval` | `$a \| Where-Object ...` → `$a`, and `Sort-Object`, `Select-Object` (#259). Tried on PSComplexity, which scored 100% without it: 8 of 59 survived |
| `SwitchParameter` | `$path -Force` → `$path` (#259). Taken away and not written as `-Force:$false`, because `Split-Path -Leaf:$false` still gives the last part of the path: the first version left 47 of 90 survivors in this module, and about a third were only that. Off for this repository; the reason is in `psmutant.self.config.json`. Not `-WhatIf` and `-Confirm`, and not the switches of a program, unless its name looks like Verb-Noun, as `apt-get` does: a mutant without them could delete something for real. A dry-run switch with another name, such as `-DryRun`, is taken away; the README warns for both. Tried on PSComplexity, which scored 100% without it, by removing the switch: 10 of 27 survived |

They are opt-in for consumers because switching one on roughly doubles the mutant count
and lowers the score, so a repo gating on `thresholds.break` would go red purely from
upgrading. **Never add one to `$script:PSMutationDefaultOperators` without a major-version
conversation.**

Two consequences worth knowing before you touch the operator set:

- **Every operator change renumbers mutants**, so existing reports stop being valid seeds
  for `-RecheckFrom`. That is detected and refused rather than guessed at (the operator
  set is recorded in the report), but it does mean a rerun.
- **The loop-condition no-mutate zone applies to all of them.** Forcing `while (X)` to
  `$true` is an unconditional hang, not a finding. That guard is reachable for *every*
  operator, including `ConditionForcing` and `ReturnValue`, because a `$( )` subexpression
  can put an `if` or a `return` inside a loop condition — `tests/Operators.Tests.ps1`
  pins each one with the construct appearing both inside the condition and in the body.

  **The list of a `foreach` is not in that zone** (#459, since 0.12.0). PowerShell's syntax tree calls it a
  condition too, so it was left out by accident until then. It is read once and then ends. Taeke chose on
  2026-12-31 to change this in a minor version, although a score can go down with no change in the
  user's code: it adds few mutants, 22 to the 3,791 in this module's own source and 3 to
  PSComplexity's 2,016. Counted by giving every file in `mutate` to `Get-PSMutationCandidate` with the operators
  of the self config, so before equivalents or coverage take any away.

  It moves the numbers of the mutants behind it, while the source and the operators stay the same. A recheck, a
  merge and a resume therefore refuse a report made before `$script:PSMutationNumberedSince`.

- **A new operator is a function plus a map entry.** `Get-PSMutation*Candidate` +
  `$script:PSMutationOperatorMap`, with `New-PSMutationCandidate` as the only place a
  candidate is shaped. Three operators were added without touching the dispatcher. Keep
  that shape; do not special-case an operator inside `Get-PSMutationCandidate`.

- **A description is derived from the source, never written by the operator.**
  `New-PSMutationCandidate` builds `<original> -> <mutated>` and takes no `-Description`.
  Four operators used to supply their own and three said nothing about what was mutated
  (`remove negation`, `return value -> $null`, `condition -> $false`), which is what made
  identical keys possible in the first place. Deriving it centrally means a NEW operator
  cannot reintroduce the problem, where the old arrangement left that entirely to whoever
  wrote the call.

  It is whitespace-collapsed, because an extent can span lines and a newline in a console
  line or a config key does not survive being pasted back, and truncated at 120 characters.
  That number is measured, not chosen: over this repo's source with every operator on, 120
  produces exactly as many distinct descriptions as no truncation at all, 80 loses a few and
  60 noticeably more.

- **A file that produces NO candidate scores a vacuous 100%, and it is not the same fault as one
  coverage emptied.** Both contribute 0 of 0 and look identical in a score. One is a test to
  write; the other is a file that does not belong in `mutate` or holds nothing this module can
  mutate. `Get-PSMutationFileEmptiedByCoverage` and `Get-PSMutationFileWithNoCandidate` are named
  apart for that reason, and both are reported.

  The second went unreported for a long time while `filesWithNoMutants` in the SCHEMA was
  described as "produced no candidate at all" -- so the field that named the case did not contain
  it, and the case no test can fix was the one nothing said. Prose about a field is a claim to
  check against what the field holds.

- **Only two of the kinds in #259 are built** (Taeke, 2026-12-31): removing a step that filters, sorts or selects, and switching a
  switch parameter off. Both are opt-in, so no score changes. The others were left:
  - Deleting whole statements: about 1,150 more mutants in this module's `src/` alone, and `ReturnValue`,
    `ConditionForcing` and the two above already reach many of the same lines.
  - `@(...)` → `@()`: about 380 more, and expected to say little: any test that looks at the result kills one.
  - `break` ↔ `continue`: such a mutant can loop for ever, and a timeout says nothing about the tests.
