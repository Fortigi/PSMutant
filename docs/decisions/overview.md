# The 100% rule, layout and architecture

*Introduction of the former CLAUDE.md:*

Mutation testing for PowerShell. Injects small faults into your source (flip `-eq` to
`-ne`, `$true` to `$false`, `N` to `N+1`, drop a `-not`) and scores how many your Pester
suite catches. Published to the PowerShell Gallery.

## The rule that matters most here

> **This is a testing tool, so its own numbers are the product. PSMutant must hold
> itself to 100% line coverage and 100% self-mutation — no exceptions carried quietly.**

A coverage tool that is itself half-covered, or a mutation tool whose own mutants
survive, has no standing to fail anyone else's build. The gate is not "high", it is
**100**, and `psmutant.self.config.json` sets `thresholds.break` to exactly that.

That cuts both ways: when a file genuinely cannot be measured, say so **in one place,
with the reason**, rather than letting the number quietly sag. Neither gate has such an
exception any more: every file in `src/` is measured for coverage and mutated by the self gate.

Every exclusion in `psmutant.self.config.json` carries a written reason. If you add
one, write why — and re-read the existing reasons before trusting them, because two of
them have already turned out to describe something other than what was really going on.

## Layout

```
src/shared/Link.ps1            where a path leads: every link in it followed as the system does it.
src/shared/Document.ps1        writing a document, and a file name as SARIF's URI. Both files are the
                               same, byte for byte, in PSComplexity.
src/PSMutation.Operators.ps1   AST walk -> mutation candidates; the operator set. Pure.
src/PSMutation.Sandbox.ps1     temp sandbox: create, path-map, sweep. Side-effects.
src/PSMutation.Pester.ps1      the boundary with Pester: which one, its path, the child's contract.
src/PSMutation.Config.ps1      config resolution: subtrees, timeout, the sandbox plan. Pure.
src/PSMutation.Output.ps1      the console seam: what a line is, and the ONE Write-Host.
src/PSMutation.Report.ps1      scoring, thresholds, equivalents, the report document, the
                               summary lines, run result. Pure except for having the JSON written.
src/PSMutation.Sarif.ps1       the SARIF log: survivors as code-scanning results, one rule per
                               operator, fingerprinted by the equivalence key. Pure except for
                               having the file written.
src/PSMutation.Recheck.ps1     -RecheckFrom, whole: compatibility, selection, the run.
src/PSMutation.Coverage.ps1    covered lines, the candidates on them, the covering suite of a file.
src/PSMutation.Verdict.ps1     what an outcome says about a mutant, and its row in the report. Pure.
src/PSMutation.Schedule.ps1    what each worker does next: a mutant, the unmutated tests or nothing, and
                               when a verdict counts. Pure.
src/PSMutation.Runner.ps1      the job runner: one mutant's evaluation, the workers, the loop.
src/PSMutation.Preparation.ps1 before the first mutant: the baseline and its green guard, the check
                               of every worker, and the refusal of code that cannot be reloaded.
src/Invoke-PSMutation.ps1      public entry point. Wiring, and nothing else.
schemas/                       the two published formats. config.schema.json is READ at run
                               time -- it is the config format, not a copy of it.
tools/                         the committed coverage, analyzer and compatibility gates.
```

