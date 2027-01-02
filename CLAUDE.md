# PSMutant: guide for AI assistants

Mutation testing for PowerShell, published to the PowerShell Gallery. It injects small faults into a
source file and scores how many the Pester suite catches.

**This file holds the rules. The reasons, measurements and history are in
[docs/decisions/](docs/decisions/README.md).** Read the linked file before you change the area it
covers or argue with a rule. A new rule goes here in a line or two, its reason goes there.

## The rule that matters most

**The numbers are the product. PSMutant holds itself to 100% line coverage and 100% self-mutation
(`thresholds.break` is 100). Every file in `src/` is measured and mutated, without exception.** If
something truly cannot be measured, say so in one place with the reason. Every exclusion in
`psmutant.self.config.json` carries a written reason; check an existing one before trusting it.

## Before you push

- Run the suite as CI does: `$ErrorActionPreference = 'Stop'`, whole `tests/`, 0 failures.
- `tools/Invoke-PSMutantAnalyzer.ps1`: every severity, throws on a finding.
- `tools/Measure-PSMutantCoverage.ps1`: 100%.
- PSComplexity: at most 15 cyclomatic and 15 cognitive per function.
- Self-mutation. While developing: `tools/New-PSMutantScopedConfig.ps1 -Since HEAD` for a changed
  file, `-RecheckFrom <report>` for a fixed survivor. Before a pull request: the scoped run over what the
  branch changed. The whole `psmutant.self.config.json` runs in CI and must pass there; it need not run
  locally. A scoped run is never the gate.
- CI is the last gate, not a way to find out whether something works. It also checks reversed order,
  each block alone, parity with PSComplexity, and every supported Pester and PowerShell minor.

More: [developing](docs/decisions/developing.md), [gates and CI](docs/decisions/gates-and-ci.md),
[coverage](docs/decisions/coverage.md).

## Branches, versions, releases

- `feature/<name>` or `bugfixes/<name>`, one issue per branch, pull request into `main`.
- Bump `ModuleVersion` in the pull request: bugfix is patch, new surface is minor. Write
  `CHANGELOG.md` by hand.
- **No bump and no changelog entry when nothing a consumer runs changes**: only `.github/`, `tools/`,
  `tests/`, a config, this file or `docs/`, only `README.md`, or only comments in `src/`.
- `ReleaseNotes` is generated from the changelog with `tools/Test-PSMutantRelease.ps1 -Apply`. Each
  `### For consumers` entry is a paragraph that opens with a bold sentence. Edit the changelog only,
  and don't paste pull request summaries together.
- Before adding under `[Unreleased]`, check that the version below it is on the gallery.
- **A published gallery version cannot be withdrawn, so `publish.yml` keeps every gate before it**: the
  suite, all tests on every supported PowerShell on Windows, Linux and macOS, CI passed for that exact commit, tag
  equals `ModuleVersion`, release consistency, and a real mutation run of the staged package that must leave
  survivors. A version already on the gallery is skipped with a warning. It never cancels a run in progress.
- The bump rules and `-ChangedFile` (never a git ref) are the same in PSComplexity. Change both or none.

More: [releases](docs/decisions/releases.md).

## Pester

- **The test estate** is pinned to exactly **6.3.0**. Bump `.github/pins.env`, this sentence and the
  README together; a test compares them.
- The module runs under the consumer's Pester, 5.2.0 or later, also with several installed. Only
  `src/PSMutation.Pester.ps1` decides which Pester: accept a loaded one, and hand children the
  **manifest** path of that one. Never list Pester in the manifest's `RequiredModules`.
- Detect a Pester feature by its presence, never by version.
- Coverage keeps `UseBreakpoints = $true`; a nested Pester run destroys the default tracer.
- A child that gives no verdict or cannot load Pester is an error, never a kill. The
  compatibility gate proves it with a fixture that **must** leave survivors; keep that.
- **Never change the Pester in the caller's session.** Only a Pester that PSMutant starts itself may be
  adjusted.

More: [Pester versions](docs/decisions/pester-versions.md).

## Code

- **Mutants never touch tracked source.** Everything runs in a temp sandbox. Keep the end-to-end test
  that proves the source is byte-identical.
- Decisions go in small pure functions with tests; `Invoke-PSMutation.ps1` is wiring only. The
  start-up every mode shares is one function, `Get-PSMutationRunContext`; its caller creates the
  sandbox and cleans it up in a `finally`.
- The public surface is `Invoke-PSMutation` and the report JSON. Tests pin their fields; widening
  them is a decision. `Id` is not part of the contract. A verdict carries its reason, and the exit
  code follows from that reason.
