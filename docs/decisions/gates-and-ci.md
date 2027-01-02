# Gates, workflows, pins and tools

## Gates

CI (`.github/workflows/ci.yml`) runs these. Self-mutation is a job of its own, `mutation`, divided
over several machines. Order independence and coverage are the job `suite`, the other PowerShell versions the job
`powershell`; the rest are the job `gates`:

| Gate | What it is |
|---|---|
| Import smoke | module loads, `Invoke-PSMutation` is exported |
| Lint | `tools/Invoke-PSMutantAnalyzer.ps1` — PSScriptAnalyzer over `PSSA_PATHS`, **every severity**. The same script code scanning runs |
| Unit tests | `tools/Invoke-PSMutantUnitTest.ps1` — whole `tests/` directory in two processes, must be 0 failures. Two gates live only here: `Layering.Tests.ps1` (file-to-file edges, acyclicity, the one `Write-Host`) and the public-help and schema assertions in `EndToEnd.Tests.ps1` |
| Order independence | `tools/Test-PSMutantOrderIndependence.ps1` — the same suite again, reversed, in two processes, plus an environment comparison |
| Coverage | `tools/Measure-PSMutantCoverage.ps1` — **100%** over `src/`, enforced. In CI measured in the reversed run |
| Complexity | PSComplexity, 15 cyclomatic / 15 cognitive per unit |
| Self-mutation | `Invoke-PSMutation -ConfigFile ./psmutant.self.config.json`, break = 100. Several hundred mutants and a handful of minutes -- deliberately not a figure to keep in step, because a hand-maintained count is how the numbers here became folklore before |
| Pester compatibility | `tools/Test-PSMutantPesterCompatibility.ps1` — a real mutation run under the Pester version the suite does *not* use |
| PowerShell compatibility | `tools/Test-PSMutantPowerShellCompatibility.ps1` — on every supported PowerShell but the runners' own: a small mutation run, and the tests of the module |

`ci.yml` is not the whole story, and reading only this table is how #26 happened — publishing
used to run about one sixth of the merge gates with the package never once loaded.