`PSMutant.psm1` dot-sources these files from an explicit list. A new `src/*.ps1` must be added
to it or it is never loaded — and, because the publish step copies `src/` wholesale, a file
missing from the list still ships (see #26).

The **order** in that list does not matter, despite what this file and `PSMutant.psm1` used to
claim. Every cross-file reference sits inside a function body and resolves at call time, so
loading all eight in reverse order behaves identically — verified.

Keep it in that order regardless. It is a topological order of the real dependency graph, so
reading the list top to bottom is the cheapest description of the architecture anyone gets —
a readable convention rather than a constraint. What is *not* true is that anything enforces
the direction it expresses: the graph is acyclic today because nobody has added a shortcut
edge, not because a gate would catch one. That is #52.

**Mutants must never touch tracked source.** Everything runs in a temp sandbox and the
real files are never written, even transiently, so a hard kill cannot leave a mutated
file staged in git. `tests/EndToEnd.Tests.ps1` asserts the tracked source is
byte-identical after a run — keep that assertion.

**A covering suite must be self-contained.** The sandbox copies only `src/` and `tests/`,
so a suite that reaches for `PSMutant.psd1` at the repo root finds nothing there, proves
nothing, and leaves the file silently unmutated while still appearing in the config.
`tests/EndToEnd.Tests.ps1` imports the manifest and is therefore useless as a covering
suite; `tests/Orchestrator.Tests.ps1` dot-sources `src/` and is the covering suite for
`Invoke-PSMutation.ps1`.

**A covering suite must also be cheap.** Mutating a timeout mechanism necessarily
produces mutants that *disable* the timeout, and against a real child runspace each of
those runs until the outer per-mutant deadline -- minutes apiece, for a verdict a mocked
child reaches in seconds. So `tests/Runner.Tests.ps1` covers `PSMutation.Runner.ps1` on
its own, mocking `Get-PSMutationWarmPesterScript` and `Get-PSMutationPesterPath` (both
now in `PSMutation.Pester.ps1`, tested for real by `tests/Pester.Tests.ps1`);
`tests/Mutant.Tests.ps1` keeps the real-runspace proofs (a genuinely non-terminating
mutant, the isolate-and-restore guarantee) and is deliberately *not* a covering suite.
Both branches of every runner decision are reachable from the mocked file, which is what
lets the self-mutation gate stay in the single digits of minutes.

**The runner is four files, along the order of a run: coverage, verdict, runner, preparation.** They
were one file of 2,500 lines, more than half of the self-mutation time, because every mutant of it ran
one suite that covered all four subjects. The calls go one way. Preparation starts its unmutated runs
through the runner's jobs, so it knows the runner, and the runner never calls back.

One link is not a call and no other test would notice it: a baseline worker process has no module and
loads the files in `$script:PSMutationBaselineSource`. A function that moves out of them breaks every
baseline while the ordinary tests of those functions pass, so `tests/Layering.Tests.ps1` compares that list
with the functions a baseline run reaches.

- **Decisions live in pure units; the entry point is wiring.** A new *decision* belongs in
  `PSMutation.Config.ps1` or another pure file, where it can be unit-tested and
  self-mutated on its own terms. `Invoke-PSMutation.ps1` is one function and should stay
  one function.

- **A `$script:` constant is read only in the file that writes it.** No file reaches into
  another's module state. Two did (#38), and the fix went in opposite directions on purpose,
  which is the part worth remembering: `$script:PSMutationDefaultOperators` stayed put and
  its resolver came to it, while the sandbox subtree default moved to `PSMutation.Config.ps1`
  beside its only reader and `New-PSMutationSandbox -Subtrees` became mandatory. Ask which
  side owns the default before deciding which one moves.

  *The reason given for that asymmetry no longer holds. It said the operator default could
  not move because `Get-PSMutationCandidate` is **exported** with it as a parameter default,
  so moving it would break a public promise. #48 un-exported that function, and the promise
  went with it. What is left is a weaker but real argument -- the operator vocabulary and its
  default belong in the file that owns the operators -- and if you ever want the two defaults
  symmetric, nothing external stops you now. Recorded rather than rewritten, per the practice
  above: the old reason was true when written and is worth knowing was load-bearing.*

  *This rule also used to say the cross-file reads "work only because of dot-source order".
  That was wrong -- they are inside function bodies and resolve at call time, so
  reverse-loading every file behaves identically.*

- **A file's docstring is a claim about its contents, and a guard lives with its subject.**
  When you add a function, either it fits the file's stated purpose or that file is the wrong
  home -- and if you move it, fix the docstring and the layout table above in the same commit.

  The rule for *where* is the subject, not the grammatical form: `Assert-PSMutationPester`
  guards which Pester is loaded, so it sits in `PSMutation.Pester.ps1` beside the resolution
  it shares; `Assert-PSMutationBaselineGreen` judges a baseline, so it sits beside
  `Invoke-PSMutationBaseline`. Grouping by form instead -- one file for "the guards" -- is how
  a `utils.ps1` starts, and it would have split the Pester guard from the Pester resolution
  that #38 had just finished deduplicating. Issue #45 proposed exactly that grouping; this is
  a deliberate departure from it.

- **The public surface is `Invoke-PSMutation` and the report JSON. Nothing else.** Two more
  functions used to be exported, and between them trafficked a nine-field `[pscustomobject]`
  that nothing declared, tested as a contract or versioned -- discoverable only by running the
  function and reading the output, and unchangeable once someone had. Neither was ever
  mentioned in the README, and `Set-PSMutationText` had one caller, inside this module (#48).

  Un-exporting did not dissolve that contract, it **relocated** it: the mutant rows in the
  report are a projection of the same internal object. So both surfaces are now pinned by
  tests that assert the exact field list -- the run result in `Report.Tests.ps1`, the report's
  top-level keys there too, and the mutant row in `Runner.Tests.ps1` and `Verdict.Tests.ps1`, where it is actually
  built rather than merely serialised. Widening any of the three should fail a test and be a
  decision, not a side effect of an internal rename.

  **A verdict travels with its reason.** `ExitCode` 1 means either a stale equivalence
  declaration or a score under `thresholds.break`, and for a long time nothing in the returned
  object told them apart -- so a run scoring 100% with one stale declaration failed with whatever
  the workflow had hardcoded, which was "below the break threshold", which was false. The
  explanation existed in exactly two places a CI run destroys: a summary line `-Quiet` suppresses,
  and a JSON file nothing uploads.

  `FailureReason` is now on the result, and **`Get-PSMutationExitCode` is derived from
  `Get-PSMutationFailureReason`** rather than deciding the same two rules again. Two independent
  rule sets would drift the first time a third failure mode arrived, one of them silently keeping
  the old vocabulary. Stale is reported before threshold when both fire: a score computed with a
  false declaration in it is not one to act on, so "below threshold" would send the reader to write
  tests when the config is what needs editing.

  **Both result shapes now share `Mode`, `ExitCode` and `FailureReason`.** They shared no field at
  all, and the absence failed in both directions from one cause: `if ($result.ExitCode -ne 0)`
  compared `$null` against `0` and threw on a successful recheck, while `exit $result.ExitCode`
  became `exit $null`, which is `0`, and passed with every survivor still alive. A recheck
  `ExitCode` is always `0` -- it applies no thresholds by design, and a verdict over a subset
  somebody chose is the filtered number this project exists to stop people quoting.

  `Id` is **not** contractual. It is a walk position, it has changed once already (#29), and
  its only consumer is this project's own `-RecheckFrom`.

  When someone asks for "what would you mutate?", the answer is a rendering this module
  controls -- #10's `-ListOnly` -- not a re-export of the AST walker.

- **A new file-to-file edge in `src/` is a decision, and `tests/Layering.Tests.ps1` makes you
  make it.** Every other gate is blind to DIRECTION: a shortcut call from `Operators.ps1`
  into `Report.ps1` still reaches full coverage and still survives self-mutation. The test
  holds an allowlist of file-to-file *relationships* -- one entry per pair, not per call
  site -- so adding a call between files that already have an edge is free and adding the
  first one is deliberate.

  It fails in **both** directions. An undeclared edge fails, and so does a declared edge the
  code no longer has: an allowlist describing relationships that were dropped is a document
  nobody can trust, and it silently readmits an edge later. Same argument as a stale
  equivalence declaration.

  It also asserts the graph is **acyclic**, which the allowlist alone cannot give you -- two
  edges each reasonable on their own review make a cycle between them, and nobody reviewing
  the second is looking at the first.

  Two blind spots are stated in the file rather than left to be rediscovered: the child
  runspace script is a here-string, so the parser never sees inside it, and the operator map
  is dispatched through `& $fn`, whose callee is a variable. Both are within-file today.

  The ordered list in `PSMutant.psm1` is not enforcement and never was -- every cross-file
  reference resolves at call time, so reverse-loading behaves identically.

- **The prelude every mode shares is ONE function, and the modes are what differ** (#63). Nine
  positional parameters into the recheck run and six of the same again into the loop, all
  produced by a prelude every mode needs in full before it can differ -- so each new mode
  re-listed the parts it wanted. `Get-PSMutationRunContext` produces it once; `-ListOnly` is
  then "run the prelude, render, stop" rather than a fourth argument list.

  The callees' signatures were deliberately left alone. The explicitness a reader greps for is
  worth keeping; what moved is where the values come from, not how they arrive.

  **It does not create the sandbox, and that omission is load-bearing.** The caller creates it
  outside its own `try`/`finally` with the prelude INSIDE, so a red baseline or a config path
  that never reached the sandbox removes the tree rather than leaking it. Both throw before the
  loop, which is exactly the window an inverted arrangement leaks in. A test drives the red
  baseline and asserts the removal, because the ordinary path cannot tell the two apart.

- **The root module stays a dot-sourced list. `NestedModules` and classes were weighed and
  declined**, so neither needs arguing again without new evidence. A nested Output module would
  turn one direction of `tests/Layering.Tests.ps1` into a property of the module system, but the
  test stays for every other edge, for acyclicity and for the one `Write-Host`, so it buys almost
  nothing -- and `Get-PSMutantUnloadedFile` requires every shipped `src/` file to be dot-sourced by
  the root module. Classes, even data-only ones for the candidate, config and report record, fall
  to two things this module already knows: a compiled script keeps a type literal bound to the
  first class it saw (#270), and a `using module` of the code under test cannot be reloaded (#249).
  `New-PSMutationCandidate` and the schema-validated config already give most of the typing benefit.

## Practices to preserve

These are habits the codebase already has. They are written down because they are cheap to
lose in a hurry and expensive to rebuild, and because each one has already earned its keep.

- **A comment names the failure it prevents, not the mechanism.** `# Read coverage from the
  result object; steer the XML to temp so we don't litter a coverage.xml in the working
  tree` tells you why the line cannot be simplified. `# set the output path` would not.
  This applies to `src/`, to tests, and to every reason string in
  `psmutant.self.config.json`.

  **Present tense, and no issue numbers.** A comment in `src/` states the failure that
  would happen *if the line were written differently* -- not the story of how the code
  reached its current shape. "Four operators used to supply their own description, and
  three of those said nothing about what was mutated (#28)" and "the same twelve lines
  twice (#38)" are archaeology: the reader is here to change this file, not to learn what
  it looked like before. Say what breaks if they change it. `#NN` is worse than useless
  in a shipped module -- a consumer reading `Get-Help` or the source has no access to
  this repo's issue tracker, and the number decays into a token nobody can resolve.

  The same goes for **why a file exists**, or why a function sits in one file rather than
  another. That is a fact about the repo's architecture, so it belongs here in CLAUDE.md,
  where someone deciding where to put new code will look. A file docstring says what the
  file contains and which contracts it must not widen.

  These rules are why the two practices below read as they do: they govern **this file**
  and the reason strings in `psmutant.self.config.json`, which are arguments addressed to
  a maintainer, not documentation shipped to a consumer.

  The sweep that established this also found two comments that had gone *stale* -- one
  claiming `Get-PSMutationCandidate` was exported, one claiming the lint gate filtered by
  severity, both true when written and both false for months. History narration ages badly
  in exactly this way, which is the second reason not to write it.

- **A corrected reason says what it used to claim.** When a stated reason turns out to be
  wrong, the replacement records the old claim and why it was wrong rather than quietly
  overwriting it. The sandbox exclusion in `psmutant.self.config.json` has been through
  three reasons and says so. This is what stops the same wrong conclusion being
  rediscovered, and it is the single most useful thing in the repo for a new reader.

- **A comment says why the code is right; why it was once wrong goes in the CHANGELOG or the
  issue.** State the invariant and the wrong assumption it kills. "Used to", "this comment
  previously claimed" and how a bug was found are history, and history in a comment goes stale
  without anything failing: `PSMutant.psm1` said nothing enforced the layering long after
  `tests/Layering.Tests.ps1` did, and `PSComplexity.psm1` said "these four" over fifteen files.
  `CLAUDE.md` is not a home a comment can lean on for a reader of the package, because it does not
  ship. Where the wrong assumption is genuinely tempting -- the sandbox name, Pester left out of
  `RequiredModules` -- keep the whole argument: beside the code is the only place it gets read.

- **Review by lens, not by file.** A pass over the same files with the same question finds what
  the last one found. Pointing an unused question at the project -- what does a hostile local
  user get, what does this cost per mutant, what does a monorepo layout do to it -- returned
  seventeen issues at once, two of them outranking everything already in the backlog. Both were
  in code that had been read many times and was at 100% coverage and 100% self-mutation.

- **Record what you could not break, and check the negative for vacuity before believing it.**
  A confirmed negative is worth as much as a finding and costs as much to establish, and without
  it the same ground gets re-dug. The sandbox sweep deletes the *name* and not the target, so a
  planted symlink does not redirect it; a hard kill leaves tracked source byte-identical **by
  construction** rather than by cleanup, since the real files are never opened for write; no
  config value reaches an eval sink; zero mutants scores 0% and exits 1, not a vacuous 100%; two
  concurrent runs never sweep each other's live sandbox; a name match in the sweep is anchored;
  and scoring is linear, not quadratic. That is the whole list -- it used to live in `ROADMAP.md`
  on a `docs/sequencing` branch, which was retired once every issue it sequenced had closed, so
  a newly confirmed negative is recorded here.

  The vacuity check is the part that is easy to skip. "I changed X and nothing broke" means
  nothing until you have also confirmed that a change which *should* break it does -- a fixture
  that cannot fail proves the same thing about every hypothesis.

- **A `process` block costs a nesting level, and cognitive complexity charges for depth.** Wrapping
  `Invoke-PSMutation`'s body to add pipeline binding took the identical code from 15 to 16 against
  this repo's own 15/15 ceiling. The body moved to `Invoke-PSMutationRun`; the public command is
  binding and streaming only, at 1/0. That also keeps the diff readable -- a `process` wrap
  re-indents every line it encloses, and `git diff -w` becomes the only way to review it.

  **`$PSBoundParameters` must be passed, not asked, across that boundary.** Inside the extracted
  function it answers about THAT function, which would silently lose the distinction between an
  omitted `-ChangedFile` and an empty one -- the distinction the whole refusal rests on.