- A new `src/*.ps1` goes in the list in `PSMutant.psm1`, in dependency order. Keep that list: no
  `NestedModules`, no classes. A new call between two files needs an entry in
  `tests/Layering.Tests.ps1`, one per pair of files, and the graph has no cycles.
- A `$script:` value is read only in the file that writes it. A function lives with its subject, not
  its form; if the file's docstring no longer fits, fix it.
- ASCII only in `src/`, `tests/` and `tools/`. A ternary only when it fits on one line.
- File headers in `src/` are `#` lines: a `<# #>` block above a function becomes its help. Help names
  only topics that ship; there is no `about_` topic, the schema describes the config.
- A comment says which failure the line prevents, in the present tense, with no history and no issue numbers.
  History goes in the changelog or the issue; why a file exists goes in `docs/decisions/`. Where a wrong
  assumption is tempting (the sandbox name, Pester not in `RequiredModules`), the whole argument stays beside
  the code. A corrected reason there or in the self config says what it used to claim.
- Test a claim about PowerShell or .NET before designing around it. When a check finds nothing,
  first prove that it can find something, then record the result. Review with a new question, not by
  rereading the same files.

More: [overview and architecture](docs/decisions/overview.md).

### PowerShell traps

- `return , $array` keeps an empty result an array; `return @()` gives `$null`. Callers of the comma
  form **assign**: never wrap in `@( )`, never pipe. Declare `[OutputType([string[]], [object[]])]`.
- `$null | ForEach-Object` runs once. Use `foreach` for a property, or declare why it cannot be null in
  `tests/NullPipeline.Tests.ps1`.
- A script block reads variables from whoever **invokes** it. Pass values as data, not with
  `.GetNewClosure()`, which loses `$script:`.
- `$PSBoundParameters` belongs to its own function; pass it on. A `process` block costs a nesting
  level, so keep the body in another function.
- A mandatory array that can hold only nulls needs `[AllowNull()]`; one that can be empty needs
  `[AllowEmptyCollection()]`.

More: [PowerShell traps](docs/decisions/powershell-traps.md).

## Running mutants

- One execution path: a serial run is a pool of one. One sandbox per worker, with **both** source and
  tests taken from that copy, and a copied candidate.
- **Tests run only in a worker process, never in the user's own**, also with one worker, in the baseline and when
  `-Incremental` measures. The location and culture are passed on for every run.
- A worker process has its own temp folder, given to it at its start, and removed as a sandbox is.
- `workers` is opt-in and defaults to 1. More than one is only right when the tests touch nothing
  outside their sandbox and their temp folder: no fixed port, no path written out in full. Otherwise verdicts are wrong without
  an error.
- Results are recorded in candidate order into a list the caller owns. The partial report is written
  from a `finally` (`catch` misses Ctrl-C) and never has a score.
- Close a worker by **removing** its key, over a snapshot of the keys. A timeout discards only that
  worker, without waiting. A worker, dead or alive, is ended through its process, an
  idle one after its runspace is closed; a runspace is disposed only once it is closed or knows that the process is gone.
- The renewal count (500 mutants per process) is a decision; don't raise it.
- The baseline gives each test file its own Pester run, never in this module's scope: in a clean runspace
  of a worker process, **side by side only in separate processes**, each with its own sandbox copy. Side by side
  in one process they fill its script cache, and covered lines go missing. A file that only passes after
  another is refused, with a clear message. Close those processes before the first mutant; map their covered
  lines to the primary sandbox. A folder with a hidden test file runs whole.
- The baseline runs the test files that cover the files of the run, and the others only when a mutant is on a line
  that these do not reach (`Get-PSMutationMeasuredSelection`). Never leave out such a mutant without asking them.
- Before the loop, not inside it, every worker proves each covering suite green, through the same shell
  preparation a mutant uses (`Get-PSMutationSuiteShell`). Then each suite runs once more, in one worker, to
  meet what a later suite or its own first run left behind. All workers are ready before the first one starts.
- Escape every path given to Pester in all three places. For source files, `Use-PSMutationLiteralBreakpoint`
  is needed too: only in the baseline's own Pester, and only when a path needs it.
- Code under test is read afresh: remove the sandbox's modules before each run, and refuse what cannot be
  reloaded.
- **A mutant in a file with a class or enum, and its check, each run in a new process that nothing else uses**.
  Don't change the text of scripts instead: that missed `using namespace`. The time
  limit of such a file is measured in a new process too.
