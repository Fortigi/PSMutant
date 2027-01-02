# Writing tests, fixtures and assertions

## Writing tests here

The house style is a comment naming the *failure the test prevents*, not a restatement
of the assertion. Choose inputs that **discriminate**: a fixture where a guard's two
halves disagree, a collection of exactly one where the code says `-gt 0`, a value that
rounds differently at one decimal than two. A test that passes against the broken
version proves nothing — when fixing a bug, run the new test against the old code and
confirm it fails.

Traps that have bitten in this repo specifically:

- **A `*fragment*` pattern on a message built with `+` cannot kill a `+ -> -` mutant.** String
  minus string throws `Cannot convert value "<the text joined so far>" to type System.Int32` -- it
  QUOTES the message, so `Should-Throw -ExceptionMessage '*resolves outside*'` matches the
  conversion error and the mutant survives. Anchor the pattern at the message's first word, and
  at its last where the tail matters. Four survivors had exactly this shape, invisible until #231
  made their lines count as covered.
- `Should -BeLike '*[3/10]*'` — in a wildcard, `[3/10]` is a **character class**. Use
  `Should -Match ([regex]::Escape(...))`.
- A property getter that throws yields `$null` in PowerShell rather than raising, so a
  `try/catch` around it never runs. Test the value, not the exception.
- **Help may only point at topics that ship.** The `.PARAMETER ConfigFile` block said "see
  about_PSMutant / the README" and there was no such topic -- no `en-US/`, no `*.help.txt` -- so a
  gallery consumer running `Get-Help Invoke-PSMutation -Full` was sent nowhere. `tests/EndToEnd.Tests.ps1`
  now scans the resolved help for `about_*` names and fails on any the package does not provide,
  paired with a case that proves the search finds things, because the list it iterates is empty
  today and an empty loop passes whatever it is asked.

  **An `about_` topic was considered and refused.** It would be a second place the config format is
  described, and this project removed the last of those on purpose: `schemas/v1/config.schema.json`
  IS the format, read at run time, with no PowerShell copy to fall out of step. The help now points
  at the schema, which ships in the package and cannot describe a config the module would reject.

- **A `<# #>` block immediately before `function` becomes that function's help.** So a
  file header written that way SHADOWS the comment-based help inside the body, and
  `Get-Help` serves the file's architecture notes instead of the documentation written for
  users -- synopsis, parameters and examples all. Nothing in the source looks wrong, and
  the source is not wrong; only the resolution is. File headers in `src/` are `#` line
  comments for that reason, and `tests/EndToEnd.Tests.ps1` asserts the public help resolves
  to the real thing.
- **A `$null` in a `-ForEach` case hashtable does not bind the variable.** `@{ Value = $null }`
  runs the body with `$Value` unset, so the case silently exercises whatever the previous case
  left behind rather than the null it names. A null arm tested that way is not tested: the
  self-mutation gate found one by flipping `-or` to `-and` in a guard whose null branch nothing
  reached. Test `$null` in its own `It`, where it is passed explicitly.
- **Pester 6 removed mock fall-through.** A call that matches none of your
  `-ParameterFilter` mocks no longer runs the real command — it throws. Any command
  mocked with a filter needs either a default mock or a filter for every shape of call
  the code under test makes. `Assert-PSMutationPester` calls `Get-Module` two different
  ways and needs both.

## Assertion style

The suite is fully on the Pester 6 `Should-*` commands (hyphen, no space), and
`Should.DisableV5 = $true` is set in `ci.yml` and in the coverage script so the classic
syntax is an **error**, not a style note.

**There is no `Should-NotThrow`, and that is not a gap to work around.** An unhandled
exception fails the test on its own, so "does not throw" asserts nothing — v6 leaves it
out on purpose. Call the thing directly and assert what it actually did:

```powershell
# not this -- the only claim is "no exception", which the runner already makes
{ Assert-PSMutationPester } | Should -Not -Throw

# this -- accepting the session means taking the already-loaded branch, so say that
Assert-PSMutationPester
Should-NotInvoke Import-Module
```

Where a guard has no observable output, assert the absence of it
(`Should-BeNull -Actual (Assert-PSMutationBaselineGreen ...)`); where it has a
postcondition, assert that (`Should-BeFalse -Actual (Test-Path $gone)`).

