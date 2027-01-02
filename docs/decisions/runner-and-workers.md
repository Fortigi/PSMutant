# Runspaces, worker processes, the baseline, timeouts and concurrency

## Tests run in a worker process, never in the user's own

Up to 0.11.3 a single worker ran in PSMutant's own process, as the baseline did, because a process costs a
second or two to start. That made the default the least safe setting, and every fault below was seen (#430, #461):

- **A test that ends its process ended the user's session**, without a report. PowerShell itself can end it too,
  when a run that is out of time is stopped.
- **A second run in one session lost mutants.** PowerShell remembers the class of the first run, so its lines
  looked as if no test ran them: 2 of 2 mutants killed the first time, and 0 mutants the second.
- **Tests changed the user's environment variables**, and a test that hung in a call that cannot be stopped went
  on in the session.
- **Two ways of doing everything**, each with its own rules for renewal, a timeout, the temp folder and
  variables. One of them was used by most people, and the other by this repository.

What it takes to keep it right:

- **The measurement of `-Incremental` runs there too**, or a class of an earlier run hides which helpers a test uses.
- **The culture is passed on for every run**, and not once at the start: in a worker it is empty, and PowerShell
  puts it back after each run. Without it a test that reads `2,5` passes in the session and is red here.
  It is passed by name. A culture object that code changed arrives as the plain one, and the README says so.
- **The current folder is that of the session, not of the process**: `cd` does not change the second, so tests
  passed the baseline and failed for the mutants.
- **An idle worker is asked to close before its process is ended**, with a limit of two seconds. Ended without that,
  its runspace does not always notice: on Unix the pipe ends in an error when the process had not read all of it.
  From the day this was left out, every PowerShell on GitHub's Linux machines that had run workers took 60 seconds
  more to end. That wait was not seen elsewhere.
- **A worker is recorded before its process starts** (#473). Ctrl-C can stop a run between any two commands. With
  the process only in a variable, nobody ended it, and it stayed with its folder until the session closed.
- **A worker whose call threw is closed.** Its shell gives no answer to the next call, without an error.
- **The worker reads the handle of its parent once and keeps that object.** Looked up by id again and again, on
  Windows an ended process is still found while anything holds a handle to it, and an id can be used again.
- **What the user set up by hand in the session is not there**: a type from `Add-Type`, a login that a module
  keeps in memory. Passing such things on was not tried: there is no list of them.

## The mutant runspaces are warm and KEYED BY WORKER, and what that costs to keep true

Every mutant used to get a fresh `[PowerShell]` and its own `Import-Module Pester`. Measured with
a real consumer repo as the target, which is a better subject than this module's own
source and is also the consumer-shaped fixture #35 asks for -- that floor is about **396 ms**, and
over an 801 s run it was **219 s, 27%**, re-importing a module that does not change between mutants.

The runspace is now built once and reused, and the covering suite stops at the first failure. End to
end, interleaved, two pairs: **221 s -> 71 s** over 225 mutants, 225 killed both sides, every
per-mutant verdict identical.

**It is a POOL now, one runspace per worker, and that is what #1 needed from this file.** A
singleton would hand the same `[PowerShell]` instance to two workers at once, and a second
`BeginInvoke` on a busy instance throws -- so the failure would not be a subtle wrong answer but a
run that dies depending on scheduling. Three tables keyed by worker id replaced three scalars, and
the per-worker recycle and the post-timeout discard now mean for one worker what they used to mean
for the process. Two things that only bite once there is more than one worker:

- **A key is REMOVED on close, never set to `$null`.** A key whose value is `$null` still answers
  `ContainsKey`, so the close guard fires again and disposes `$null`, and the getter hands back
  nothing while believing it has a shell.
- **`Close-PSMutationWarmRunspacePool` snapshots `.Keys` with `@()`.** A hashtable being enumerated
  cannot be modified, and the per-worker close removes the key it is given -- so iterating `.Keys`
  directly throws on the second worker, which is a failure that appears only once somebody runs in
  parallel.

Four things about it are easy to undo:

- **Reuse is safe because nothing about a mutant is cached.** The covering suite dot-sources the
  file under test, so each run reads the spliced source afresh. What COULD travel is state a suite
  leaves behind, which is why the runspace is retired after a fixed number of uses. It was fifty for a runspace and is 500 for a process, for
  the reason under "Renewal is expensive" below. It is a
  decision, not a constant to tune upward: the saving is already ~93% of the floor there, so a
  larger number buys almost nothing and widens the window in which a leak goes unnoticed. A test
  pins the number for exactly that reason -- the boundary test is written in terms of the constant,
  so changing it would otherwise slide past.
- **A timeout discards THAT WORKER, by ending its process**, and nothing waits for it (#250). Asking the
  run to stop waits for a blocking .NET call to return -- 7.4s for an 8s `Thread.Sleep` -- while the
  single-threaded scheduler, and so every worker, waits with it. Discarding the pool instead would make every other
  worker pay a cold start for one mutant's overrun.
- **A failed Pester import throws rather than yielding a shell.** A shell without Pester runs every
  covering suite into a command-not-found and returns no verdict -- which `Get-PSMutationVerdict`
  reads as a KILL. Same shape as the version collision this file already documents at length, reached through
  a different door. There is deliberately no `HadErrors` check beside the `catch`: the child's
  `-ErrorAction Stop` makes a failed import terminating, so that branch could never fire.
- **`SkipRemainingOnFailure` is feature-detected, never version-compared.** It arrived in **Pester
  5.3.0** -- measured, not looked up: 5.2.0 does not carry the property and 5.3.0 does. So the guard
  exists for 5.0.0 to 5.2.x and nothing else. It is kept because the module promises to run under
  whatever Pester >= 5 the consumer already has, and assigning a missing property would fail the
  whole run for a speed optimisation. The comment beside it said 5.5 until the versions were
  actually installed and checked, which is why it now says how it was measured.

  Both arms are pinned by tests against stand-in objects, because every Pester CI installs -- the
  estate pin and every compatibility leg -- has the property, so the false arm would otherwise
  never execute.

**The baseline proves the suite green in a fresh runspace over the primary sandbox;
`Assert-PSMutationWorkerGreen` proves it green where the mutants run** (#248, #322). They are
different places: each worker has its own sandbox copy and its own runspace or process. A
suite green in the first and red in the second scores every mutant Killed. So before the loop, each
distinct covering suite runs once unmutated in every worker -- through `Get-PSMutationSuiteShell`, the
same shell preparation a mutant uses, so the two cannot drift. Then each suite runs once more, in one
worker. Seven things about it:

- **It is called BEFORE the loop, by both callers, not from inside it.** A throw inside the loop is an
  interruption to `Invoke-PSMutationRun`, which writes a partial report saying "Interrupted after 0 of
  N" -- the wrong account of a run that was refused.
- **Every worker, not one.** Each has its own sandbox copy, and a suite red in one copy kills that
  worker's mutants only. The workers check in parallel, so it costs one pass, not one per worker.
- **Every suite runs again, after all of them have run** (#357). In one pass a suite only meets what
  the suites BEFORE it left behind. A suite listed last that sets an environment variable broke an
  earlier one unseen, and all 4 mutants of that one were scored Killed where no test caught any. The
  same goes for a suite that breaks its own next run. By the second pass every worker has run every
  suite, so one worker per suite is enough: the cost is one pass divided by the workers. It is not a
  proof for every order: state that a third suite happens to clear again can still pass.
- **All workers are made ready before the first one starts.** A process takes about a second to come up.
  Started one by one, 8 copies of a suite that holds a fixed port for 2 seconds did not always meet, and
  one run passed the check and counted 3 of 4 mutants Killed.
- **Their time limits run at the same moment** (#426). Waited for one after another, the limits of hanging
  workers add up, and a worker that died is noticed only after the ones before it. Before, a slow worker that
  was not the first got the time of the ones before it on top, so a project close to its limit passed.
- **A pass in only TWO workers was tried and declined** (#336, #337). It missed the case above, and with a
  second pass it saves time only well above 4 workers. The times it measures are too short as well: with
  8 workers on 4 cores the slowest mutant took 10 times the shortest suite, and the limit allows 4.
- **The baseline runs in a runspace of its own, never through `Invoke-Pester` in this module** (#322).
  Pester runs a suite in its CALLER'S session state, and called from here that is PSMutant's: a
  consumer's `Mock Write-Host -ModuleName $null` captured nothing, and a parameter filter reading an
  unbound `$ConfigFile` found `Invoke-PSMutation`'s own. Both suites were green under Invoke-Pester and
  red under PSMutant. `Invoke-PSMutationIsolatedPester` costs one runspace and one Pester import,
  about 0.4s, inside a worker process, and coverage still works there -- the end-to-end exact mutant counts under
  `coveredLinesOnly` say so. `Get-PSMutationSuiteDependency` runs there too (#325): in the session, code
  that reads an unset `$Source` took another path than it does against a mutant, and the helper it then
  skipped was missing from the key of `-Incremental`, which reused an old kill after that helper changed.
- **Pester is handed over by its MANIFEST** (#322). `Get-Module`'s `.Path` names `Pester.psm1`, and
  imported by that Pester reports version 0.0, so a test file opening with a versioned
  `#Requires -Modules Pester` cannot load -- 82 of 85 files in one consumer did. Before #248 every such
  mutant was scored Killed with no killer named, which is the shape to look for in an old report.

**The baseline gives each test file a Pester run of its own, in worker PROCESSES: one after another with
one worker, and side by side with more, over copies of the sandbox that are its own.** One run per
file exists because PowerShell clears its compiled-script cache at about 1024 entries, and a line
breakpoint does not bind to a compile made after the clear. That cache is the PROCESS's, which is why
the parallel runs are processes and not runspaces of this one: side by side in one process they
would fill it as fast as the serial runs do. Eight things about it are easy to undo:

- **A test file must pass on its own, and the refusal says so.** One that passes only after another file
  is green in the consumer's CI and red here. Running the files together as a second try was considered
  and declined: refusing with a clear message was chosen over it.
- **Every path handed to Pester is escaped, in every run and not only here.** Pester reads `Run.Path`
  as a wildcard. Escaped in the baseline alone, a test file with `[ ]` in its name was green there and
  skipped for the mutants, which then survived. The three places are `New-PSMutationBaselineConfiguration`,
  `Invoke-PSMutationChild` and `Get-PSMutationSuiteDependency`.
- **For a SOURCE file, escaping `CodeCoverage.Path` is only half.** Pester then passes the plain path to
  `Set-PSBreakpoint -Script`, a wildcard too, so `a[1].ps1` got its breakpoints in `a1.ps1` or nowhere,
  without an error. `Use-PSMutationLiteralBreakpoint` replaces that command in the baseline's own Pester,
  and only when a path needs it, because it reaches inside Pester. A Pester that keeps the command and does
  not use it would drop the mutants without a word, so the files it was used for are kept, and a run with
  a file that needed it and was not among them stops (#361). `Get-PSMutationSuiteDependency` goes
  through the same function, so it measures such a file as well.
- **The copies belong to the baseline** (`Get-PSMutationRunBaseline` makes and removes them, red or
  green). Two test files running at once in one tree can meet in a file they both write, and a red
  baseline for that reason is not one the consumer's CI ever shows. A copy costs about 1.5s on a
  52-file consumer; the mutants make their own afterwards.
- **The baseline's worker processes are closed before the mutants start**, so no mutant runs in a
  process a baseline run has been in.
- **A worker's covered lines are re-keyed to the primary sandbox** in `Receive-PSMutationBaselineJob`.
  Keyed by the copy, every candidate of the primary would read as uncovered, and `coveredLinesOnly`
  would drop it in silence. The cache-clear test in `EndToEndProjects.Tests.ps1` runs both arms for real.
- **`DurationSeconds` is the larger of the wall clock and the SUM of the per-file times, and the
  per-mutant timeout is sized on `WallSeconds` instead.** The sum was measured with the other files
  running, so multiplied by the workers it counts the load twice. Divided by the number of processes
  first, it is too short for one long file among short ones. The wall clock times the workers is never
  less than the sum, and needs neither correction.
- **A folder with a hidden test file is run whole.** Pester runs such a file through its folder and
  refuses its own path. Every other folder is split.

**The baseline runs only the tests that the run needs** (#458). Up to 0.11.3 a run over one changed file, and a
recheck of one survivor, ran every test file of the config first. That was meant as a gate over the whole suite.
It made the run for a small pull request slow, a red test of another file stopped it, and every project
already runs its suite elsewhere. With 12 files of one test file each, `-ChangedFile` with one of them took
23 s, and takes 12 s now, on Linux with one worker.

- **The covering tests alone are not enough with `coveredLinesOnly`.** A mutant on a line that only another
  file's tests run would be left out. In a trial the score went from 33 to 67 that way, over 3 mutants instead of 6. So the other
  test files run when such a line is left.
- **But not for a line that no command spans**, such as a `param()` default. No test can make it covered, and
  most files have one, so nearly every run would wait for all tests.
- **A recheck asks no coverage**, so it needs only the tests of the files that still have a survivor.
- **With nothing to mutate no test runs.** A pull request that changes only documentation used to fail on a red
  suite. That was a decision, and it went with the gate it belonged to: a red test beside a changed
  file passes, so one beside a changed text must too.
- **A whole run is not touched by this**: its files together have all the tests.

**Reuse is safe only for code read from disk afresh, and the child makes it so** (#249). The claim
above -- "the covering suite dot-sources the file under test" -- was an assumption about the
consumer. A suite that imports a module got the cached one back, so the child now removes every
module loaded from its own sandbox before each run. What that cannot fix is refused up front by
`Get-PSMutationReloadFault`, and both were measured, not assumed: `using module <path>` stays at its
first version through `Remove-Module`, a fresh runspace and a touched test file, and an `Add-Type`
type cannot be compiled twice in the process. A fresh runspace per mutant was the obvious answer and
is wrong for both -- the cache is the PROCESS's, which is what separate worker processes would buy.

**A type name is remembered by the PROCESS, so a mutant of a class gets a process of its own** (#270, #457).
Two caches hold it, and both were measured. A compiled script is kept by its text, and `[MyClass]` in it
stays bound to the first class it saw. And a name looked up under a `using namespace` line is kept by the
name and those namespaces, whatever the text of the script.

What it did, over small projects of 4 mutants:

- Good tests that reached the class through a function in another script killed 0 instead of 4.
- A function with a `[Thing]` parameter killed 4 mutants that nobody checked, instead of 0: an object of the
  new class is no `Thing` to a script bound to the old one. The check with unmutated tests passes, and does
  not see that.

**Changing the text of scripts for each mutant was tried twice and dropped.** Up to 0.11.2 a comment line went
in each covering test file, which missed every other script. Then one went in every script that names the
class, or a class built on it. That missed `using namespace`, script text read from a file with another
extension, and `using module` of another module. On Windows it was slow as well: with 85 files that name
the class, 15 mutants took 88.6 s, about 5 s each, because PowerShell reads and compiles every changed file again.

A new process gives the right verdict in all of these. Its price is the start of PowerShell, the import of
Pester and a first run in which nothing is compiled: without the start ahead about 2 s per mutant on
Linux and 1.7 s on Windows, and 3.5 s on Windows when the test loads 100 files, which are all compiled again.

- **Only for mutants in a file that defines a class or enum** (`Get-PSMutationTypeFile`). In a shared process the
  other mutants see the same class every time, which gave the right verdicts too.
- **It is never used again, also not by a run that asks to stay.** The check of these mutants gets a new process as well.
  It can only see what is left outside a process, and nothing else can be left.
- **The next process starts while this one runs** (`Start-PSMutationNextProcess`), and loads Pester by itself. On
  Linux with four cores 8 mutants of a small class took 20 s instead of 25 with one worker, and 16 s instead of 22
  with three. With as many workers as cores it saves little, because there is no core left to do it on. One
  process ahead per worker, not two: in a trial the second saved a quarter more with one worker and nothing with
  three. It is handed out once, to any run that needs a new process, so the promise above holds: it has loaded
  Pester and nothing else.
- **Its runspace is opened only once that process is done with loading Pester.** It then writes a file `ready` in its
  folder, also when Pester did not load, and the parent waits for that. The worker loads Pester again and reports the
  error. The first version opened the runspace and went on while the process was still busy. On a GitHub Windows
  machine two tests then failed with "An error occurred while creating the pipeline". PowerShell gives that for any
  unexpected error while it turns a script into a command. That the overlap was the cause is likely and not proven:
  neither hundreds of tries on Linux nor 40 runs and 243,000 commands on Windows showed the error. A wait in the
  worker's own first command was dropped, because that command is itself made during the overlap.
- **`OpenAsync` and a look at the process, not `Open`.** When a worker process ends while its runspace opens, `Open`
  returns after a minute or never. With processes ended on purpose around that moment 6 of 15 runs hung. `OpenAsync`
  itself waits for the pipe, a minute or more when the process ended before it made one, so it is called on a thread
  of its own. Now such a worker is replaced by another process, with a warning. The same holds for the two questions
  that follow, setting the debugger and loading Pester: on Linux 3 of about 160 processes that were ended there left
  the run waiting.
- **The debugger is waited for, two seconds at most.** PowerShell makes it just after the runspace counts as opened.
  Without that wait a busy machine lost a good worker now and then.
- **It loads Pester and runs no test to compile more.** In a trial a first test run in the process ahead made one worker
  faster (17.5 s instead of 20) and three slower (18 s instead of 16). It also made a time limit measured in a
  prepared process too short for one that was not ready. As it is, the first test run is as cold in every new process,
  so the limit and the mutant are alike.
- **The baseline does the same for the mutants' processes,** once its last test file has started. Its own processes
  are still closed, and none of them gets a mutant.
- **The schedule counts the same tests as other tests** for the two kinds of mutant. Else a mutant with its own
  process ends the shared one before the mutants in it were checked.
- **The time limit comes from a run in a new process.** From one that already ran the tests it is too short, and a
  mutant that runs out of time counts as killed.

Coverage uses breakpoints for a related reason: Pester 6's tracer fails any test touching a class.

**`Get-PSMutationRunspaceError` lives in `PSMutation.Pester.ps1`, not `PSMutation.Runner.ps1`.**
Reading a child runspace's error stream is this file's domain. The first draft of the warm runspace
left it in Runner and called upward, making a cycle -- and coverage, the suite and the mutation gate
all passed. `tests/Layering.Tests.ps1` failed on the second run, naming both the undeclared edge and
the cycle. That is the gate doing the one job nothing else can do.

## Process, state and concurrency

The module's stance on what runs when, what is held in memory, and what leaves temp. Four clauses,
each with the line that enforces it and what would have to change for it to stop being right.

Written down because it was inferable only by reading `Runner.ps1` carefully, and because clause 1
is load-bearing for the headline correctness claim during exactly the design pass most likely to
trade it away. The cost of leaving an invariant unnamed is already on the record here: the
`Sandbox.ps1` mutation exclusion was explained two different wrong ways before the third, because
the reason behind it had no name.

- **1. What keeps mutants apart is ONE SANDBOX PER WORKER. It used to be serialisation, and this
  clause is the record of that changing.** A mutant is a file spliced in place, and the covering
  tests run against the whole sandbox tree -- so two mutants sharing a sandbox are **not
  independent**: each child sees the other's mutation, and a "Survived" verdict is a verdict about
  a double mutant.

  Until #1 the answer was that only one mutant ran at a time. The condition this clause recorded in
  advance -- *it stops being right when each worker gets its own sandbox copy* -- is what #1 bought,
  and the cost it predicted is exactly what was paid: `New-PSMutationWorkerSandbox` clones the
  primary sandbox once per worker past the first, and `Get-PSMutationWorkerPath` re-roots both the
  candidate's file and its covering tests into that copy.

  **Re-rooting the TESTS is the half that is easy to forget.** A worker running the primary
  sandbox's test files would dot-source the primary sandbox's source, so every mutant would run
  against unmutated code and survive -- a score of zero, arrived at silently. The candidate is a
  COPY for the same reason: the candidate list is shared across workers, and re-rooting in place
  would point every later worker at whichever sandbox ran it last.

  *It stops being right if anything a worker touches lives outside its sandbox* -- a fixed port, an
  absolute temp path, an environment variable. That is the consumer's suite rather than this
  module's code, which is why `workers` is opt-in and defaults to 1.

- **2. Rows are accumulated in a CALLER-OWNED list, and the report is written once at the end --
  except on interruption.** This clause changed with #39 and the old wording is no longer true.
  `Invoke-PSMutationLoop` takes a `-Sink` and adds to it; the orchestrator holds that list, so a
  run stopped by Ctrl-C or a cancelled CI job still writes a **partial** report from a `finally`.
  Roughly 208 bytes per mutant, which is why holding them is affordable at present scale.

  *It stops being right when a run is large enough that the rows do not fit*, which is #194's
  sidecar -- and that issue is the place to change it, not the loop.

- **3. Only the REPORT and the SARIF LOG leave temp.** Everything a run writes goes to the sandbox
  root except the documents named by `reportPath` and, when set, `sarifPath`, which must survive the
  sandbox's deletion because they are the output. Deliberate and correct.

  The condition this clause used to record -- *it stops being right the moment a second artefact
  needs to outlive the run* -- is what the SARIF log met, and it was measured against the rule in
  the next paragraph: it is written to a path the caller named, not to temp, so it needs no
  lifecycle of its own. It is also written only by a run that SCORED. A recheck and an interrupted
  run write none, because a code-scanning service reads a missing result as a fixed one and would
  close every alert they did not re-examine; a `-ChangedFile` run writes the `.changed` sibling for
  the same reason.

- **4. Ownership and liveness are both keyed on `$PID`, and that is the one clause nobody decided.**
  It is #53. Half of it is now closed: the sweep used to treat any directory holding our OWN process
  id as reclaimable, on an argument that stopped being true when the sandbox name gained 128 bits of
  randomness -- so a live sandbox, and a nested run's, both read as abandoned. Measured, then
  removed; a live sandbox now survives its own sweep.

  What remains is that a pid still answers both "who owns this" and "is that owner alive", which
  cannot distinguish two runs inside one process. The condition recorded here -- *it stops being
  right when one process holds several sandboxes at once* -- **is now the ordinary case**: a
  parallel run holds one per worker, all under the same pid. Nothing is broken by it, because the
  sweep spares a live pid and every sandbox this run made is removed in the same `finally`; what it
  costs is that the sweep can no longer distinguish a leaked sandbox from a live sibling by name
  alone. #53 is where that gets decided, and it is now reachable rather than hypothetical.

**Every temp artefact a run creates lives inside the sandbox.** `PSMutation.Sandbox.ps1` is a full
lifecycle -- an owner id, a liveness test, and three cleanup paths -- and an artefact written
outside it has none of that. The sweep matches `psmut-sandbox-*` directories and
`psmut-coverage-*.xml` files by name, so anything under a different name **cannot** be reclaimed by
construction.

Measured twice, and the second time is why this rule is written rather than assumed: the runner's
coverage XML used to live in shared temp and 177 had accumulated; that was fixed by moving it into
the sandbox. `tools/Measure-PSMutantCoverage.ps1` then minted its own under
`psmutant-coverage-*.xml` -- one letter different, invisible to the sweep -- and **56 of them, 4.2
MB**, had accumulated by the time this section was written. It now deletes the file in a `finally`,
because nothing ever reads it back and a gate script has no sandbox to put it in.

The lesson is the general one: a cleanup that matches by NAME is a cleanup that a new name silently
escapes. A new temp artefact belongs in the sandbox, or it deletes itself.

- **Every mutant runs its whole covering files, because only they give the exact verdict.** Two ways to
  start with fewer tests were built, and both counted surviving mutants as killed.

  *`killersFirst`* first tried the tests that had killed a mutant nearby. A test that passed alone on
  unmutated source can still fail alone on a mutant the whole file lets survive: an earlier test filled a
  cache, so the mutated line never ran there. `EndToEndProjects.Tests.ps1` keeps that example. The setting was on
  by default from 0.8.0, off from 0.10.0, and is removed in 0.11.0. A config that still has it stops, also
  with `false`, so that nobody believes it still does something.

  *`selectedTests`* started with the tests that reach the mutated line, plus every test that sets state
  one of them reads. It was finished but never released (pull request 388). It has to know every way in
  which one test can depend on another, and PowerShell has too many. A review found about ten kinds of
  wrong kills. Seen again on a second machine: a value read through `Get-Variable`, a function replaced
  with `function script:X`, a call through `& ${function:X}`, a script block made by a setup function, and
  state that the mutant leaves behind and that a skipped test or setup would have reset. The review also
  named environment variables read in other spellings, preference variables, and mocks of the commands the
  measurement itself uses. A static of a .NET class cannot be seen at all. Checking one quick kill in
  twenty with the whole files does not find a rare one.

  The gain was small. Single runs with three workers:

  | what | whole files | `selectedTests` |
  |---|---|---|
  | PSMutant, 3408 mutants | 45:27 | 36:04 |
  | PSComplexity | 8:12 | 7:09 |
  | one small file, Linux | 0:23 | 0:38 |
  | one small file, Windows | 0:18 | 1:37 |

  Stricter rules made the repeated examples right again, and would have left an estimated 6 to 7 of the 45
  minutes. A reader would still have needed a full run for the score to gate on. A new attempt has to
  explain first how it knows about state nobody named, not how much time it saves.

- **MORE WORKERS IS NOT MONOTONICALLY BETTER, and the `x workers` budget is well calibrated. Both
  were measured, and the second retired an issue rather than closing one** (#217). Interleaved in
  both orders over 174 mutants, per-mutant LATENCY -- not throughput, which is what the earlier
  numbers here were and what made the wrong inference look right:

  | workers | latency | inflation vs solo | budget multiplier | margin | wall |
  |---|---|---|---|---|---|
  | 1 | 0.178s | 1.00x | 1x | 1.00 | 36.2s |
  | 2 | 0.197s | 1.10x | 2x | 1.82 | 18.9s |
  | 4 | 0.278s | 1.56x | 4x | 2.56 | **13.9s** |
  | 8 | 0.571s | 3.20x | 8x | 2.50 | 14.6s |
  | 16 | 1.471s | 8.25x | 16x | 1.94 | 18.4s |

  Two things follow, and the first is the one nobody expected. **Wall clock has an optimum and gets
  WORSE past it**, because every worker is a runspace in ONE process sharing ONE GC heap -- so
  contention is real and it is not only about cores. A pool sized to the core count is past the
  useful point.

  *That was the runspace model, and #256 replaced it.* Each worker is now
  a `pwsh` process reached through an out-of-process runspace, so the scheduler's handles,
  `BeginInvoke` and `EndInvoke` are unchanged. Against PSComplexity's whole config, 1424 mutants
  with identical verdicts every run: `workers: 8` went from 426/438s to 251/255s, and `workers: 3`
  pinned to four cores from 376/380s to 282/326s. Five things about that transport were measured,
  on Windows and Linux both, and each is load-bearing:

  - **It never notices its process die.** Killed, or ended by `[Environment]::Exit`, the pipeline
    stays `Running` forever and disposing the runspace HANGS. So the scheduler watches the process
    (`Test-PSMutationWorkerExited`, polled at least once a second), and a dead or killed worker is
    released only through `PowerShellProcessInstance.Dispose()`, which ends it at once; its
    runspace is disposed later, when its state is `Broken`. *This used to dispose the runspace of a
    worker that still ran.* That waits, without a limit, for the worker to answer, and on 7.0 and 7.1
    the answer sometimes stays away: two test runs hung there, both seen in `RunspacePool.EndClose`,
    while 180 closes one after another on those versions did not.
  - **Over the pipe the runspace does learn that its process ended.** Measured on Linux on 7.0, 7.1 and
    7.6: `Broken` within 52 ms after the kill, also with a pipeline running, and the dispose
    then took at most 5 ms, 90 times out of 90. Never disposing it leaves about 2 threads per worker in
    this process, also after a garbage collection. So a retired runspace waits on the same list as one
    whose stop was requested, and nothing waits for it. The last ones of a run are disposed at the start
    of the next run in the session. Asking the worker to close first (`CloseAsync`) needs a limit on
    the wait, and a kill before the answer leaves the runspace in `Closing` for good.
  - **That also makes a timeout better than before**: ending the process stops a blocking .NET call,
    which a stop request cannot (#250).
  - **It refuses a breakpoint until the client allows remote debugging**: "Breakpoints cannot be
    set in the remote session because remote debugging is not supported by the current host". So
    Pester's breakpoint coverage failed in a worker and passed in the session, and the green check
    refused `tests/Incremental.Tests.ps1` -- found by CI on the first run with both features. The
    client's debugger is set to `RemoteScript` once the runspace opens. A breakpoint that STOPS
    then waits for the client forever, where in-process it runs on; the sweep and the green check
    resume it (`Resume-PSMutationWorkerBreakpoint`). `UnhandledBreakpointMode = Ignore`, on either
    side, does not help -- measured.
  - **It starts in the user's home**, not the current directory an in-process runspace starts in.
    The warm-up sets the location to `[Environment]::CurrentDirectory`.
  - **Renewal is expensive.** A new process compiles Pester and the code under test again: at the
    runspace's fifty mutants a renewal cost about 12 worker-seconds, and the run used 65% more CPU
    and was 3% SLOWER than runspaces. Without renewal the same run was 28% faster. Process workers
    renew every 500, by the same 93%-of-the-floor rule the fifty came from.

  **A test that runs two workers now starts two processes, and every mutant of the file it covers
  pays for them.** The first full self-run after the change took 2140s against 1328s, and the
  instrumented run that found why counted only 18 process starts in the whole run: the cost was the
  TESTS. `Preparation.Tests.ps1`'s green-check block closed the pool after every test and so started two
  processes per test, 20.7s where it had been 6.7s. It closes the pool once, after the block, now
  (7.7s), and the process tests in `Pester.Tests.ps1` share processes where one test can say several
  things. The self-run is 1442s. Before adding a test that starts a worker process, see whether an
  existing one can carry the assertion.

  **Where that optimum sits depends on the repo, and one project is not enough to say.** The same
  sweep on a second consumer repo -- 112 mutate files against this one's 3 covering suites, 381
  mutants -- bottoms out at EIGHT, not four:

  | workers | 3 covering suites | 112 covering suites | inflation A | inflation B |
  |---|---|---|---|---|
  | 1 | 36.2s | 102.0s | 1.00x | 1.00x |
  | 2 | 18.9s | 57.9s | 1.10x | 1.10x |
  | 4 | **13.9s** | 40.1s | 1.56x | 1.44x |
  | 8 | 14.6s | **33.6s** | 3.20x | 2.31x |
  | 16 | 18.4s | 39.8s | 8.25x | 5.53x |

  More distinct covering suites means more independent work and less contention on the same few
  files. So the README says "measure yours" rather than naming a number, and the first draft of it
  said "bottoms out around four" on one project's evidence -- which was over-fitting, caught by
  running the sweep again somewhere else.

  Second, the multiplier tracks the contention it exists to absorb, and this is the part that held
  across both: the margin stays between **1.8 and 3.5** at every worker count on both repos rather
  than growing. **#217 argued the opposite** -- that the model assumes `1/N` and should scale by
  oversubscription instead, which would give a factor of 1 while workers <= cores. Against these
  numbers that would hand a 16-worker run a solo-sized budget for mutants running 5.5x to 8.25x
  slower, time out most of them, and score them KILLED: a fake 100%, which is exactly the failure
  #62 exists to prevent. The issue was filed on a throughput reading and closed on a latency one.

  The second repo also carries the strongest determinism evidence there is: 381 mutants, verdicts
  identical to serial at 2, 4, 8 AND 16 workers, over 112 distinct covering suites.

  **The "three day run bound" in that issue was not a parallelism fault either.** Derived serially
  it is 268,830s and at 23 workers 262,830s -- the same number, because the derivation assumes
  every mutant takes its full budget. It is loose by design, on the record, to end an overnight
  hang rather than to trim a slow run.

- **The worker count is PINNED at 3 rather than set to `0`, and the reason is the table above.**
  `0` means ProcessorCount - 1, so on the ubuntu-latest runner a public repo gets 4 vCPU and the
  two are the same number in CI. They differ on a developer's machine, and there `0` is worse
  rather than merely bigger: it resolves to 23 on a 24-core box, which is past the point where
  more workers stop helping and start costing. Three is what the runner resolves to anyway.

  The condition for revisiting is written in the config beside the number: the runner size
  changing.

- **One execution path, and a serial run is a POOL OF ONE through it.** `workers: 1` does not take a
  simpler route; it builds a one-slot scheduler and dispatches through the same
  `Start-PSMutantEvaluation` / `Complete-PSMutantEvaluation` pair. Two paths would be two places a
  verdict is decided, and they would disagree in whichever case nobody tests -- which is the failure
  this module exists to find in other people's code. It is also what makes the determinism test
  meaningful: `tests/EndToEndProjects.Tests.ps1` runs one fixture at `workers: 1` and `workers: 4` and
  compares the rows, and that comparison would prove nothing if the two ran different code.

- **Finished mutants are RETIRED IN CANDIDATE ORDER, and that one mechanism answers three
  requirements.** Workers finish out of order -- a killed mutant stops at the first failing test and
  a survivor runs the whole suite, an 83% spread measured on this repo's sibling -- so a finished
  mutant is parked under its index and recorded only once every mutant before it has been. That
  makes the report deterministic, keeps the progress line a monotonic `[n/total]` instead of jumping
  about, and makes the partial report an interrupted run writes a genuine PREFIX of the full one
  rather than whichever mutants happened to land first. No worker waits
  for it. What can be finished and unrecorded is the mutants that wait for a check, at most 25 for each
  worker, and those after them.

  Sorting at the end would give the first of those three and neither of the others.

- **`[AllowNull()]` beside a mandatory array parameter is not decoration when the array can be all
  nulls.** PowerShell's mandatory check UNWRAPS a single-element collection before testing it, so an
  idle one-worker pool -- `@($null)` -- binds as null and is refused. Measured the hard way: the
  serial case, which every existing test exercised, failed at the first dispatch while every
  parallel one bound fine.

- **A budget measured alone is wrong for work that shares a machine, and the error runs toward the
  flattering answer.** The per-mutant timeout is `max(floor, baseline x factor x workers)`. The
  baseline is measured once with the machine to itself; N mutants sharing it are slower for reasons
  that have nothing to do with the fault injected in them, and an overrun is scored **Killed** -- so
  a solo-sized budget turns ordinary contention into kills and the score goes UP. A repo adopting
  parallelism to make the gate affordable would watch its score improve with no way to tell that
  from having written better tests. The cost of erring the other way is that a genuinely
  non-terminating mutant takes N times longer to cut off, bounded by the run deadline: patience
  rather than a wrong answer. The run deadline is DIVIDED by the same number for the same reason --
  undivided it would allow N^2 times the patience of the run it replaced.

  The FLOOR is not scaled. It exists for suites so fast that the factor gives a near-zero budget,
  and a fast suite is still fast under contention.

  **Only a time measured ALONE is scaled** (#310). Each file's deadline (#253) and a first pass's
  (#254) come from times measured in the workers while the others ran -- the green check runs each
  suite in every worker at once and keeps the slowest copy -- so the contention is in them already.
  Both were multiplied by the workers too, which counted the load twice and made a deadline grow
  with its square: a consumer's run with 32 workers waited 5.6 hours on a hung mutant whose suite
  took 2.6 minutes. The argument above is about a solo measurement, and holds only for one.

  A PARALLEL baseline follows the same rule: the sum of its files' times is loaded, so the run-wide
  timeout multiplies its wall clock and not that sum.

- **One timeout is not a kill: the mutant runs once more, alone** (redesign, step 5). A limit is sized on
  a time measured before the first mutant, and nothing makes the machine as quiet later. With 8 processes
  on 4 cores the clock time of one test file grew up to 4.9 times, past the default factor of 4. In a
  small project whose only test checks nothing, a burst of other work during the run made a surviving
  mutant count as killed.

  - **Processor time as the limit was dropped.** It does not count the programs a test starts, with one
    worker it cannot be told from PSMutant's own, and a deadlock uses none, so the clock would stay anyway.
  - **Alone, at once, under the same limit.** Nothing new starts until every worker is idle. Doing all
    second runs at the end costs about as much, because the workers are idle then too, but the rows after
    the first timeout would have to wait: finished mutants are recorded in order, and an interrupted run
    would lose them all. The same limit, because a shorter one needs its own argument and its own
    measurement.
  - **On the same worker, made new first**, as the next point describes. In the old copy the second run would
    fail on what the first one left there.
  - **With one worker too.** Another program can make the machine busy just as well, and one rule is
    easier to trust than two.
  - **The run limit gives every mutant one more budget that is not divided by the workers**, because a
    second run is alone. Left out, a run on 32 workers at the 15-second floor would be stopped as hung when
    about 6 in 100 mutants ran out of time.
  - **The run limit grows with what it cannot foresee**: the time limit of every check with unmutated tests
    and of every run of a mutant after its second, and the time it takes to start a worker. How often those
    happen is known only during the run. Two mutants with a limit of 5 seconds, of which one timed out
    twice, were stopped after 31 seconds on a slow Windows machine, when both had their verdict. A larger
    factor for every mutant was declined: it stops a run that hangs hours later, and a limit in hours no
    longer helps. A hang adds nothing, because then nothing starts. A run in which every mutant has its
    verdict is never stopped, also when verdicts still wait to be recorded in order, and a limit from the
    config does not grow.
  - **The stall check looks only at the run that decides.** A first run whose bound did not fire, as after a
    machine slept, is repaired by the second one, so there is nothing to stop the run for.
  - **What it cannot see** is another program that keeps the machine busy through both runs.

- **A kill that names no failed test counts only when a second run says it too, and its worker is made new**
  (#394, #401). Such a kill is a guess: the mutant ran out of time, its worker process died, or a test file
  failed outside its tests. All three can come from what an earlier mutant left behind. In the full
  self-run 3 of 2843 mutants are killed that way, so the second run costs next to nothing.

  - **New process and new sandbox copy.** Tests that are cut off never reach their `AfterAll`. A file they
    left failed the second run of the same mutant, and a test in another suite, for as long as that worker
    lived. On main one example gave a hanging mutant "Killed by waits" and another gave a survivor
    "Killed by needs no data"; both are right now.
  - **Copied from a spare copy no test runs in**, made when the loop starts and not before the green check: a
    test file may need what another one left in the sandbox, and in that state every suite has just
    passed. A copy of an earlier state was never tried.
  - **A new folder each time.** On Windows a process that was just ended can still hold a file in the old one.
    The primary sandbox is never removed,
    because the report is made from it.
  - **What a copy costs** depends on the project: about 3 seconds for 100 MB on Windows. There a run with 12
    hanging mutants took 201 seconds instead of 130.
  - **Replaced before the worker's next mutant**, not at once: after the last mutant nothing needs it.
  - **Only a timeout needs a run alone.** A crash does not come from a busy machine, so its second run is
    beside the others. A crash and then a timeout makes three runs, which is the most there can be.
  - **A changed Pester closes the worker.** A mutant that removes every module removes Pester too. PowerShell
    then loads the NEWEST installed Pester by name, over the assembly of the older one, and every later file
    fails with "The property 'Reason' cannot be found on this object". Seen with 6.2.0 in use and 6.3.0
    installed: 8 survivors counted as killed. The child compares where `Invoke-Pester` comes from before and
    after.
  - **And a failure in that same run is no kill** (#412), also when it names a test: `RuntimeError`, out of the
    score. Shown with 5.7.1 in use beside a newer one: every `Should` after the removal failed, `1 | Should
    -Be 1` too. A second run gives the same. Loading the right Pester again while the old one is removed
    was tried, and did not help. A run that passes there stays a survivor.
    **A real kill can be lost this way**: a `throw` on a wrong value gives the same error, and the run cannot
    tell the two apart. In one trial the score went from 66.7 to 50. Too low is the safe side.

- **Every mutant starts from the same files and variables** (#408). A test that fails skips its own last lines,
  so an ordinary `Remove-Item` there never runs. One rightly killed mutant then made every later mutant in
  that worker count as killed, by a test that is named, so no second run looks at it. Shown with a file,
  an environment variable and a global variable.

  - **Put back, not replaced.** 49 mutants on 3 workers took 22.9 and 35.8 s without this, 22.1 and 34.7 s with
    it, and 71 s with a new process and copy for every mutant. It stays beside the check of the next point:
    without it, one test that leaves a file in the sandbox would fail nearly every check, and most
    mutants would run twice.
  - **Two listings are compared, no file is read**: 1 ms for 61 files, 37 ms for 5000. A copy keeps the time of
    the last change, so length and time are enough to see that a file was touched.
  - **After survivors too.** The mutated code itself can leave something, with every test passing.
  - **The spare copy holds everything in the primary sandbox**, not only the configured subtrees. A test file
    may need what another one made beside them, and removing that would make each of its mutants a kill.
  - **Never through a link.** A test can rename a folder, put a link to a real one in its place and fail before
    it puts that back. An ordinary listing of all folders goes INTO links, and what it finds there looks like
    something new in the sandbox: a first version deleted a user's files that way. So the listing stops at a
    link, and a folder that is gone or replaced means a new copy, with nothing removed or copied in the old
    one. A file is removed before it is copied, because writing to a link writes to what it points at. For
    the same reason the mutated file is not put back through a link after its run.
  - **A link is removed before a file is written, whatever the listing says.** A hard link to the original in the
    repository has its length and time, so the comparison sees no change. A mutant written to it landed in
    the user's own source. Finding such links in the listing would mean opening every file.
  - **Variables are put back by the child, after the run.** A run that throws or is cut off closes its worker, so nothing
    is put back there. The child runs in a scope of its own; in the global scope its own variables would be removed with the rest.
  - **Not after a run that loaded a module.** A module sets its variables once, while it loads. Removed, they do
    not come back, and the tests that need them fail for every later mutant. Modules from the sandbox do not
    count, because they are loaded again for every run. Nor do modules whose file is gone when the run ends,
    such as one a test makes in `TestDrive`: each run loads a new one, so nothing would ever be put back. Nor
    do the modules that come with PowerShell: any command can load one, and they set no variables.
  - **A killed run that is the first to load a module still leaves its variables.** Replacing the worker then
    was considered. A new worker has loaded nothing, so in a project whose module sets a variable the next
    killed mutant would replace it again, and the run would take a new process for nearly every mutant.
    Two other ways were weighed in #418. Loading the module in a clean process shows what it sets, but not
    what it sets with the arguments the tests give it, or on its first call; taking that away makes wrong
    kills of its own. Loading it beforehand in every new worker has the same trouble with arguments. The
    check of the next point finds these.
  - **What is left** is everything else: files outside the sandbox, ports, global functions, static properties,
    what a test changes INSIDE a global hashtable or list, and what the first run that loads a module leaves
    in variables. The next point is about those.

- **A kill counts only when the unmutated covering tests pass in the same worker, right before it or after it**
  (#424, #418). What is left behind takes more forms than can be listed and put back, but all of them
  matter in one way: they fail tests. So the worker is asked that directly. In example projects a static
  property, a global function, a changed hashtable, a module's variable and a file in the temp folder each
  made all 4 surviving mutants of the next file count as killed. None does now.

  - **One check for at most 25 mutants.** A check costs a whole run of the tests, where a killed mutant stops at
    the first failure. PSComplexity, 443 mutants with 3 workers: 68 s without checks, 73 s with, the same
    verdicts. The worst case is slow tests with few mutants each, because a worker also checks before it goes
    on to other tests: 12 test files of 4 seconds with 2 mutants each took 134 s instead of 115 s. Single runs on Linux. On
    Windows with all 796 mutants of PSComplexity: 178 and 173 s against 155 and 159 s, and 156
    against 124 s for the 12 slow files.
    - **The first check of a worker comes after 5 mutants, and the number doubles up to 25** (#479). Rows are
      recorded in candidate order, so until the first kill is checked every later row waits too: a run
      stopped after 28 seconds had run many mutants and had none to resume from. It costs at most two more
      checks per worker in a whole run, and none in a project with fewer than 5 mutants per test file.
  - **A survivor is recorded at once**, unless a kill already waits: whatever was left, it failed no test.
  - **When the check fails, the mutants that waited run one by one**, each right after a check that passed. Which
    of them left something is not known, and the ones before it could be told apart only by running them
    again anyway. Such a verdict needs no check after it.
  - **A failure in a new worker is not a mutant's.** It means something outside the worker, or a test that fails
    now and then. So the tests run once more in another new worker, with nothing beside them, after the other
    workers have checked what they ran: a test that passes often removes the file that a failed one left.
    If they fail again the run stops, because every later mutant would count as killed.
  - **A worker that is lost takes no verdicts with it.** The mutants that waited in it go back in the list. The one
    that ended it gets a run of its own, or it would end the next worker with the same others waiting.
  - **A worker is not renewed while mutants wait in it**, because its check has to run in the same process.
  - **Its process can still end while it is idle**, and a new one then starts without a word. A check in the new
    one passes whatever was left in the old one. In a trial a leftover ended its process later, while the worker
    waited for another mutant that ran alone, and 5 or 6 of 9 survivors counted as killed. So a worker whose
    process ended is replaced like any lost one. The process can also end just after that look, so the shell of
    each run is compared with the one in which the waiting mutants ran.
  - **Letting a worker stay with its own tests was tried and dropped.** It saves checks between test files, but
    only 4 of the 134 seconds above. And it runs different test files side by side all the time: in a project
    where two of them share a file in the temp folder, 3 or 4 of 4 survivors counted as killed in each of
    4 runs, against 0 or 1 in the ordinary order.
  - **What it cannot see** is something that is gone again when the check runs. Tests of two workers that share a
    fixed path can fail each other for a moment. On Windows, with 2 workers and a file in the temp folder that
    the next test removes, 1 or 2 of 4 survivors counted as killed in every run. The temp folder is no longer
    shared, see the next point; a path written out in full is. And a mutant that fails on what the one
    before it left can also remove it, mostly with `recordAllKillers`, where the tests after the first failure run
    too. A leftover that makes tests pass or skip gives a wrong survivor. That makes the score too low, never too high.

- **A worker process has a temp folder of its own** (#431), because the check above cannot see a file that was
  there for a moment, and tests with a fixed name in the temp folder are common. It is a folder in the worker's
  own one, so it goes with the worker, together with what a failed test left there.

  - **Given to the process at its start, not set in it later.** Later was tried first. On Unix .NET reads the
    folder of named pipes once, so tests in the worker could not reach the pipe of a process they started, and
    waited until they ran out of time. The worker's own pipe is a socket file in that folder too, so this
    process asks for it by its whole path. Such a path has a length limit, 104 bytes on macOS, which is why
    the names are short.
  - **Given through `ProcessStartInfo`, not by setting it in this process and putting it back.** That was built
    first. Runs side by side in one process (`ForEach-Object -Parallel`) then saw each other's: on Windows 6 of
    12 runs stopped because their folder was gone, on Linux a worker's start waited a minute, and on both the
    process kept a temp folder that no longer existed. Anything else in the user's session would see it too, so
    a lock between runs was not enough. `Start-Process -Environment` needs PowerShell 7.4. The price is that
    the worker's output comes through this process, which reads it all the time and throws it away, or a test
    that writes much would wait. Its errors go to a file, for the message about a worker that did not start.
    Each of the two has a thread of its own for that, and not one of the pool, which grows slowly on Windows:
    with `CopyToAsync` a run on 7.0 with 23 workers took 136 s instead of 105. On 7.7 it made no difference.
  - **What .NET leaves in the temp folder goes with it.** On Linux each worker that was ended left four files in
    the user's: two debugger pipes, a diagnostics socket and PowerShell's own pipe.
  - **`TMP` and `TEMP` only where they are set.** Code on Linux may ask for them to learn where it runs.
  - **It costs no measurable time.** PSComplexity, 359 mutants with 3 workers on Linux: 184 and 184 s against 179
    and 185 s with a shared folder, with the same verdicts.
  - **It is not emptied between mutants.** A module that stays loaded may have put a file there. What a mutant
    leaves is found by the check.
  - **The folder is removed as a sandbox is**: links first, since a test can leave one that leads to the user's
    files. On Windows a process that is ending can still have files open there (#442), so the end of the run
    tries 20 times, with 0.1 s between them. When a program that a test left running holds a file there, that
    takes about 4 s, and the folder stays until the next run.

- **The scheduler waits on the SOONEST deadline, not on a fixed poll interval.**
  `Get-PSMutationWaitBudget` returns the least budget any in-flight mutant has left, and `WaitAny`
  is given exactly that -- so a mutant is cut off on its own clock rather than whenever the next
  tick happens to arrive. Floored at 1ms: a zero timeout makes `WaitAny` a non-blocking poll, and a
  mutant already past its budget would spin the scheduler at full speed until the sweep reached it.

  `Wait-PSMutationWorker` is NOT guarded against an empty in-flight set, and the invariant that
  makes that safe is written in its docstring rather than defended by a branch. A guard for a state
  the loop cannot reach is a branch no test can distinguish from its own absence, and it would turn
  a future scheduling bug into a spin instead of an exception.

- **A resolved number gets a floor that means something, and the floor refuses rather than
  clamps.** The per-mutant budget is `max(floor, baseline x factor)`, and it must be at least as
  long as the unmutated suite took -- not merely non-zero. A 1-second budget against a 3-second
  baseline times out every mutant by construction, exactly as a 0-second one does, so a minimum
  of 1 would only move the boundary. It throws instead of substituting a working value, because
  the substituted number would then be written into the report as though the config had asked
  for it -- a silent substitution in the same place a silent substitution caused the bug.

  This is the project's own headline failure turned inward: every mutant dying on the clock is
  scored Killed, so the run reports a perfect score over tests that never ran.

- **The child stops at the first failing test, so a killer list is TRUNCATED unless asked
  otherwise.** `SkipRemainingOnFailure = 'Run'` exists because a mutant asks one question -- does
  ANY test notice -- and once one has, every test after it is work whose outcome cannot change the
  verdict. `recordAllKillers` drops it and records every killer, at a measured cost: over this
  repo's `Operators.ps1`, 118 mutants all killed, **50s becomes 73s** for the **same 118 verdicts**.
  It buys data, not accuracy, which is why it is opt-in.

  **Truncated is not "exactly one", and assuming so is wrong.** Measured on that same run: the
  default still reported several killers for **20 of 118** mutants, because more than one test can
  be marked failed before the early stop takes hold. With every killer recorded the figure is 85. So
  the LENGTH of a row's `KilledBy` says nothing about how many tests kill it -- read
  `killersComplete`, which every report carries.

  **`testsWithoutKills` is absent unless the lists are complete, and the schema refuses it
  otherwise.** Under the early stop a test that WOULD have killed but was skipped is
  indistinguishable from one that cannot kill at all, and what a reader does with such a list is
  delete things. Same principle as forbidding `mutationScore` on a partial run: make the dangerous
  reading unrepresentable rather than merely undocumented.

- **The child body every mutant runs is a SCRIPTBLOCK, not a here-string, so the toolchain can see
  it.** As a string nothing examined it: PSScriptAnalyzer saw a string literal, the parser saw
  nothing until `AddScript` at run time, and a test could only match substrings. Measured with the
  same typo in both shapes -- **here-string: 0 parse errors, scriptblock: 2**. Verified the other
  way too, by planting a syntax error inside the block and watching the lint gate fail.

  Anything the child needs to vary is a **parameter**, never a line the caller concatenates in.
  The early-stop flag was briefly assembled that way, which put the text back beyond the parser's
  reach one conditional at a time. One script, always the same one.

  The tests assert it **parses** and that its `param()` names match what the runner binds by name --
  `AddParameter` binds by name, so a rename fails at run time with a binding error rather than at
  parse time. Assertions about behaviour go through the AST rather than the text: the early-stop
  decision now lives inside the script, so the string always mentions `SkipRemainingOnFailure` and
  a substring check would pass whatever the condition said.

- **Bound the RUN, not only each unit of work, and stop between units.** Every mutant was bounded
  and the run was not, which shows up only as patience: a suspended run had 875 minutes of wall
  clock against 333 seconds of CPU and looked exactly like a slow one. Checking between mutants
  rather than inside one means a stop never leaves a spliced file behind, and the rows already in
  the caller's sink are what the partial report is written from -- so the stop leaves evidence
  instead of a zero-byte file.

  Keep such a bound LOOSE. It exists to end an overnight hang, not to trim a run having a bad day,
  and one that fires on a slow-but-working run is switched off within a week.