- A run in a process of its own starts that worker's next process ahead (`Start-PSMutationNextProcess`), and so
  does the baseline once its last test file has started. It only loads Pester, and it is handed out once.
  The parent opens its runspace only once that process says it is ready, and never waits for one that has ended.
  Never wait for a worker without watching its process: the answer may never come. So call no `Open()`,
  `OpenAsync()` or `Invoke()` on the run's own thread.
- The child body is a script block with parameters, never a string or lines added to it.
- A mutant that runs out of time counts as killed, so a limit that is too short makes the score too good.
  One timeout never decides: the mutant runs again under the same limit, with nothing beside it.
- **A kill that names no failed test counts only when a second run says it too**: a timeout, a dead worker, a
  file that failed outside its tests. Before its next mutant that worker gets a new process **and** a new
  sandbox copy, in a new folder. Copies come from the spare one, made after the green check, in which no
  test runs. Never record the first run, not even in a partial report. A worker whose Pester was replaced
  is closed too.
- **Every mutant starts from the same files and variables.** Before each one the worker's copy is made equal to
  the spare one (`Restore-PSMutationSandbox`: never through a link; what cannot be put back means a new copy).
  After each run the child puts environment and global variables back, unless that run loaded a module.
- **A kill counts only when the unmutated covering tests pass in the same worker**, right before the mutant or
  after it. That check runs after at most 25 mutants (a decision), before other tests, and at the end. When
  it fails, nothing since the last good one is recorded: replace the worker and run those mutants one by one,
  each right after a check that passed. A failure in a new worker with nothing beside it stops the run.
  A worker takes the first mutant left, never by preference one with its own tests.
- Scale by workers only a time measured **alone**, and never scale the floor. The limit per mutant comes from
  the baseline's `WallSeconds`, not from the sum of the files. The run limit is divided by the workers. A
  limit below the unmutated suite's own time is refused, not raised. The run limit is loose, grows
  with what cannot be foreseen (checks, further runs, new workers), and is checked between mutants. The scheduler waits for the soonest deadline; it does not poll.
- Every mutant runs its **whole** covering files. Don't start with, or run only, some of the tests: that
  counted surviving mutants as killed, twice. A killer list is complete only when `killersComplete` says
  so; only then may `testsWithoutKills` exist.
- Changing `workers` (3 in the self config) needs the same mutant count and the same verdicts as a
  serial run, not just the same score.

More: [runner and workers](docs/decisions/runner-and-workers.md).

### Process, state and concurrency

1. One sandbox per worker keeps mutants apart, not serial running.
2. Rows live in the caller's list; the report is written once at the end, or on interruption.
3. Only documents at a path the caller named (such as `reportPath` and `sarifPath`) leave temp. SARIF
   is written only by a run that scored; a `-ChangedFile` run writes the `.changed` sibling.
4. The process id decides both who owns a sandbox and whether that owner is alive.

Every temp file goes in the sandbox or deletes itself: the sweep only finds known names.

## Sandbox and paths

- The sandbox name has 128 bits from `RandomNumberGenerator`, not `Get-Random` and not a GUID: nobody may be
  able to predict it. An existing path is refused, never cleared. After creation it must be a plain directory.
  The sweep skips links and sandboxes of a running process, and still accepts the old name form. Nothing is
  removed whose name is not that of a sandbox.
- Delete a sandbox only through `Remove-PSMutationFolder`: links first and one by one, because `Remove-Item -Force`
  clears the marks of the user's own file behind one. File times never prove an owner gone within a day: a clock
  can be set back.
- Every config path goes through the mapper, which checks that the **result** is inside the sandbox.
- Convert sandbox paths to repository paths at one point, before they reach a report. Compare paths
  only in the same form.

More: [sandbox and paths](docs/decisions/sandbox-and-paths.md).

## Output

- Functions return lines with a **role**, never a colour. `src/PSMutation.Output.ps1` holds the only
  `Write-Host`. An unknown role throws; a new role is a promise to every renderer.
- `-Quiet` is handled only in `Write-PSMutationOutput`; callers pass it on. Annotations are the one
  exception: they are not silenced. They have no colour and read `-Data`, never the text. The renderer gets
  its format passed in and never reads the environment.

More: [output](docs/decisions/output.md).

## Operators

- A new operator is a function plus an entry in the operator map, with candidates only from
  `New-PSMutationCandidate`, which also writes the description. It reads the shared node index and
  does not walk the tree again.
- **Never add an operator to the default set without a major version.** Changing operators renumbers
  mutants, so older reports cannot be rechecked.