**Fixture source stays classic.** The here-strings written out as a consumer's test
files — in `tests/EndToEnd.Tests.ps1`, `tests/EndToEndProjects.Tests.ps1`, `tests/Mutant.Tests.ps1` and
`tools/Test-PSMutantPesterCompatibility.ps1` — must keep `Should -Be`, because the
compatibility guard runs one of them under **Pester 5.8.0**, where the `Should-*`
commands do not exist. `DisableV5` cannot reach them: every one of those files is
executed by a *different* `New-PesterConfiguration` built inside the module. Do not
"finish the migration" by converting them.

Two traps worth knowing when adding assertions:

- `Should-Be` **errors** if the expected value is a collection — use
  `Should-BeCollection`. This bites on a parenthesised range (`(1..$n)`) just as much as
  on `@(...)`.
- `Should-BeCollection` **compares the order** since Pester 6.3.0. Add `-IgnoreOrder` when the
  claim is a set. Up to 6.2.0 it ignored order without a switch to change that, and a test written
  that way passed against the exact defect it was added to catch (#29). That is why older tests
  join both sides and use `Should-Be`; both forms are right. It also takes a one-item array that
  arrives unrolled as **one item**, so assign the result of a function that returns
  `, $array` first, then pipe the variable.
- `Should-BeTrue`/`Should-BeFalse` are **strict** in v6 (`$true`/`$false` only), where
  the classic ones accepted anything truthy/falsy. Every use here is a real boolean, so
  strict is correct — reach for `Should-BeTruthy`/`Should-BeFalsy` only if that changes.

- **A test that WRITES process state cannot be run beside itself, and a covering suite is run
  beside itself** (#216). `$env:` is per-PROCESS, not per-runspace -- measured, a child runspace's
  write is visible in the parent -- so a suite that sets a variable to exercise a branch races
  with the other mutants of the same file, when those run that same suite in other runspaces of
  the same process, as they did then.

  The symptom is a VERDICT, not an error. A flipped value fails an assertion that should have
  passed, which is scored as a KILLED mutant: one the suite did not actually catch, with the score
  moving toward the flattering answer and nothing to notice.

  TWO instances, and the second is the one nobody would have found by reading.

  1. **An environment variable a test WRITES.** `Test-PSMutationAnnotationHost` is now split into a
     pure `Test-PSMutationAnnotationFlag` that takes the VALUE, so the three cases are decided
     without touching the environment, and `Orchestrator.Tests.ps1` says "do not annotate" with a
     mock instead of by clearing the variable other tests read. READING is safe and stays.

  2. **`$PID` used as a uniqueness token in a temp fixture name.** Every worker shares one process
     id, so `psmut-ops-$PID.ps1` was a file four workers wrote and four workers deleted -- one's
     `AfterAll` removing it out from under another's test. Twenty such names in
     `Operators.Tests.ps1`, five in `Report.Tests.ps1`, one each in `Runner.Tests.ps1` and
     `SandboxSweep.Tests.ps1`. They all carry a per-run GUID now; `$PID` stays only where the
     name's shape is the thing under test.

  The gate found the second one, not a reviewer: the parallel run reported a **stale equivalence
  declaration** -- a mutant declared equivalent had been "killed" -- and failed. That is the
  equivalence mechanism paying for itself, because without it the race would have been a silent
  +1 to the numerator.

  **The acceptance for turning `workers` on anywhere is two numbers** -- the same mutant COUNT and
  the same verdicts as the serial run -- not a score that happens to match. Measured here: 1120
  mutants both ways, identical verdicts in identical order, no stale declarations, **778s serial
  against 306s**. `psmutant.self.config.json` sets `workers` on the strength of that and nothing
  else.

  What is NOT process state, checked rather than assumed: `Set-Location` is per-runspace (a child
  setting its own location leaves both `$PWD` and `[Environment]::CurrentDirectory` alone in the
  parent), and `$script:` in a dot-sourced source file belongs to the runspace that sourced it.
  Those are why `Push-Location` in two covering suites is harmless.

  **Both hazards are gone in a run of PSMutant, and the fixes stay.** Each
  worker is a `pwsh` process of its own, with its own environment block and its own `$PID`.
  But the suites here also run in a developer's own session and share one process in the gates, so
  `tests/ParallelSafety.Tests.ps1` keeps holding them.

- **A "this is filtered" assertion pairs the filtered case with a kept one.** A fixture that
  lacks the construct being filtered makes the assertion pass without proving anything.
  This is not hypothetical: two such tests were written and shipped green in the #5 work,
  and only the self-mutation gate caught them.

- **Covering a predicate is not covering its application, and both gates will tell you it
  is.** `Test-PSMutationSandboxAbandoned` was at 100% line coverage and survived every
  mutant, and the pipeline stage in `Clear-PSMutationStaleSandbox` that *called* it could
  still be deleted with all 246 tests green -- reverting issue #2, a fixed bug, in silence.
  Coverage saw the predicate's lines execute; self-mutation mutated the predicate's logic.
  Neither gate has any way to notice that the caller ignores the answer.

  So exercise a filter **through the real entry point**, with one item that survives and one
  that does not in the same call. Two items, because a single-outcome fixture passes just as
  well against a stage that was deleted. This is the strongest routine check in the repo and
  it has exactly this blind spot; nothing else will catch it for you. (#31)

- **A test's title names what the test calls.** The test titled "does NOT sweep the sandbox
  of a concurrently running process" never called the sweep. It was not wrong about anything
  -- it asserted a true fact about the predicate -- but its title claimed coverage of the
  behaviour above it, which is what let the gap sit unnoticed. When a title says a *verb*,
  the body invokes that verb.

- **A regex carrying a LINE ENDING is a platform assumption, exactly like one carrying a path
  separator.** A test fixture built with `-replace '...,\r?\n', ''` matched on Linux and matched
  NOTHING on Windows, where the report is CRLF -- so the "broken" document handed to the validator
  was byte-identical to the good one, and the test asserted that a valid report is valid. It was
  green on Linux and only failed on the Windows leg.

  Match the line's CONTENT and anchor with `(?m)...$`, never the terminator: `'(?m)^[ \t]*"field":
  [ \t]*\d+,[ \t]*\r?$'` blanks the line on both platforms, and JSON does not care about the
  empty line left behind. Probe a pattern against both endings before trusting it -- building the
  same string twice, once with `\n` and once with `\r\n`, takes ten seconds and is the check that
  would have caught this.

  **What made it visible was the vacuity guard, not the assertion.** The test carried
  `$bad | Should-NotBe $original -Because 'the fixture must actually differ, or this asserts
  nothing'`, and that is the line that failed. Without it the test would have passed on both
  platforms while checking nothing at all. Every test that builds a broken fixture by editing a
  good one needs that guard.

- **A RELATIVE path in a test fixture is a path some MUTANT will write to, and the sandbox does not
  cover it.** Three stub candidates in `Runner.Tests.ps1` carried `File = 'a.ps1'`. Nothing writes
  them in unmutated code -- the sweep skips a job that is still running -- but a mutant of the sweep
  or of `Get-PSMutationJobState` reaches `Complete-PSMutantEvaluation`, whose `finally` restores the
  file: `WriteAllText('a.ps1', '')` against the process working directory, which is the repo root.

  The symptom is a stray empty `a.ps1` in the working tree that appears during self-mutation and
  never when the suite is run on its own, so it survives every ordinary check and looks like it came
  from nowhere. It cost a sweep of every test file, individually and together, before the shape of
  it -- empty, and only under mutation -- named the cause.

  **The sandbox does not protect against this**, and that is the part worth remembering. It protects
  tracked source from the mutants of a RUN, by mapping every config path into a temp copy. A unit
  test's own fixture never goes through that mapper, so a relative path in one is resolved against
  whatever the working directory happens to be. Absolute, and under temp, always.

- **A bare `function` inside a `Describe` is declared at DISCOVERY and gone by the time a test
  runs.** The same phase split as the `$script:` rule below, with a different symptom: every test in
  the block fails with "not recognized" while the file reads perfectly well. A helper a test calls
  belongs in that block's `BeforeAll`.

- **A top-level `$script:` assignment in a test file runs at DISCOVERY and never reaches the run
  phase.** It does not merely leave the variable empty when the block runs alone -- it leaves the
  block reading whatever a sibling Describe's `BeforeAll` wrote under the same name. Verified with a
  two-Describe fixture: run intact, the second Describe sees the FIRST one's `BeforeAll` value, not
  the top-level one; run alone, it sees an empty string.

  Four Describes in `Config.Tests.ps1` named `[System.IO.Path]::GetTempPath()` and were reading a
  fake repo under `TestDrive`. They passed for two releases because their assertions only ever check
  a file NAME, never the root -- which is the same shape as any test whose fixture is wider than
  what it asserts on.

  Both halves are guarded, and they are separate for the reason the order-independence gate's two
  halves are: `tests/SuiteHygiene.Tests.ps1` walks the AST for the **cause** -- an assignment with
  no enclosing scriptblock -- and fires on a file that leaks whether or not anything reads it yet;
  `tools/Test-PSMutantBlockIsolation.ps1` runs every Describe/Context alone for the **symptom**, 19s
  for 102 blocks, and is a probe over the blocks that exist rather than a proof.

  **Context, not It, is the isolation boundary.** An `It` shares its Describe's `BeforeAll` by
  design, so isolating one would report a fault for the arrangement Pester documents. A Context is
  where a file may legitimately keep its own setup.

  Kept after the per-block test selection it was built for was measured and abandoned: Pester's
  coverage is per-RUN, so the map needs one run per block, and that premium is proportional to the
  test estate while the payoff is proportional to the mutant set. The gate earns its 19s on the
  inner-loop argument instead, and on catching a dependency that arrives by some route the static
  check does not model.

  When planting a defect to check this gate can fire, make the plant FAITHFUL: the intact suite must
  stay green while the isolated block fails. A plant that also reddens the whole file proves only
  that a broken file is broken -- the first attempt here broke the syntax and tripped a different
  guard entirely.

- **A comparison against a live clock cannot have its boundary tested, so make it a pure decision.**
  The whole-run budget started as `if ($runClock.Elapsed.TotalSeconds -gt $DeadlineSeconds)` inline
  in the loop. Elapsed wall-clock never lands exactly on the budget, so no fixture could tell `-gt`
  from `-ge`, and self-mutation reported both. Extracted to `Get-PSMutationOverBudgetFault`, taking
  elapsed as a number, the boundary is one assertion.

- **A `max()` of two arms needs a fixture on EACH arm.** The stall limit is
  `max(budget * 4, budget + 30)`. With a 15-second budget the multiple wins; with a 5-second budget
  the floor does. Round numbers far from either boundary left every mutant of the multiplier, the
  addend and the comparison alive -- a fixture sitting on one arm cannot observe the other change at
  all. Two rows, each exactly at its own limit and one second past it, kill all of them.

- **A fixture that agrees with the code and not with the DATA proves nothing.** The merge gate read
  `.length` off each recorded test-file size. PowerShell answers `.Length` of 1 for any scalar, so
  the comparison became "is 150 less than 1" and never fired -- and the unit test agreed, because
  its fixture nested the number in an object, a shape the report never writes. Only running it end
  to end caught it. When a fixture stands in for something a real run produces, build it the way
  that run does or assert against a real one.

- **A loop that waits needs a quick test that fails when it never ends.** A mutant that makes such a loop endless
  runs to its time limit, and then once more with every other worker waiting. Five of them, in the two loops of
  `PSMutation.Preparation.ps1`, cost the self-mutation of that file many minutes. Test the step inside the loop, or let a mock
  throw after some looks, and put it before any test that runs the loop for real.
- **A test that looks for something left in the temp folder gives it a new name each time.** The runs of one worker share
  that folder, and its process id too. A mutant that leaves the folder `psmut-worker-<pid>-78-...` behind is killed, and
  rightly. But under that fixed id the unmutated tests then fail on it in the next check, so every mutant since the last
  good check runs again, each with a check of its own. Three such mutants made one part take 22 minutes instead of 13.
- **A value written to an unredirectable stream cannot be asserted, so compute it separately.**
  `Write-Progress` goes where PowerShell cannot capture it, so the percentage inside the reporter
  was unobservable and every mutant of the arithmetic survived a test that could only say "did not
  throw" -- multiplication and division swapped included. Extracted to
  `Get-PSMutationProgressPercent`, one `-ForEach` table asserts the whole range, and the 1-of-3 row
  is what tells `*` from `/`.

  Same shape as the run deadline compared against a live stopwatch, and as the stand-in baseline a
  `-ListOnly` preview uses: its zeros reach the timeout through `Get-PSMutationTimeout`, where the
  floor swallows any small value, so `0.0 -> 1.0` produced the identical budget and survived. A
  named function whose return value a test can state directly is what makes it observable --
  `Get-PSMutationRunBaseline`, not two lines inside an `else`.

  Whenever the observable effect is out of reach, the DECISION has to come out of the effect.

- **In a slow covering suite, tests that start no process come first.** A mutant is done at its first failing test, so
  what matters is how much runs before that one. In `tests/Pester.Tests.ps1`, 45 seconds of which 40 are real processes,
  checks of a constant stood at the end. 29 of 248 mutants then took 12 to 47 seconds each. In the other order the
  part took 10.6 minutes instead of 14.8, with the same verdicts.