**`code-scanning.yml`** runs `tools/Invoke-PSMutantAnalyzer.ps1` — the very script the lint gate
runs — and uploads its findings as SARIF. It is a **required** check, so it can block a merge on
its own. One script rather than two shared variables: the two used to agree about `PSSA_PATHS`
and the settings file and still disagree about severity (#76).

**`publish.yml`** gates the one irreversible action in the project — a gallery version cannot
be withdrawn — and runs, in order:

| Gate | What it is |
|---|---|
| All tests on every PowerShell | `powershell-every-version.yml`, on the tagged commit, on Windows, Linux and macOS, each version on a machine of its own. `ci.yml` runs them on some versions and on Windows only. The publish job `needs` it, so nothing else starts when one version fails |
| Unit tests | the suite again, on the tagged commit, under the pinned Pester |
| Tag vs `ModuleVersion` | refuses when the git tag and the manifest disagree |
| Release consistency | `tools/Test-PSMutantRelease.ps1` — `ModuleVersion`, the newest CHANGELOG heading and the shipped `ReleaseNotes` must agree |
| Scheduled checks are on | `tools/Test-PSMutantSchedule.ps1` — GitHub switches scheduled workflows off after 60 days without activity, and the weekly tests cannot report that themselves |
| CI must have passed | `tools/Wait-PSMutantCiRun.ps1` — the newest `ci.yml` run for this exact commit, and its `test` job, must have succeeded. A pull request's run does not count: it tests the merge with main and may skip gates. It waits up to 120 minutes, since a run took up to 87; a run that failed or was cancelled, or no run at all, is refused without waiting that long. GitHub cancels a run on `main` that has not started when a newer push arrives, so a tag on that commit is refused until its CI run is started again |
| Already published | skips rather than fails when that version is on the gallery, and warns that it skipped |
| Package smoke test | `tools/Test-PSMutantPackage.ps1` — loads the *staged* package in a fresh process, asserts every exported name resolves, asserts every shipped `src/*.ps1` is dot-sourced by the root module, and runs a real mutation whose fixture must leave survivors |

- **Every gate is a committed script, not a snippet inside a workflow.** `tools/` exists so
  that measuring by hand and measuring in CI cannot drift. Numbers that live only in
  `ci.yml` become folklore -- that is exactly how the coverage figures here went wrong.

- **Add a new pinned dependency to `.github/pins.env`, never inline.** Every workflow loads
  that file into its environment after checkout and asserts each key arrived, so the gates
  cannot analyse with different analyzers or test against different Pesters. `PSSA_PATHS`
  lives there too, so the lint gate and the required code-scanning check cannot disagree
  about what they look at. Before this existed the two coincided only because
  PSScriptAnalyzer ignores non-PowerShell files -- a coincidence, not an agreement.

  The one thing the file cannot hold is a `uses:` action SHA, because `uses:` does not
  expand variables. Those stay written out per workflow, all SHA-pinned with the version in
  a trailing comment, and have to be kept in step by hand.

  **Install a pinned module only if it is not already there, then assert it is.** Both
  workflows now do this. An unconditional `Install-Module -Force` collides with what the
  runner image already ships: the install warns "currently in use" and carries on, and the
  tool then fails somewhere else entirely -- `code-scanning.yml` died inside
  `Invoke-ScriptAnalyzer` with a bare "Object reference not set to an instance of an object"
  naming neither a file nor a rule, on a branch that was green, and a re-run with no code
  change passed. Agreeing on the version is not enough if the workflows disagree about how
  they get it.

- **A pass/fail decision in `tools/` belongs in `tools/GateDecisions.ps1`, behind a pure
  function with tests.** A gate that silently stops being able to fail looks exactly like a
  green build, and these are the scripts that decide whether every other number here is true.
  The decisions are arithmetic and string comparison -- free to test, and where an inversion
  hides.

  The orchestration around them is deliberately **not** tested or mutated, and that is a
  decision rather than an omission. Three of the four scripts are side effects end to end
  (run Pester, stage a package, spawn a child process), so a covering suite would have to
  execute them and each mutant would cost a full gate run -- the same wall that makes
  `Sandbox.ps1` impossible to self-mutate. `tools/` is also outside `sandboxSubtrees`, so it
  is not copied into the sandbox at all. Coverage stays measured over `src/`; the gates are
  proven by running for real in CI.

  *This bullet lived under "Practices to adopt" citing #27 after #27 had been closed, which
  made a finished mechanism read as owed work. The same thing happened to the whole section: by
  the time it was removed, every one of the 28 issues it cited had closed. A gap worth a rule now
  goes in an issue, and the rule comes here in the PR that closes it -- not into a list of rules
  that are owed.*

- **A workflow gets a concurrency group and a `timeout-minutes`.** All three have both. A
  superseded run that keeps going is waste, and a wedged runner holds a **required** check
  pending for the six-hour default, which blocks every merge behind it.

  `cancel-in-progress` is the part to think about rather than copy: `ci.yml` and
  `code-scanning.yml` cancel on pull requests, because a superseded run answers a question
  nobody is asking any more. `publish.yml` must **never** cancel -- a half-finished publish
  is a gallery version that cannot be withdrawn -- so its group serialises releases and a
  second tag waits. #42 fixed only `ci.yml`; the other two each went on missing one of the
  two guards until this was written down.

- **Both analyzer gates run one committed script, `tools/Invoke-PSMutantAnalyzer.ps1`.** They
  used to spell the invocation out inline in each workflow, sharing `PSSA_PATHS` and the settings
  file but not the severity: `ci.yml` filtered to `-Severity Error, Warning` and
  `code-scanning.yml` -- a **required** check -- did not. So every Information-severity rule was
  invisible to the gate that *fails* and visible to the gate that *blocks*, and a finding in that
  band passed lint locally and in CI before surfacing where nobody was looking. It happened twice
  in one PR before anyone noticed the band existed (#76).

  There is **no `-Severity` filter** now. Rules are excluded by name in
  `PSScriptAnalyzerSettings.psd1`, with a reason -- a decision someone made -- where a severity
  filter mutes a whole band nobody decided about. Run `./tools/Invoke-PSMutantAnalyzer.ps1`
  before pushing; it reads `PSSA_PATHS` and `PSSA_VERSION` from `.github/pins.env` itself, so by
  hand and in CI are the same run with no setup step.

  **It throws on a finding, so the exit code is the answer.** It did not always: it returned
  findings and exited 0 either way, the verdict lived in `ci.yml`, and running it was therefore
  not the same as passing it -- a branch was reported analyzer-clean three times before CI failed
  it on both legs. Two of the three committed gate scripts failed loudly and this one did not,
  which is what made the trap invisible. `-PassThru` returns the findings without failing, for
  `code-scanning.yml`, which uploads them rather than gating on them; the decision itself is
  `Get-GateLintFault` in `tools/shared/CiJobs.ps1`, with tests, like every other gate decision.

  It refuses to analyse nothing, which is the failure that would otherwise look identical to
  success: an empty `PSSA_PATHS` would have both gates report clean over zero files. The pin
  parsing behind that lives in `tools/shared/Versions.ps1` with tests, for the same reason.

- **The suite runs in two orders here, and both are checked.** `Invoke-Pester ./tests` discovers
  files alphabetically; the mutation baseline runs the mapped covering suites in the order
  `psmutant.self.config.json` lists them. Those orders differ, and they have already disagreed:
  `Output.Tests.ps1` sorts first and its `AfterEach` cleared an environment variable, so
  `Recheck.Tests.ps1` saw the ambient value in config order and the cleared one alphabetically. The
  suite was green locally and red in the gate, and three CI rounds went into finding out why.

  `tools/Test-PSMutantOrderIndependence.ps1` runs the suite **reversed** and compares the
  environment before and after. The two halves fail on opposite ends of the same problem, which is
  why both are there: the reversed run catches a dependency by its **symptom** and is a probe
  rather than a proof -- one more permutation, not all of them -- while the environment comparison
  catches the **cause** and is direction-blind, firing on the file that leaks whether or not
  anything reads it yet. Reversal alone can miss exactly that, because it moves the reader in front
  of the leaker as readily as behind it.

  **Two other kinds of state were tried and rejected, and the measurements are in the script.** The
  working directory cannot fire, because Pester restores it around a run -- verified both with a
  test that wanders off via `Set-Location` and with a full run of this suite. Global variables fire
  on a *clean* suite: this one already leaves `d`, `p`, `root` and `LASTEXITCODE` behind, so
  keeping the check would mean an allowlist that grows with the tests it is watching. A check that
  cannot fire and a check that always fires are the same defect wearing different clothes; neither
  was written and left in.

  The failure message names keys and **never values**. An environment variable holds tokens as
  often as it holds flags, and this message is printed into a build log anyone can read.

- **A watcher that cannot see reports no faults, which looks exactly like nothing being wrong.**
  `tools/Test-PSMutantPinFreshness.ps1` covers the four single pins and, since #182, the two
  per-minor compatibility lists. The lists needed a different question from the pins: a single pin
  is stale when something newer exists, but a LIST is the compatibility claim itself, and
  `PowerShellVersion = '7.0'` with no upper bound means **every version released from now on is
  already promised**. A promise that grows by itself needs something watching it.

  Asked as **three tiers**, because they are three different decisions and flattening them puts the
  same weight on all three: PATCH (a leg is no longer the newest of its minor -- mechanical), MINOR
  (a released minor no leg covers -- a small choice), MAJOR (a whole line promised and possibly
  broken -- the one worth waking someone for). `New-PesterConfiguration` arriving in a MINOR already
  cost this repo its Pester floor, so the middle tier is not decorative.

  **An exemption is a declaration with a reason, and a stale one is a fault.** `PS_COMPAT_EXEMPT_MINORS`
  holds 7.6 -- the runners' own PowerShell, covered by the ordinary suite and not repeated as a
  downloaded leg. Without the declaration the job reports it every week until somebody mutes it,
  which is the failure `pin-freshness.yml` already names in its own comments. So the watcher also
  fails an exemption that was never released, or one a leg now covers.

  **The exemption's REASON is checked too, and not by the watcher.** "The runners' own PowerShell"
  stops being true when GitHub moves the image, on GitHub's schedule: the new minor is then reported
  as uncovered, and the old one silently loses all coverage while its exemption keeps everything
  quiet. `Get-GateExemptHostFault` compares each exempted minor with `$PSVersionTable` of the
  host running the suite, and the suite asserts it on every CI leg -- so the first pull request
  after the image moves fails naming both minors, rather than a Monday issue doing so a week later.
  Skipped off CI, because a developer's PowerShell says nothing about the runner's.

  Three ways to be silently blind, each found by planting a stale leg and checking the watcher
  noticed -- never by reading the code:

  - **`@(Invoke-RestMethod ...)` NESTS rather than flattens.** That cmdlet hands back a JSON array
    as a single object, so the wrap produces one element whose `.tag_name` is every tag at once,
    `.Count` is 1, a paging loop breaks after one page, and a `Where-Object` filter removes the lone
    nested entry. Assign it directly.
  - **The GitHub releases API is paged**, and one page of 100 reaches back only to PowerShell 7.2.3
    -- so an unpaged request cannot see 7.0 or 7.1, and the check is blind to precisely the floor it
    exists to guard while reporting confidently on everything newer.
  - **`Find-Module -AllVersions` returns `Version` as a `System.String`**, so `.Major`/`.Minor` are
    empty and a bare `-ge` is a string comparison in which `5.9.0` outranks `5.10.0`. Cast both
    sides to `[version]`.

  The lower bound is the lowest leg rather than a separate pin, because the list IS the claim
  everywhere else here and a second source for the same number is a second thing to keep in step.
  It cannot drift silently: the suite asserts a leg exists for every supported minor and ties the
  PowerShell floor to the manifest's own `PowerShellVersion`.

- **`tools/shared/` is the same folder, byte for byte, in this repository and in PSComplexity.** Both
  held copies of the same functions under different names, and nothing compared them. The names in it
  start with `Gate` and belong to neither module, and nothing in it calls a function from outside the
  folder. PSComplexity compares the two every week in its `pin-freshness.yml` and opens an issue when
  they differ; doing that here as well would file every difference twice. Line endings and a byte
  order mark do not count as a difference there. A function that has to differ
  moves out of the folder, and one that is only alike never goes in.

  Some decisions look alike and stay apart on purpose. The two `ci.yml` files name their last job and
  their steps differently, so what can swallow a failure (`Get-PSMutantSwallowedFailureFault`) and which steps
  a job must have are checked by different rules. Which paths a gate does not read differs too, so
  `Test-PSMutantSkipSafePath` stays here and only the plan built on it is shared.

- **`src/shared/` is the same agreement for code that ships.** Both modules follow links and write
  documents in the same way, and a fault repaired in one copy only is still in the other: PSComplexity
  encoded file names in its SARIF log while this module still wrote them as they are. The names there
  start with `Shared`. Each file has a test file of its own, `tests/<name>.Tests.ps1`, which loads nothing
  else and is compared too: a covering suite has to kill the file's mutants in both repositories. Each
  module still ships its own copy, because neither may depend on the other being installed.

  One pattern for a volume id stays in `Get-PSMutationLinkAboveFault`. It asks whether a path that is already
  worked out is the top of a drive, which PSComplexity never asks, and no shared function may be unused there.

- **Every other tested gate decision lives in `tools/GateDecisions.ps1`, and there is no third place.**
  It loads the shared ones, so a script needs that one file.
  Nine release and changelog decisions used to sit inside `tools/Test-PSMutantRelease.ps1`, so the
  repo held two conventions for one idea and anyone looking for "where do the decisions live" got
  the right answer about half the time.

  That is not only untidy. The sibling repo keeps all of its in one file, grew a gallery-staleness
  check there, and this repo did not have one for two releases -- #115, whose fix already existed
  next door. A decision with no obvious home is a decision nobody finds when they go looking for
  its neighbours.

  The gate scripts dot-source the file at script scope and keep their entry-point guard
  (`$MyInvocation.InvocationName -ne '.'`), so a test can dot-source the SCRIPT and reach both.
  Measured, rather than assumed: the guard holds when dot-sourced at top level, inside a function
  and inside a scriptblock, so the arrangement is safe in all three.

- **`tests/NullPipeline.Tests.ps1` is the gate for a class no other gate can see** (#211). A
  PROPERTY piped into `ForEach-Object` must be declared, with the reason that property cannot be
  `$null`, or written as a `foreach` statement. `$null | ForEach-Object` runs its body once with
  `$_ = $null`, which is how the baseline came to hand `GetFullPath` an empty string the first
  time the coverage tracer was switched off.

  Coverage watches the line execute, self-mutation finds no survivor because no operator turns a
  pipeline into a `foreach`, and the tests never supply the one value that triggers it. Both were
  at 100% while it was live.

  **The scope is measured, not intuited.** Property-sourced `ForEach-Object` is 5 sites; variable-
  sourced is 33 and Where-Object is 28. A variable is almost always a local assigned from `@( )` a
  line above, so an allowlist over those would be a rubber stamp -- and a rubber stamp is how a
  list stops being read. A property is null when its OWNER chose not to populate it, which is
  exactly what Pester does with `.CodeCoverage`. `Where-Object { $_ }` is excluded because it IS
  the null guard; the dangerous shape there is a DEREFERENCING predicate, which is a narrower rule
  and its own decision. Both exclusions are asserted as counts, so if either collapses the
  exclusion is worth revisiting.

  Like the layering gate it fails in **both** directions, and it carries a third test asserting it
  finds sites at all -- two empty lists agree, so a walker broken by a renamed Ast type would
  satisfy both halves while checking nothing.

  Writing it hit the sibling trap immediately: `Get-PropertyPipeline` comma-wraps its result, and
  PIPING that wrapper hands the whole array through as one element. The caller assigns.

- **Self-mutation runs beside the other gates, and `test` is the one check that sums them up.** One
  after the other on Linux, main took 46 minutes, 34 of them mutation. Neither half needs anything the
  other produces, so they are two jobs and the slower one sets the time. The cost is that the mutation
  run also starts when a cheap gate is about to fail.

  - **The branch ruleset and `publish.yml` read `test` and nothing else.** A job missing from its
    `needs` can fail while the merge and the release go through, with a valid workflow and a green
    check. `Get-GateUngatedJobFault` refuses that, and any line it cannot read as a job name.
  - **Three more edits would hide a failure, and `Get-PSMutantSwallowedFailureFault` refuses them:**
    `continue-on-error` on a job or step, `exclude` in a matrix, which drops Windows while the job still
    succeeds, and `test` without `if: always()`. Without the last a
    failed job skips `test`, and GitHub accepts a skipped required check as passed. Only the download
    of main's report may fail, because losing it means every mutant is evaluated.
  - **A step's condition is on a list, word for word.** A skipped step leaves its job green, so a
    misspelled plan output would switch off self-mutation on every run. `Get-GateStepConditionFault`
    compares each with the list in `GateDecisions.ps1`.
  - **A plan that gives no answer runs everything.** The conditions say `!= 'false'`, because GitHub reads a
    missing output as empty, and `== 'true'` would then skip the gate on every run.
  - **Every step and job is on a list too,** in `Get-PSMutantMissingCheckFault`: a deleted step leaves its
    job green. A new one is refused until it is listed, because an unlisted check could be deleted later
    unseen. It also refuses `steps.<id>` for an id no earlier step of the job has, and an `os` matrix whose
    job does not run on `matrix.os`. A name used twice is refused, since the second hides that the first is gone.
    A step whose command is emptied, or ends in `|| true`, is not seen, and neither is a listed name put on
    another step in place of the real one.
  - **A step can also run and prove nothing.** `Get-PSMutantStepInputFault` refuses a `shell` other than plain
    `pwsh`, which can end with exit code 0 after a failure, a checkout with `ref` or `repository`, which tests
    something other than the change, and a fixed `PART`, `PARTS` or `NEEDS`. A workflow without its
    `pull_request` trigger, or with a `paths` filter, needs no rule here: `test` then never reports, and a merge waits for it.
  - **`test` reads `ci.yml` itself,** with `Test-PSMutantJobResult.ps1`. The unit tests hold the same rules, but
    they run inside `gates`: `continue-on-error` on `gates` would turn their own failure into success.
  - **An unread spelling is refused, not guessed.** YAML writes one key in many ways, and a pattern that
    missed one would pass it.
  - **Only `success` counts.** The mutation job therefore always runs and skips its STEPS by the plan.
    Skipped as a job, a planned skip would look the same as a run that never happened.
  - **The setup steps are YAML anchors in `gates` and aliases in the other jobs,** so they cannot
    install different versions.

- **The mutation run is divided over five machines, by whole files.** On one machine it took 48 to 68
  minutes. `PSMutation.Runner.ps1` alone was 58% of the mutants' time, so it was
  first cut in three by line number. Since that file is four files with a suite each, whole files
  balance. `tools/MutationParts.ps1` holds the division, `tools/Invoke-PSMutantMutationPart.ps1` runs
  one part.

  - **Balance by measured time, not by mutants.** `PSMutation.Report.ps1` was with the runner, and that part took 18 to
    20 minutes against 8 for `PSMutation.Preparation.ps1` alone. So these two changed places. Then the runner with
    the preparation took 17, and the report alone 6. Now each of the three slowest files has a part without another
    slow one, and the report is with the small files.
  - **A part that suddenly takes much longer mostly repeats runs.** First look for mutants that never end: the log names
    them. Then run its changed mutants here without `-Quiet`, and look for "left something behind": see
    [writing tests](writing-tests.md).
  - **Every mutant is in exactly one part by construction.** Files nobody named are the last part, and a
    file named twice is refused.
  - **Cutting a file was dropped, not only unneeded.** A cut file reused nothing on a pull request, a
    mutant over several lines ran twice, and a declaration that matched one mutant in each of two cuts
    looked right in both.
  - **A source file outside `mutate` fails the suite,** and one left under `tests` stops every part. No
    part sees another's files, so none would miss it.
  - **A missing part fails.** Each part compares how many the workflow runs with how many there are, a
    test compares the names, and `needs.mutation` is `success` only when the whole matrix is.
  - **Code that only another file's tests run fails its part.** In a whole run it is covered and its
    mutants survive. A part does not load those tests and drops the mutants as uncovered. So a part fails
    on every uncovered mutant except the ones that stay uncovered when every command has run, such as a
    `param()` default. `Get-PSMutantUnreachableMutant` asks PSMutant's own functions for those, so there is
    no list to keep. `tests/MutationPartsRun.Tests.ps1` compares the parts with a whole run and holds this.
  - **Every part reuses main's report on a pull request,** each its own.
  - **Running only the tests that reach the changed line was the alternative.** Measured at 57 to 34
    minutes on one machine, with one of five trap examples still scored wrong, and it changes the module.
    Dividing the run changes no verdict, and the two can be combined later.

- **The tests of the module run on several PowerShell versions, on one machine.** A small mutation run was
  the only thing that ran on 7.0 to 7.5, and it passed while five faults stopped real runs on 7.0 and 7.1.
  The unit tests found four at once, and the fifth, a hang now and then, after some more runs.

  - **A push runs them on 7.0, 7.1, 7.4 and the newest, and the two `EndToEnd` files on 7.0 only.** The other
    versions get the small mutation run. The first try ran them on all versions, and `EndToEnd.Tests.ps1`,
    which takes about as long as all other files on one version, on two: 19.5 minutes, where 12 is the aim. It is two
    files since every run starts a process: as one it passed the 15 minutes a file may take on 7.0. A second
    machine would do too, but then two runs of this workflow no longer fit in the 20 jobs that may run at
    once. Every fault found so far shows on 7.0 or 7.1, and 7.4 is the first with a full `Test-Json`.
  - **`powershell-every-version.yml` runs the full set, and a release cannot do without it.** `publish.yml` calls it for
    the tagged commit, and `powershell-weekly.yml` once a week and by hand, where a failure becomes an issue. The
    weekly run alone was not enough: it came after a release as easily as before one, and 0.11.2 to 0.12.0 were published
    without it. Each version has a machine of its own, so the `EndToEnd` files run on all of them. Both callers use
    one file, so a release is never tested on less than the weekly run.
  - **Every version starts on all three systems, 7.0 and 7.1 on Linux in an Ubuntu 20.04 container.** Measured: on Ubuntu
    26.04, 7.0 finds no ICU it knows, and 7.1 starts but has no OpenSSL 1.1, which the name of a sandbox needs. On macOS
    both run on an Intel machine. On an Apple processor they start, but there 7.0 needed two to four times as long and
    four test files failed on a time limit. macOS is only in this full set: GitHub runs five such jobs at once.
  - **The temp folder of a leg is short, and on Linux and macOS under `/tmp`.** A worker is reached there through a file
    whose whole path may have 107 characters, on macOS 103. Under a longer folder no worker starts, and the first
    trial on both systems failed for that reason alone.
  - **The tests of the scripts in `tools/` do not run there.** Those scripts run only on the runners' own
    PowerShell, and may use what only that one has. Tests that only read the text of `src/` do not run there
    either. A new test file runs until somebody lists it.
  - **A test that is skipped or not found on another version fails.** The runner's own PowerShell lists the
    tests without running them, and every one it would run has to pass there. A leg that stops half way, or
    in which another version ran than the one meant, fails too. The tag `NeedsPowerShell7.4` keeps a test
    from an older version, and is only for a test whose tool cannot do it there: before 7.4 `Test-Json`
    ignores `if` and `const` in a schema. `tests/SuiteHygiene.Tests.ps1` refuses it on any other test.
  - **A test file that runs longer than 15 minutes is stopped and named.** A hang would otherwise hold the
    job until its own limit, and then nothing says which test or version it was.
  - **PowerShell 7.0 to 7.3 get a temporary copy of Pester with another build inside.** Pester 6 picks its
    .NET 8 build there, which does not load; its Windows PowerShell build does. When a later Pester drops
    that build, the script says so.
  - **`src/` is written for all versions at once.** Use the form that means the same on 7.0 and on the
    newest. No branch on a version: self-mutation runs on one PowerShell and would not test it.

- **A run may take 20 minutes at most, and should take about 15.** Before the job `suite` existed, half of
  the runs went over 20. `gates` was the longest job every time, up to 24 minutes, because it ran the
  whole suite three times in a row: as it is, reversed, and for coverage. The last two are now one run, in
  a job of its own.

  - **Coverage is measured in the reversed run.** As two runs they took 18 minutes on Windows once the suite
    had grown to 9. The run in the normal order is the unit tests of `gates`, so no test and no order was
    dropped. Two gaps are accepted. Coverage that is complete only in the reversed order passes. That takes a
    test that chooses its path by what another file left behind, without failing in either order. And a leak between files that
    run in different processes both times stays unseen.

  - **The reversed run is divided over two processes, as the unit tests are.** In one it took 15 to 16 minutes, the same
    files in two about 10. It was one process to find a leak between files that the unit tests run apart. So now it is
    divided in another way: two files that are apart in one run are together in the other, except the two slow
    files of the unit tests against the five of this run. Each part writes which commands it ran, and `Join-PSMutantCoverage` puts them together.
    Parts that did not measure the same commands are refused.
    `Test-PSMutantOrderIndependence.ps1 -WithCoverage` does both checks; by hand each still runs alone.
    Without that switch the step stays green and measures nothing, so `Get-PSMutantStepCommandFault` holds
    its command.

  - **The unit tests run in two processes on one machine.** One after another the files took 10.6 minutes on Linux,
    of which `EndToEndProjects.Tests.ps1` and `MutationPartsRun.Tests.ps1` took 5.7, mostly waiting for processes they
    start. Those two run in one process and every other file in the second: `Get-PSMutantTestPart` names only
    the first part, so a new test file cannot be left out. Two and not three, because
    four cores are busy by then: all files but the two `EndToEnd` ones took 263 s beside one other process and 371 s
    beside two. A test that ends its process gives exit code 0 while the files after it never ran, so each process says at its
    end how many files it ran. A leak between files in different parts is found by the reversed run, which is
    divided in another way, except one between these two and the five files that run names. Dividing one file by its blocks was tried: later blocks need what earlier ones wrote.
  - **A part of the self-mutation run names the mutants that ran out of time** (`Get-PSMutantTimedOutLine`).
    They count as killed, so nothing fails, and PSMutant runs there without output. Two of them, which never
    ended, made one part take 15 minutes instead of 6, and nothing in the log said so.
  - **Both jobs run on both systems.** The parity rule reads the workflow as a whole, so one job with both
    systems would hide that the other lost Windows. `Get-PSMutantMissingCheckFault` holds it per job.
  - **`test` prints the time and warns above 20 minutes,** with `Measure-PSMutantCiTime.ps1`. It never
    fails: a slow machine says nothing about the change, and a release waits for this check. Waiting for
    a machine counts, and is named apart, because no edit of a job makes it shorter.
  - **At most 20 jobs ran at once in both Fortigi repositories together,** and the next ones waited. One run
    here now takes 10, so a third at the same moment waits, and takes about as long as every run did before.
    Calculated from measured job times, not observed.
  - **Three jobs instead of two was left out:** the longest mutation parts take 14 minutes, so the run would
    not end sooner, and it would reach those 20 jobs earlier.

- **A pull request pays only for the expensive gates its change can reach.** `Get-PSMutantGatePlan`
  in `GateDecisions.ps1` decides, from the files a PR changed, whether self-mutation and the
  compatibility legs run; `tools/Get-PSMutantGatePlan.ps1` gathers the inputs and prints the
  reason for each gate, so a skip is never silent. Documentation alone used to cost a full
  quarter-hour chain.

  Four choices in it are easy to undo and each guards a specific failure:

  - **An allowlist of SAFE paths, never a list of each gate's inputs.** A forgotten input would skip
    a gate that should have run -- a green build over something unchecked -- where a forgotten safe
    path only costs minutes. A path nobody listed runs everything.
  - **Only a pull request is planned.** A push to main, a tag and a manual run get every gate, so
    what main is green at stays fully proven and `publish.yml`'s "CI passed for this commit" still
    means everything ran.
  - **An empty change list runs everything.** A `git diff` that fails prints nothing and exits 0.
  - **Skipped by `if:` inside the job, never by a workflow-level `paths:` filter.** A required check
    that never starts holds the PR pending forever. The shared parity rules now refuse both a path
    filter on `ci.yml` and a `ci.yml` whose expensive steps do not read the plan, so the sibling
    cannot drift back.

  The cheap gates are not planned at all. The unit tests read the README and the pins, coverage
  reads every test file, and both cost about a minute -- not worth a decision that can be wrong.
  A change to `ci.yml` or `pins.env` runs everything, because the run is the only proof a workflow
  change still works.

- **A pull request's self-mutation reuses main's verdicts; main's never does.** Every run passes
  `-Incremental`. A push to main finds no previous report, so it evaluates every mutant and records
  each file's key (about a fifth more), and uploads the report as it always did. A pull request the
  plan allows downloads that report from main's last green push run first, and evaluates only files
  whose key changed. Measured here, 2300 mutants: 28 minutes recording; 2.5 minutes with nothing
  changed, under 5 with a test, a leaf file or `Config.ps1` touched, 22 with `Runner.ps1` touched;
  verdicts identical to a full run every time.

  `Get-PSMutantReusePlan` refuses reuse when a PR changes any non-script file inside a sandbox
  subtree, because a key hashes what a suite RUNS and cannot see what a test reads as data -- the
  config schema, the vendored Stryker schema. It is that one shape rather than a list of today's
  data files. Version, timeout-rule and candidate changes need no rule here: PSMutant refuses to
  reuse across them itself. A failed download is harmless for the same reason -- no previous
  report means every mutant is evaluated.

  Main staying un-reused is the point, not caution for its own sake: what a release tags must be a
  full measurement, so any blind spot the keys have is caught there, at most one merge late.