- Nothing mutates the condition of a `while`, `for` or `do`; the list of a `foreach` is mutated. A change in which
  code gets mutants moves `$script:PSMutationNumberedSince`. Force a `switch` clause to `{ $true }`, never to `$true`.
- Judge an operator's reach on a consumer's code, not on this repository.
- A file with no candidates and a file emptied by coverage are different; report both.

More: [operators](docs/decisions/operators.md).

## Config, commands and schemas

- `schemas/v1/config.schema.json` **is** the config format, read at run time. A new key goes there and
  in the README table, with no copy in code. A missing schema throws. Check in this order: key name,
  missing or empty, schema.
- An unknown key or operator is an error that names it, never a warning. A `tests` key must name a file in
  `mutate`; `_` comments are allowed only at the top level.
- Compare resolved values, never raw ones. Each value has a resolver with a documented default and a
  test for it; test `$null -ne` where `0` or `''` is valid. `thresholds.break` may be absent. A default
  of `$false` needs no guard for an absent key.
- Changing a threshold, operator set or message? Search `README.md`, this file, `docs/decisions/` and
  `examples/psmutant.config.json` in the same commit.
- `-ChangedFile` takes a list, never a git ref. An empty list is refused; a list without mutated files
  passes and says so.
- Argument refusals are one ordered decision, `-SourceRoot` first. Try a new parameter's binding in a
  scratch function first; `PSPath` is not an alias.
- `-ListOnly` answers what the run would do, coverage filter included.
- `schemaVersion` moves when a field changes meaning, disappears or becomes required, or an enum
  grows; not for an optional field. A version that never shipped may still change. Older schemas keep
  shipping. The report's and baseline's versions are separate.
- Extra properties are allowed in the report schema, refused in the config schema. Make a misleading
  report impossible in the schema, such as a partial one with a score.
- Schemas: validate the report **file**, not a parsed object. Test that a new rule can fail:
  `Test-Json` ignores `not`. Prefer a type union to `oneOf`, and key a condition on the common shape.
  Validate a document with every value the writer can produce. A description says what the field is.

More: [config and commands](docs/decisions/config-and-commands.md),
[schemas](docs/decisions/schemas.md).

## Scores, equivalents and baselines

- An equivalent is a claim with a written argument, verified first. It fails when killed, unmatched or
  ambiguous. Key it `File:Function:Description`, by line only when that is ambiguous or outside a function.
- A baseline lists surviving mutants, not a score, in its own file. It is debt, not equivalence, and
  one mutant cannot be in both. A fixed entry or a file that left the scope is a fault.
  `-UpdateBaseline` writes on a failing run too.
- A scoped run judges only declarations in its scope. Per-file scores call `Get-PSMutationScore`.
- A stale equivalent is reported before a missed threshold.
- A recheck applies no threshold: its exit code is always 0.
- Resume and merge refuse a report whose kills `killersFirst` can have decided. That setting is gone; the
  report always says `false`.
- Resume and merge share one staleness guard. Check compatibility in both directions.
- An incremental key covers the files a suite really ran, as measured. Every other file of the project counts for all
  suites, whatever its kind, as it was before the first test ran.
- One decision drives both the coverage tracer and the candidate filter. A line counts as covered when
  the innermost command around it ran; `[Parameter()]` and `[CmdletBinding()]` arguments follow the body.

More: [verdicts and baselines](docs/decisions/verdicts-and-baselines.md),
[coverage](docs/decisions/coverage.md).

## Workflows and tools

- Every gate is a committed script in `tools/`. Its pass or fail decision is a pure, tested function in
  `tools/GateDecisions.ps1` or `tools/shared/`, nowhere else. The scripts around them are not mutated.
- `tools/shared/`, `src/shared/` and `tests/<name>.Tests.ps1` of each file in `src/shared/` are the same, byte
  for byte, in PSComplexity. Change one there too. Names start with `Gate` in `tools/shared/` and with `Shared`
  in `src/shared/`; both folders call nothing outside themselves.
- Versions and lint paths come from `.github/pins.env`, never inline. Action SHAs are pinned per
  workflow. Install a pinned module only if missing, assert it is there, and
  import it with `-RequiredVersion`.
- The lint gate refuses to run over nothing; empty input must never look like a pass.
- Exclude a lint rule by name with a reason, never by severity.
- Don't write a count that changes into prose; let a script print it.
- The unit tests run in two processes, `tools/Invoke-PSMutantUnitTest.ps1`: the slow files it names, and
  every other file. An exit code of 0 is no pass; each process has to say that all its files ran.
