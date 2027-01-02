# PSMutant

**Mutation testing for PowerShell.** The metric that proves a test would *catch a bug*,
not merely *run the line*.

Line/branch coverage only tells you a line executed. PSMutant injects small faults
("mutants") into your scripts — flip `-eq` to `-ne`, `$true` to `$false`, `5` to `6`,
drop a `-not` — and checks whether your Pester suite **fails**. The percentage it catches
is your **mutation score**: the share of injected bugs your tests would actually stop.

It's built on PowerShell's own AST (no Python, no external parser — StrykerJS is JS-only),
and every mutant runs inside a **throwaway sandbox**, so your source is never modified,
even if a run is interrupted.

> To our knowledge, PSMutant is the first mutation-testing module on the PowerShell Gallery.

## Install

```powershell
Install-Module PSMutant -Scope CurrentUser
```

Requires PowerShell 7.0+ and Pester 5.2+. Both floors are executed by a CI gate rather than
declared -- one leg per supported minor of each. On PowerShell 7.0 to 7.3 use Pester 5.x:
Pester 6 fails there with `Unable to find type [PesterConfiguration]`, which is Pester's
constraint rather than this module's.

**Windows PowerShell 5.1 is not supported.** The module's own source uses the ternary operator, which
5.1 cannot parse, so it fails to load rather than running degraded. Support would be much work, and is
not planned until someone needs it ([#247](https://github.com/Fortigi/PSMutant/issues/247)).

**PSMutant does not import a Pester for you, and does not declare one as a required module.**
It runs under whichever Pester >= 5.2.0 your session already has, and only imports one if none
is loaded at all. That is what makes the >= 5 promise real: a manifest dependency is a
*minimum* that PowerShell satisfies with the newest version installed, so declaring one would
mean choosing your Pester before you got a say. The trade is that `Install-Module PSMutant`
will not install Pester for you -- `Install-Module Pester -MinimumVersion 5.2.0` if you need
it, which is also what the error message says.

## Use

Create a config pointing at the pure modules you want to test and the Pester files that
cover them (see [`examples/psmutant.config.json`](examples/psmutant.config.json)):

```json
{
  "mutate": ["src/MyModule.Transform.ps1"],
  "tests":  { "src/MyModule.Transform.ps1": ["tests/Transform.Tests.ps1"] },
  "coveredLinesOnly": true,
  "thresholds": { "high": 85, "low": 70, "break": null },
  "reportPath": "reports/ps-mutation.json"
}
```

Run it from your repo root:

```powershell
Import-Module PSMutant
$result = Invoke-PSMutation -ConfigFile ./psmutant.config.json
"$($result.Score)% ($($result.Killed)/$($result.Total))"
exit $result.ExitCode        # 0 unless thresholds.break is unmet, or a declaration went stale
                            # $result.FailureReason says which: None | StaleEquivalents | BelowThreshold
```

Survivors are printed with `file:line` and the exact source→mutant change — each is a
missing assertion, an equivalent mutant (a change that can't alter behaviour), or dead code.

### Gating a monorepo, one package at a time

```powershell
Get-ChildItem ./packages -Directory |
    Invoke-PSMutation -ConfigFile ./psmutant.config.json -Quiet |
    Where-Object ExitCode -ne 0
```

`-ConfigFile` binds from the pipeline by value and by property name, and `-SourceRoot` by property
name with `FullName` aliased — so a list of configs, or a list of directories, each becomes an
independent run with its own sandbox, baseline and report. They are processed **as they arrive**
rather than collected first, so twenty packages give the first verdict in the time the first run
takes. One result object per config; fold them if you want a single answer:

```powershell
$worst = $configs | Invoke-PSMutation -Quiet | Sort-Object ExitCode -Descending | Select-Object -First 1
```

`PSPath` is deliberately **not** aliased. It is provider-qualified
(`Microsoft.PowerShell.Core\FileSystem::/x`), and every path in the config resolves against
`-SourceRoot`.

**`-SourceRoot` must be a directory.** Piping *files* binds `-ConfigFile` by value **and**
`-SourceRoot` from the same object's `FullName`, which would point the root at the config file —
so that is refused by name rather than surfacing later as a puzzling sandbox error.

To check only what a pull request changed, pass the same list to every package. git names files from
the repository root, and each run picks out the files of its own package:

```powershell
$changed = git diff --name-only origin/main...HEAD
Get-ChildItem ./packages -Directory |
    Invoke-PSMutation -ConfigFile ./psmutant.config.json -ChangedFile $changed -Quiet |
    Where-Object ExitCode -ne 0
```

A list made inside the package with `git diff --name-only --relative` works too. When a name fits both
ways, such as `pkg/a.ps1` in a package `pkg` that has a folder `pkg` of its own, both files are checked.
The keys of `-ChangedLine` are read the same way. A package or folder reached through a link or junction
is found under its real name too.

**A submodule needs a list of its own.** git lists a changed submodule as its folder and not the files in
it, so pass what `git diff --name-only` prints inside the submodule.

### Gating a pull request on what it changed

```powershell
$changed = git diff --name-only origin/main...HEAD
$result  = Invoke-PSMutation -ConfigFile ./psmutant.config.json -ChangedFile $changed
exit $result.ExitCode
```

`mutate` is intersected with what changed, and everything follows: only those files are enumerated,
hashed and answered for. It answers the question a reviewer actually has — **are the lines this PR
introduced tested well enough?** A whole-repo score cannot answer that, and a whole-repo score is
what makes people turn the gate off.

**You compute the diff.** There is deliberately no `-ChangedSince <ref>`: a diff is not a fact this
module can work out. It needs a base, and every way that goes wrong goes wrong in *your*
environment — a shallow clone where the ref was never fetched, a detached HEAD, a merge base that
is not the one the reviewer sees. Resolving it here would turn those into a mutation tool refusing
to run, several layers from the shell where they can be fixed.

**An empty list is refused**, because `git diff` against a ref that was never fetched prints
nothing and exits 0 — and read as a pass, that is a green gate that measured no mutants at all. A
list that *holds* files, none of which are in `mutate`, is a different situation: an ordinary
documentation change, which passes and says so.

**Leave git's `core.quotepath` on**, which is its default. Turned off, a console with another code
page can damage a name such as `src/café.ps1`. A PowerShell name outside ASCII, or with a `?` in it,
that arrives without git's escapes and matches no file is refused, because the file it stood for would
go unchecked.

**A name that is no file on disk is listed in the output**, and the run goes on. That is right for a file the
change deleted. For any other name, nothing was checked. `-Quiet` does not hide this line.

**A PowerShell file on another drive or network share than the project is refused.** It can be the same
folder under another name, as with `subst`. Name it as git does, or through the drive of `-SourceRoot`.
When `mutate` reaches a file through a link to another drive, a changed file with the same name and content
counts as that file, and it is then mutated whole.

**Only the tests that cover those files run first.** The other test files run only when a mutant is on a line
that these do not reach and `coveredLinesOnly` is on, because another test may reach it. So a red test of
another file does not always stop the run, and when nothing in `mutate` changed, no test runs. Keep a step
that runs your whole suite.

The score is real — every mutant in those files was evaluated — but it is not the project's. So the
report goes to `<report>.changed.json` and never the project's file, `mode` is `"Changed"`, and
`changedFiles` sits beside the score in both the document and the result object. The schema
*requires* it there: a percentage over part of a tree that does not say which part is the number
this module exists to stop people quoting.

An accepted survivor in the `survivorBaseline` is called fixed only when the run mutated its file,
because nothing looked at the others. One whose file is no longer in `mutate` still fails the run.

It cannot be combined with `-RecheckFrom`, `-UpdateBaseline` or `-MergeIntoBaseline` — folding a
scoped run's survivors into a whole-project baseline would record "no survivors" for every file the
run never looked at. `-ListOnly` *is* allowed, and previewing what a PR would mutate is the cheapest
use either has.

#### Narrowing to the changed lines

```powershell
$lines  = @{ 'src/a.ps1' = 12, 13, 40; 'src/gone.ps1' = @() }
$result = Invoke-PSMutation -ConfigFile ./psmutant.config.json `
    -ChangedFile 'src/a.ps1', 'src/b.ps1', 'src/gone.ps1' -ChangedLine $lines
```

`-ChangedLine` takes a hashtable: each key a file named the way `-ChangedFile` names it, each value
the line numbers that changed in it, counted from 1. **You compute the lines**, for the reason you
compute the diff — the hunk offsets need the same base.

It **refines** `-ChangedFile` and never replaces it:

- Without `-ChangedFile` it is refused, and so is a key that names no file of `-ChangedFile`, and a
  line number that is not a whole number from 1 up.
- A file of `-ChangedFile` with **no key** is mutated whole — the shape for a file you want measured
  in full, such as one just added to `mutate`.
- An **empty list** is allowed: the file changed and no line of it is left, as after a pure
  deletion, so it yields no mutant.

A mutant is kept when **any** changed line lies between its first and its last line, inclusive. Those
are the lines of the code it replaces, not of the whole statement. When a condition spans three lines
and changed on the third, `ConditionForcing`, which replaces the condition, keeps its mutants; a
mutant of one operator or number in it is kept only when its own line changed. The others are
taken out after numbering, so every kept mutant has the id a full run gives it. They are counted per
file as `Unchanged` — on the `-ListOnly` result as well — and the scoped report records the lines as
`changedLines` (file to sorted line numbers) and the count as `skippedAsUnchanged`, which is
excluded from `total` and from both scores as `skippedAsIgnoredCall` is. Everything `-ChangedFile`
refuses is refused here too, `-Incremental` and `-ResumeFrom` included.

When no mutant is on a line you named, as after a changed comment or a pure deletion, there is
nothing to score and the run passes, whatever `thresholds.break` says. A mutant that is on such a
line and that no test covers still counts against it.

A declared equivalent whose mutant is on a line you did not name is not evaluated, so it is not
called stale, and an accepted survivor in the `survivorBaseline` is not called fixed. A declaration
that matches no mutant at all still fails the run.

### In CI: survivors on the pull request

Two ways to put a survivor in front of a reviewer instead of in job-log scrollback. Both list
**survivors only**, never killed mutants, and both are worth having: annotations need no setup,
and the SARIF log keeps a history.

**Annotations, automatically.** Under GitHub Actions (`GITHUB_ACTIONS=true`) each survivor is
also printed as a `::warning file=...,line=...::` workflow command, which GitHub shows on the
diff. Under Azure Pipelines (`TF_BUILD=True`) it is a
`##vso[task.logissue type=warning;sourcepath=...;linenumber=...]` command, which appears in the
build summary linked to the line. Neither is printed anywhere else, so a developer's console stays
clean. `-Quiet` does **not** silence them: it exists to keep a CI log short, and CI is where a
survivor most needs to be seen.

**A SARIF log, when you ask for one.** Set `sarifPath` and the run also writes a SARIF 2.1.0 log of
its survivors, which code-scanning services turn into alerts that open, persist and close across
runs:

```json
{ "reportPath": "reports/ps-mutation.json", "sarifPath": "reports/ps-mutation.sarif" }
```

- One rule per operator the run applied (`PSMutant/BinaryOperator`, ...), so a team can suppress
  one operator's findings without the others.
- `warning` level: a survivor is a gap in the tests rather than a defect in the code.
- A declared equivalent produces no alert. The config already argued it, and the report still
  lists it.
- Each alert is fingerprinted by `file:function:description`, the same address an equivalence
  declaration uses, and **never** by mutant id or line. Ids renumber and lines move whenever
  anything above them changes, and an alert keyed on either would close and reopen on unrelated
  edits. Identical mutations in one function are numbered `#1`, `#2` so neither swallows the other.
- `run.properties` carries the score, killed, survived and total, so the log can be read on its own.
- A run with no survivors writes a log with no results. That is what closes the alerts it used to
  have.

**Which runs write one.** A full run writes `sarifPath`. A `-ChangedFile` run writes
`<name>.changed.sarif` beside it, never over it: uploaded as the project's log, a few files'
survivors would close every alert in every other file, because a code-scanning service reads a
missing result as a fixed one. A `-RecheckFrom` run, a `-ListOnly` preview and an interrupted run
write **none**, for the same reason.

**The log carries no category (`automationDetails`), deliberately.** On GitHub a category in the
file overrides the one the upload step names, so a fixed one would make two PSMutant uploads in one
repository replace each other. Name it in the pipeline:

```yaml
# GitHub Actions
- uses: github/codeql-action/upload-sarif@v3
  if: always()
  with:
    sarif_file: reports/ps-mutation.sarif
    category: mutation
```

```yaml
# Azure Pipelines, with GitHub Advanced Security for Azure DevOps
- task: AdvancedSecurity-Publish@1
  condition: succeededOrFailed()
  inputs:
    SarifsInputDirectory: '$(Build.SourcesDirectory)/reports'
    Category: 'mutation'
```

Without Advanced Security, install the *SARIF SAST Scans Tab* extension and publish the directory
holding the log as a pipeline artifact named exactly `CodeAnalysisLogs`. Each run then gets a
*Scans* tab. That view is per run: there is no alert history, and nothing closes when a survivor
is killed.

Either way the upload step needs `if: always()` / `condition: succeededOrFailed()`. A run that
fails its `break` threshold is exactly the run with findings, and a step that runs only on success
uploads them on every build except the ones that have any.

[`examples/azure-pipelines.yml`](examples/azure-pipelines.yml) is a complete Azure pipeline. It
covers a full run on `main`, a `-ChangedFile` run on pull requests (which needs `fetchDepth: 0`,
because Azure Pipelines checks out shallow and detached by default), and both ways of publishing
the log. It uploads to Advanced Security from full runs only: a pull request's log covers the
files it changed, and its findings already reach the PR as build-summary warnings.

### Browsing every mutant: the mutation testing report

Set `mutationTestingReportPath` and a run also writes every mutant it ran in the
[`mutation-testing-elements`](https://github.com/stryker-mutator/mutation-testing-elements) report
format, the open format Stryker's tools read. Each file carries its source, and each mutant its
operator, its exact start and end, its replacement and its verdict, so a viewer can draw it in place:

```json
{ "reportPath": "reports/ps-mutation.json", "mutationTestingReportPath": "reports/mutation-testing.json" }
```

PSMutant writes the data and **ships no viewer**. Open the file with Stryker's
`<mutation-test-report-app>` HTML component, or upload it to the Stryker dashboard.

- Statuses map one to one: `Killed`, `Survived`, `TimedOut` as `Timeout`, `CompileError` and
  `RuntimeError`. A declared equivalent is `Ignored`, with its argument as the reason; both tools
  leave it out of the score.
- Mutants on lines no test ran (`coveredLinesOnly`) are **not listed**. The format would count them
  as `NoCoverage`, undetected, and show a lower score than the one the run gated on; the JSON
  report counts them.
- Which runs write one is the same as for SARIF: a full run writes the path, a `-ChangedFile` run a
  `.changed` sibling, and a recheck, preview or interrupted run none.

### Seeing what a config would mutate, before it costs you minutes

```powershell
Invoke-PSMutation -ConfigFile ./psmutant.config.json -ListOnly
```

Prints the mutant set — per file, per operator, and how many candidates survive the
`coveredLinesOnly` filter — and stops. Nothing is evaluated, no report is written, no score is
produced. It is the answer to "what would this actually do?", which is the question you have
exactly when you are least sure: adding a file to `mutate`, changing `operators`, or wondering
why a file scores 100%.

That last one is the reason it exists. **A file that produces no candidates scores a vacuous
100%** — it is listed in `mutate`, hashed into the report, contributes 0 of 0, and in a blended
score is invisible. Two files in a real repository were in that state and it took a dedicated
investigation to notice. `-ListOnly` names them, along with the files whose candidates the
coverage filter removed entirely. Different faults with different fixes, so they are listed
apart: one is a test to write, the other is a file that does not belong in `mutate`.

```
     34 src/Transform.ps1 -> 31 covered
     19     ConditionForcing -> 18
     11     BinaryOperator -> 10
      4     ReturnValue -> 3
      0 src/Constants.ps1

  31 mutant(s) over 2 file(s) would be evaluated.
  1 file(s) produced NO candidate, so each scores a vacuous 100%: src/Constants.ps1
```

The result object carries both sets by name — `FilesWithNoCandidate` and
`FilesEmptiedByCoverage` — so a repository that considers either one a mistake can fail its own
build on it. The module does not: a file with nothing to mutate is not always an error, and a
preview that evaluated nothing has no business issuing a verdict. `ExitCode` is always 0.

Cost: one baseline suite run, because `coveredLinesOnly` is part of what would actually be
mutated and a preview that skipped it would answer a different question than the run does. Never
the mutants x suite that a run pays.

### Rechecking survivors while you write assertions

Killing survivors is an edit-run-edit loop, and re-running the mutants you already killed
is most of the wait. `-RecheckFrom` runs **only** the mutants a previous report recorded as
survivors, minus any you have declared equivalent — the config already states in writing that
no test can kill those, so re-evaluating them is guaranteed-wasted work. Before that it runs only the
tests of the files that still have a survivor.

**A recheck report can seed the next recheck**, so the loop gets shorter every round rather
than starting over from the full set:

```powershell
Invoke-PSMutation -ConfigFile ./c.json                                        # full: 127 mutants
# ...add assertions...
Invoke-PSMutation -ConfigFile ./c.json -RecheckFrom ./reports/ps-mutation.json          # 56
# ...add more, killing 20...
Invoke-PSMutation -ConfigFile ./c.json -RecheckFrom ./reports/ps-mutation.recheck.json  # 36
```

Each round overwrites that one `*.recheck.json` scratch report. The full report is never
touched, whichever report you chain from.

Two things it deliberately will not do:

- **It produces no score.** Killing 6 of 10 survivors is not 60% of anything — the
  denominator is a filtered set. The result object and the `*.recheck.json` report carry
  counts (`NowKilled`, `StillSurviving`), never a percentage, and thresholds are not
  applied. The recheck report is written beside the full one, so a partial run can never
  overwrite the baseline that CI reads.
- **It will not guess.** Mutants are matched by `(file, id)`, and the id is an AST-walk
  position — it only means anything for byte-identical source and the same operator set.
  Reports therefore record a SHA256 per mutated file plus the operator list, and a recheck
  whose source or operators moved *refuses to run* rather than confidently rechecking the
  wrong mutants.

Finish with a full run before trusting a number or raising `thresholds.break`. A recheck is
sound only for **additive** test changes: editing or deleting an existing test can revive a
mutant that was killed before, and a recheck never evaluates those.

### Resuming an interrupted run

Ctrl-C, a cancelled CI job or a killed agent leaves a **partial report**. `-ResumeFrom` continues
that run instead of starting over:

```powershell
Invoke-PSMutation -ConfigFile ./c.json -ResumeFrom ./reports/ps-mutation.json
```

The mutants it already recorded are carried over and only the ones it never reached are evaluated.
The result is a **complete** run and carries a real score — which is what separates this from
`-RecheckFrom`, whose set is filtered and whose number would mean nothing. What it cannot claim is
that one run stood behind all of it, so the report says `resumed` and `carriedOverUnverified`.

It **refuses rather than resuming** when the carried-over verdicts might be stale, on exactly the
terms `-MergeIntoBaseline` uses:

- the report must be a **partial** one — a completed report has nothing left to evaluate, and a
  recheck report describes a different kind of run;
- it must be numbered against the **same source and operator set**, because mutant ids are AST-walk
  positions and an edit renumbers them;
- **no mapped test file may have shrunk or disappeared.** Adding a test cannot revive a mutant the
  earlier run killed; editing or deleting one can, and a resume never looks at it again;
- **no other file in the sandboxed folders may have changed, appeared or disappeared**, such as a helper that the
  tests load or a JSON fixture that they read. A change there can revive a mutant too, and the report cannot tell which
  mutants it touches. So a new comment, other line ends or a new test file that `tests` does not name refuses as well,
  and a file that every build writes there refuses every time. The message names it: let the build write it
  elsewhere. PSMutant's own config and reports do not count, nor does what is in a `.git` folder;
- **its kills must not come from `killersFirst`**, a setting that no longer exists. It could count a
  surviving mutant as killed, and a resume would keep that kill. The report records the setting since
  0.10.1. An older report does not say, and before 0.10.0 the setting was on by default, so run the full
  set once;
- **its kills that name no failed test must have run twice.** A report from before 0.11.0 counted a mutant
  as killed after one timeout, or after one run that ended its worker. A busy machine, or an earlier
  mutant, can cause that too. Such a report is refused only if it has a kill like that.

Up to 25 mutants for each worker may be evaluated again, because a kill is recorded only once the
unmutated tests have passed after it. That is harmless — they simply run again. A run stopped in its first
moments can have no verdict to record yet, and says so.

### Reusing verdicts for files nothing touched

`-Incremental` reuses the previous report's verdict for every mutate file whose verdicts cannot
have changed, and evaluates only the rest:

```powershell
Invoke-PSMutation -ConfigFile ./c.json -Incremental
```

A mutant's verdict depends on its file, the tests that run against it, and the other code those
tests run. So each mutate file gets a **key**: a hash over the file, its covering test files, and
every other source file its covering suite **executed**. Which files those are is measured, once per
covering suite, with Pester's coverage over every script in the sandbox, and recorded in the report
beside the key. A file whose key is unchanged since the previous report reuses its rows; every other
file is evaluated, and its key recorded for the next run. The first `-Incremental` run has nothing
to reuse: it evaluates everything and records the keys.

**The executed files are the point.** Replayed over this repo's last 60 merges, a key on the mutate
file and its tests alone would have reused the verdicts for about 78% of the mutated code (weighted
by line count), and missed every change to a helper the tests also run. Keyed on all of `src/`
instead, only 35-40% would have been reused. The files the
suite actually executed are the ones that can change a verdict.

Measured on PSComplexity's own config, 1424 mutants, 3 workers, every run's verdicts identical to a
plain run's:

| run | wall | reused |
|---|---|---|
| plain | 401s | -- |
| first `-Incremental`: nothing to reuse, dependencies measured | 479s | 0 |
| nothing changed | 24s | 1424 |
| one source file touched | 161s | 1065 |

Touching that one file re-ran it and the four files whose covering suites execute it, and reused the
other ten. The first run costs about a fifth more, for measuring each suite's dependencies; a run
that re-evaluates a file measures its suite again.

The previous report is the one at `reportPath`, and it must be a **full** run's report that recorded
incremental data, written by the same PSMutant, Pester and PowerShell minor version, under the same
`timeoutFactor`, `timeoutFloorSeconds` and `recordAllKillers`. Anything else is not reused, nor is a
report whose kills without a failed test ran only once, and the run says why. A file whose candidates no longer match its recorded rows -- you changed `operators`,
say -- is evaluated in full. The result is a **complete** run with a real score; before it starts it
says how many verdicts it reused, under `-Quiet` too, and the report marks each reused row with
`"Reused": true` and counts them in `reused`.

**What the key cannot see:**

- an **installed module**, or anything else that is not in the sandbox;
- a **script that a test only reads as text**, with `Get-Content` for instance, when it is a test file, lies outside the folders
  of your tests, or is run by another suite;
- a file the suite **loads but runs nothing from**: dot-sourcing a file of functions none of which is
  called counts no command, so a later edit that adds top-level code to it, or redefines a function
  the suite does call, is not seen.

After changing one of those, run without `-Incremental`. It cannot be combined with `-RecheckFrom`,
`-ResumeFrom`, `-MergeIntoBaseline`, `-ChangedFile` or `-ListOnly`.

After adding a script, the next `-Incremental` run evaluates everything once, and says so. A suite can load
every file of a folder, and the previous report cannot tell which suite will pick up the new one.

A file that is no script, such as a JSON fixture or a `.psd1`, counts for every mutate file, because nothing shows
which suites read it. When one in the sandboxed folders is changed, new or gone, the next run evaluates everything and names
it. What the tests themselves write there during a run does not count. A script in a folder that holds your tests counts in the
same way when no suite ran a command in it, such as one that a test only reads.

A hidden script and one that defines a class or enum count for every mutate file, because Pester does not show
which suites use them. When one changes, every other file is evaluated again too.

### Declaring equivalent mutants

Some mutants provably cannot change behaviour — `ConvertTo-Json -Depth 6` versus `-Depth 7`
on data four levels deep, for instance. No test can kill them, and chasing them produces
fixtures that assert nothing. Declare them, with a reason:

```json
"equivalents": {
  "src/Report.ps1:55:6 -> 7": "Depth N and N+1 emit identical JSON for any graph shallower than N; this report nests 4 deep at worst."
}
```

The key is `file:line:description`, exactly as printed in the survivor list. A declared
mutant leaves the denominator, so `thresholds.break: 100` becomes a meaningful gate:
*every catchable fault is caught*.

The file may be written as `mutate` accepts it, so `./src/Report.ps1` and `src\Report.ps1` are the same
file. A full path is refused. File and function are read without regard to case. The description is not:
`'ABC' -> ''` and `'abc' -> ''` are two mutants. A config cannot hold two keys that differ only in case, so
when both are equivalent, write one with its line number.

The declaration is a **claim that gets checked**, not a mute button:

- A blank reason is ignored — the mutant stays in the score.
- If a declared mutant is ever **killed**, the run fails: the config asserted no test could
  catch it, and one did.
- If a declared mutant **no longer exists**, the run fails: the code moved and nobody
  revisited the claim.
- If the run **left the mutant out**, because no test runs its line or `ignoreCalls` names the call
  around it, the run fails too, and says that instead.
- Both fail **regardless of `thresholds.break`**, including report-only mode — a stale
  declaration is not a low score, it is a false statement inflating whatever score is printed.

The number of exclusions is printed next to the score and stored as `declaredEquivalent`, so
a 100% resting on a dozen declarations can never be mistaken for one that killed everything.

**A declaration can also sit in the code**, on the line directly above the mutated one:

```powershell
    # PSMutant-Equivalent: 0 -> 1: -Path is the only positional parameter
    [Parameter(Mandatory, Position = 0)]
    [string[]]$Path,
```

The comment is `<original> -> <mutated>: <reason>`, the description exactly as the survivor list
prints it, because a line often holds several mutants and the declaration argues about one. It
becomes the config key `file:line:description` for the line below it, so it faces every check above
unchanged -- and it moves with the code, where a line-keyed config entry goes stale on any edit
above it.

- **Directly above** means through any comment lines that follow it, with no blank line in between.
- **A declaration that cannot become a key is refused** before anything is mutated: a blank line
  below it, code before it on its own line, nothing below it, no `->` in it, or no reason.
- **One mutant declared both in the code and in the config is refused**, naming both keys: two
  arguments for one mutant drift apart, and one of them silently does nothing. The same goes for a
  config that declares one mutant under both its function form and its line form.
- Only the `mutate` files are read for declarations.

## How it works

1. **Baseline** — runs your tests once (must be green) with Pester code coverage over the
   `mutate` files, recording which lines actually executed. Each test file gets a Pester run of
   its own: PowerShell clears its cache of compiled scripts at about 1024 entries, and a coverage
   breakpoint does not bind to a script compiled after the clear, so in one long run the lines of a
   later test file could read as not run. A folder is split into its test files, unless it
   holds a hidden one: Pester opens that only through its folder, so the folder then runs whole. Every
   test file must pass on its own: one that passes only after another file fails the baseline. A statement written over several
   lines counts on all of them: a line is covered when the innermost command spanning it ran, so
   the second line of a long condition is judged with the condition, and the body of a script
   block that never ran stays uncovered even though the pipeline holding it did. A line no
   command spans at all — a `param()` default — is never covered, because nothing Pester
   instruments can say whether it executed. The one exception is an argument of
   `[Parameter()]` or `[CmdletBinding()]`, such as `Mandatory = $true`: it counts as covered when
   a line of its function's body ran, because PowerShell reads these two on every call. A test
   that calls the function without that parameter and expects the error kills the mutant. A
   validation attribute such as `[ValidateRange(1, 10)]` stays uncovered: it runs only when its
   parameter is bound, and the body running does not show that it was.
2. **Enumerate** — parses each file's AST and collects candidates; only those on covered
   lines are kept (an uncovered mutant is guaranteed to survive and teaches nothing).
3. **Evaluate** — copies the source subtrees into a temp **sandbox**, splices each mutant
   into the copy, runs the covering tests in a worker, and restores the copy. Tracked source
   is never touched. The sandbox is created under a name carrying 128 bits of randomness, and
   a path that already exists is refused rather than cleared: temp is world-writable on a
   shared machine, and a predictable name is one another local user can occupy first.

   Before the first mutant, each covering suite runs once, unmutated, where the mutants will
   run: a new process per worker that has only Pester, not your session's modules, global
   functions or preferences. A suite green in your session but not there is refused, named with
   its failing tests and the first line of each one's error, because every mutant would otherwise
   be scored Killed by that failure. When
   a `BeforeAll` failed, its tests carry no error, and the refusal adds the one Pester kept on the
   block or the file. When no test failed, the refusal gives what Pester reported instead: a failed `AfterAll`, or a
   TestDrive that Pester could not remove because a file in it was still open. A suite that runs
   no test there, every test skipped or never discovered, is refused too: it can say nothing about
   any mutant it covers.
4. **Score** — `killed / total`, written to the JSON report. A kill that names no failed test counts only
   when a second run says it too: a mutant that ended its worker, a test file that failed outside its
   tests, or a timeout. A mutant that hits the per-mutant timeout runs again with no other mutant beside
   it. If it runs out of time again it counts toward `killed`, because a mutant that hangs your suite is a
   fault -- but it is also reported on its own as `timedOut`, in the JSON and on the
   summary line. "The suite proved this fault is caught" and "the suite hung and we
   assumed so" are different claims, and a rising `timedOut` means your timeout is too
   tight or a covering suite too slow, not that your tests got better.

   A mutant whose covering tests "passed" without running a single test is a `RuntimeError`, not
   a survivor: it ended their discovery -- an `exit` reached while a test file was loading, say in
   a function a `BeforeDiscovery` calls for its cases -- so nothing was asked about it. It is left
   out of the score and counted as `runtimeErrors`, and the summary line says how many. So is a mutant
   that removes the loaded modules when another installed version of Pester then takes the place of
   yours: a test that fails there says nothing about the mutant.

   A mutant whose covering run failed with no test failing is `Killed` with an empty `KilledBy`:
   an `AfterAll` failed, a test file did not load, or Pester's own teardown of the file failed. Its row then carries
   `KilledByError`, one line for each error Pester kept on a block or file, such as
   `d: 1 file(s) still open`. A teardown that fails for a reason of its own, and not because of
   the mutant, is then visible in the report.

A **loop-condition guard** drops any candidate inside a `while`/`for`/`do` condition, so a
flipped comparison can never spin an infinite loop. The list of a `foreach` statement is mutated: it is read once
and then ends. A `foreach` inside the condition of a `while`, `for` or `do` still gets no mutants.

**Mutated code that reaches `exit`** cannot end the run. Reached inside a test, or a `BeforeAll`,
it fails that test and the mutant is killed; reached while tests are being discovered, it is a
`RuntimeError` as above; at the top of a file a test dot-sources, it ends only that file.
`[Environment]::Exit()` ends the worker process. The mutant counts as killed, with no test named, and the run
goes on in a new one.

### Running mutants in parallel

Wall-clock is `mutants × suite`, and that is the reason mutation testing gets set off and walked
away from rather than run in an edit loop. `workers` evaluates several at once:

```jsonc
{ "workers": 0 }   // this machine: ProcessorCount - 1
{ "workers": 4 }   // exactly four
```

**Capped at 64**, which is the framework's number rather than a taste: the scheduler blocks on
`WaitHandle.WaitAny`, and that throws above 64 handles. Clamped rather than refused, because the
worker count does not change the answer.

**Your tests never run in your own PowerShell session.** Each worker is a `pwsh` process of its own, also when
there is only one (since 0.12.0), and so is the run that measures which lines your tests reach. A test that ends
its process, or changes an environment variable, does not touch your session. The other way round, what you
set up by hand in your session is not there for the tests: a type made with `Add-Type`, a login that a module
keeps in memory, a global variable. Do that in the tests. Environment variables, the current folder and the
culture are passed on. The culture goes by its name, so a change made to it in code, such as another decimal
sign, is not.

Workers used to be runspaces in one process, sharing one GC heap, and they stopped scaling at about four.
Measured on one 24-core machine over seven of PSMutant's own covering suites, the same 112 runs
spread over warm workers, interleaved:

| workers | runspaces, Windows | processes, Windows | runspaces, WSL 2 | processes, WSL 2 |
|---|---|---|---|---|
| 1 | 34.9s | 35.7s | 46.9s | 47.5s |
| 4 | 17.1s | 14.3s | 17.8s | 14.8s |
| 8 | 15.3s | 9.8s | 13.6s | 9.0s |
| 16 | 16.6s | 7.1s | 12.8s | 6.4s |

A process costs about 1.3 seconds to start with Pester, once per worker and again
after every 500 mutants, when a worker is renewed, and more total CPU at high counts -- each has
its own JIT and GC.

**More workers is still not monotonically better, and the best number depends on your repo —
measure yours.** These were measured with runspace workers, before 0.8.0, on two consumer repos on
the same 24-core machine, each interleaved in both orders:

| workers | 8 mutate files, 3 covering suites | 112 mutate files, 112 covering suites |
|---|---|---|
| 1 | 36.2s | 102.0s |
| 2 | 18.9s | 57.9s |
| 4 | **13.9s** | 40.1s |
| 8 | 14.6s | **33.6s** |
| 16 | 18.4s | 39.8s |

Both get *worse* past their own optimum, and the optima differ: four for the first, eight for the
second. More distinct covering suites means more independent work and less contention on the same
few files, so the wider repo scales further. Process workers move both optima up, by the table
above, but not to infinity: a disk and a set of cores are still shared. `0` is a starting point
rather than an answer. Try a few numbers on your own repo and keep the one that wins; PSMutant's
own gate pins `3`.

Each worker gets **its own sandbox copy and its own Pester-loaded runspace**, in its own process,
so nothing is shared but the read-only candidate list. Finished mutants are recorded in candidate order rather than
completion order, so the answer does not depend on which worker finished first. Measured against
PSComplexity, whole config:

| | mutants | wall | score |
|---|---|---|---|
| serial | 554 | 266s | 100 |
| `workers: 8` | 554 | 100s | 100 |

The two reports are **identical row for row** — same order, same verdicts, same `KilledBy` — with
only the duration fields differing. That is asserted by a test that runs one fixture both ways and
compares, because "deterministic regardless of scheduling" is a claim worth checking rather than
reasoning about.

**It is opt-in, and the default is 1.** Your covering suite runs N times concurrently, and file
isolation is complete. Two hazards that bit PSMutant's own suite are gone, because each
worker is a process: **an environment variable a test writes** is written in that worker's own
environment. Since 0.11.2 **a file in the temp folder** is written in a temp folder of that worker's own. What
no process isolates is anything outside it -- a fixed path outside the sandbox, a network port, a database, a registry key -- and a suite that writes one races itself.

The symptom is a **verdict**, not an error: a flipped value fails an assertion that should have
passed, which is scored as a killed mutant. So turning this on by default could move your score for
a reason that is not about your tests' quality. Try it, and if the score moves, the two runs
disagree about your suite rather than about your code.

**A mutant that ends its worker's process is scored Killed**, with no test named, and the worker is
replaced: a mutant that calls `[Environment]::Exit`, say, or recurses until the stack overflows.
The tests did not pass, and the run goes on. An unmutated covering suite that ends its worker is
refused before the first mutant.

**The run-wide per-mutant timeout is multiplied by `workers`.** It is sized on the baseline's
wall clock. With several workers the baseline's test files run side by side, so the sum of their times
already holds the load; the wall clock times the workers covers that sum without counting the load twice.
N mutants sharing a machine are slower for reasons that have nothing to do with the
fault injected in them — and an overrun is scored **Killed**, so a budget sized for a solo run turns
ordinary contention into kills and the score goes **up**. A repo adopting parallelism to make the
gate affordable would watch its score improve with no way to tell that from having written better
tests. The cost of the other direction is that a genuinely non-terminating mutant takes N times
longer to cut off, bounded by the run deadline, which is patience rather than a wrong answer.

**A mutant that runs out of time gets a second run, alone.** No limit is right for every moment: a
machine can be busier later than it was when the tests were timed. So one timeout is not counted.
PSMutant lets the other mutants finish, runs this one again with the same limit and nothing beside it,
and takes that answer. A mutant that really hangs therefore costs its limit twice, the second time
with the other workers idle; a run without timeouts takes no longer. PSMutant cannot see other programs
on the machine: one that keeps it busy through both runs can still cause a wrong kill, and a higher
`timeoutFactor` prevents that.

**A kill that names no failed test gets a new worker.** Tests that are cut off, by the time limit or
because the worker ended, do not clean up. So before its next mutant the worker starts again with a new
copy of the sandbox, made from one in which no test of a mutant ever ran. The second run of the same
mutant happens in that new copy too. What tests leave **outside** the sandbox stays: a file at a fixed
path, a port, a database.

**Each mutant's deadline comes from its own covering test file's time, not the whole suite's.** A
mutant runs only the tests mapped to its file, so a deadline sized from the whole baseline -- which
also pays for coverage instrumentation -- let a mutant looping forever run for minutes on a repo
with many test files. Before the first mutant, each covering suite runs once, unmutated, in every
worker (the same pass that refuses a suite green only in your session), and that time sets the
deadline for the files it covers: `max(floor, seconds × factor)`. It is **not** multiplied by
`workers` again: every worker ran the suite at the same time, and the slowest copy's time is the
one taken, so the contention is already in it. Multiplied again, a hung mutant of a run with 32
workers waited 128 times its suite. The report's `durations.perMutantTimeoutSeconds` is the
largest deadline any mutant got.

**Tests must clean up after themselves.** After that pass, each covering suite runs once more, in one
worker. A suite that fails then stops the run: some test file, perhaps the suite itself, left
something behind, such as a file, a lock or a static property of a .NET class. The same worker runs
many mutants, so every mutant of that suite would otherwise be scored as killed.

This check is one extra run, so it does not see everything. It misses what builds up over many runs, such
as a counter that fails a test at the tenth run, and a test that fails now and then by chance. The first
is mostly found by the check during the run, below.

**What a mutant makes the tests leave behind is put back.** A test that fails skips its own last lines, so
what it would have cleaned up there is still present. Before each mutant the files in the sandbox are made
as they were, and after each run the environment variables and global variables. When a run loads a module
for the first time, the variables stay as that run left them, because the module may need them.

**A kill counts only when the unmutated tests pass in the same worker**, right before the mutant or after it.
Other things a test leaves cannot be put back: a global function, a static property of a .NET class, a file
outside the sandbox. They would fail the tests of every later mutant. So the covering tests also run without
a mutant: after at most 25 mutants, and before the worker goes on to other tests. When they fail, the
kills since the last time they passed do not count. The worker is replaced, and those mutants run again one
by one, each right after unmutated tests that passed. The line of a killed mutant appears only after that
check, so the log grows in batches; the progress bar counts every mutant that ran.

When they fail in a new worker too, with nothing beside them, something was left outside it, such as a file
at a fixed path. The run then stops and names the failing test. Clean up in `AfterEach` or `AfterAll`,
which run after a failure too, and not in the last lines of the test.

**A worker process has a temp folder of its own** (since 0.11.2), so tests may use the same file name there with
several workers. It starts empty and goes with the worker. A test that needs a file which is already in your
temp folder must make it. This covers `TMPDIR`, `TMP`, `TEMP`, `[System.IO.Path]::GetTempPath()`, `Temp:` and
Pester's `TestDrive`.
The path is about 30 characters longer than your own. On macOS and Linux the path of a named pipe or
socket has at most 104 and 108 bytes. So on macOS, or where `TMPDIR` is long, a test that makes one with a long
name, such as a whole GUID, can fail in a worker. The run then stops before the first mutant; use a shorter name.

A fixed path anywhere else, such as `/tmp/x` written out, is still shared. A file that one worker's test
left there can fail the tests of another worker, and a later test can remove it before the check. Those mutants
count as killed, without a message.

Something left by one mutant can also be cleaned up by the next one while it fails on it. That is a wrong
kill too, and happens mostly with `recordAllKillers`. And something left behind that makes a test pass or
skip gives a wrong survivor, which makes the score too low and never too high.

## Operators

| Name | Mutation |
|---|---|
| `BinaryOperator` | `-eq`↔`-ne`, `-gt`↔`-le`, `-lt`↔`-ge`, `-and`↔`-or`, `+`↔`-`, `*`↔`/` |
| `BooleanLiteral` | `$true`↔`$false` |
| `NumberLiteral` | `N` → `N+1` |
| `NegationRemoval` | `-not X` → `X`, `!X` → `X` |
| `StringLiteral` | quoted string → `''` (opt-in — high-volume/low-signal) |
| `ConditionalBoundary` | `-gt`↔`-ge`, `-lt`↔`-le` (opt-in — off-by-one at a boundary, which the swaps above cannot produce) |
| `ConditionForcing` | an `if`/`elseif` condition → `$true` and → `$false` (opt-in) |
| `ReturnValue` | `return <expr>` → `return $null` (opt-in) |
| `ComparisonOperator` | `-like`↔`-notlike`, `-match`↔`-notmatch`, `-contains`↔`-notcontains`, `-in`↔`-notin`, `-is`↔`-isnot`, and the `-c`/`-i` spellings of `-eq`…`-le` negated as `BinaryOperator` negates the bare ones (opt-in) |
| `CaseSensitivity` | `-ceq` → `-eq`, `-ieq` → `-ceq`, and likewise for every operator with a case-sensitive spelling, `-creplace` and `-csplit` included. Bare → `-c` is not tried: on a number it changes nothing (opt-in) |
| `BitwiseOperator` | `-band`↔`-bor`, `-bxor` → `-bor`, `-shl`↔`-shr` (opt-in) |
| `StringOperatorRemoval` | `$a -replace 'x','y'` → `$a`, and the same for `-split` and `-join`: the transformation skipped. Not a `-join` that is the whole of a `$(...)` in a double-quoted string, where removing it changes only the separator (opt-in) |
| `NumberBoundary` | an integer `N` → `N-1` and → `0`, and a fractional number such as `1.5` → `N+1`, `N-1` and `0`, which `NumberLiteral` never reaches. A value equal to the original or already listed is dropped, so `1` gives only `0` and `0` only `-1` (opt-in) |
| `ArithmeticOperator` | `%` → `*`, `+=`↔`-=`, `*=`↔`/=`, `%=` → `*=`, and `++`↔`--` on either side of the operand. Not inside a `for` loop's iterator, where `$i++` → `$i--` never ends (opt-in) |
| `PipelineStageRemoval` | `$a \| Where-Object { ... }` → `$a`, and the same for `Sort-Object` and `Select-Object`, also by their aliases: the step skipped. Finds a filter, a sort order or a selection that no test looks at (opt-in) |
| `SwitchParameter` | a switch taken away: `$path -Force` → `$path`. Only a switch with no value behind it, in a call of a command named `Verb-Noun`. Never `-WhatIf` or `-Confirm`, as a test would then really do what the code only shows, and not `Split-Path -Parent`, which does the same without it (opt-in) |

**With `PipelineStageRemoval` and `SwitchParameter` the code really runs without that step or switch.** In
`Get-ChildItem $dir -File | Where-Object { $_.Name -like '*.old' } | Remove-Item`, a mutant deletes every file in
`$dir`, not only the old ones. Let the tests of code that deletes, overwrites or stops things use a folder of their
own, or a mock. Only `-WhatIf` and `-Confirm` always stay: a dry-run switch with another name, such as `-DryRun`, is
taken away, and so is a switch of a program named like `apt-get`.

`ConditionForcing` and `ReturnValue` reach decisions that live in **structure** rather than in an expression.
A phase guard like `if ($SyncUsers) { ... }`, or a fallback chain of
`if ($Ref.Value) { return ... }`, holds no comparison, no literal and no negation — so
every default operator emits nothing and the file scores a **vacuous 100%** over code
nothing has tested. `ConditionForcing` asks the only question that matters about such a
guard: does any test notice which way the decision went?

They are opt-in because switching one on roughly doubles the mutant count and lowers the
score, so a repo gating on `thresholds.break` would go red purely from upgrading. Turn
them on deliberately, and expect to move the threshold down before moving it back up.
Adding an operator also renumbers mutants, so any existing report can no longer seed a
`-RecheckFrom` run — the operator set is recorded in the report and the mismatch is
refused rather than guessed at.

## Config reference

The format is defined by **[`schemas/v1/config.schema.json`](schemas/v1/config.schema.json)**, which
ships with the module. Naming it in the config makes the file self-describing -- a mistake
surfaces while you are writing the config, rather than several minutes into a run:

```json
{
  "$schema": "https://raw.githubusercontent.com/Fortigi/PSMutant/main/schemas/v1/config.schema.json",
  "mutate": ["src/MyModule.ps1"],
  "tests": { "src/MyModule.ps1": ["tests/MyModule.Tests.ps1"] }
}
```

**The module validates against this same file when it runs**, so nothing depends on the
config having been checked first — the schema is the format, not a description of it. It
refuses rather than warns: a warning in a CI log is indistinguishable from silence, and every
mistake in this class makes the gate *weaker* while the build stays green.

That matters because both of PowerShell's coercions fail **open**. `"timeoutFactor": "four"`
would otherwise leave the per-mutant timeout empty, and a timeout expiry counts as a *kill* —
a run reporting a number it never measured. `"coveredLinesOnly": "no"` would mean yes.

An unknown key is still answered with the nearest valid name (`Did you mean 'break'?`), and a
missing `mutate` or `tests` with what the key is for, because those are the two answers a
schema cannot give.

| Key | Meaning |
|---|---|
| `mutate` | Files to mutate. Pure / I/O-free logic pays off most. **Required.** An entry holding `*` or `?` is a pattern: `*` and `?` stay within one path segment, `**` spans any number of them, and a pattern also matches everything below what it names (`src/**/*.ps1`). Each pattern is expanded once at start-up and the files it matched are printed; a pattern matching no file is refused. A file that a pattern finds twice, through a folder link, is taken once. Two files whose paths differ only in capitals are refused. |
| `tests` | Map each mutate file → the Pester file(s) covering it (per-file test scoping). **Required.** Every key must be a file listed in `mutate` (or matched by a pattern there); one that is not is refused, because it covers nothing while its tests still join the baseline. A test entry may be a pattern too, read as in `mutate`. Comments (`_`-prefixed keys) go at the top level, not inside this map. |
| `testsByConvention` | Pair a mutate file that has no `tests` entry with `tests/<Name>.Tests.ps1`, when that file exists (default `false`). An explicit entry always wins, every pair made this way is printed at start-up, and `tests` may then be `{}`. A file with neither still runs the whole suite, as before. |
| `operators` | Operator classes to inject. Default is the four expression operators; `StringLiteral`, `ConditionalBoundary`, `ConditionForcing`, `ReturnValue`, `ComparisonOperator`, `CaseSensitivity`, `BitwiseOperator`, `StringOperatorRemoval`, `NumberBoundary`, `ArithmeticOperator`, `PipelineStageRemoval` and `SwitchParameter` are opt-in. |
| `coveredLinesOnly` | Restrict mutants to lines the baseline executed (default `true`). A hidden file in `mutate` is then refused, because Pester does not measure its lines. |
| `ignoreCalls` | Commands whose arguments are never mutated. Default: the logging commands `Write-Verbose`, `Write-Debug`, `Write-Information`, `Write-Host` and `Write-Progress`, whose text rarely says anything about your tests. `[]` mutates inside every call. Every mutant inside such a call is skipped, from any operator, and the number is printed beside the score and written to the report as `skippedAsIgnoredCall`, with the list as `ignoreCalls`. Matched by name, ignoring case and a module qualifier. `Write-Warning`, `Write-Error` and `throw` are not in the default, because tests often assert those messages. |
| `sandboxSubtrees` | Directories copied into the sandbox (default `["src","tests"]`; set to your layout). What a link leads to is copied, so a link to the top of a drive, or to the project or a folder above it, is refused. |
| `workers` | How many mutants to evaluate at once, each in its own sandbox copy and its own `pwsh` process. Default `1`; `0` means this machine (`ProcessorCount - 1`). See [Running mutants in parallel](#running-mutants-in-parallel) — it is opt-in for a reason. |
| `timeoutFactor` / `timeoutFloorSeconds` | Per-mutant timeout = `max(floor, seconds × factor)`, where `seconds` is how long the mutant's own covering tests took unmutated, in every worker at once (defaults 4 / 15). A file whose tests were not measured gets `max(floor, baseline × factor × workers)`, from the baseline run alone. A non-terminating mutant is cut off, runs once more alone, and is then counted Killed, so the run never hangs. |
| `runTimeoutSeconds` | Limit for the whole run, checked between mutants. Absent means a loose one that PSMutant works out and that grows with the work, so only a run that hangs should meet it. A value you give is fixed; `0` means no limit. |
| `equivalents` | `file:function:description` → reason, for mutants that provably cannot change behaviour. Excluded from the denominator. The run fails if a declaration is killed, matches nothing, **or matches more than one mutant** — a declaration argues about one mutant, so matching several is ambiguous rather than a broader claim. `description` is `<original> -> <mutated>`, taken from the source. `file:line:description` is still accepted, and is the only form available for code outside any function; prefer the function form, because a line number moves whenever anything above it is edited. |
| `thresholds.high` / `thresholds.low` | Colour bands for the console score: green at or above `high`, yellow at or above `low`, red below (defaults 85 / 70). They affect the printed colour only, never the exit code. |
| `thresholds.break` | `null` = report-only. A number fails the run (`ExitCode 1`) below it. The score is rounded to one decimal, but is 100 only when no mutant survived, so `100` allows no survivor. |
| `reportPath` | Where the JSON report is written (relative to `-SourceRoot`). A `-RecheckFrom` run writes `<name>.recheck.json` beside it and never touches this file. |
| `mutationTestingReportPath` | Where every mutant is written in the `mutation-testing-elements` format, for Stryker's HTML viewer or dashboard (relative to `-SourceRoot` unless rooted). Absent means none. See [Browsing every mutant](#browsing-every-mutant-the-mutation-testing-report). |
| `sarifPath` | Where a SARIF 2.1.0 log of the survivors is written, for GitHub code scanning or Azure DevOps Advanced Security (relative to `-SourceRoot` unless rooted). Absent means none. A `-ChangedFile` run writes `<name>.changed.sarif`; recheck, preview and interrupted runs write none. See [In CI](#in-ci-survivors-on-the-pull-request). |

**Unrecognised keys are an error, not a warning.** A misspelling used to resolve to `null`
and quietly weaken the run: `thresholds.brake` left the break gate unable to fail, and a
misspelled operator name was dropped while still being recorded in the report as though it
had been applied. The run now stops and names the key, with the nearest valid one where
there is one. Keys starting with `_` are ignored, so you can use them for comments — JSON
has none of its own.

Every report also carries how it was produced:

```json
"schemaVersion": 3,
"producedBy": { "module": "PSMutant", "version": "0.7.0" },
"generatedAt": "2026-08-20T14:05:09Z",
"durations": { "baselineSeconds": 12.4, "totalSeconds": 354.1, "perMutantTimeoutSeconds": 50 }
```

`schemaVersion` is there so a consumer can branch on a number instead of guessing from which
keys are present. It changes when a field changes meaning, disappears, or **becomes required** —
the three ways a document that was valid stops being valid — never when an optional one is added.
It is **3** as of 0.7.0: a mutant's `Status` can now be `TimedOut`, `CompileError` or
`RuntimeError` as well as `Killed` and `Survived`, which a version 2 reader would reject, and
`timedOut`, `compileErrors` and `runtimeErrors` joined the required full-run disclosures. A
`TimedOut` mutant counts as killed, as before. `CompileError` (the mutated source did not parse, so
no test ran -- a PSMutant defect, please report one) and `RuntimeError` (the run ended without a
verdict) are left out of the score. `schemas/v2/` and `schemas/v1/` still ship, because an
archived report says `schemaVersion: 2` or `1` and only its own schema can validate it. `durations` makes a run comparable with the next one — the timeout sits beside the
baseline it was derived from, so a suite drifting toward its bound is visible before it
crosses.

Beside `mutationScore` sits **`totalMutationScore`**: the same kills over every mutant the operators
produced, with the uncovered ones counted as not killed, as Stryker's total is. `mutationScore` says
how well the tests check the code they run; the total says how much of the code they check at all.
The summary prints it when the two differ. The thresholds gate on `mutationScore`.

A full report also discloses what its score does **not** answer for: `skippedAsUncovered`,
`uncoveredMutants` (one row per mutant counted there, with its `File`, `Line`, `Function`,
`Operator` and `Description`, so you can name the lines no test reaches),
`filesWithNoMutants` (files whose candidates the coverage filter removed entirely) and
`filesWithNoCandidate` (files no operator matched at all). The last two are the two shapes of a
vacuous 100%, kept apart because the fixes differ, and they are what `-ListOnly` shows you
before a run rather than after one.

Reports also record `operators` and a `sourceHashes` map (SHA256 per mutated file). Those
exist so `-RecheckFrom` can prove the mutant ids in a report still refer to the same code.

The report format is defined by **[`schemas/v3/report.schema.json`](schemas/v3/report.schema.json)**,
which ships with the module, so a dashboard or a ratchet can validate a report without
reading this repo's tests:

```powershell
Test-Json -Json (Get-Content ./reports/ps-mutation.json -Raw) `
          -Schema (Get-Content ./schemas/v3/report.schema.json -Raw)
```

It covers both shapes — a full run, and the partial run `-RecheckFrom` writes, identified by
`"mode": "Recheck"`. A recheck may not carry `mutationScore` at all, so a partial number
cannot be mistaken for a real one even by a reader who ignores the `note`.

Validate the **file**, not a parsed object: PowerShell's `ConvertFrom-Json` recognises the
ISO-8601 `generatedAt` and hands back a `[datetime]`, so the string the schema describes is
already gone. Extra properties are permitted deliberately — `schemaVersion` changes when a
field changes meaning, disappears or becomes required, never when an optional one is added, so a validating reader keeps
working across releases that record more.

## What to point it at

Pure, deterministic logic where a subtle fault is a real bug: transforms, validators,
classifiers, SQL-fragment builders. Skip entry points that do live I/O on load — a mutant
there is unreachable without real infrastructure.

Treat the score like a ratchet: **directional**. Don't chase 100% — equivalent mutants and
untested log strings make the last stretch noise. Raise `thresholds.break` to lock in gains.

### How your tests should load the code under test

Every worker is one PowerShell process serving many mutants. So each mutant's tests must read the source **from disk, as it is now**:

| In a covering test | Works? |
|---|---|
| `. $PSScriptRoot/../src/Thing.ps1` in a `BeforeAll` (dot-source) | yes |
| `Import-Module $PSScriptRoot/../src/Thing.psm1`, with or without `-Force` | yes -- PSMutant unloads every module loaded from its sandbox before each mutant |
| code that defines a PowerShell `class` or `enum`, loaded either way above | yes -- see below |
| `. ./src/Thing.ps1`, by the current folder | **no** -- it reads your own file and not the mutant, so the mutants survive. Use `$PSScriptRoot` |
| `using module ../src/Thing.psm1` | **no** -- refused. PowerShell keeps the first version it loads for the life of the process, even across runspaces |
| a mutant inside an `Add-Type` call | **no** -- refused. A compiled type cannot be compiled again in the process; only the opt-in `StringLiteral` operator reaches one |

A refused run names the file and line, and says what to change.

**A mutant in a file with a class or enum gets a PowerShell process of its own.** PowerShell remembers, for the
life of a process, which class a script means by `[MyClass]`. In a process that has seen the original
class, the tests, or a script they call, can go on using that one. A new process has seen nothing, so
each of these mutants is tested as you would test it by hand.

That takes longer: one to two seconds for each mutant in a small project, for starting PowerShell and loading
Pester. The next process starts while a mutant runs, which saves most with one worker. Each new process also
compiles every file the tests load: with a hundred files it was 3.5 seconds on Windows. It applies only to mutants in files that define a class or enum. If such a run takes too long, put the
classes in files without other code, and use `workers`, `-ChangedFile` or `-Incremental`.

## Development

The test estate is written against **Pester 6.3.0** and CI pins that exact version. That
is a contributor requirement only -- the module itself still supports Pester 5.2+, and
`tools/Test-PSMutantPesterCompatibility.ps1` proves it on every CI run.

Every gate is a committed script, and running it is passing it: each one throws on a fault, so
what you run by hand is what CI runs. In the order CI runs them:

```powershell
Import-Module Pester -RequiredVersion 6.3.0 -Force                 # PESTER_VERSION in pins.env
./tools/Test-PSMutantCiParity.ps1                                  # workflow rules shared with PSComplexity
./tools/Test-PSMutantRelease.ps1                                   # manifest, CHANGELOG and release notes agree
./tools/Invoke-PSMutantAnalyzer.ps1                                # lint: PSSA_PATHS, every severity
./tools/Invoke-PSMutantUnitTest.ps1                                # unit tests, in two processes side by side
./tools/Test-PSMutantOrderIndependence.ps1                         # the suite reversed, plus an environment check
./tools/Test-PSMutantBlockIsolation.ps1                            # every Describe and Context run alone
./tools/Measure-PSMutantCoverage.ps1                               # coverage gate (100%)
Test-PSComplexity ./src -Recurse                                   # complexity gate (needs PSComplexity)
Invoke-PSMutation -ConfigFile ./psmutant.self.config.json -SourceRoot .   # dogfood: PSMutant on itself
./tools/Test-PSMutantPowerShellCompatibility.ps1                   # every supported PowerShell (downloads them)
./tools/Test-PSMutantPesterCompatibility.ps1                       # every supported Pester (needs them installed)
```

CI divides the self-mutation line over several machines with
`./tools/Invoke-PSMutantMutationPart.ps1`; by hand, the one command above is the same gate. Its last
job runs `./tools/Test-PSMutantJobResult.ps1`, which has nothing to check outside CI.
It then runs `./tools/Measure-PSMutantCiTime.ps1`, which warns when the run took over 20 minutes.

Two more run outside the merge gate: `./tools/Test-PSMutantPackage.ps1 -Path <staged package>` when
publishing, and `./tools/Test-PSMutantPinFreshness.ps1` weekly, which needs network access.
A weekly run also gives `./tools/Test-PSMutantPowerShellCompatibility.ps1` the switch `-Full`: all tests of the
module on every version, where a pull request gets 7.0, 7.1, 7.4 and the newest. The weekly
run and publishing do this on Windows, Linux and macOS.
Publishing also runs `./tools/Wait-PSMutantCiRun.ps1`, which waits until CI passed for the tagged commit.
Before that it runs `./tools/Test-PSMutantSchedule.ps1`, which stops when GitHub has switched off a weekly check.

While developing, `./tools/New-PSMutantScopedConfig.ps1 -Since HEAD -Run` mutates only the files you
changed -- seconds instead of minutes, and never a substitute for the full run before a PR.

### Quality gates (all required on `main`)

Every one of these runs in the CI `test` job and blocks the merge on failure:

- **Unit tests** — the suites under `tests/`, in their usual order and again reversed.
- **Coverage** — 100% of `src/`, measured by `tools/Measure-PSMutantCoverage.ps1`.
- **PSScriptAnalyzer** — zero findings at every severity over `PSSA_PATHS`; rules are excluded
  by name, with a reason, in `PSScriptAnalyzerSettings.psd1`.
- **Complexity** — every unit must stay at or under **15 cyclomatic** and **15 cognitive**,
  measured by [**PSComplexity**](https://github.com/Fortigi/PSComplexity)
  (`Test-PSComplexity`) — a faithful cognitive metric, not a bundled approximation.
- **Self-mutation** — PSMutant mutation-tests itself; the score must stay above the
  `thresholds.break` floor in `psmutant.self.config.json`.
- **Compatibility** — a real mutation run under every supported Pester and every supported
  PowerShell, and the tests of the module on each of those PowerShell versions.

The two Fortigi modules dogfood each other: PSMutant gates its complexity with PSComplexity,
and PSComplexity gates its test quality with PSMutant. Separately, `code-scanning.yml`
uploads PSScriptAnalyzer findings to GitHub code scanning.

## License

MIT © Fortigi
