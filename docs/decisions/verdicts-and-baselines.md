# Scores, equivalents, baselines, resume, recheck and incremental runs

- **A resume is a MERGE in disguise, and reusing the merge's guard is what made it small** (#194).
  `-ResumeFrom` carries over every verdict a partial report holds, so it has exactly the staleness
  hazard `-MergeIntoBaseline` guards: adding a test cannot revive a mutant the earlier run killed,
  but editing or deleting one can, and a resume never re-looks. `Get-PSMutationResumeFault` asks
  four questions in order -- is it a Partial report, was it numbered against this source
  (`Test-PSMutationRecheckCompatible`), can `killersFirst` have decided its kills
  or a single run that names no failed test (`Get-PSMutationShortcutFault`), could the verdicts have gone stale (`Get-PSMutationMergeFault`) --
  and only the first is its own.

  The last one also compares every other file that a test can run or read, the report's `otherFiles`. Before 0.12.1 it looked only at
  the mapped test files, and a helper that was added or edited after the stop left the old verdicts standing,
  for `-MergeIntoBaseline` too. Which verdicts a helper touches is not recorded, so any change refuses. A test file
  may still grow or be added, also in a folder that `tests` names, because adding a test is what these two options are for. `-RecheckFrom` alone carries nothing
  over and does not ask.

  Every kind of file counts (#490), for `-Incremental` too: which suite reads a data file is not shown by Pester, and a
  list of kinds misses one without a word. The price is a full run after an edit of a file that no test reads, such as a readme.
  In the history of both modules no merge would have paid that for nothing. Of the merges that touched a sandboxed folder,
  16 of 53 in PSMutant and 2 of 36 in PSComplexity changed a file that is no script, and each was a JSON file that the
  code or a test reads. The report grows with the number of files: 274 KB for 2,000 of them, 2.7 MB for 20,000. PSMutant's own config, baseline and reports are left out, because the report is another
  one after every run, and `.git`, where every command writes.

  The issue described "a JSONL sidecar and -ResumeFrom" as one piece of work. It was two, and the
  second is #219: the partial report already survives Ctrl-C and a cancelled CI job, because a
  `finally` sees a pipeline stop, so a sidecar buys only a HARD kill and costs a second artefact
  outliving the run. That gets built when somebody can show hard kills are frequent enough to pay
  for it.

  **The blocker the issue named dissolved rather than got resolved.** It said out-of-order
  evaluation would change what "already recorded" means. In-order retirement, which #1 added for
  three other reasons, makes the partial report a genuine PREFIX -- so the question never arose.

  What DID have to land first was `testFiles` on the partial report. Without it
  `Get-PSMutationMergeFault` refuses outright -- correctly, since it cannot tell -- and every
  resume there could ever be would be refused.

- **A merge or a resume asks the report whether `killersFirst` was on, not which version wrote it.**
  That setting is gone, but its reports are not: it could count a survivor as killed, and a carried-over
  kill is never run again. 0.10.0 turned it off by default, so a version check would still let through a
  0.10.0 report made with it on. The report therefore keeps its `killersFirst` field and always says
  `false`, which 0.10.1 also needs before it will take such a report. A report without the field is refused. That
  includes 0.10.0, and versions before 0.8.0 that never had the setting: one full run is the price.

  `killersComplete` is not accepted as proof instead. A merge by 0.9.2 left it true on a report it had
  added a recheck's kills to, and a recheck used `killersFirst` even under `recordAllKillers`.

- **A report's kills that name no failed test are carried over only when it says they ran twice**
  (`unnamedKillsRepeated`). Before 0.11.0 one timeout or one crash was a kill. Such a report is refused for
  having one, not for its age: one without any holds nothing the second run could have changed. A partial
  report needs no mark per row, because a mutant waiting for its second run is not in it. `-Incremental`
  asks too (#404): a development build of 0.11.0 has the version of the release, so the comparison of
  versions lets its report through.

- **An incremental run's key is the files a covering suite EXECUTED, measured, not guessed**
  (#255). The two cheaper keys were measured over this repo's history first and both are wrong in
  a known way: the mutate file plus its tests reuses ~78% of mutated code between merges and misses
  every helper change; all of `src/` is safe and reuses 35-40%. The executed set is measured once
  per covering suite with Pester coverage (breakpoints, as the baseline) and RECORDED beside the
  key, and a later run re-hashes the recorded files instead of measuring again -- the same files
  unchanged means the suite runs the same code. Two traps, each pinned by a test in
  `tests/Incremental.Tests.ps1`: Pester counts no command for a function DEFINITION, so a file the
  suite loads but runs nothing from is not a dependency (the README says so); and an empty
  `dependsOn` reads back from JSON as `$null`, which `@()` turns into one path.

  Two kinds of file count for every suite, because the measurement cannot see them (#463). Pester measures no
  hidden file, also when it is named. A value of an enum and a base class are no command, so no breakpoint
  is hit; tried on 0.11.3, a lower enum value kept a survivor that a fresh run kills. A project
  with classes reuses less for it: a change in one class file evaluates everything.

  A script that a test only reads as text is in no list either. One among the tests that no suite ran counts for every suite,
  as a data file does; a helper of which only functions are loaded is such a script too. Every script that no suite ran is surer, and was
  not chosen: of the last 65 merges into PSMutant 32 could reuse verdicts, and 23 of those changed a test file that is in
  no covering suite, so they would have reused nothing. A part of the run on GitHub would lose it at every edit in `src/`, because
  its tests run 2 to 10 of the 20 files there. The README names what is left.

  A new script makes the next run evaluate everything once (#470). A suite that loads every file of a folder runs
  the new one too, and no list names it, so old verdicts were reused that a fresh run does not give. Looking
  for such a loop in the tests is cheaper and was not chosen: it can miss a form, and then a verdict is wrong without
  a word. The list is the report's `otherFiles`, made before the first test runs: a script that a test makes in the sandbox
  under a random name would be new in every run.

- **An equivalence declaration is a checkable claim, not a mute button.** It carries a
  written argument someone can disagree with, and the run fails if it is ever killed, stops
  matching a mutant, **or matches more than one**. Before declaring one, verify the claim --
  run the code without the guard and confirm the output is identical.

  The key is `File:Function:Description`, with `File:Line:Description` still accepted so
  existing configs keep working -- and it is the only form available for code outside any
  function. Prefer the function form: a line number moves whenever anything above the mutant
  is edited, and the declaration then goes stale although the mutant has not changed. That
  happened on the first run after the feature shipped and twice more while fixing #28 (#3).

  The function form is not universally better, which is worth knowing before reaching for it:
  a function containing three `if ($isDeclared)` guards makes
  `Get-PSMutationScore:$isDeclared -> $true` match all three, so it is refused as ambiguous
  and that declaration has to stay keyed by line. This repo has exactly one such case, and
  its reason string says so.

  The ambiguity arm was the hole (#28). A declaration
  argues about ONE mutant, so matching several is not a broader claim -- it is an ambiguous
  one that excludes mutants nobody argued about, silently, while stale-detection stays quiet
  because the key still matches something. Two mutants can share a key honestly:
  `[math]::Min($prev[$j] + 1, $curr[$j - 1] + 1)` puts two `1 -> 2` on one line, and this
  repo has nine such ties. Undeclared ties are fine and are left alone; only a declaration
  over one is refused.

- **An interrupted run writes what it got through, and `finally` is the only construct that sees
  the interruption.** Ctrl-C and a cancelled CI job raise a pipeline STOP, not a terminating error:
  measured in a runspace with `$ps.Stop()`, a `catch` beside the loop does **not** run and a
  `finally` does. Written with a `catch`, the partial report would appear for a crash and be missing
  for the interruption people actually hit -- which is the only one that happens often.

  The rows reach the caller through a **caller-owned accumulator** (`-Sink`), because a loop that is
  stopped returns nothing at all. Whatever it had evaluated is recoverable only because the list
  never belonged to it. `-Sink` is MANDATORY for the reason `-UnitTable` is in the sibling: an
  internal list used when none was supplied is a branch whose two arms produce identical output,
  which no test can tell from its own absence. It also needs `[AllowEmptyCollection()]`, since a
  mandatory parameter refuses an empty collection and the sink is always empty at call time --
  without it the loop threw on every single call.

  The flag is **"did the loop return"**, never "is the sink empty". A run whose files contribute no
  covered candidates completes normally with zero rows and must write the ordinary report with a
  score, not a partial one.

  A partial report is `mode: "Partial"` with `evaluated` and `planned`, and **never a score**. The
  loop evaluates in candidate order, so an interrupted run has seen whichever files sort earliest --
  not a sample of anything. The schema forbids `mutationScore` there rather than trusting a writer.

- **A per-file score is grouping, not new arithmetic, and `Get-PSMutationScore` was built for it.**
  That function is a fold over the rows it is handed and says so: asking a whole-run question inside
  it -- like whether a declaration matched nothing -- would make the answer wrong for any subset,
  and per-file scores were named in its comments as the first thing that would hit that. Calling it
  per group is what the design was for, so a declared equivalent still excuses only its own file.

  The console prints only files BELOW the good band, and only when more than one file was mutated.
  Listing every file puts the one needing attention inside a wall of 100%s; printing a breakdown for
  a single file restates the headline under a heading implying it found something.

- **Baseline a SET of findings, never an aggregate.** The first attempt at #6 ratcheted a per-file
  SCORE and was thrown away. A score is a ratio and its denominator moves with the source; measured
  against a file baselined at 90%, adding ten well-tested lines reads as an improvement that must be
  re-recorded, and deleting ten well-tested lines reads as a regression to 88.9% though nothing got
  worse. Three of four ordinary edits fail the build, one of them usefully.

  Baselining the surviving MUTANTS behaves the way PHPStan's and Psalm's baselines do, and for the
  same reason: they list specific findings rather than a percentage. Re-measured on the same four
  cases, one true positive and no false ones. The paired module reached the same shape from the
  other direction -- complexity is an absolute number per unit, so its baseline can compare numbers
  safely where this one cannot.

- **Debt and equivalence are different claims and must not share a list.** `equivalents` means
  *this mutant cannot be killed* and carries a written argument the gate checks; a baseline entry
  means *this mutant is not killed yet* and is generated with no prose. Before the baseline existed,
  the only way to record debt was to overstate it as equivalence -- which corrupts the one list
  whose entries are supposed to be claims somebody actually made. An entry that is BOTH is refused,
  because the declaration already excuses the mutant and the entry then permits nothing.

  An entry or a declaration whose mutant the run LEFT OUT -- uncovered, inside an ignored call, or without
  a verdict -- still fails the run, with a message of its own. Passing it would let a deleted test
  hide the survivor it used to reach. Called "no longer survives", it sends the reader to
  `-UpdateBaseline`, which removes the entry although nobody caught the mutant.

- **Keys are compared in one place, `ConvertTo-PSMutationMatchKey`: file and function without case, the
  mutant's text exactly.** The function without case because PowerShell calls it that way, and a config
  that says `get-thing` has always matched. The text exactly, because two string literals that differ
  only in case are two mutants, and one argument or one accepted survivor covers one of them.
  The baseline file is therefore read as a hashtable and written from a map that compares exactly: an
  object keeps one of two such names. The config has no such way out, so there one of the two is keyed by line.

  Four rules the baseline needs, three of which the paired module had first: a finding that is
  fixed but still recorded is a fault (otherwise the ratchet has slack and it can come back), one
  whose file left the scanned set is a fault (dropping a file hides findings rather than fixing
  them), one that is also an argued exception is a fault, and the key must be STABLE -- function,
  not line, since a baseline is committed once and reviewed rarely.

- **`-UpdateBaseline` writes on a FAILING run, deliberately.** Accepting today's mess on a codebase
  that is already red is the whole use case, and refusing would make the first run impossible --
  PHPStan's `--generate-baseline` takes the same stance. It cannot launder a regression, because
  the next run compares against what was recorded.

- **A compatibility check that walks one side only is half a check.** The recheck gate iterated the
  CURRENT mutate set against the report, so it saw a file added and a file changed -- and could not
  see a file the REPORT covers that this run does not, because nothing asked about it. A config
  mutating `a.ps1` accepted a report over `a.ps1` and `b.ps1` with zero reasons, and `-RecheckFrom`
  would then evaluate `b.ps1`'s survivors with no tests mapped and no `b.ps1` in the sandbox.

  The tell is in the shape rather than the logic: a `foreach` over one collection comparing into
  another answers "is everything here also there", never "is everything there also here". Both
  questions have to be asked, and both need a test, because the direction that is missing looks
  exactly like the one that passes.

- **A scoped run must judge only the declarations it could have matched.** An equivalence
  declaration is stale when it matches no mutant -- and under `-ChangedFile`, every declaration
  about a file outside the scope matches none, because the run never looked at that file. Reported
  as stale it fails the gate at any score, for declarations that are perfectly correct. Verified by
  planting: without the filter, a run scoped to `a.ps1` accuses `src/b.ps1:Get-Flag:-gt -> -le` of
  describing a mutant that does not exist.

  `Get-PSMutationDeclarationCoverageFault` already carried the note that this check "is the one
  question in scoring that a subset cannot answer", written when per-file scores raised the same
  hazard. A scoped run is that hazard one level up, and the fix is the same shape: `$null` scope
  means judge everything, a list means judge only those.