- Every workflow has a concurrency group and `timeout-minutes`.
- The branch ruleset and `publish.yml` read one check, `test`. A new job in `ci.yml` goes in its `needs`,
  and every job and step in `$script:PSMutantJobStep`.
- CI divides self-mutation into the parts of `tools/MutationParts.ps1`. All parts together are the gate.
  A part mutates its files whole, and a file is in exactly one.
- The gate plan lists **safe** paths; an unknown path or empty list runs everything. Only pull requests
  are planned or reuse `main`'s verdicts. A pull request that changes a data file
  in a sandboxed folder reuses nothing. Skip with `if:` in the job, never with `paths:`.
- The order gate runs the suite reversed **and** compares the environment before and after. It has two processes too, over
  other parts than the unit tests, so files that are apart in one run are together in the other, except the
  slow files that either run names against those of the other.
- Failure messages name environment variables, never their values.
- `src/` and the tests of the module must work on PowerShell 7.0 and later: use the form that means the same on
  all, never a branch on the version. A test may not be skipped on an older one,
  except with the tag `NeedsPowerShell7.4` when its tool (`Test-Json`) cannot do it there.
- A compatibility leg is the newest patch of its minor. An exemption carries a reason that is checked.
- GitHub release lists are paged, `@(Invoke-RestMethod ...)` nests, and `Find-Module` versions are
  strings.

More: [gates and CI](docs/decisions/gates-and-ci.md).

## Tests

- A test must fail against the broken code. Name the failure it prevents, and call what its title says.
- A covering suite needs only `src/`, `tests/` and `schemas/`, and is cheap: mock the
  child, and let an existing test carry a new check before starting another worker process.
  `EndToEnd.Tests.ps1`, `EndToEndProjects.Tests.ps1` and `Mutant.Tests.ps1` are not covering suites.
- "This is filtered" needs one filtered and one kept item in the same call, through the real entry point.
- Suites run beside themselves: never write `$env:` or name a fixture after `$PID`; use a GUID. Fixture
  paths are absolute and under temp.
- Setup and helper functions go in `BeforeAll`, not loose in the file or `Describe`. Every `Describe`
  and `Context` must pass alone, in any order.
- Use Pester 6 `Should-*` only. There is no `Should-NotThrow`: assert the result. `Should-BeCollection`
  compares the order; add `-IgnoreOrder` when the claim is a set. `Should-Be` refuses collections.
  `Should-BeTrue` is strict. **Fixture source stays classic `Should -Be`**, as it runs under Pester 5.
- Test `$null` in its own `It`, not in `-ForEach`. For an empty array assert the type, not `.Count`.
- `-BeLike '*[3/10]*'` is a character class; use an escaped `-Match`. Anchor a message pattern at the
  first word, or a `+ -> -` mutant survives.
- A mock with a filter needs a default mock too. A throwing property getter gives `$null`, not an error.
- A broken fixture starts from a valid one; assert that it differs. Match line content, not `\r\n`.
  Shape fixtures like real output.
- A loop that waits gets a quick test that fails when it never ends, before any test that runs it for real.
- Move clock arithmetic and unreadable streams into a pure function. Test each arm of a `max()` at its
  limit.

More: [writing tests](docs/decisions/writing-tests.md).

## Layout

| File in `src/` | Holds |
|---|---|
| `Invoke-PSMutation` | the public command; wiring only |
| `shared/Link`, `shared/Document` | where a path leads; writing a document, and a name as SARIF's URI. The same in PSComplexity |
| `PSMutation.Operators` | syntax tree to candidates. Pure |
| `PSMutation.Config`, `.Glob`, `.Inline` | config, path patterns, equivalents written in the code |
| `PSMutation.Sandbox` | create, map, sweep |
| `PSMutation.Pester` | which Pester, and the child's contract |
| `PSMutation.Coverage` | covered lines, the mutants on them, which tests cover a file |
| `PSMutation.Verdict` | what an outcome says about a mutant, and its row. Pure |
| `PSMutation.Schedule` | what a worker does next, and when a verdict counts. Pure |
| `PSMutation.Runner` | workers, mutant loop |
| `PSMutation.Preparation` | before the first mutant: baseline, check of every worker, reload refusal |
| `PSMutation.Recheck`, `.Incremental` | `-RecheckFrom`; reuse of earlier verdicts |
| `PSMutation.Report`, `.Sarif`, `.MutationTestingReport` | scoring and the published formats |
| `PSMutation.Output` | the console, and the only `Write-Host` |

`schemas/` holds the published formats, `tools/` the gate scripts. `psmutant.self.config.json` maps
each source file to its covering suites.
