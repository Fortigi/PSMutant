## [0.12.1] - 2027-01-02

### For consumers

**A hidden file in `mutate` is refused when the run looks at covered lines.** Pester does not measure such a file, so
every mutant in it was skipped as if no test reached it. Make the file visible, leave it out of `mutate`, or
set `coveredLinesOnly` to false. Most runs on Linux meet this only for a file with a dot in front of its name.

**A run from `Env:`, `Function:` or another place without files says so when a path is not written out in full.** It stopped
on a parameter of `Get-Content` that the reader never gave. This holds for `-ConfigFile`, `-SourceRoot`, `-RecheckFrom`
and `-ResumeFrom`.

**A run goes on when Windows refuses to start a worker process once.** A start that failed with "Access is denied", for example, ended
the whole run. It is now tried again, up to three times, as for a worker that ends while it starts. One
started ahead of time is not tried again then, but when it is needed.

**A link in `sandboxSubtrees` to another drive is no longer refused because two folders have the same times.** Folders made by one
script or one unpacked archive can. The names in them must be the same too.

**`SwitchParameter` leaves alone what it should.** A switch right behind the name of a command in `ignoreCalls`, such as
`Write-Host -NoNewline`, no longer gets a mutant. And when a redirection stands in front of the switch, the
mutant no longer takes it away too: `Get-A x > out.txt -Force` lost its file.

**A script called by its path is not taken for the command it is named after.** `.\Sort-Object` runs a script, and
was treated as `Sort-Object`. Mutants can get other numbers, so `-RecheckFrom`, `-MergeIntoBaseline` and `-ResumeFrom`
refuse a report made by an older version. Make a new one with one run of the full set.

**After you add a script, the next `-Incremental` run evaluates everything once.** A test that loads every file of a folder
runs the new script too, and nothing in the previous report says so. Old verdicts were reused that a full run does not give.
The run names up to ten of them. The first run with this version also evaluates everything.

**`-ResumeFrom` and `-MergeIntoBaseline` refuse when another file in the folders of `sandboxSubtrees` has changed.** They looked only at
the files with mutants and the test files. After you added, edited or removed a helper or a data file, an old verdict stayed that
a full run does not give. Every file there counts, except PSMutant's own. Run the full set then.

**`-Incremental` evaluates everything again after a data file changed.** It did not see an edit in a JSON fixture or a `.psd1` that a
test reads, or in a script in the folder of your tests that is only read. Every such file counts, also one that no test reads. If a build
writes one every time, nothing is reused; the run names the file.

**A project file that another program keeps locked stops the run, with the reason.** The run printed an error and went on without the
file. A test that skips its check when the file is missing then passed, and killed mutants counted as surviving.

**A folder in `tests` now counts as the test files in it.** With `"src/a.ps1": "tests"`, `-Incremental` kept old verdicts after
you edited a test, a merge or a resume did not see that a test was removed, and a test with `using module` and a path
was not refused. Test files that you name one by one, or with a pattern, always worked.

**A run that is stopped early leaves more to go on from.** A kill is recorded once the unmutated tests have passed after
it. The first time that happened after 25 mutants, so a run stopped in its first minute could leave an empty report. Now it is
after 5, and step by step up to 25. An empty report says that `-ResumeFrom` has nothing to go on from.

**Ctrl-C at the moment a worker starts no longer leaves its process behind.** It stayed, with a folder in the temp folder,
until you closed the session. A stop while the project is being copied no longer leaves that folder either.

**The message about a mutant inside an `Add-Type` call names the operator that made it.** It always said to leave out
`StringLiteral`.

## [0.12.0] - 2027-01-02

### For consumers

**Your score can go down without a change in your code: the list of a `foreach` now gets mutants.** In
`foreach ($x in $items | Where-Object { $_.Size -gt 10 })` the filter was never mutated, and nothing said so. A
survivor there is a filter that no test checks. Most lists are only a variable and get none. An equivalent that
now matches two mutants is refused; name it by its line instead. A survivor baseline can fail for the same reason.
Write a test for the new survivor, or accept it with `-UpdateBaseline`.

**`-RecheckFrom`, `-MergeIntoBaseline` and `-ResumeFrom` refuse a report made by an older version.** The new mutants
change the numbers by which a report names them. To use these three again, make a new report with one run of the
full set.

**Your tests no longer run in your own PowerShell session, also with one worker.** Up to now that was so only with
several workers. A test, or mutated code, that ends its process now ends only a worker: before, your session was
gone, without a report. Your environment variables stay as they were. Each run starts at least one PowerShell process, so with one worker it
takes two to three seconds longer, and up to seven for a second run in the same session.

**Mutants in a class or enum take less time with one worker.** Each runs in a PowerShell process of its own. The next
one now starts while a mutant runs, instead of after it. In a small project that saved about a fifth of the whole run on Linux.
The gain is smaller with as many workers as the processor has cores. Each worker can have two processes at a time then,
so three workers use up to about 1.1 GB of memory instead of 0.6.

**A run no longer hangs when a worker process ends while it starts.** PSMutant could wait for it for a minute, or
forever. It now starts another one, and says so. Ctrl-C now also ends nearly every worker process that was still starting.

**A run with `-ChangedFile` or `-RecheckFrom` no longer runs all your tests first.** It starts with the tests that
cover the files in the run. In a project with 12 files and one changed file, the first run of the tests took 5 seconds
instead of 18, and the whole run 12 instead of 23. The other tests run only when a mutant is on a line that these
tests do not reach, so you see the same mutants as before. A red test of another file stops the run only when those
other tests have to run. When no file in `mutate` changed, no test runs at all. Run your whole suite as a step of its
own.

**What you set up by hand in your session is not there for the tests any more.** Examples are a type made with
`Add-Type`, a login that a module keeps in memory, and a global variable. With several workers this was already so. Set it up in the
tests. Environment variables, the current folder and the culture are passed on.

**One worker now also needs `pwsh` beside the PowerShell that runs PSMutant.** A program that hosts PowerShell
without it is told so at the start.

**After a `cd`, a test that reads a file by a relative path passes for the mutants too.** They ran in the folder PowerShell
was started in, and the run was refused because a test failed there.

**A run that is started from `Env:` or `Function:` works.** It stopped with a message about a missing schema.

**A second run in the same session finds the mutants in a class or enum again.** PowerShell remembered the class of the
first run, so its lines looked as if no test ran them. The second run then checked fewer mutants, or none.

**With several workers, tests run under the culture of your session.** Workers had none, so a test that expects `2,5` in a
session with Dutch settings passed the first check and was refused in a worker.

**PSMutant also works on Windows when PowerShell itself is in a folder with `[ ]` in its name.** It could not start its
workers there, and the run stopped.

**`-Incremental` no longer reuses an old verdict after a change in a hidden script, a class or an enum.** Pester does
not show which tests use these, so a change to one went unseen: a test helper with a dot in front of its name, on
Windows a file marked as hidden, a value of an enum. Now such a file counts for every file in `mutate`, and a
change to it evaluates all of them again.

**A run under the execution policy `AllSigned` is refused at the start.** A mutant is a changed script, so its signature
no longer fits and PowerShell does not load it. Every mutant would then look caught. The message says how to
start PowerShell for the run.

**On a drive made with `subst`, a link in `sandboxSubtrees` to a folder above the project is refused in two more cases.**
The drive can stand for a folder on another such drive. And Windows can give a folder name with special letters
in a form that leads nowhere; the run then stops and asks for the project's own path.

**New operator `PipelineStageRemoval`, off by default.** It takes a step that filters, sorts or selects out of a
pipeline: `$a | Where-Object { ... }` becomes `$a`, and the same for `Sort-Object` and `Select-Object`. A survivor is
a step that no test looks at. On PSComplexity, which scored 100% without it, 8 of 59 survived. To turn it on, add it to
`operators` in the config. The code then really runs without that step, so let tests of code that deletes or stops
things use a folder of their own, or a mock.

**New operator `SwitchParameter`, off by default.** It takes a switch away: `Get-ChildItem $a -Force` becomes
`Get-ChildItem $a`. Never `-WhatIf` or `-Confirm`, because a test would then really do what the code only shows.
To turn it on, add it to `operators` in the config. The advice about tests that delete or stop things holds here too:
`Get-ChildItem $a -File | Remove-Item` then becomes `Get-ChildItem $a | Remove-Item`, which can also delete folders. A
dry-run switch of your own, such as `-DryRun`, is taken away as well.

**`Add-Type` is recognised also when it is written with its module.** PSMutant already refused a mutant inside an
`Add-Type` call, because the process keeps the old type. It missed `Microsoft.PowerShell.Utility\Add-Type`.

## [0.11.3] - 2026-12-31

### For consumers

**Mutants in a class or enum get the right verdict, also when the tests reach it through another script or have a `using namespace` line.**
PowerShell remembers the original class for the life of a process. When a function in another script used the
class, or the tests or another script had a `using namespace` line, good tests missed mutants they catch. A function that takes an object of the class failed
for mutants that nobody checks, so these counted as killed. The score of a project with classes can go up or down.

**Mutants in a file with a class or enum take longer.** Each now runs in a PowerShell process of its own, which costs
about two seconds per mutant in a small project, and more when the tests load many files: 3.5 seconds with a
hundred of them on Windows. Mutants in other files take as long as before.

## [0.11.2] - 2026-12-30

### For consumers

**With several workers, tests that use the same file in the temp folder no longer cause wrong kills.** The
workers shared that folder, so a file that a test in one worker had there for a moment failed a test in another.
Each worker process now has a temp folder of its own. It starts empty, so a test that needs a file that is already
in your temp folder must make it. A fixed path elsewhere is still shared.

**A run with several workers normally leaves no files in the temp folder any more.** On Windows small folders
stayed until the next run, and on Linux four small files for each worker stayed for good.

**`-ChangedFile` no longer misses a file that `mutate` reaches through a link to another drive for the same project.**
On Windows a folder in the project can be a link to a drive made with `subst`. The changed file then matched
nothing, and the run passed over 0 mutants. A changed file with the same name and content now counts as
that file.

**The line about changed files that are not on disk is shown with `-Quiet` too.** It is right for a deleted file. For
a damaged name or a submodule it is the only sign that nothing was checked.

**In the SARIF log, a file with a space, a `#` or a `%` in its name is found again.** The name was written as it is,
while the format asks for an encoded one. Code scanning then showed the finding at another file or at none.

**A report that PowerShell would cut off is refused.** PowerShell's own conversion to JSON writes a type name in place
of what lies too deep, without an error. No such report is known; the run now stops instead of writing one.

**A file named twice in `mutate`, once through a folder link, is refused.** It was mutated twice and counted double in
the score. When a pattern such as `**/*.ps1` finds a file twice that way, it is taken once, and the run says so.
A key in `tests` that uses the name left out stops the run, with a message that gives the name to use.

**On Linux, a pattern no longer leaves out a file whose path differs from another only in capitals.** With `src/a.ps1`
and `Src/a.ps1`, a pattern took one and said nothing about the other. In `mutate` the run now stops and names
both. In a list of tests both are run.

**A link to a whole drive in `sandboxSubtrees` is refused.** Everything behind the link was copied to the temp folder
without a word. The same goes for a link to the project itself or to a folder above it. Let the link lead to
the folder the tests need.

**A run stops when coverage of a file with `[ ]` in its name cannot be trusted.** No Pester version is known that
causes it. A future one could make every line of such a file look as if no test runs it, and its mutants would be left
out in silence.

**A folder whose name starts with two dots and an invisible character is no longer refused as outside the project.**

**The message is clear when Windows does not say which drive a link leads to.** For a link that names a disk by its id
it was only a text such as "Access denied". A folder that is really called `Volume{...}` is no longer taken for such
an id.

## [0.11.1] - 2026-12-30

### For consumers

**What a failed test leaves behind no longer makes later mutants count as killed.** A test that fails skips its
own clean-up. A global function, a static property or a file in the temp folder that it left then failed
the tests of every later mutant, and the score came out too good. PSMutant now also runs your tests
without a mutant during the run, and a kill counts only when those pass. The console therefore lists killed
mutants in batches. A score can go down where a wrong
kill disappears, and a run takes longer: about 5 to 10 percent for a project with fast tests, and up to about 25
percent when tests are slow and each test file covers only a few mutants. Reports
from before this version can still hold such kills, so run the full set once instead of resuming or
merging one.

**A run stops when a test leaves something that stays, such as a file at a fixed path in the temp folder.** The
message names the test that fails on it. Until now every later mutant counted as killed. Clean up in
`AfterEach` or `AfterAll`, which also run after a failure.

**A run with tests that hang before the first mutant stops sooner with several workers.** PSMutant waited for one
worker after another, so their time limits added up, and a worker that ended was noticed late. A worker that was
not the first also got extra time that way. When your tests need almost their whole limit, a run can now stop with
"did not finish within the per-mutant timeout". Raise `timeoutFloorSeconds` or `timeoutFactor` then.

**A small project on a slow machine is no longer stopped as if it hangs.** The limit for a whole run did not count
the time for new workers after a mutant ran out of time, and with a low `timeoutFloorSeconds` that could be
enough to pass it, even when every mutant had its verdict. The limit now grows with that work. One that you set yourself
with `runTimeoutSeconds` stays as it is, but no longer stops a run in which every mutant has its verdict.

**A run no longer deletes the files of another run after the system clock was set back.** Every run first cleans up
what runs that were killed left behind. When the clock had been set back by more than two seconds, or summer
time ended, it could take a run that was still going for one of those, and that run then stopped with
"Could not find a part of the path". What a killed run left can now stay a little longer. An older PSMutant that
runs beside this one on the same machine still does it, so use the same version for both.

**Removing the sandbox no longer changes a file of yours that a test linked to.** When a test put a link to one
of your files in the sandbox, hard or symbolic, that file lost its read-only mark, and on Windows a file
behind a hard link its hidden and system marks too. The content was never changed.

**A project with read-only source files can be mutated on Windows.** The run stopped with "Access to the path is
denied". Only the copies in the sandbox are made writable.

**A test that fails under another Pester than yours is no longer a kill.** A mutant that removes all loaded modules
takes Pester too. With several versions installed, PowerShell then loads the newest, and tests fail there
whatever they check. Such a mutant now counts under `runtimeErrors`, outside the score.

**Folders that a run could not remove from the temp folder go at the next run in the same session.** On Windows a
test that was cut off can keep a file open, and the folder stayed until PowerShell was closed.

**A hidden test file named in `tests` gives a message that says what to do.** Pester does not open such a file by
its own path, and the run stopped with "Could not find item".

**The messages about a damaged survivor baseline fit in more cases.** One without a usable `survivors` object, or
with an entry without a name, now says so, and an entry named `Keys` no longer hides the others.

**On PowerShell 7.0 and 7.1 on Linux a run no longer stops when the console has no width.** That is the case in
many containers and CI jobs. Every run stopped there with "Length cannot be less than zero", because
those versions cannot draw a progress bar on such a console.

**On PowerShell 7.0 and 7.1 a mutant that ends its worker process no longer stops the run.** It stopped with
"Cannot process request because the process has exited". The mutant now gets its verdict and the run goes
on, as on later versions.

**On PowerShell 7.0 and 7.1 a run with worker processes no longer hangs now and then.** Closing a worker waited
for its answer without a limit, and on those versions that answer can stay away. The process is now ended
without asking.

**On Windows with PowerShell 7.0 to 7.3 the message about a worker that did not start gives its exit code.** The
code was left empty there.

**On PowerShell 7.0 `ConditionForcing` works on a `switch` with a `default`.** The run stopped with "Cannot bind
argument to parameter 'Tokens' because it is null".

**On PowerShell 7.0 and 7.1 the mutation testing report also works for files with Windows line endings.** The
line breaks were not found there, so positions were wrong or writing the report failed. On Windows only 7.1
had this.

**`-ChangedFile` no longer misses a file behind a link with `..` in its target.** On Linux and macOS that happened
when the target went through another link first, such as `hop/../deep`. On Windows it happened for such a
link in a folder that is reached through a junction. The run then said that there was nothing to mutate, and passed.
When PSMutant cannot tell where a link leads, the run now stops and says so.

**On Windows, a changed file behind a junction that names its volume by an id is no longer passed over.** Such a
target starts with `\\?\Volume{`, and a drive mounted in a folder always has one. When the path and the changed
file reached the file in two ways, one of them through such a junction, `-ChangedFile` matched nothing
and the run passed.

## [0.11.0] - 2026-12-29

### For consumers

**`killersFirst` is gone, and a config that still has it stops with an error.** Remove the line, also when it
says `false`. The setting first tried the tests that had killed a mutant nearby, and could count a
surviving mutant as killed. It was off by default since 0.10.0. Every mutant now runs against its whole
test files, so a config without the setting runs and scores as before.

**A report made with `killersFirst` on is never merged into or resumed.** `-MergeIntoBaseline` and
`-ResumeFrom` made an exception for a run that had the setting on too. A report from before 0.10.1 does
not say whether it was on and is refused as well: run the full set once.

**A mutant that runs out of time once no longer counts as killed.** On a busy machine the tests of a
surviving mutant can take longer than their limit, and it then counted as killed, which makes the score
too good. Such a mutant now runs once more, with no other mutant beside it, and that run decides. A
mutant that really hangs costs its limit twice, so a run with many of them takes longer. A score can go
down where a wrong kill disappears.

**Any other kill that names no failed test now needs a second run too.** That is a mutant that ended its
worker process, or a test file that failed outside its tests. Something an earlier mutant left behind can
cause both.

**What the tests of a cut-off mutant leave behind no longer counts for another mutant.** Tests that are
stopped do not clean up. A file they left in the sandbox could fail the second run of that mutant, and
every later mutant in the same worker, which then all counted as killed. After such a mutant the worker
now starts again with a new copy of the sandbox.

**What a failed test did not clean up no longer counts for another mutant.** A test that a mutant makes fail
skips its own last lines. A file, environment variable or global variable it would have removed there
stayed, and could fail the tests of every later mutant in that worker, which then counted as killed. The
files in the sandbox and these variables are now put back for every mutant, also after a test that was cut
off in a run with one worker. A score can go down where a wrong kill disappears.

**PSMutant no longer writes through a link that a test leaves in the sandbox.** When a test replaced the folder
of a mutated file with a link and failed before it put the folder back, the original text was written to
a file with that name behind the link.

**A mutant that removes the loaded modules no longer damages the ones after it.** With several versions of
Pester installed and an older one in use, PowerShell then loaded the newest over it, and every later
mutant in that worker counted as killed. That worker is now replaced.

**`-Incremental` no longer misses a file because of a variable inside PSMutant.** It measured which files the
tests run in its own scope, where a variable the tests did not set, such as `$Source`, had a value. When
the code under test then took another path, a changed file could be missed and an old verdict reused.

**A report with a kill that ran only once and names no failed test is never reused.** That is a report from
before 0.11.0 that has a timeout, a mutant that ended its worker, or a test file that failed outside its
tests. `-MergeIntoBaseline` and `-ResumeFrom` refuse it, so run the full set once. New reports say that
these kills ran twice in the field `unnamedKillsRepeated`.

**The check before the first mutant explains a hang or a crash better.** When a suite passed in a worker, and
then runs out of time or ends the worker when it runs again, the message now says that a test file may
have left something behind.

**`-ChangedFile` now finds a changed file that is reached through a link.** With `-SourceRoot` on a
junction or symbolic link to a package, or on a PowerShell drive, and with a folder in the package that is
a link, the names git prints matched nothing, and the run passed with no mutant. The same went for a
package in a submodule when the names came from the repository around it. All of these are now matched by
the real path, and so are the keys of `-ChangedLine`. A gate can fail where it passed before.

**A Windows path in quotes is read as a path.** In `"src\test.ps1"`, `-ChangedFile` took the `\t` for a tab,
as git writes one, and the run passed without looking at the file. When only the path as written is a
file, that is now the one checked.

**A changed name that is no file on disk is now listed in the output.** The run goes on, because a deleted file
is ordinary. For any other name it shows that nothing was checked: one that arrived damaged, or a
submodule, which git lists as its folder. A name that lost the dot before `ps1` to a Japanese console is
refused, as other damaged names already were.

**A changed PowerShell file on another drive than the project stops the run.** A drive made with `subst`, a
mapped drive and a network share can be the folder the project is in. `-ChangedFile` with the full path
through the other one matched nothing, and the run passed without looking at the file. Names as
`git diff --name-only` prints them are relative and work as before.

**A project in a folder with `[ ]` in its path can be run.** It stopped with a message that the config file
does not exist.

**A merged report says when it was merged, in `mergedAt`.** `generatedAt` stays the time of the run that
measured the other mutants. After `-MergeIntoBaseline` with a test file added to `tests`, the report also
leaves out `testsWithoutKills`: the new file ran against a few mutants only, and the list did not say so.

**A declaration in `equivalents` may write its file as `./src/a.ps1` or `src\a.ps1`.** `mutate` already
took both, but such a key was reported as one whose mutant is gone. Two keys that name the same mutant
in two spellings are refused, and so is a key with a full path, which matched nothing.

**A declaration no longer matches a mutant that differs only in upper and lower case.** One for
`'ABC' -> ''` also excused `'abc' -> ''`, and was then refused as ambiguous. The file and the function are
still read without regard to case. A key whose description has other case than the mutant now fails, and
the message names the mutant to copy.

**An accepted survivor that the run left out is no longer called fixed.** When no test ran its line any
more, or `ignoreCalls` named the call around it, the message said that it no longer survives and
advised `-UpdateBaseline`, which drops the entry. It now says that the mutant was not evaluated, and
why, and what has to change for that. A declared equivalent that was left out gets the same reason instead of "no such mutant exists".

**A red baseline also names the test files that did not load.** Only failing tests were listed, so a
file that threw while loading was first heard of after the tests were fixed. The error of a failed
`BeforeAll` or `AfterAll` is there too.

**A temp folder with a wildcard character in its path is refused with a message that names it.** PowerShell
reads `[`, `]`, `*` and `?` as wildcards, so Pester's `TestDrive` does not work in such a folder and a run with more than
one worker stopped on an unclear error. A run that needed neither did work, and now has to be started
with another temp folder.

**A folder in `tests` works when the source holds a class or an enum.** The run stopped before the first
mutant with "Access to the path is denied", and only naming each test file helped.

**`-MergeIntoBaseline` works when `-RecheckFrom` is a file name without a folder.** The recheck ran all its
mutants and then failed on an empty path.

**The survivor baseline holds two mutants that differ only in upper and lower case.** `-UpdateBaseline`
recorded one of `'ABC' -> ''` and `'abc' -> ''`, and every later run called the other one new. An older
PSMutant cannot read a baseline that holds such a pair; any other baseline is the same file as before.

**A survivor baseline file without a `survivors` list stops the run.** An empty file, `[]` or a file without
that name accepted every survivor without a word. A file that is not there yet still accepts none.

### Internal

- `PSMutation.Killers.ps1` is gone. `docs/decisions/runner-and-workers.md` records why no mutant starts
  with a selection of its tests, with the measurements.
- `PSMutation.Runner.ps1` keeps the workers and the mutant loop. What comes before the first mutant is in
  `PSMutation.Preparation.ps1`, the covered lines and the choice of mutants in `PSMutation.Coverage.ps1`,
  and what an outcome means in `PSMutation.Verdict.ps1`. Each has its own covering suite, and every
  mutant kept its verdict.
- A folder is removed only when its name is that of a sandbox.
- The self-mutation run on GitHub is divided by whole files and no longer cuts a file by line number.

## [0.10.1] - 2026-12-28

### For consumers

**A changed file with a special character in its name is no longer skipped.** `git diff --name-only`
quotes such a name: `src/café.ps1` arrives as `"src/caf\303\251.ps1"`. `-ChangedFile` matched that to no
file in `mutate`, so the file was left out without a message, and a run whose only change was that
file passed with no mutant. Such names are now read as git means them, in `-ChangedFile` and in the
keys of `-ChangedLine`, and `changedFiles` in the report holds the real name. A gate on changed files
can fail on a file it passed over before.

**A changed PowerShell file whose name arrives damaged stops the run.** With `core.quotepath` off, git
prints `src/café.ps1` as it is, and a Windows console with another code page turns that into a name no
file has. The run passed without looking at the file. It now stops, and asks you to let git escape
such names with `git -c core.quotepath=on diff --name-only`. A deleted file still passes, unless its
name holds a special character that git did not escape. git never escapes a `?`, so on Linux a deleted
file with a real `?` in its name is refused as well.

**A run on changed files now checks a package in a subfolder of the repository.** git names a changed
file from the repository root, as `pkg/src/a.ps1`. With `-SourceRoot ./pkg`, `-ChangedFile` looked for
`pkg/pkg/src/a.ps1`, found nothing in `mutate`, and the run passed with no mutant. It now reads each name
from the repository root as well as from `-SourceRoot`, and so do the keys of `-ChangedLine`. A list
made with `git diff --relative` keeps working. A gate on such a package can fail where it passed before.

**Merging or resuming no longer takes over kills that can be wrong.** With `killersFirst`, on by default
from 0.8.0 to 0.9.2, a surviving mutant could count as killed, and `-MergeIntoBaseline` and
`-ResumeFrom` copied that kill into the new score. The report now records the setting in
`killersFirst`. Both options refuse a report made with it on, or one that does not say, unless the run
has it on too. No report from before 0.10.1 says it, so run the full set once.

**A test file that leaves something behind now stops the run, also when it comes last.** Before the first
mutant, PSMutant runs your covering tests unmutated where the mutants run, and refuses the run if they
fail there. A test file that sets an environment variable or a global variable and never clears it was
only noticed when a test it breaks came after it. Listed last, or breaking only its own next run, it
passed, and every mutant of the broken tests was counted as killed: 4 of 4 in an example where no test
caught any. Each covering suite now runs once more after all the others, spread over the workers, so
the check takes a little longer. A run that this now refuses may have counted wrong kills before:
clean up in `AfterAll`, or in `AfterEach`.

**Two workers that need the same port or file are noticed more reliably.** The workers now start that check
at the same moment. Started one by one, copies of a short test file could run one after another and
never meet, and the clash then showed up as killed mutants.

## [0.10.0] - 2026-12-28

### For consumers

**`killersFirst` is now off by default, because it could count a surviving mutant as killed.** Tests
that killed a neighbouring mutant ran first, alone, and a failure there was final. When an earlier
test of the file leaves state behind, such as a filled cache, the whole file can pass where that one
test fails. The whole files now decide every verdict, as before 0.8.0. A score can drop, and a run
with a slow test file takes longer. Kills in older reports can be wrong: run the full set once
before `-ResumeFrom` or `-MergeIntoBaseline`. `true` turns it back on.

**A run with a survivor no longer scores 100%, so it no longer passes `thresholds.break: 100`.** The
threshold was compared with a score rounded to one decimal, so from 2000 mutants on a single survivor
could disappear: 2460 killed of 2461 passed as 100%. A score, also `totalMutationScore` and the score
per file, is now 100 only when every scored mutant was killed, and 99.9 at most otherwise. A run that
large with a gate of 100 may fail after this upgrade: the survivor it names was there before.

**PSMutant's own Pester runs no longer put error annotations on a pull request.** In GitHub Actions
and Azure Pipelines, Pester 5.3 and later printed a run that fails as a whole as a CI error, pointing
at no file of yours. PSMutant reports those failures itself. Its survivor annotations are unchanged.

**A worker process that ends, does not answer, or starts without a debugger no longer stops the run.** With
`workers` above one, three events stopped a run at random, with "Interrupted after N of M mutant(s)"
and no score. After a worker process ended, on Windows another process could still hold the mutated
file for a moment, and writing it back failed with "The process cannot access the file ... because it
is being used by another process". PSMutant now waits for the file, up to thirty seconds, and stops
the run only when it stays held. A new worker could also open without a debugger ("You cannot call a
method on a null-valued expression"), or end or give no answer for a minute before it opened.
PSMutant now starts another process, up to three times, and writes a warning for each with the exit code and the
error output of the process that ended.

**On Linux, a damaged PowerShell startup cache no longer stops a run with workers.** PowerShell keeps
a startup profile in the user's cache folder. Once that file was damaged, each new process on Linux
ended while it started, with exit code 134, and the run stopped with "Worker N could not start 3
times in a row". Workers now start with the .NET setting `MultiCoreJitMinNumCpus` at a value that
leaves the profile alone, and processes that your tests start in a worker inherit it.

**The report says where each uncovered mutant is.** A full report counted the mutants the
covered-lines filter removed as `skippedAsUncovered` and named only the files that lost all of
them. It now also lists them in `uncoveredMutants`, one row each with the fields of a mutant row up
to its `Status`. The field is optional in the report schema, so `schemaVersion` stays 3.

**`testsWithoutKills` no longer lists test files that killed mutants.** With `recordAllKillers`, the
report listed every mapped test file, also one that killed every mutant, by its path in a temporary
directory. Do not delete a test because an earlier report listed it. The list now holds the paths
your config names, and only files that killed nothing. When a kill has no known file, such as a
timeout or a worker process that ended, no test file that covers that mutant is listed. A
`-ChangedFile` run no longer writes the list, because the tests of every other file had no mutant to
kill. Nor does a run resumed from one that ran without `recordAllKillers`: its `killersComplete` is
now `false`.

**A killed mutant names the test files that killed it.** Its row now has `KilledByFile` beside
`KilledBy`, also for a file that failed without a failed test, such as one that did not load. It is
truncated as `KilledBy` is unless `killersComplete` is true, and absent when no file is known. The
field is optional, so `schemaVersion` stays 3.

**A report that a recheck was merged into now matches the report schema.** With `-RecheckFrom` and
`-MergeIntoBaseline`, PSMutant records `mergedFrom` and `carriedOverUnverified` in the full report,
and the schema refused every such report. It now accepts them. `schemaVersion` stays 3, and a report
merged by an earlier version is valid too. Merging into an interrupted run's report or a recheck
report is now refused before a mutant runs: such a report never carries a score, and a merge wrote
one into an interrupted run's report.

**A report that a recheck was merged into no longer keeps old numbers.** `-MergeIntoBaseline`
updated `mutationScore` and its counts and left the rest as the earlier run wrote it. It now also
updates `totalMutationScore`, `perFile`, `compileErrors`, `runtimeErrors`, `staleEquivalents`,
`reused` and `testFiles`. A kill by the recheck sets `killersComplete` to `false` and removes
`testsWithoutKills`, because a recheck stops at the first failing test; a timeout removes the list
too. A full run with `recordAllKillers` gives both back. A rechecked file also loses its
`-Incremental` key, so the next such run evaluates it: before, deleting the test that made the new
kill went unnoticed.

**A merged verdict no longer reaches another mutant with the same description.** When one function
held two mutants that read the same, such as two `$true -> $false`, `-MergeIntoBaseline` gave the
verdict on one to both, and the score moved with it. Rows are now matched on the file and the mutant's `Id`.

**An argument of `[Parameter()]` or `[CmdletBinding()]` is no longer always uncovered.** Pester's coverage counts
commands, and `Mandatory = $true` in a `[Parameter()]` attribute is not one, so its mutant was
skipped as uncovered on every run. Such an argument now counts as covered when a line of its
function's body ran; a test that calls the function without the parameter and expects the error
kills it. A validation attribute, such as `[ValidateRange(1, 10)]`, keeps its old rule, because it
runs only when its parameter is bound. Mutant ids do not change. A run of code with such attributes
can report more mutants and more survivors.

**A suite that fails only in a worker, with no failed test, is refused with what failed.** An
`AfterAll`, or Pester's removal of TestDrive at the end of a test file, fails no test. The refusal
blamed a `BeforeAll` and showed nothing. It now gives one line of what Pester reported for each
failed block or test file, such as `Add-One: The process cannot access the file 'session.jsonl'
because it is being used by another process.`

**A suite that fails only in a worker gives the error of each failed test.** The refusal named the
failed tests without their errors, and running the file alone does not show such a failure. Each name
now has the first line of the test's error after it, as in the baseline refusal:
`Failed: Add-One.adds -- Expected 2, but got 3.` When a `BeforeAll` failed, the refusal
gives that error.

**A kill that no test made says what failed.** Such a mutant is still `Killed` with an empty
`KilledBy`. Its row now also carries `KilledByError`, with the same lines, so a teardown that fails
for a reason of its own can be told from a kill by a test. The field is optional, so
`schemaVersion` stays 3.

**`-ChangedLine` narrows a `-ChangedFile` run to the lines a pull request changed.** It takes a
hashtable: each key a file named the way `-ChangedFile` names it, each value the changed line
numbers, counted from 1. A file of `-ChangedFile` with no key is mutated whole, and one with an
empty list yields no mutant. A mutant is kept when any changed line lies between the first and the
last line of the code it replaces, with the id a full run gives it. The others are counted per file
as `Unchanged`, on the `-ListOnly` result too, and the scoped report records the lines as
`changedLines` and the count as `skippedAsUnchanged`, both optional fields of the report schema.
When no mutant is on a named line, as after a changed comment or a pure deletion, the run passes
whatever `thresholds.break` says. A declared equivalent or an accepted survivor on a line that was
not named is not evaluated, so it is not called stale or fixed; a declaration that matches no mutant
at all still fails the run.

**A `-ChangedFile` run no longer fails on accepted survivors in files it did not mutate.** With a
`survivorBaseline`, every accepted survivor outside the changed files was reported as "accepted in the
baseline but no longer survives", and the run failed with `SurvivorBaseline`. Such an entry is
now judged only when the run mutated its file. An accepted survivor that the run killed still fails
it, and so does an entry whose file has left `mutate`.

**A line that a test ran is no longer dropped as uncovered in a large suite.** PowerShell clears its
cache of compiled scripts at about 1024 entries, and a coverage breakpoint does not bind to a script
compiled after that. In one long baseline run, lines that only a later test file ran read as not run,
and their mutants were listed as uncovered: 314 on a suite of 34 files. Each test file, also one in a
folder, now gets a baseline run of its own. **So each must pass alone: a file that passes only after
another one now fails the baseline**, and the message says so. With one worker the baseline took 572
seconds against 344.

**The baseline runs its test files side by side when `workers` is above one.** Each worker process runs
one test file at a time, and no two share a sandbox. A worker process that ends under a test
file stops the run and names the file. `durations.baselineSeconds` is then the sum of the test files'
times, and the console also gives the wall clock. On a suite of 39 test files with 4 workers: 345
seconds against 1090 one after another.

**A `mutate` path may be written as `./src/a.ps1` or `src\a.ps1`.** Results name that file
`src/a.ps1`, and some checks compared that with the config's spelling. With a `survivorBaseline`,
every run failed with "no longer in mutate". A declaration in such a file's code was called stale,
and a `-ChangedFile` run missed stale declarations about it. A declaration in the config still has
to say `src/a.ps1`.

**A source file with `[` or `]` in its name is now mutated.** Pester reads the name as a wildcard, so
`src/a[1].ps1` counted as not run and all its mutants were skipped as uncovered.

## [0.9.2] - 2026-11-09

### For consumers

**A suite that passes under Invoke-Pester now passes PSMutant's baseline too.** The baseline used to
call Pester from inside PSMutant, and Pester runs a suite in the session state of whoever calls it.
So `Mock Write-Host -ModuleName $null` captured nothing, and a mock's parameter filter that read a
parameter its call did not bind, such as `$ConfigFile`, found `Invoke-PSMutation`'s own. Both made a
green suite fail the baseline and refuse the run. The baseline now runs in a runspace of its own,
which costs about 0.4 seconds per run. A suite that passes the baseline but fails where the mutants
run is still refused, and the refusal now says what can differ between the two instead of blaming
the calling session.

**A test file that requires a version of Pester is run, not scored as a kill.** Mutants were run
against Pester imported by its `.psm1`, which reports version 0.0, so a file opening with
`#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }` failed to load. Before 0.7.0
each such mutant was scored Killed with no test named; since then the run refused, blaming the
suite. PSMutant now imports Pester by its manifest. If an older report shows kills with no killer
named, run it again: some of those mutants may survive.

## [0.9.1] - 2026-10-26

### For consumers

**A mutant that hangs is cut off after its factor, and no longer after the factor times the
workers.** Each file's deadline comes from the time its covering tests took unmutated, in every
worker at once, and the slowest copy is the one kept -- so that time already holds the contention
of the workers. It was then multiplied by `workers` too, as the deadline from the solo baseline is,
which counted the load twice: a run with 32 workers gave a hung mutant 128 times its tests' time,
and one measured run waited 5.6 hours on a mutant whose tests took 2.6 minutes. A file's deadline
is now `max(floor, seconds x factor)`, and the first pass of the tests that killed a neighbour gets
the same rule. The deadline of a file that was not measured is still scaled by `workers`, because
its baseline ran alone. With the default factor of 4 and one worker nothing changes; with more, a
slow mutant that used to pass inside the larger deadline can now be scored Timeout, which counts
as killed -- raise `timeoutFactor` if a suite really is that uneven. Reported and fixed by
@alexey-petrov-ext.

**A child process of the code under test no longer hangs or stops a run with more than one
worker.** A worker process used to be reached over its standard input and output, which made them
the remoting channel, and its standard error was read as an error of the run. A child that the code
under test started without redirecting a stream inherited that stream: a child reading its input
read the channel and never ended -- Git for Windows does that on a missing object -- and one line
written to its output or its error output broke the worker and stopped the run. Workers are now
reached over a named pipe of their own (`-CustomPipeName`, as `Enter-PSHostProcess` uses), and their
standard streams are files nobody reads, so such a child reads an empty input and writes where
nobody looks. A worker also ends by itself once the run that started it is gone, and what it leaves
in the temp directory is reclaimed by the next run. A run with one worker is as before. Reported
by @alexey-petrov-ext, who also wrote the test that pins it.

## [0.9.0] - 2026-10-19

### For consumers

**Two opt-in operators reach the numbers and arithmetic the defaults never touched.**
`NumberLiteral` only ever turned `N` into `N+1`, so a boundary test that catches one of `N+1`, `N-1`
and `0` and not the others looked complete, and a fractional literal such as `1.5` produced no mutant
at all. `NumberBoundary` turns an integer into `N-1` and `0`, and a fractional number into `N+1`,
`N-1` and `0`; a value equal to the original or already listed is dropped, so `1` gives only `0` and
`0` only `-1`, and a negative result is bracketed so it still parses after a unary minus.
`ArithmeticOperator` turns `%` into `*`, swaps `+=` with `-=` and `*=` with `/=`, turns `%=` into
`*=`, and swaps `++` with `--` on either side of the operand -- except in a `for` loop's iterator,
where `$i++` turned into `$i--` is a loop that never ends. Both are opt-in, like every operator
after the first four: on by default they would lower the score of a repo that changed nothing but
its PSMutant. Add them to `operators` to use them.

**Every mutant can be written in the format Stryker's tools read.** Set `mutationTestingReportPath`
and a run also writes a `mutation-testing-elements` report: each mutated file with its source, and
each mutant with its operator, its exact start and end, its replacement and its verdict, which is what
Stryker's HTML viewer and dashboard need to draw it in place. PSMutant writes the data and ships no
viewer. A declared equivalent is `Ignored` with its argument as the reason, `TimedOut` is `Timeout`,
and mutants on lines no test ran are left out, so the score a viewer shows is the one the run gated
on. Like the SARIF log it is opt-in, a `-ChangedFile` run writes a `.changed` sibling, and a recheck,
a preview or an interrupted run writes none.

**`-Incremental` now reuses a file covered by more than one test file.** Such a file -- two
entries in its `tests` mapping, or no mapping at all, so the whole suite of two or more files covers
it -- was evaluated in full on every run. Its covering files were joined into one path with a space
in it: measuring what the suite executes failed on a path that does not exist, and the sandbox's
random name went into the file's key, so the key never matched the next run's. No verdict was ever
wrong, because a key that does not match means "evaluate again"; the cost was the time. Found by
measuring this repository's own incremental runs, where the one file mapped to two test files
re-ran 85 mutants with nothing changed.

**A dependency measurement that fails no longer fails the run's CI step.** Recording keys,
`-Incremental` runs each covering suite once more with coverage to see what it executes. When that
run went wrong, Pester's error reached the caller's error stream and Pester set the global
`$LASTEXITCODE` -- which a GitHub Actions `pwsh` step exits with -- so the step failed after a run
that had scored fine. The measurement now captures what Pester writes and restores `$LASTEXITCODE`.
A suite whose run returned nothing, threw or did not pass is treated as unmeasured: its files get
no key, the next run evaluates them in full, and the run says so in one line. Not passing counts
because a suite that stopped part-way ran fewer files than it does, and a key short of a file would
later reuse a verdict whose dependency had changed. An error a passing test provokes on purpose --
every `Should-Throw` writes one -- does not count.

## [0.8.0] - 2026-10-19

### For consumers

**Killed mutants are much cheaper: the tests that killed a neighbour run first.** Once a mutant is
killed, its killing tests are remembered, and each later mutant in the same function, then the same
file, first runs up to three of them alone; only if none fails do its whole covering files run. A test
is trusted for this only after it has passed on its own against unmutated source, checked once on an
idle worker -- so a test that depends on an earlier test's state is never tried alone, and verdicts
are unchanged. On by default; the new `killersFirst` config key turns it off, and `recordAllKillers`
does too. **The test a report names in `KilledBy` can change**, and with several workers can differ
between two runs of the same config. Measured interleaved on this repo's own runner file, 307
mutants with three workers over two rounds each way: wall clock 931 and 924 seconds off, 703 and 729
on -- about 22% less -- every mutant killed both ways. A first pass gets its own short deadline,
sized from how long its tests took alone, so a mutant that hangs them is not held for the whole
files' deadline before they run.

**With more than one worker, each worker is a `pwsh` process of its own, and runs scale further.**
Workers used to be runspaces in PSMutant's process, sharing one GC heap, and stopped gaining at
about four. Measured against PSComplexity's whole self-mutation config, 1424 mutants with identical
verdicts in every run: at `workers: 8`, 426 and 438 seconds before, 251 and 255 after; at
`workers: 3` pinned to four cores, as a CI runner has, 376 and 380 before, 282 and 326 after. One
worker still runs in PSMutant's own process, where it is as fast and pays for no process start.
Two parallel-safety hazards go with the shared process: a test that writes an environment variable
now writes its own worker's, and `$PID` names one worker. **A mutant that ends its worker's
process** -- `[Environment]::Exit`, or a recursion that overflows the stack -- is scored `Killed`
with no test named, and the worker is replaced; an unmutated covering suite that does so is refused
before the first mutant. A worker process is renewed every 500 mutants rather than every 50: a new
process compiles Pester and your code afresh, which at 50 cost more than the processes saved.

**Four new opt-in operators reach the comparisons `BinaryOperator` never touched.**
`ComparisonOperator` negates `-like`, `-match`, `-contains`, `-in` and `-is`, and the `-c` and `-i`
spellings of `-eq` to `-le` -- `-ceq` was never mutated at all, because the default swaps are keyed
by the bare spelling. `CaseSensitivity` turns `-ceq` into `-eq` and an explicit `-ieq` into `-ceq`,
for every operator with a case-sensitive spelling, `-creplace` and `-csplit` included; bare to `-c`
is not tried, as on a number it changes nothing. `BitwiseOperator` swaps `-band` and `-bor`, `-bxor`
for `-bor`, `-shl` and `-shr`. `StringOperatorRemoval` replaces `$a -replace 'x', 'y'` -- and a
binary `-split` or `-join` -- with `$a`, except a `-join` that is the whole of a `$(...)` in a
double-quoted string, where removing it changes only the separator. All four are off unless `operators` names them, so the
default mutant set, and your score, are unchanged by the upgrade.

**On Linux, a backslash in a file name is kept in the paths a report shows.** Only the platform's own
separator becomes `/` now; before, every backslash did, so `src/a\b.ps1` -- one file there -- was
reported as `src/a/b.ps1`.

**A config value of the wrong type is named on every PowerShell.** On PowerShell 7.6.7 a fault
inside a nested object or a list -- a string in `thresholds.break`, a number in a `tests` list -- was
refused with nothing after "does not match the PSMutant config schema:", and beside another fault it
was not mentioned at all: `Test-Json` there writes no message for it. PSMutant now finds the faults
itself and words them as 7.5's `Test-Json` did, so the message names the key and what was wrong with
it whatever the version.

**`-Incremental` reuses the previous report's verdicts for every file nothing touched.** Each
mutate file is keyed on a hash over the file, its covering test files, and every other source file
its covering suite executed -- measured once per suite with Pester's coverage and recorded in the
report. A file whose key is unchanged reuses its rows; the rest are evaluated and keyed for next time.
Measured on PSComplexity's config, 1424 mutants with verdicts identical to a plain run every time: a
plain run took 401 seconds, the first incremental run 479, a second with nothing changed 24, and one
after touching a single source file 161, reusing 1065 verdicts. The run says how many it reused
before it starts, and the report marks each reused row `"Reused": true` and adds `reused` and
`incremental`. A previous report written by another PSMutant, Pester or PowerShell version, or under
other timeout or `recordAllKillers` settings, is not reused. The key cannot see a file a suite reads
as data, an installed module, or a file the suite loads but runs nothing from; after changing one,
run without `-Incremental`. It cannot be combined with `-RecheckFrom`, `-ResumeFrom`,
`-MergeIntoBaseline`, `-ChangedFile` or `-ListOnly`.

**A mutant that stops the tests from being found is no longer a survivor.** When mutated code
reaches `exit` while a test file is being discovered -- in a function a `BeforeDiscovery` calls for
its cases, say -- the file's tests are never found, and Pester calls a run of no test `Passed`.
Such a mutant was scored Survived, as though the tests had looked and missed it. It is now a
`RuntimeError`: left out of the score, counted in `runtimeErrors`, and named on the summary line.
For the same reason, an unmutated covering suite that runs no test in a worker -- every test
skipped or never discovered -- now refuses the run before any mutant, naming the suite, where its
mutants used to be scored as survivors over tests that never ran. A mutant reaching `exit` anywhere
else was already contained: inside a test it fails that test, and at the top of a dot-sourced file
it ends only that file. `[Environment]::Exit()` ends the process and still cannot be contained; the
README says to leave code that calls it out of `mutate`.

**An equivalent mutant can be declared in the code.** A `# PSMutant-Equivalent: <original> ->
<mutated>: <reason>` comment on the line directly above a mutated line declares that mutant
equivalent. It becomes the same `file:line:description` key a config entry would, so it faces the
same checks -- it must match exactly one mutant, and the run fails if the suite kills it -- and it
moves with the code instead of going stale on an edit above it. A declaration that cannot become a
key (a blank line below it, code beside it, no description or no reason) is refused before anything
is mutated. One mutant declared twice -- in the code and in the config, or under both of a config's
key forms -- is now refused by name, where before the second key was reported as matching no
mutant.

**Logging calls are no longer mutated.** Mutants inside the arguments of `Write-Verbose`,
`Write-Debug`, `Write-Information`, `Write-Host` and `Write-Progress` are skipped, because the text
of a log line rarely tells you anything about your tests. The new `ignoreCalls` config key replaces
that list, and `[]` turns it off. Every operator's mutants inside such a call are skipped, and the
number is printed beside the score and written to the report as `skippedAsIgnoredCall`, with the
list applied as `ignoreCalls`; neither is counted in `total` or either score. Mutant ids do not
change, so a recheck still matches. **This can lower your mutant count after upgrading** -- a run
that mutated inside logging calls before will now skip those mutants; set `"ignoreCalls": []` to
keep the old behaviour. `Write-Warning`, `Write-Error` and `throw` are not in the default, because
tests often assert those messages. A `-ListOnly` result carries the count as `Ignored`.

**Patterns in `mutate` and `tests`, and pairing by name.** An entry holding `*` or `?` is a pattern,
read as PSComplexity reads its config's `exclude`: `*` and `?` stay within one path segment, `**`
spans any number of them, and a pattern also matches everything below what it names. Patterns are
expanded once at start-up, before anything else reads the lists, and the files each matched are
printed, so the run still names exactly what it covers. A pattern matching no file is refused,
naming every such pattern at once. The new `testsByConvention` switch pairs a mutate file that has no
`tests` entry with `tests/<Name>.Tests.ps1` when that exists; an explicit entry always wins, each
pair is printed, and `tests` may then be `{}`. Off by default, so upgrading changes no mapping.
Matched without regard to case on every platform, as every other path here is.

## [0.7.0] - 2026-10-15

### For consumers

**The report format is version 3: a mutant's `Status` can be `TimedOut`, `CompileError` or
`RuntimeError`, and the version 2 schema rejected the first of those already.** A timed-out mutant
has always been written with `Status: TimedOut`, and `schemas/v2` allowed only `Killed` and
`Survived` -- so any report with a timeout in it failed the schema this module shipped. Version 3
defines all five. `TimedOut` still counts as killed. A mutant whose mutated source does not parse is
now recorded `CompileError` without running any test, where before it was run and scored a kill;
every operator works on the syntax tree, so one is a PSMutant defect -- please report it.
`RuntimeError` is defined for a run that ends without a verdict. Both are left out of the score and
counted in the new `compileErrors` and `runtimeErrors`, which, with `timedOut`, are now required
beside a score. `durations.perMutantTimeoutSeconds` is defined as the largest deadline any mutant got,
which is today's only one. **A reader validating against `schemas/v2` must move to `schemas/v3`;**
v2 and v1 still ship, to validate archived reports.

**Two runs starting at once on one machine no longer kill each other at startup.** Every run
sweeps temp for sandboxes left by killed runs. Two sweeps at the same moment found the same leftover
and both removed it, and the loser's `Remove-Item` threw "An object at the specified path ... does
not exist" -- a terminating error, which the sweep's `-ErrorAction SilentlyContinue` does not
contain -- so a run died before it did anything. A removal that fails because the item is already
gone is now the outcome the sweep wanted; one that fails while the item remains is still an error.

It mattered to this module's own gate too: with several workers, mutants of the sandbox code ran
the sweep's tests side by side, and a covering run that failed on the race scored its mutant Killed.

**A suite that is green only because of your session is refused, instead of scoring 100%.**
The baseline runs your suite in the session you call `Invoke-PSMutation` from, with whatever that
session has loaded: modules, global functions and variables, `$ErrorActionPreference`, strict mode,
`$PSDefaultParameterValues`. Each mutant runs in a fresh runspace that has only Pester. A test that
leaned on the session passed the baseline and failed for every mutant, for a reason that had nothing
to do with the mutant, and every mutant was scored Killed: a perfect score with nothing to flag it.

Before the first mutant, every covering suite the run will use now runs once, unmutated, in every
worker's runspace and sandbox -- the same shell and script a mutant gets. A suite that fails there,
returns nothing, or overruns the per-mutant timeout refuses the run, naming the suite, the worker and
the failed tests. The workers check in parallel, so the cost is about one pass over the covering
suites. A `-RecheckFrom` run checks only the suites its survivors use. If a run of yours is now
refused, make the failing test load what it needs itself, in its own `BeforeAll`.

**A suite that imports the code under test is judged on each mutant's own code.** A worker reuses
its runspace for many mutants, and `Import-Module` without `-Force` returns a module that is already
loaded -- so a test importing the file under test ran later mutants against an earlier mutant's code,
producing kills and survivals about code that was not running. Every module loaded from the sandbox
is now unloaded before each mutant, so the next import reads the file as it is; a module defining a
class reloads the same way. Dot-sourcing was never affected.

Two things PowerShell keeps for the life of the process are refused instead, naming file and line:
`using module <path>` of the code under test, which stays at the first version loaded even in a
fresh runspace, and a mutant inside an `Add-Type` call, whose type cannot be compiled twice. The
README's new "How your tests should load the code under test" says what works.

**A mutant stuck in a blocking call no longer stalls every other worker.** Stopping a timed-out
mutant waited for the call it was stuck in to return -- 7.4 seconds for an 8-second
`Thread.Sleep`, and longer for a runaway regex -- and the scheduler waited with it, so every worker
stood idle and the stall check could abort the run blaming a machine that had slept. The stop is now
requested without waiting, and the worker carries on with a fresh runspace at once.

**Each mutant's deadline comes from its own test file, so a mutant looping forever is cut off in
seconds rather than minutes.** The deadline was the whole baseline -- every test file, with
coverage instrumentation -- times the factor and the worker count, while each mutant runs only the
tests mapped to its own file. On a repo with many test files that let a non-terminating mutant run
for minutes before it was stopped. Each covering suite's time is now measured once, unmutated, in
the worker runspaces before the first mutant, and sizes the deadline of the files it covers, with
the same factor, worker multiplier and floor. `durations.perMutantTimeoutSeconds` reports the
largest deadline given.

**The report carries a total score beside the covered-code score.** `mutationScore` leaves out
mutants on lines no test ran, so it says how well the tests check the code they run and nothing
about the code they never reach. `totalMutationScore` counts those uncovered mutants as not killed,
as Stryker's total does, and the summary prints it whenever the two differ. The thresholds still
gate on `mutationScore`.

**Code that defines a class or an enum can be mutation-tested.** Its baseline failed with "Index was
out of range" -- Pester 6's default coverage tracer cannot handle a class -- and the tests were
blamed. Coverage is now measured with breakpoints, which also record a line the tracer missed, for
about 6% more time. Behind that was a second fault: PowerShell keeps a compiled script by its text,
and a type literal such as `[MyClass]` in an unchanged test file stays bound to the first class it
saw, so every mutant inside a class was tested against the original and survived. When a mutate
file defines a class or an enum, each covering test file in the sandbox now gets one comment line
per mutant, restored afterwards, so it is recompiled against that mutant's class. Measured: a class
fixture went from 0 of 4 mutants killed to 3 of 4, the fourth an honest survivor.

## [0.6.0] - 2026-10-10

### For consumers

**Mutants on the later lines of a multi-line statement are evaluated now, and your score may go
down.** `coveredLinesOnly` keeps a mutant only on a line the baseline executed, and a line used to
count as executed only when a command STARTED on it. So the second line of a condition split over
two lines, a continued argument list or a message built from several strings was never covered,
although the statement ran, and every mutant there was dropped from the score in silence while
the coverage gate reported 100% over the same code.

A line is now covered when the innermost command spanning it ran. That is narrower than "any
command spanning it": a pipeline that ran does not cover the body of a script block that never
executed, so those mutants are still skipped rather than handed to the loop to survive. Checked
against a real Pester coverage run, not only against hand-built records.

**What to expect.** `skippedAsUncovered` falls, and the mutants it used to hide are evaluated.
Any that survive are real gaps: a comparison on the second line of a condition, say, that no test
pins. The same tests can therefore score lower than before, so a `thresholds.break` gate can go
red on upgrade. That is the gate measuring code it used to skip, not the code getting worse.

A `param()` default is still never covered: no command spans it, so nothing Pester instruments
can say whether it ran.

**A SARIF log of the survivors, with `"sarifPath"`.** Set it and a run also writes a SARIF 2.1.0
log, which GitHub code scanning and Azure DevOps Advanced Security turn into alerts that open,
persist and close across runs:

```json
{ "reportPath": "reports/ps-mutation.json", "sarifPath": "reports/ps-mutation.sarif" }
```

One rule per operator the run applied, `warning` level, and no alert for a declared equivalent.
Each alert is fingerprinted by `file:function:description` -- the address an equivalence declaration
uses -- never by mutant id or line, so an unrelated edit above a survivor does not close and reopen
it. A run with no survivors writes a log with no results, which is what closes old alerts.

Only a run that scored writes one. A `-ChangedFile` run writes `<name>.changed.sarif` beside the
configured file, never over it, and a `-RecheckFrom` run, a `-ListOnly` preview and an interrupted
run write none: a code-scanning service reads a missing result as a fixed one, so a partial log
would close every alert it did not re-examine. The log names no category of its own -- on GitHub a
category in the file overrides the upload step's -- so give one in the pipeline (`category:` on
upload-sarif, `Category:` on `AdvancedSecurity-Publish@1`).

Checked with the SARIF validator's GitHub Advanced Security and Azure DevOps rule sets: it passes
both, apart from the category, which is left to the pipeline on purpose.

**The stale-sandbox sweep no longer deletes a live run's files on Windows.** At startup a run
reclaims sandboxes and coverage files whose owning process is gone, and treats an id that has been
reused as gone too: an owner that started after the file was made cannot have made it. That test
read the file's CREATION time, and two things on Windows can make a live owner's fresh file look
older than its owner -- a file stamp is only as fine as the timer tick, and NTFS hands a name that
was deleted and recreated moments later its old creation time. The sweep now reads the last WRITE
time, with two seconds of slack, so a concurrent run's working files are left alone. Real id reuse
leaves a far larger gap, so leftovers are still reclaimed.

**Survivors are annotated under Azure Pipelines too.** Under GitHub Actions a survivor has always
been printed as a `::warning` workflow command. Under Azure Pipelines (`TF_BUILD=True`) it is now
a `##vso[task.logissue type=warning;...]` command, which lists it in the build summary linked to the
line. As before, `-Quiet` does not silence it, and nothing is printed outside a CI.

New in the README: how to get survivors onto a pull request, on both platforms, and
`examples/azure-pipelines.yml`, a complete Azure pipeline -- a full run on `main`, a `-ChangedFile`
run on pull requests, and both ways of publishing the log.

The SARIF log and the Azure annotations move no score and change no existing output. The config
gains one optional key.

**A red baseline says where to look when no failing test said why.** The refusal names the failing
tests and the first line of each one's error. When NONE of them carried an error -- the shape of a
`BeforeAll` that died, whose error Pester attaches to the test file, or of a damaged Pester install
that fails even a test with no assertion -- the names alone point nowhere, so the message now says
so and names both places to look.


## [0.5.0] - 2026-09-01

### For consumers

**Evaluate mutants in parallel, with `"workers"`.** Wall-clock was `mutants x suite`,
strictly serial -- which is why mutation testing gets set off and walked away from rather than run
in an edit loop.

```jsonc
{ "workers": 0 }   // this machine: ProcessorCount - 1
{ "workers": 4 }   // exactly four
```

Each worker gets its own sandbox copy and its own Pester-loaded runspace; nothing is shared but the
read-only candidate list. Finished mutants are recorded in **candidate order**, not completion
order, so the answer does not depend on which worker finished first. Measured on a real repo:
**554 mutants, 266s serial against 100s at `workers: 8`**, reports identical row for row -- same
order, same verdicts, same killers. A test asserts it by running one fixture both ways.

**Opt-in, default 1.** Your suite runs N times concurrently, and nothing isolates a process-wide
resource. Two turned up in PSMutant's own suite: an environment variable a test WRITES (a runspace
does not get its own environment) and a temp file named after `$PID` (every worker shares one
process id). Both show as a VERDICT rather than an error -- a flipped value fails an assertion that
should have passed, which scores as a kill. Both are fixed, and this project's own gate now runs
at `workers: 3`: 1120 mutants, identical verdicts, 778s down to 306s.

**The per-mutant timeout is multiplied by `workers`.** The baseline is measured alone; N mutants
sharing a machine are slower for reasons unrelated to the fault in them, and an overrun scores as a
**kill** -- so a solo-sized budget turns contention into kills and the score goes **up**.

**An interrupted run can be CONTINUED, with `-ResumeFrom`.** Ctrl-C, a cancelled CI job or a killed
agent already left a partial report; now it seeds the next run instead of only saying how far the
last one got.

```powershell
Invoke-PSMutation -ConfigFile ./c.json -ResumeFrom ./reports/ps-mutation.json
```

Recorded mutants are carried over and only the ones never reached are evaluated. The result is a
**complete** run and carries a real score -- the difference from `-RecheckFrom`, whose set is
filtered and whose number would mean nothing. It cannot claim ONE run stood behind all of it, so
the report says `resumed` and `carriedOverUnverified`.

**It refuses rather than resuming when the carried-over verdicts might be stale**, on exactly the
terms `-MergeIntoBaseline` uses: the report must be a partial one, numbered against the same source
and operator set, and **no mapped test file may have shrunk or disappeared**. Adding a test cannot
revive a mutant the earlier run killed; editing or deleting one can, and a resume never re-looks.

**Configs pipe in, one independent run each.** There was no pipeline binding at all, so a monorepo
gating per package meant a `foreach` with the exit codes collected by hand.

```powershell
Get-ChildItem ./packages -Directory |
    Invoke-PSMutation -ConfigFile ./psmutant.config.json -Quiet | Where-Object ExitCode -ne 0
```

`-ConfigFile` binds by value and by property name; `-SourceRoot` by property name with `FullName`
aliased (`PSPath` deliberately not -- it is provider-qualified). Each config runs **as it arrives**
with its own sandbox, baseline and report. One result object each.

**`-SourceRoot` must be a directory, and says so at the source** -- piping FILES binds it from the
same object's `FullName`, which used to surface as a sandbox error naming a temp directory.

**Gate a pull request on what it changed, with `-ChangedFile`.**

```powershell
$changed = git diff --name-only origin/main...HEAD
exit (Invoke-PSMutation -ConfigFile ./c.json -ChangedFile $changed).ExitCode
```

`mutate` is intersected with what changed, so a run costs a fraction of a full one and answers the
question a reviewer has: are the lines this PR introduced tested well enough? A whole-repo score
cannot answer that, and a whole-repo score is what makes people turn the gate off.

**You compute the diff** -- no `-ChangedSince <ref>`, because every way of resolving a base goes
wrong in *your* environment. An **empty list is refused**: `git diff` against an unfetched ref
prints nothing and exits 0, which is a green gate over zero mutants. A list of files simply not in
`mutate` passes and says so, even under a break threshold.

The score is real but not the project's: the report goes to `<report>.changed.json`, `mode` is
`Changed`, and the schema **requires** `changedFiles` beside it. It cannot combine with
`-RecheckFrom`, `-UpdateBaseline` or `-MergeIntoBaseline` -- folding a scoped run's survivors into
a whole-project baseline would record "no survivors" for files it never looked at.

**Preview what a config would mutate, with `-ListOnly`.** Per file, per operator, and how many
candidates survive `coveredLinesOnly`, then it stops -- nothing evaluated, no report written.

It exists for the **vacuous 100%**: a file producing no candidates is still listed in `mutate`,
contributes 0 of 0, and in a blended score is invisible -- two files in a real repository were in
that state. It names those, and separately the files coverage emptied. `FilesWithNoCandidate` and
`FilesEmptiedByCoverage` travel on the result so a build can fail on either. `ExitCode` is always 0.

**A committed list of accepted survivors, so the gate is adoptable on code already red.** Point
`survivorBaseline` at a path; its presence enables the gate and `-UpdateBaseline` writes it.

```json
{ "mutate": ["src/a.ps1"], "survivorBaseline": ".psmutant-survivors.json" }
```

A survivor **not** in the list fails the run. So does a listed one that has been **fixed**, one
whose **file has left `mutate`**, and one that is **also** declared equivalent.

This is **debt, not equivalence**. `equivalents` means *this mutant cannot be killed* and carries a
written argument the gate checks; a baseline entry means *this mutant is not killed yet* and is
generated. Without the second, recording debt meant overstating it as equivalence, which corrupts
the one list whose entries are claims somebody made.

A set of mutants rather than a per-file score: a ratio's denominator moves with the source, so
against a file baselined at 90% three of four ordinary edits fail the ratchet. Entries are keyed by
file, function and change, so one survives a line moving. `-UpdateBaseline` writes **even on a
failing run**, which adoption needs.

**`-MergeIntoBaseline` folds a recheck's verdicts back into the report it came from**, instead of a
full run purely to refresh a baseline the rechecks already made stale. Each re-evaluated mutant
takes its new verdict, everything else keeps its status, and the report is **re-scored** -- new
verdicts under the old number is a self-contradictory document. It refuses when a mapped test file
**shrank** or disappeared, for the reason -ResumeFrom does.

**A recheck no longer pays for coverage instrumentation it cannot use.** It matches the mutants a
prior report listed on `(File, Id)`, and ids come from the *unfiltered* candidate set, so the
intersection is identical either way. Measured interleaved: the baseline is **13.2s without the
tracer against 16.4s with, +24%**.

**A run that stops running now stops, instead of looking like a slow one.** Every mutant was bounded
and the run was not -- observed, a run suspended overnight at 875 minutes of wall clock against 333
seconds of CPU. Two bounds, checked **between** mutants: a **stalled mutant**, and a **whole-run
budget** as backstop. `runTimeoutSeconds` overrides it, **0 disables it**, and both stop by throwing
so the partial report is still written.

**An interrupted run writes a partial report instead of nothing.** Ctrl-C, a cancelled CI job or a
killed agent used to discard everything. It is marked `"mode": "Partial"` with `evaluated` and
`planned`, and is **counts, never a score**: the loop evaluates in candidate order, so it has seen
whichever files sort earliest, not a sample of anything.

**The report and the console break the score down per file.** A blend is an average, so a strong
file carries a weak one -- observed on a real consumer at ~89% blended while files ranged from
39.6% to 100%.

```
  2 of 3 file(s) score below 85%:
      39.6%  src/weak.ps1  (19 killed / 48)
        78%  src/middling.ps1  (39 killed / 50)
```

`perFile` carries each file's score with its counts, weakest first. The console prints only files
below the good band, and nothing when one file was mutated or every file clears it.

**The report says which tests killed each mutant.** Every row carries `KilledBy`, **truncated** by
default -- a mutant's suite stops at the first failure. Truncated is not "exactly one": over 118
killed mutants the default still reported several killers for 20, so read `killersComplete`.
**`recordAllKillers: true`** records every killer at the cost of the early stop, and adds
**`testsWithoutKills`** -- absent by default, because under the early stop a test that would have
killed but was skipped looks exactly like one that cannot.

**`-Verbose` now tells you something.** A run traces its **resolutions**: the sandbox, the subtrees
copied, the files that resolved into the mutate set, the Pester found, and which covering suite each
file mapped to. `-Verbose` and `-Quiet` are **independent**. Per-mutant progress also goes through
`Write-Progress`, which no caller collecting output swallows.

**`schemaVersion` is now 2, and the report discloses more of what its score does not cover.**

- `filesWithNoCandidate` -- files in `mutate` no operator matched, which score a vacuous 100%.
  **Required** on a scored report, which is what the version bump is for.

`schemas/v2/report.schema.json` ships beside the module, and `schemas/v1/` still ships: an archived
report says `schemaVersion: 1` and only that schema can validate it. The rule for the number is
stated correctly now -- it moves when a field changes **meaning**, **disappears** or **becomes
required**, never when an optional one is added.

**Fixed: the `-ListOnly` result promised arrays and delivered `$null`** for
`FilesWithNoCandidate` and `FilesEmptiedByCoverage` on a clean run. The report was unaffected.

**A schema failure on a scored report names the field that is actually missing.** The full/recheck
split was keyed on the presence of `mode`, so a report missing one disclosure failed the `else` arm
while the validator reported the `if` arm's requirement -- naming `mode`, the one field whose
presence would make it a different kind of report. The discriminator is keyed on `mutationScore`.

### Internal

**The complexity gate chose this shape.** Wrapping the body in `process { }` adds a nesting level to
every branch inside it, and cognitive complexity charges for depth -- the same code went from 15 to
16 against this repo's own ceiling. `Invoke-PSMutationRun` holds the run and `Invoke-PSMutation` is
binding and streaming only, at 1/0. `$PSBoundParameters.ContainsKey('ChangedFile')` is passed to it
rather than asked inside, where it would answer about the wrong function and lose the distinction
between an omitted `-ChangedFile` and an empty one.

**Every argument refusal is one ordered decision.** The new `-SourceRoot` guard made a third `if`
and pushed the body back to 16; `Get-PSMutationInputFault` sequences source root, then mode
conflicts, then an empty `-ChangedFile`, and the body dropped to 12. The order is a decision -- the
root comes first because every other answer is relative to it -- and it now lives with the decision
instead of in whichever sequence the guards happened to be written.

**The binding hazard was found by probing the proposed shape, not by reasoning about it.** A
throwaway function with the parameters the issue suggested showed files binding both parameters at
once, which is what the `-SourceRoot` guard above exists for.

**A scoped run judges only the declarations it could have matched.** An equivalence declaration is
stale when it matches no mutant, and under `-ChangedFile` every declaration about an out-of-scope
file matches none -- so the gate would fail, at any score, for declarations that are correct. That
would make the mode unusable by any repository that declares an equivalent. Verified by planting the
defect: a run scoped to `a.ps1` accuses `src/b.ps1:Get-Flag:-gt -> -le` of describing a mutant that
does not exist.

`Get-PSMutationDeclarationCoverageFault` already carried a note that this check is "the one question
in scoring that a subset cannot answer", written when per-file scores raised the same hazard. A
scoped run is that hazard one level up.

**An empty scope has to survive three separate refusals.** A docs-only pull request produces no
mutate file, and each layer rejected it in turn: `Invoke-PSMutationBaseline` and
`Select-PSMutationCandidate` both had a mandatory `[string[]]` that refuses `@()`,
`Select-PSMutationScopedMutateFile` unrolled its empty result to `$null` (#212) which then hit
`$null | ForEach-Object` (#211), and `Get-PSMutationFailureReason` scored it 0 and failed the break
threshold. Every one of those is an ordinary outcome dressed as an error.

**The scope decision went to the wrong function first.** `Test-PSMutationBaselineNeeded` and
`Test-PSMutationCoverageNeeded` have near-identical parameter blocks, and an anchor matched the
first. It would have skipped the green gate for a docs-only run -- a red suite passing because
nothing was mutated.

**A gate for the one bug class every other gate is blind to.** `tests/NullPipeline.Tests.ps1`
requires a PROPERTY piped into `ForEach-Object` to be declared with the reason it cannot be `$null`,
or written as a `foreach` statement. `$null | ForEach-Object` runs its body once with `$_ = $null`,
and coverage, self-mutation and the unit tests were all at 100% while exactly that was live in the
baseline collector -- coverage sees the line run, no mutation operator turns a pipeline into a
`foreach`, and no test supplies the triggering value. Verified by planting the original bug: the
gate names `PSMutation.Runner.ps1 -> $result.CodeCoverage.CommandsExecuted`.

Scope is measured rather than intuited -- 5 property-sourced sites against 33 variable-sourced and
28 `Where-Object` -- and both exclusions are asserted as counts so a collapse in either is visible.

**One decision drives the tracer and the filter, because the two disagreeing is not survivable.**
`Test-PSMutationCoverageNeeded` answers `coveredLinesOnly -and -not recheck`, and both the baseline's
`CodeCoverage.Enabled` and `Select-PSMutationCandidate`'s filter read it. Split in two they could
differ, and one of the two disagreements evaluates NOTHING: a filter with no coverage behind it
keeps no candidate, so a recheck would report that none of the previous survivors are still alive.
Found by building it that way first.

**Turning the tracer off uncovered a latent null-pipeline bug that unconditional coverage had
hidden.** With no `CommandsExecuted` to report, `$result.CodeCoverage.CommandsExecuted |
ForEach-Object { ... }` ran its body **once with `$_ = $null`**, so `GetFullPath` was handed an empty
string and the run died inside the baseline. Wrapping in `@( )` does not help -- `@($null)` has one
element and that element is `$null`. Measured all three forms: the pipeline iterates **1**, the
wrapped pipeline **1**, and a `foreach` statement over `$null` **0**. It is a `foreach` statement now.

**0.5.0 absorbed everything that had accumulated behind it.** The version was cut -- heading dated,
manifest bumped -- but never tagged or published: the gallery's newest is 0.4.0, and fifteen commits
of work landed under `## [Unreleased]` afterwards. Tagging `v0.5.0` would have published a build
whose notes described roughly a sixth of it. The two sections are now one release describing what
actually ships, which also forced the consumer block back under the gallery's 10600-character limit
-- it had reached 16254 as a concatenation of per-PR summaries, which is not what a release note is.

**The prelude every mode shares is one function, and the modes are what differ.** Everything a run
needs was threaded through positional parameters -- `Invoke-PSMutationRecheckRun` took nine and
`Invoke-PSMutationLoop` six of the same values again -- all of them produced by the same prelude
that every mode needs in full before it can differ. Each new mode re-listed the parts it wanted, and
each new value the prelude produced had to be added to every one of those lists.

`Get-PSMutationRunContext` produces it once. `-ListOnly` is then "run the prelude, render, stop"
rather than a fourth argument list, which is what made it cheap enough to be worth doing now.
The callees' signatures are unchanged, so the explicit parameter lists a reader can grep are still
there; what moved is where the values come from.

It does **not** create the sandbox, and the omission is load-bearing: the caller creates it outside
its own `try`/`finally` and the prelude runs inside, so a red baseline or a config path that never
arrived removes the tree instead of leaking it. Both of those throw before the loop, which is
exactly where an inverted arrangement would leak.

**A scriptblock resolves an unbound variable in the scope that INVOKES it, not the one that created
it.** The provenance closure reads the baseline duration and the timeout, and moving its definition
into the context would have made both `$null` -- silently, with the report still written. Measured
before designing around it: a scriptblock built inside a function and invoked after that function
returns reads empty for every local it names. The early values are bound into a hashtable in the
context; the scriptblock stays at the call site, where every callee that invokes it is called from
its own frame. A test asserts the durations in the written report, so the trap fails loudly if
anyone moves it.

**The baseline a preview does not measure is a named function, not two lines in an `else`.** Its
zeros reach the timeout through `Get-PSMutationTimeout`, where the floor swallows any small value
-- so a mutant turning `0.0` into `1.0` produced the identical budget and survived every test that
only looks at the run. `Get-PSMutationRunBaseline` returns it, a test states the contract directly,
and the timeout is now derived on both paths from the one duration rather than hardcoded in the
preview arm. It carries no `Passed` flag: a green verdict is the one thing a skipped baseline did
not establish.

**One predicate for "coverage emptied this file", not three.** It was spelled out separately in the
exclusion collector, the preview lines and the preview result. Two of those were written in this
change and would have been the copies that drifted; the third was already there.

**`Get-PSMutationMutantListLine` renders the file blocks through a second function.** Written as one
it reached cognitive 16 against this repo's own 15/15 gate -- caught by the gate, not by review.

**A test fixture that omits `coveredLinesOnly` is testing the COVERED case.** The key defaults to
true, so the first version of the cheap-preview test proved the no-baseline path against a config
that does not take it, and failed. The fixture now writes the value in both directions.

**The sandbox sweep suite is a covering suite at last.** `tests/SandboxSweep.Tests.ps1` was
deliberately named nowhere in the mutation config, because listing it deleted the live run's own
sandbox and turned the baseline red before a single mutant was tried. Removing the sweep's carve-out
for our own process id removed that hazard, so the suite is now mapped and its mutants are counted
instead of it covering nothing.

Mapping it immediately surfaced a mutant nothing could reach before: the sweep's `-WhatIf` guard.
The test for it mocks the removal rather than checking temp afterwards, because `-WhatIf` propagates
into nested cmdlets -- with the outer `ShouldProcess` forced true the inner `Remove-Item` is itself
in WhatIf mode and still deletes nothing, so "the directory survived" proves only that PowerShell
propagated the preference. Its pairing test asserts the removal IS reached without `-WhatIf`, and
had to filter on `Path` rather than `LiteralPath`: the sweep passes the name positionally, and
filtering the wrong parameter reports zero calls, which reads exactly like a sweep that removed
nothing.

**A leaking temp file, and the rule that should have caught it.** `tools/Measure-PSMutantCoverage.ps1`
wrote `psmutant-coverage-<pid>.xml` into shared temp and nothing removed it. The runner's sweep
matches `psmut-coverage-*.xml` -- one letter different -- so it could not match by construction:
**56 files, 4.2 MB** had accumulated on the machine this was found on. That is the second time this
exact leak has happened here; the first was the runner's own coverage XML, fixed by moving it into
the sandbox, and this one appeared beside it under a name the fix could not see.

Nothing ever reads the file back -- coverage comes from the result object -- so it is now deleted in
a `finally`, which also covers the failing run, the case that produced the pile.

**The process and state stance is written down.** It existed only as a sentence in a retired
sequencing document, framed as a limitation to be scheduled rather than a property to be preserved.
CLAUDE.md now carries a `Process, state and concurrency` section: four clauses, each with the line
that enforces it and what would have to change for it to stop being right.

The one that matters is that **sequential evaluation is a correctness mechanism, not a performance
default** -- mutants share one sandbox copy, so two evaluated at once would not be independent and a
"Survived" verdict would be a verdict about a double mutant. Reading it as a tuning knob is the most
plausible way to break the headline claim while improving a benchmark.

One clause had already stopped being true: rows are no longer held to the end of the run, because
an interrupted run writes a partial report. And the self-config's comment cited a closed issue for
an assumption that is still open; it now names the clause and the issue that owns it.

**Writing clause 4 down closed half of it.** The sweep treated any directory holding our OWN process
id as reclaimable, on the argument that it was a leftover we were about to recreate anyway. That was
true while the sandbox name was exactly `psmut-sandbox-<pid>`; once the name gained 128 bits of
randomness a new run creates a different directory, so the second half stopped being true and all
the first half did was make this process's own live sandboxes reclaimable. Measured: a sibling run's
sandbox and the caller's own both read as abandoned.

Removed, and a live sandbox now survives its own sweep -- which is what a nested run needs. What is
given up is reclaiming a crashed run's leftovers while the same process still runs; with the process
alive there is no way to tell that from a live sibling, and deleting a live run's files is worse
than leaving a directory until the process exits.

**The code every mutant runs is now real code.** The child body handed to each runspace was a
here-string, so nothing ever examined it: PSScriptAnalyzer saw a string literal, the parser saw
nothing until `AddScript` at run time, and the tests could only match substrings. A typo in it
failed no lint, no parse and no test -- it surfaced on a consumer's machine mid-run as "the
covering tests produced no result", a message pointing at the mutant rather than at the script.
The version-resolution bug behind #16 lived in this script's predecessor.

The same typo, measured in both shapes:

```
here-string (before)   parse errors: 0
scriptblock (after)    parse errors: 2
```

It is now a `{ }` scriptblock passed as `.ToString()`, so the parser checks it when the file is
dot-sourced and the analyzer lints it -- both verified by planting a syntax error inside the block
and watching the lint gate fail. A test asserts it parses, which is a real assertion and cheaper
than the substring checks it replaces.

Coverage is what forced the child body to be tested at all. As a string it was invisible to the
instrumentation, so nothing noticed it had never been executed in-process; as code it dropped the
gate to 98.95% until a test invoked it against a real fixture. The function returns the
**scriptblock**, not its text: a caller can only run text by re-creating it, and a re-created block
has no file association, so nothing it executes is attributed back.

The early-stop decision moved **inside** the block and became a parameter. It had briefly been a
line the caller concatenated in or left out, which made the thing handed to the runspace assembled
text again -- one conditional away from the problem this fixes. There is now exactly one script and
it is always the same one.

**Every Describe and Context now has to pass on its own, and four did not.** #43 fixed two
shared-state instances somebody happened to notice; nothing then checked whether there were more.
Measured across the nine covering suites: **4 of 102 blocks failed when run alone**, 14 tests, all
from one cause in `Config.Tests.ps1`.

The cause is worse than the ergonomics complaint #43 recorded. A top-level `$script:` assignment in
a Pester 5+ file runs during **discovery** and never reaches the run phase, so such a block does not
merely lose its fixture -- it silently reads whatever a sibling Describe's `BeforeAll` left under the
same name. Four Describes naming `GetTempPath()` were reading a fake repo under `TestDrive`, and had
been for two releases, because their assertions only ever check a file name. Reordering the Describes
would have broken them.

Guarded on both sides, the way order independence already is:

- `tests/SuiteHygiene.Tests.ps1` catches the **cause** statically -- no `$script:` assignment at the
  top level of a test file -- and fires on a file that leaks whether or not anything reads it yet.
- `tools/Test-PSMutantBlockIsolation.ps1` catches the **symptom** by running each block alone. 19s
  for 102 blocks. It is a probe over the blocks that exist rather than a proof, which is why the
  static half is not redundant.

Both were verified against a planted defect rather than by reading the code, and the planted case
was made faithful: the intact suite stays green while the isolated block fails, which is what made
the original invisible to every other gate.

The block-isolation gate was first built to unblock coverage-driven test selection, which was then
measured and abandoned as costing more than it saves. It is kept for the reason #43 gave in the
first place: running one Describe is the normal inner loop, and a block that passes only in company
fails for reasons unrelated to what it asserts.

**Schema `description` fields say what a field IS, not why it exists.** The rationale moved to the
code and to this file. `filesMutated` shipped last release with 862 characters of design argument in
its description, which every consumer validating a document had to read past.

**The sandbox isolation layer is now mutation-tested.** `src/PSMutation.Sandbox.ps1` -- the file
enforcing the promise that a hard kill cannot leave a mutant in tracked source -- was the one source
file the self-mutation gate did not measure, because its covering suite could not be named in the
config: `AllTests` is the union of every file under `tests/`, and the sweep tests delete other
processes' sandboxes by design, including the one the measuring run is using.

Splitting the destructive tests into `tests/SandboxSweep.Tests.ps1`, which is deliberately mapped by
nothing, unblocked it. The file produces **61 mutants, not the 9 last estimated**, and ten of them
survived the suite that had always passed against it. All ten are now killed; none needed an
equivalence declaration.

Four of the ten are worth naming, because each is a way a test can look like a test and assert
nothing:

- **A wildcard assertion on the FIRST operand of a `+` chain cannot kill `+ -> -`.** PowerShell
  fails a string subtraction by trying to convert to `Int32`, and the conversion error quotes the
  whole left operand back -- so `Should-Throw -ExceptionMessage '*already there*'` matched a message
  that was never built. Assert text from the LAST operand instead.
- **`-WhatIf` propagates into nested cmdlets.** With the outer `ShouldProcess` forced true, the inner
  `Remove-Item` is itself in WhatIf mode and still deletes nothing, so "the tree survived" proves
  only that PowerShell propagated the preference. Mock the removal and assert it is never reached.
- **`Remove-Item -ErrorAction SilentlyContinue` is a silent no-op on a missing path**, which made the
  `Test-Path` guard in front of it unfalsifiable from outside. Same fix.
- **The middle arm of a three-arm `-or` needs its own case.** `../victim/x` is caught by the
  `StartsWith('../')` arm, so only a path whose way back is exactly `..` -- a config entry naming the
  repo's parent -- distinguishes `-or` from `-and` there.

**Something now compares this repository's CI to the one it is paired with.** The two gate each
other, which makes it easy to assume their pipelines are comparable; they were not, in thirteen ways
at once, and nothing compared them, because each workflow reads perfectly well on its own and a gap
is only visible from outside either repo.

`tools/Test-PSMutantCiParity.ps1` checks `.github/workflows/` against the shared rules in
`tools/ParityDecisions.ps1`: every job carries a `timeout-minutes`, every workflow a concurrency
group and a `permissions` block, `publish.yml` never cancels in progress, every action pinned to a
SHA with the version in a trailing comment, no version written out where `pins.env` should be read,
no lint spelled inline, every Pester configuration disabling the classic `Should` syntax, and
`ci.yml` running a matrix over both operating systems with `fail-fast: false`.

**The rules are stated as shape, never by file name**, so `ParityDecisions.ps1` is byte-identical in
both repos apart from the command prefix. That is the whole mechanism: **diffing the two copies IS
the comparison**, and declining a rule becomes a deletion somebody has to argue for in a diff rather
than a silence. Until now only one side held a copy, so there was nothing to diff and the gate could
not fire in the direction that mattered.

It found a real fault here on its first run, the same class it found on its first run in the other
repo and reached independently: `publish.yml` ran the suite with the classic `Should` syntax still
legal while `ci.yml` forbade it -- a publish-time gate weaker than the merge gate, which is the
direction that matters, since it is the last one before something irreversible. Fixed in this change.

Reads **comment-stripped** text, which is not fussiness: a workflow can spend six lines of prose on
`Invoke-ScriptAnalyzer` explaining why it does *not* call it, and a grep reads that as an inline lint
gate. Text rather than parsed YAML because PowerShell ships no YAML parser, and pinning one would add
a dependency to the gate that watches the dependencies.

Note for anyone extending the complexity gate beyond `src/`: `Get-PSMutantWorkflowFact` measures
21 cyclomatic / 25 cognitive. It is the parser, it is not gated in either repo today, and it cannot
be refactored on one side alone without breaking the byte-identity the mechanism rests on.

**The compatibility version lists are now watched.** `tools/Test-PSMutantPinFreshness.ps1` covered
the four single pins; `PESTER_COMPAT_VERSIONS` and `PS_COMPAT_VERSIONS` were watched by nothing, and
0.4.0 had just added more list pins to that blind spot.

The lists need a different question from the pins. A single pin is stale when something newer
exists. A list IS the compatibility claim, and `PowerShellVersion = '7.0'` with no upper bound means
**every version released from now on is already promised** -- so the question is not "is our pin
old" but "has the world moved past what we prove".

Asked as **three tiers**, because they are three different decisions and flattening them would put
the same weight on all three: PATCH (a leg is no longer the newest of its minor -- mechanical),
MINOR (a released minor no leg covers -- a small choice), MAJOR (a whole line promised and possibly
broken -- the one worth waking someone for). `New-PesterConfiguration` arriving in a *minor* already
cost this repo its Pester floor once, so the middle tier is not decorative.

**Exemptions are declared with a reason, and a stale one is itself a fault.**
`PS_COMPAT_EXEMPT_MINORS` holds 7.6: the runners' own PowerShell, covered by the ordinary suite and
deliberately not repeated as a downloaded leg. Undeclared, the job would report it every week until
somebody muted it -- the failure `pin-freshness.yml` already names in its own comments. The watcher
also fails an exemption that was never released, or one a leg now covers.

Verified by planting stale legs rather than by reading the code: a superseded patch, a dropped
minor on both feeds, and an exemption for a version that does not exist are each reported; the suite
also fails if a supported minor loses its leg or an exemption collides with one.

Two blind spots avoided, both already paid for elsewhere: `@(Invoke-RestMethod ...)` **nests rather
than flattens** a JSON array, which silently yields one element and a loop that breaks after a page;
and the GitHub releases API is **paged**, where one page of 100 reaches back only to PowerShell
7.2.3 -- so an unpaged request cannot see 7.0 or 7.1, leaving the check blind to precisely the floor
it guards.

Running it now reports one real fault, from the pre-existing half: `PSCOMPLEXITY_VERSION` is pinned
at 0.5.0 and 0.5.1 is available.

## [0.4.0] - 2026-08-28

> Renamed from an unreleased 0.3.3. That version was prepared but never tagged and never
> published -- the gallery went 0.3.2 straight to here -- so nothing pins it and nothing needs a
> 0.3.3 to exist. It became 0.4.0 rather than shipping twice when the run result gained fields.

### For consumers

**An equivalence declaration for code outside any function no longer churns.** Such a mutant had no
function to name it, so it kept only the `file:LINE:change` form -- and a line moves whenever
anything above it is edited. This repo's own was re-keyed twice in one day, `154 -> 167 -> 181`, the
second time by a comment-only edit that changed no code. That is how a declaration stops being a
claim anyone has checked: the number gets updated, the argument does not get re-read.

File-scope mutants now also answer to `file:<script-body>:change`. Existing line-keyed declarations
keep working, and where both are present the stable one wins.

**Both version floors are executed now, not merely declared.** `PowerShellVersion` was 7.2, set in
the first commit and never revisited; the Pester floor said 5.0.0. CI ran whatever the runners
shipped and one Pester, so neither number had ever been tried.

Pointed at them, one was wrong in each direction. **PowerShell is lowered to 7.0** -- nothing in the
source reaches past it. **Pester is raised to 5.2.0**: `New-PesterConfiguration` arrives there, and
5.0/5.1 also return code-coverage results with no usable file or line, which `coveredLinesOnly`
needs. If you are on 5.0.x or 5.1.x, PSMutant did not work for you before this release either; it
now says so instead of failing with an assembly-version error that never mentions this module.

Both are proven by gates that download or load every supported version, one leg per minor, each in
its own process -- 7.0 through 7.5, and 5.2.2 through 6.1.0.

**If you are on PowerShell 7.0 to 7.3, use Pester 5.x, not Pester 6.** Measured while building
that gate: Pester 6.1.0 fails on PowerShell 7.2 with `Unable to find type [PesterConfiguration]`
and works on 7.4, while its own manifest claims it needs only PowerShell 5.1. That is Pester's
constraint rather than this module's, but PSMutant drives Pester, so it lands on you either way and
is better said out loud than discovered.

**Several of these make a run that used to pass fail, and one makes a score go down. In every case
the new answer is the honest one.**

**SECURITY -- the mutation sandbox no longer uses a predictable path.** It was
`$TMPDIR/psmut-sandbox-<pid>`, and creating it began by removing whatever was already there. On a
shared machine another local user can create that path first as a symlink to a directory they own:
your `Remove-Item` of THEIR entry fails on the sticky bit, the failure is non-terminating, the run
carries on, and your source is copied through the link. Reproduced with two real users on a current
kernel -- `fs.protected_symlinks` guards only the FINAL path component, and the planted link is an
intermediate one. The sandbox is where your tests run from, so whoever controls it can substitute a
file between the copy and the run.

Sandboxes now carry 128 bits from a cryptographic RNG, an existing path is **refused rather than
cleared**, and what was created is checked to be a plain directory. The stale sweep still reclaims
old-style names, and now skips symlinks instead of deleting through them. One residual, stated
rather than left to be found: the sandbox is world-READABLE while a run lasts, because it is created
with your umask. Closing that needs `File.SetUnixFileMode`, which is .NET 7 and above this module's
floor. The unguessable name closes the write-through attack; a reader must still find the name.

**A mutant that ran out of time is no longer counted as a kill.** A timeout scored exactly like a
test noticing the change, so a suite too slow for its budget reported mutants as caught that nothing
had caught. Timeouts are their own outcome now, reported separately. If your score drops after
upgrading it did not get worse -- it stopped counting the clock as a test.

**Runs are about three times faster, and no score moves.** A fresh runspace was created and Pester
imported into it for every mutant -- about 396 ms each, 219 s of an 801 s run re-importing a module
that does not change. It is built once and reused now. And a mutant asks one question, does ANY test
notice, so the covering suite stops at the first failure: a killed mutant's 2.03 s suite finishes in
0.34 s, while a survivor is unaffected by construction. Measured interleaved on a real consumer
repository: **221 s -> 71 s** over 225 mutants, every per-mutant verdict identical.

The fail-fast half needs `SkipRemainingOnFailure`, which arrived in **Pester 5.3.0**, and is set
only when the loaded Pester has it -- so 5.2.x simply misses that part of the speedup.

**`ConditionForcing` now reaches the ternary operator and every `switch` clause, `default`
included.** It looked for one node type, `IfStatementAst`, so `$x = $cond ? $a : $b` was invisible
to it and to every other operator: a ternary compiles to no if-node, and a bare-variable condition
offers no comparison, literal or negation to touch.

A clause is forced to a SCRIPT BLOCK, not a bare value -- PowerShell matches with `$_ -eq <clause>`,
so `1` forced to `$true` only changes what is compared. `1 { "one" }` becomes `{ $true } { "one" }`,
which always matches and shadows every later clause, or `{ $false } { "one" }`, which makes it dead.
A clause that swallows the ones below it is a real bug no expression operator reaches. `default` is
the one switch decision not on the AST, but the keyword is an ordinary token, so forcing it yields a
switch whose fallback is dead. On a 235-file consumer: **4404** candidates to **4548**.

**An absolute `reportPath` is honoured instead of being rewritten.** `Join-Path` concatenates rather
than letting a rooted right-hand side win, so `/var/artifacts/report.json` became
`<SourceRoot>/var/artifacts/report.json` -- written somewhere you did not ask for, with no error,
inside the tree this module otherwise never writes to. A CI step pointing at an artifacts directory
outside the checkout found nothing to upload. Relative paths still resolve against `-SourceRoot`,
`../shared/report.json` still climbs above it, and `recheckPath` is fixed with it.

**The run result now says WHY it failed.** `ExitCode 1` meant either a score under
`thresholds.break` or a stale equivalence declaration, and nothing said which -- so a run scoring
100% with one stale declaration failed with whatever reason your workflow had hardcoded. The result
carries `FailureReason` (`None` / `StaleEquivalents` / `BelowThreshold`), the stale list and the
declared-equivalent count. Nothing existing changed meaning.

**A recheck result now carries `ExitCode` and `Mode` too, and this fixes a live bug.** The two
shapes shared no field, so `if ($result.ExitCode -ne 0) { throw }` -- the idiom this README taught
-- compared `$null` against `0` and threw on a successful recheck, while `exit $result.ExitCode`
became `exit $null`, which is `0`, and passed even when every prior survivor was still alive. A
recheck `ExitCode` is always `0`; `StillSurviving` is the number to read.

**The report no longer publishes `"filesWithoutTestMapping": [null]`** -- an array holding one
`null` where the honest answer is `[]`. It was the DEFAULT path, so most reports carried it, and a
consumer listing the files that fell back to the whole suite got an entry that is not a file. All
three list fields now share one normaliser, and `filesWithNoMutants`, `filesWithoutTestMapping` and
`skippedAsUncovered` are **declared in the report schema** for the first time and required on a full
run -- their absence is why nothing caught this, since undeclared fields validate cleanly by design.

**The coverage XML no longer piles up in your temp directory.** The baseline wrote it to
`$TMPDIR/psmut-coverage-<pid>.xml` and nothing deleted it: the startup sweep matched *directories*
named `psmut-sandbox-*`, so it could not match that file by construction -- 67 had accumulated on the
machine this was found on. It now goes inside the sandbox, which is already removed when the run
ends, and the sweep reclaims what older versions left behind.

**A report that cannot be written now fails the run.** Writing the JSON failed non-terminatingly, so
an unwritable path left the run reporting success with no artefact behind it. That is the shape of
failure this tool exists to find, and it was in the tool.

**A number now answers for what was left out of it.** Candidates dropped by the covered-lines filter
are recorded beside the score, so a figure computed over less code than you asked for says so.

**A `tests` key that names no file in `mutate` is refused.** It covered no mutant, its test files
still joined the baseline's set, and the file it was meant to name had no entry -- so all of that
file's mutants fell back to running your whole suite. A typo made runs far slower while the score
stayed believable. `_`-prefixed comments belong at the top level, not inside `tests`.

**Three more config mistakes are refused instead of quietly changing what runs.** A file listed
twice in `mutate` doubled its mutants and its weight in the score. A `mutate` file with no `tests`
entry silently ran your whole suite per mutant. And a path escaping the source root was mutated
where it lives rather than in the sandbox -- interrupt such a run and the mutated file stayed on
disk. Paths merely containing `..` that still resolve inside, like `src/../src/a.ps1`, keep working.

**Under GitHub Actions, survivors now appear on the pull request diff.** One warning per survivor,
against its file and line, so a failing gate says what survived rather than only what it scored.
Nothing is emitted outside a recognised CI.

### Added

- **`FailureReason`, `StaleEquivalents`, `DeclaredEquivalent` and `Mode` on the full-run result;
  `ExitCode`, `FailureReason` and `Mode` on the recheck result.** The exit code is now derived from
  the reason rather than deciding the same rules a second time, so the two cannot disagree about one
  run. `ci.yml` reads the reason instead of assuming one.

- **Survivors land on the pull request diff instead of in job-log scrollback.** Under GitHub
  Actions the run now emits a `::warning file=...,line=...` per survivor, so the finding appears
  next to the code that needs the assertion. Both the full run and `-RecheckFrom` do it.

  They are emitted even under `-Quiet`, which is the point rather than an oversight: `-Quiet`
  exists so a CI log is not several hundred progress lines long, and CI is exactly where a
  survivor most needs to be visible -- suppressing both left a failed gate printing a score and
  nothing else. The annotations are built from the mutant row the line already carries, not by
  parsing the console text, and nothing is emitted outside a recognised CI.

  The suite is CI-neutral by construction: the files that start real mutation runs clear the
  variable and restore it, and the annotation path is tested by mocking the host check rather
  than by setting an environment variable. Otherwise this project's own fixtures decorate every
  pull request with warnings pointing at files that do not exist in the repository.

### Fixed

- **`Get-Help Invoke-PSMutation -Full` no longer points at a help topic that does not exist.** It
  said "see about_PSMutant / the README", and there is no `about_PSMutant` -- no `en-US` directory
  and no `*.help.txt` anywhere -- so a consumer installing from the gallery was sent somewhere that
  does not resolve. It now names `schemas/v1/config.schema.json`, which ships beside the module and
  is what the module validates against, so it cannot describe a config PSMutant would reject. A test
  now fails on any `about_` topic the package does not actually provide.

- **The `-Operators` help named one opt-in operator when there are four.** It read "StringLiteral
  off -- opt in explicitly", implying that was the only one, while `ConditionalBoundary`,
  `ConditionForcing` and `ReturnValue` are equally off by default -- and those three are what stop
  structural code scoring a vacuous 100%.

- **A `tests` key naming no `mutate` file is refused rather than accepted and misused.** Its values
  still joined `AllTests` -- the baseline's test set and the fallback covering suite -- while its
  entry covered nothing, and the file it was meant to name silently fell back to the whole suite per
  mutant. Checked in `Get-PSMutationSandboxPlan` on resolved paths, beside the duplicate-mutate
  check and for the same reason: two spellings of one path are only equal once resolved. The schema
  cannot express this -- a bare string is a legal single test file, so a comment key is schema-valid.

- **Running the analyzer by hand is now the same as passing it.**
  `tools/Invoke-PSMutantAnalyzer.ps1` returned its findings and exited 0 whether or not it found
  any, so `$?` was not a verdict and the gate was the `if` around it in `ci.yml`. A branch was
  reported analyzer-clean three times before CI failed it on both legs. It throws now, like
  `Measure-PSMutantCoverage.ps1` and `Test-PSMutantRelease.ps1` beside it -- two of the three
  committed gate scripts failed loudly and this one did not, which is the inconsistency that made
  the trap invisible. `-PassThru` returns the findings without failing, for `code-scanning.yml`,
  which uploads them rather than gating on them; the decision itself is `Get-PSMutantLintFault`
  in `GateDecisions.ps1`, with tests, like every other gate decision.

- **A file listed twice in `mutate` is refused instead of doubling the run.** Every mutant was
  generated and evaluated twice, so `total`, `killed` and `survived` in the report -- a published
  contract -- were all doubled, the run cost twice what it should, and `(File, Id)` stopped
  identifying one mutant, which is what `-RecheckFrom` matches on. Checked on the **resolved**
  paths, so `src/a.ps1` and `src/../src/a.ps1` are caught as the one file they are.

- **A `mutate` file with no `tests` entry now says so.** The fallback runs the whole suite for
  every one of that file's mutants -- correct, never less thorough, and measured at 74% slower on
  a four-mutant fixture. On a several-hundred-mutant run it is the difference between minutes and
  tens of minutes, and it was invisible: adding a file to `mutate` and forgetting its `tests`
  entry produced no error, no warning and no symptom other than a slow run. Named on the console
  before the loop starts, where it can still be acted on, and recorded as `filesWithoutTestMapping`
  in the report -- because the console line is suppressed by `-Quiet`, which is how CI runs it.

- **Config paths get a resolver, like every other config value.** Four failures shared one
  missing concept, and each used to fail in its own place with a message naming neither the key
  nor the cause. `reportPath` is documented optional and was mandatory in practice --
  `Join-Path $root $null` returns the root, so an omitted key surfaced as "unable to clear
  content ... because it is a directory" **after the whole run had finished**; it now has a
  documented default of `reports/ps-mutation.json`. A `..` in `sandboxSubtrees` copied from
  outside the source root into the sandbox and was never reclaimed by the sweep; it is refused.
  A `[`, `]`, `*` or `?` in any config path is a wildcard to PowerShell and to Pester's
  `Run.Path`, so `sr[c]` matched nothing and died far away; it is refused, naming the key and
  the character. And a path that never reached the sandbox -- what a consumer-shaped layout does
  when `sandboxSubtrees` still names this module's own -- was diagnosed as "Baseline suite is
  not green", an affirmatively false statement about a green suite; it is now caught **before**
  the baseline, naming the paths and the setting that decides them.

- **A score now answers for what the coverage filter removed.** Uncovered candidates are
  dropped per file before the run, silently, and that is the **default** path. A file added to
  `mutate` before its tests exist, or one a refactor stopped exercising, contributed nothing --
  and the score went **up** while the gate stayed green. In a three-file fixture, eight of ten
  candidates were removed and the run reported `100% (2 killed / 2)`, exit 0; the only trace
  was that `sourceHashes` listed three files while `mutants` listed one. The report now carries
  `skippedAsUncovered` and `filesWithNoMutants`, and the console prints
  `N mutant(s) skipped as uncovered (M file(s) contributed none: ...)` beside the score --
  named, not just counted. `declaredEquivalent` was already reported for exactly this reason;
  this filter removes far more.

- **An outcome PSMutant does not model is refused rather than scored.** Every mutant verdict
  came from one comparison over an open string channel -- whatever Pester's run result says,
  plus `TimedOut` minted into the same namespace -- and anything unrecognised fell through to
  `Killed`, toward the flattering answer, with no test failing. The collapse is correct for
  every shipping Pester, whose run-level result is two-valued; what was unguarded is a
  **widened** vocabulary rather than a renamed one. A rename fails loudly at the baseline,
  which compares against the literal `Passed` before any mutant runs; a third state coexisting
  with it would leave the baseline green while every mutant returning it scored as killed.

- **A report that cannot be written now fails the run instead of reporting success.** The
  directory creation and the write were both non-terminating, so an ordinary `reportPath`
  mistake -- one containing a `[`, an absolute path, a read-only directory, a file open in an
  editor -- printed `Report: <path>` for a file nothing had written and returned
  `Score=100, ExitCode=0`. A consumer's CI published an empty artifact over a green build. Both
  writers now go through one function that uses a literal path and stops on failure; a
  `reportPath` containing a bracket, which used to fail silently, now works.

- **A timed-out mutant is no longer counted as a plain kill.** `Invoke-PSBoundedPester` has
  always distinguished a timeout; the verdict was discarded one line later, so "the suite
  proved this fault is caught" and "the suite hung and we assumed so" became the same number.
  A covering suite that is merely too slow therefore inflated the score, and a genuinely
  non-terminating mutant -- often a loop whose termination nothing asserts -- disappeared into
  the kill count. Timeouts still score **with** the kills, so your number does not move, but
  they are now reported apart from them: `timedOut` in the JSON report, and
  `[N killed on the clock, not by a failing test]` on the summary line. A rising count means
  the timeout is too tight or a suite too slow, not that the tests got better.

### Security

- `publish.yml` no longer interpolates the tag name into a PowerShell script. An Actions
  expression is pasted into the script as text before pwsh parses it, so a tag name
  containing a quote closed the string literal and ran as code -- in the one job holding
  the gallery API key. git accepts `v1.0";$x;"` as a ref name, and pushing a tag requires
  no review while pushing to main does. The name now arrives through an environment
  variable, which is read at run time and stays data whatever it contains.

### Internal
- **A re-run of `Test-PSMutantRelease.ps1 -Apply` no longer corrupts the manifest** (#171). The
  value is escaped correctly on the way in -- each `'` doubled -- but the pattern that FOUND the
  value to replace did not understand that escaping. It was `'.*?'` guarded by a lookahead for a
  newline or a closing brace, which reads correctly until the stored value already contains a
  doubled quote: the second quote of an escaped pair, followed by ` }` or a line break, satisfies
  the lookahead, so the match ends INSIDE the old value, the new one is spliced in there, and the
  remainder is left behind as bare tokens. The manifest then fails to parse, and the error names a
  stray word rather than the cause.

  Any quoted phrase at the end of a line arms it -- `the mode is called 'strict'` is enough -- and
  it takes two `-Apply` runs and no other change to fire, because it is the value the FIRST write
  leaves behind that arms the second. Found while regenerating the notes for this release.

  The pattern is now the unrolled-loop spelling of a single-quoted PowerShell string,
  `'[^']*(?:''[^']*)*'`, which consumes an escaped quote as content, can only end at the real
  terminator, and backtracks linearly. Being exact it needs no lookahead at all.

  `Get-PSMutantRewrittenManifest` had **no tests**, which is how this shipped. It has five now,
  and three of them rewrite the manifest twice -- deliberately, because a single rewrite over a
  pristine manifest passes with the broken pattern too. Verified by reverting the fix: all three
  go red, and a one-shot version of the same tests stayed green.

- The script-block-only guard in `Get-PSMutationSwitchConditionCandidate` is gone, which makes the
  walker simpler rather than more complex: every clause is forced the same way. The reasoning that
  put the guard there -- that a value clause needed a syntax rewrite and new machinery -- was wrong,
  and was written into an issue before it was checked. It is now recorded in CLAUDE.md so the next
  reader does not have to re-derive it.
- **CLAUDE.md gains the practice that would have caught a three-push CI failure**: run the suite
  with `$ErrorActionPreference = 'Stop'`, because that is how the workflow steps run it and a
  developer shell defaults to `Continue`. Under `Stop` a dying `BeforeAll` becomes terminating, so
  Pester attaches the error to the container rather than the test and `$test.ErrorRecord` is empty
  -- a difference in control flow, not in formatting.
- **A failing baseline no longer prints a dangling `Some.Test -- .`** Three separate things were
  wrong in one line, and only the first was the one guessed at.

  `ErrorRecord` is a **collection**, not one record -- a test can fail for several reasons and
  Pester hands back a `List`. Reading `.Exception.Message` off the list works only by PowerShell's
  member enumeration, which yields the inner value for a one-element list and nothing for zero or
  many. It is now read as the collection it is.

  The **first non-empty** line is taken rather than simply the first, so a message that opens with
  a blank line is not reported as an empty reason.

  And when there is genuinely nothing to say, the test is named **alone**. That case is real: when
  a `BeforeAll` dies under `ErrorActionPreference = Stop` -- which is how CI runs the suite and how
  a developer machine usually does not -- Pester marks every test in the block Failed and attaches
  the error to the CONTAINER, so the test carries no error record at all. The container's record
  holds Pester's own break/continue guard text, which says nothing about the consumer's failure, so
  it is deliberately not reached for. `Some.Test -- ` reads as a reason that was lost; `Some.Test`
  reads as one that never existed, which is the truth.

  The behaviour predates this change -- `main` produces the same dangling output -- and was found
  by one of the new consumer-shaped fixtures going red on both CI legs while passing locally.

- **The end-to-end counts are asserted exactly** (#36). They were open inequalities --
  `Total | Should-BeGreaterThan 0` -- over a fixture that is fully determined and produces the
  same three mutants on every run, so they could not tell 3 from 30 or from 1. That suite is the
  last line of defence against a run producing plausible-looking but wrong counts. The mutant SET
  is pinned too: three mutants of the wrong operator on the wrong lines sum to three just as well.
- **Two shared-state defects in the suite are closed** (#43). `Operators.Tests`' `guards` Context
  read `$script:returns` from its sibling Context and so could not run alone -- verified on main,
  a run filtered to `guards` failed on a `$null` unrelated to what it asserts. And `Runner.Tests`
  carried an assertion that could not fail: a local was declared, never assigned, then asserted
  null. Removing it exposed the real problem underneath -- `$script:seenTests` is written by a
  sibling test, so the surviving assertion could pass on the previous test's value with the mock
  never firing. Both tests now clear it first.
- **Two consumer-shaped fixtures** (#35), where every previous one had this module's own flat
  `src/` + `tests/` shape. A NESTED source tree, which is where the sandbox path mapping is
  actually exercised -- a flat layout has no separator in the relative part and cannot assert the
  display path comes back `src/Domain/Calc.ps1` with forward slashes. And a MODULE-SHAPED consumer
  whose test imports a manifest at the repo root, outside `sandboxSubtrees`.

  The second came out differently from what #35 assumed, which is why it was worth running rather
  than reasoning about: the issue expected a silent, vacuous score and proposed a new feature to
  detect it. Measured, the run already refuses loudly -- `Assert-PSMutationBaselineGreen` throws
  and names the failing test and its message. The tests pin a guard that was already right, and
  the proposed feature is not needed.

- `Invoke-PSMutationBaseline` takes `-SandboxRoot` and writes coverage there. Mandatory rather than
  defaulted to temp: the sandbox is the one directory a run owns and disposes of, and a default
  would put the file back in shared temp for any caller who forgot.
- `Get-PSMutationSandboxOwnerId` also reads the id out of a legacy `psmut-coverage-<pid>.xml` name,
  and the sweep now looks at files as well as directories. Both arms are transitional and say so:
  they exist to reclaim what earlier versions left, and can go once no machine plausibly still has
  any.

- `Get-PSMutationConditionCandidate` is now a dispatcher over three small walkers -- if, ternary,
  script-block switch clause -- sharing `New-PSMutationForcedCandidate` so the loop guard, the
  already-forced guard and the operator name cannot drift between them. The shared helper takes the
  two forced spellings rather than assuming `$true`/`$false`, because a switch clause is a script
  block and forcing it means `{ $true }`; comparing a script-block extent against a bare `$true`
  would never match and would emit an unkillable identical-source mutant.

- **The mutate file is read once per FILE, not twice per mutant** (#101). It was read in the loop
  to splice against and again inside `Invoke-PSMutant` to restore from -- the same unchanged bytes
  off disk twice, producing two strings equal by construction, for every one of a file's mutants
  (125 for the largest file in this repo's sibling). `Invoke-PSMutant` now takes the original text
  rather than fetching it.

  On Linux the four operations totalled about 0.16 ms per mutant, which is not where the time goes;
  #101 reports a far larger cost on Windows, which this removes either way. The reason it is worth
  doing regardless is that the cache is a **correctness** property: a loop that re-reads would
  splice the next mutant onto whatever is on disk, so a restore that did not happen -- a process
  killed between the write and the restore -- would stack mutants and produce a score describing
  code that never existed. A test pins that, because re-reading returns the same bytes and is
  otherwise invisible; the mutation gate said so.

  The per-mutant **restore** write is deliberately kept. It is redundant between two mutants of one
  file, since the next writes the whole file anyway, but it is what makes `Invoke-PSMutant`
  self-contained: a mutant that throws leaves the sandbox as it found it.

- **The mutant runspace is warm.** `Get-PSMutationWarmShell` builds one runspace with Pester in it
  and hands it to every mutant, rebuilding after a fixed number of uses and unconditionally after a
  timeout -- `Stop()` leaves a runspace unusable. Nothing about a mutant is cached: the covering
  suite dot-sources the file under test, so each run reads the spliced source afresh. The recycle
  interval bounds any state a suite leaves behind.
- `Get-PSMutationRunspaceError` moved from `PSMutation.Runner.ps1` to `PSMutation.Pester.ps1`, where
  the child-runspace contract lives. Leaving it made `Pester.ps1` call upward into `Runner.ps1` --
  a cycle `tests/Layering.Tests.ps1` caught on the first run, which coverage, the suite and the
  mutation gate would all have passed. Its tests moved with it, because a test in the wrong file
  covers a function while being unable to kill any of its mutants.
- The child script is now **parse-checked by a test** (part of #49): it is a here-string, so nothing
  lints the code every mutant runs, and a typo in it surfaces only at run time as "the covering
  tests produced no result".
- Two guards in `Close-PSMutationWarmRunspace` were collapsed into one. The shell and the runspace
  are always set together and cleared together, so two guards implied a state that cannot exist --
  and the mutation gate proved the cost: forcing either one false left the OTHER object disposed,
  so a test asking whether the shell still worked threw anyway and both mutants survived.

- **The sandbox path is now a security boundary.** `New-PSMutationSandbox` gained two guards with
  their own tests: `Assert-PSMutationSandboxPath` refuses an occupied path, and
  `Assert-PSMutationSandboxReal` refuses one that is not the plain directory just created. The
  second is tested directly, because through `New-PSMutationSandbox` it is reachable only in the
  race between the check and the create -- a window that is real, which is why the check is
  repeated, and not one a test can schedule.
- The test asserting that creation **wipes** an existing sandbox is replaced by one asserting it
  refuses. The wipe existed only because the name was per-process and therefore reused; it is also
  exactly what the attack rode on.
- The complexity gate now runs against PSComplexity **0.5.0**, up from 0.3.0.

- **The suite now has to give the same answer in a different order.** This project runs its own
  tests in two orders -- alphabetically by hand, in config order under the mutation baseline -- and
  nothing checked they agree, which is how one file's uncleaned `AfterEach` made the suite green
  locally and red in the gate for three rounds. A new gate runs the suite reversed and compares the
  environment before and after it. The reversed run catches such a dependency by its symptom; the
  environment comparison catches the cause, and is the half that fires on the file that leaks
  rather than the file that happens to read. Values are never printed -- a variable holds tokens as
  often as it holds flags.

- **Pinned dependencies are watched instead of only written down.** A weekly job checks each
  pinned module against the gallery and opens one tracking issue when any has moved on;
  Dependabot watches the action SHAs, which `pins.env` structurally cannot hold because `uses:`
  does not expand variables and a SHA cannot be read to learn whether something newer exists.
  An unreachable gallery is reported as **unknown** rather than as current, because a watcher
  that reads "could not look" as "nothing newer" has stopped being able to fail.

  `PESTER_COMPAT_VERSION` is judged on **difference, not freshness**: it is deliberately old,
  because the compatibility guard runs a real mutation under the Pester the suite does *not*
  use. Bumped to the newest it would equal the estate pin and prove nothing about the
  manifest's `>= 5.0.0` promise -- while looking more up to date than a pin that works.

- The orchestrator splats two clusters of run values rather than naming each at every call
  site: what a run **executes** with (candidates, timeout, sandbox, quiet) and what a report
  **documents** itself with (source hashes, operators, equivalents, report path). Three calls
  that needed line continuations now fit on one line each. `Provenance` stays explicit at both
  sites, because the recheck takes the scriptblock and the report takes its invoked result --
  a difference a shared key would hide.

## [0.3.2] - 2026-08-21

### Internal
- The complexity gate moves from PSComplexity 0.1.0 to **0.3.0**, two majors on. That release
  scores the flow constructs PowerShell actually has -- `ForEach-Object`, `Where-Object`, `&&`,
  `||`, `??` -- which previously counted as straight-line code, so 16 of this module's 78 units
  score higher than they did. Nothing breaches: the worst unit is cognitive 13 against a
  ceiling of 15.
- `Get-PSMutationScore` is a per-set fold again. It also answered a whole-run question --
  whether a declaration matched no mutant, or several -- which made that answer wrong for
  any subset: scoring one file's rows accused every declaration belonging to another file of
  being stale. The check moved to `Get-PSMutationDeclarationCoverageFault`, which takes every
  row, and `Write-PSMutationReport` merges the two. No output changes for a whole run.

### For consumers

**A per-mutant timeout that resolves too low is now refused instead of faking a perfect
score.** The budget is `max(timeoutFloorSeconds, baseline x timeoutFactor)`, and with a small
enough floor *and* factor it could resolve to zero. A zero-second budget expires immediately,
an expired mutant counts as a kill, and so every mutant was killed on the clock rather than on
behaviour -- 100%, exit 0, over tests that never ran. The budget must now be at least as long
as your unmutated suite took, and a config that asks for less fails with a message saying so.

If this affects you, your reported score was wrong in the flattering direction, and the run
that fails after upgrading is the honest one.

**A config path that escapes the source root is now refused.** Every path in a config is
copied into a temp sandbox and mutated there; a leading `..` survived that mapping, so a path
like `../shared/Util.ps1` was mutated **where it lives**, in your working tree. Interrupt such
a run and the mutated file stays on disk. Paths that merely contain `..` and still resolve
inside -- `src/../src/a.ps1` -- keep working.

### Fixed

- `Get-PSMutationTimeout` bounds the resolved budget below by the baseline duration rather
  than by zero, because a budget shorter than the suite times out every mutant by construction
  whatever the number is.
- `ConvertTo-PSMutationSandboxPath` checks where a mapped path landed, not whether the input
  contained `..`.

## [0.3.1] - 2026-08-21

### For consumers

**Breaking: the module now exports one function.** `Invoke-PSMutation` is the whole surface.
If you called `Get-PSMutationCandidate` or `Set-PSMutationText`, they are gone -- they were
never documented, and the object they returned was never a declared contract. What you should
depend on instead is the report JSON, which now has a published schema.

**Your config is checked more strictly, and mistakes are errors rather than silence.** A
misspelled key used to be ignored, which quietly weakened the run: `thresholds.brake` left the
break gate unable to fail at all, and a misspelled operator was dropped and then reported as
though it had run. A value of the wrong type did the same -- `"timeoutFactor": "four"` left the
per-mutant timeout empty, and an expired timeout counts as a kill, so the score was higher than
the tests earned. Both are refused now, and the message names the key and suggests the nearest
valid one.

If you have been running with a typo, this release will fail your config where it previously
ran. That is the point: the run it was giving you was not measuring what you thought.

**Both formats are published as JSON Schemas**, in `schemas/v1/`. Point your config at
`config.schema.json` with a `$schema` key and it can be checked before a run instead of minutes
into one. Validate a report against `report.schema.json` if you build anything on top of it --
a dashboard, a ratchet, a merge tool. Extra fields are allowed on purpose, so a validating
reader keeps working when a later release records more.

**Reports say how they were produced**: a schema version, the module version, a timestamp, and
how long the baseline, the whole run and the per-mutant timeout took.

**`-RecheckFrom` does less work.** It skips mutants your config already declared unkillable,
and a recheck report can now seed another recheck, so the loop narrows as you write assertions.

**`Get-Help Invoke-PSMutation` returns the real documentation** -- every parameter described,
with worked examples. It was previously serving an internal note by accident.

**Score colours are correct.** A config without colour bands used to print every score green,
including 0%.

### Fixed
- **The gallery page for a release was the maintainer changelog entry.** It opened mid-document
  at `### Changed`, ran to 9646 characters, and carried ten `[#nn]` references that are
  undefined in the notes and so rendered as literal text pointing at nothing. Its reader has no
  access to this repo's issue tracker, and the prose was an argument addressed to whoever wrote
  the code rather than to someone deciding whether to upgrade.

  Each version section now carries a `### For consumers` block, and that block is what the
  gallery gets. The rest of the entry stays as it is -- issue numbers, the argument behind a
  decision, and what a stated reason used to claim are all worth keeping for a maintainer, and
  none of them survive the trip to a package page.

  **A missing block fails the release.** Falling back to the full section is what published
  0.3.0, and a gallery page cannot be edited or withdrawn -- only unlisted, which is what
  happened to it. Refusing costs one paragraph before a release; the fallback cost a permanent
  page.

- **The release-notes limit is 10600, not the 35000 the first error reports.** The gallery
  enforces two: 35000 for a generic NuGet package, and 10600 when the notes are extracted from
  a PowerShell manifest. Only the first is mentioned when you exceed it, so bounding at 35000
  looks correct, publishes, and then fails on the second. Both numbers cost a release before
  the smaller one was believed.

## [0.3.0] - 2026-08-21

**Unlisted.** The code is identical to 0.3.1; the gallery page was the maintainer changelog
entry rather than notes written for a consumer. Use 0.3.1.

### Changed

- **The module exports one function.** `Get-PSMutationCandidate` and `Set-PSMutationText` are no
  longer public ([#48]). Between them they trafficked a nine-field `[pscustomobject]` that
  nothing declared, tested as a contract or versioned -- discoverable only by running the
  function and inspecting the output, and unchangeable once anybody had. Neither was mentioned
  anywhere in the README, and `Set-PSMutationText` had exactly one caller, inside this module.
  They were a leak, not an API.

  Un-exporting them did not dissolve that contract, it **relocated** it: the mutant rows in the
  report are a projection of the same internal object, so the report was always the real public
  surface. What a consumer can depend on is now exactly two things, both of which this module
  fully controls, and both now pinned by tests asserting the exact field list:
  - the object `Invoke-PSMutation` returns -- `Score`, `Killed`, `Survived`, `Total`, `ExitCode`
  - the report JSON, top level and mutant row

  The row assertion lives in `Runner.Tests.ps1`, where `Invoke-PSMutationLoop` actually builds
  it. Asserting it through `Write-PSMutationReport` would have tested the fixture instead, since
  that function serialises whatever it is handed.

  **`Id` is not contractual.** It is a walk position, it changed once already in [#29], and its
  only consumer is this project's own `-RecheckFrom`. Saying so is what frees the remaining
  identity work to pick a scheme on its merits.

  "What would you mutate?" remains a fair question, and the answer should be a rendering this
  module controls -- see [#10]'s `-ListOnly` -- rather than a re-export of the AST walker.
- **Both PSScriptAnalyzer gates now run one committed script**, `tools/Invoke-PSMutantAnalyzer.ps1`
  ([#76]). They each spelled the invocation out inline, sharing `PSSA_PATHS` and the settings file
  but **not the severity**: `ci.yml` filtered to `-Severity Error, Warning` and
  `code-scanning.yml` -- a **required** check -- passed no filter. Every Information-severity rule
  was therefore invisible to the gate that fails the build and visible to the gate that blocks the
  merge, so a finding in that band passed lint both locally and in CI and then surfaced as a code
  scanning alert where nobody was looking. It happened twice in one PR before the band was noticed
  at all.

  Dropping the filter would have fixed that instance; a shared script is what stops the class,
  and it is the rule this repo already had -- a gate is a committed script precisely so measuring
  by hand and measuring in CI cannot drift. There is no `-Severity` filter now: rules are excluded
  by name in `PSScriptAnalyzerSettings.psd1` with a reason, which is a decision someone made,
  where a severity filter mutes a whole band nobody decided about.

  The script reads `PSSA_PATHS` and `PSSA_VERSION` from `.github/pins.env` itself, so running it
  by hand needs no setup and cannot use a different analyzer than the gate. It **refuses to
  analyse nothing** -- an empty or misparsed path list would otherwise have both gates report
  clean over zero files, which is indistinguishable from success -- and the pin parsing behind
  that is `Get-PSMutantPinValue` in `tools/GateDecisions.ps1`, with tests, because a parser that
  quietly returns nothing is exactly how a gate stops being able to fail.
- **Mutant ids no longer depend on the order the config listed its operators in** ([#29]).
  Ids came from the order the operator list was iterated, while `Write-PSMutationReport`
  records that list **sorted** and `Test-PSMutationRecheckCompatible` compares it sorted. So
  swapping two entries in `"operators"` renumbered every mutant while the recorded set stayed
  byte-identical: the gate saw no change, accepted the report, and a `-RecheckFrom` run matched
  survivors by id against a different set of mutants. A formatter or an alphabetising editor
  plugin does that unprompted.

  Reproduced before fixing: with `["BinaryOperator","BooleanLiteral"]`, id 1 was `-eq -> -ne`
  at offset 51; with the two swapped, id 1 was `$true -> $false` at offset 67. That is the
  confident-wrong-answer case `PSMutation.Recheck.ps1` says it prevents, reachable by
  reordering a JSON array.

  Candidates are now sorted into a canonical order -- `StartOffset`, then `Operator`, then
  `Description` -- before ids are assigned, so an id means a position in the file. `Description`
  is part of the key because `ConditionForcing` emits both the `$true` and the `$false` forcing
  at one extent, so offset and operator together are not unique. The compatibility gate is
  unchanged and still compares the operator set sorted, which is now simply correct: a reorder
  no longer changes anything, so refusing one would be a nuisance rather than a guard.

  **Existing reports are invalidated once.** Ids for a given source and operator set change with
  this release, so a `-RecheckFrom` against a report written by an earlier version will match
  the wrong mutants. Run the full set once to regenerate.
- `Get-PSMutationCandidate` and `Get-PSMutantUnloadedFile` now cast their returned array to the
  type they declare, silencing two `PSUseOutputTypeCorrectly` findings. The first was introduced
  by the sort above; the second had been sitting in `tools/GateDecisions.ps1` unnoticed. Neither
  was visible to the lint gate, which filters to Error and Warning, while the **required**
  code-scanning check evaluates Information rules too -- an asymmetry now tracked as [#76].
  The cast goes on the *expression* with `@()` inside it: casting the variable leaves the
  analyzer inferring `System.Object[]` regardless, and dropping the `@()` turns an empty result
  into `$null` rather than an empty array, which four tests caught immediately.
- The invariant that mutant ids are assigned **before** the covered-lines filter is now stated
  at the numbering site and pinned by a test ([#59]). It was correct but undocumented, and it is
  what lets a recheck match survivors across a coverage change -- which matters because writing
  the assertions that kill survivors is exactly what widens coverage, and the compatibility gate
  deliberately does not inspect coverage. The plausible refactor is "do not number candidates you
  are about to discard": move the numbering into `Select-PSMutationCandidate` and a recheck
  starts answering confidently about the wrong mutants, with every gate still green. The test
  fails the moment that happens.
- **PSMutant no longer declares Pester in `RequiredModules`, and no longer imports one when
  you import PSMutant** ([#30]). `ModuleVersion` in `RequiredModules` is a *minimum*, and
  PowerShell satisfies it by importing the **newest installed** version -- at import time,
  before `Assert-PSMutationPester` or `Get-PSMutationPesterPath` can have a say. Every #16 fix
  operates one layer below the thing that had already chosen a Pester.

  Verified on a machine holding 6.1.0, 5.8.0, 5.7.1 and 3.4.0: a clean session went from no
  Pester to **6.1.0** purely by importing PSMutant. The consumer-visible symptom was worse than
  a wrong version -- `Import-Module PSMutant` followed by
  `Import-Module Pester -RequiredVersion 5.7.1` died on
  `Could not load file or assembly 'Pester, Version=5.7.1.0' ... Assembly with same name is
  already loaded`, cascaded into `Should operator 'Be' is not registered`, and left the caller
  on 6.1.0 anyway. The **same two lines in the other order worked fine**, because
  `RequiredModules` was then already satisfied. Order-dependent, with no diagnostic pointing at
  the cause.

  Pester is a **run-time** dependency, and `Assert-PSMutationPester` already enforces it: it
  accepts an already-loaded Pester >= 5, imports one only when none is loaded, and refuses with
  an actionable message otherwise. It is now the single point of enforcement, which is what
  makes the manifest's >= 5.0.0 promise something the module honours rather than pre-empts.

  **The trade, stated plainly:** `Install-Module PSMutant` will no longer install Pester for
  you. That is deliberate for a module whose whole promise is running under *your* Pester, and
  the dependency stays documented in the manifest description, the README and the error
  message. Run `Install-Module Pester -MinimumVersion 5.0.0` if you do not already have it.

- **A config key the module does not recognise is now an error** ([#24]). Keys were read
  straight off the parsed JSON, so a misspelling was never rejected -- it resolved to `$null`
  and made the run quietly weaker while staying green, which is the exact failure class this
  tool exists to find in other people's code. Three verified instances:
  - `thresholds.brake` disabled the break gate outright. `Get-PSMutationExitCode` reads
    `$Thresholds.break`, so a repo shipping `{"brake": 100}` had a mutation gate that could
    never fail and nothing said so.
  - A misspelled operator name was silently dropped **and then written into the report's
    `operators` array**, so the artifact recorded a set that was never applied. That defeats
    the operators added in [#5]: opt into `ConditionForcing`, misspell it, and you get your
    old vacuous score back and conclude the new operator found nothing in your code.
    `Get-PSMutationCandidate` now throws instead of skipping.
  - `mutat` for `mutate` surfaced as
    `Access to the path '...\psmut-sandbox-<pid>' is denied`, mentioning neither the config
    nor the key.

  The message names the offending key and offers the nearest valid one within two edits --
  two being what a transposition costs, which is what `brake`/`break` is. Beyond that no
  suggestion is made, because a wrong guess sends the reader off to fix a key that was never
  the problem. `mutate` and `tests` are now required and must be non-empty. Keys starting
  with `_` are exempt: JSON has no comments, and the shipped configs use them. An error and
  not a warning, deliberately -- a warning in a CI log is indistinguishable from silence.
- **`coveredLinesOnly` now defaults to `true`, matching what the README has always promised**
  ([#25]). It was the only config value with no resolver at all: the orchestrator cast the
  raw value inline, and `[bool]$null` is `$false`, so omitting the key silently opted into
  mutating uncovered lines. Every mutant on an uncovered line is a guaranteed survivor, so a
  consumer who trusted the table and omitted the key got a materially worse score than the
  tool is designed to give, with nothing to explain why -- and the number measured coverage
  rather than test quality, which is a separate gate. Set `"coveredLinesOnly": false`
  explicitly to keep the old behaviour.

  The documented defaults are now pinned by tests rather than by prose, so the README config
  table cannot drift from the resolvers again. It had drifted twice: this one, and
  `sandboxSubtrees`, documented as `["tools","test","setup"]` -- a value the code has never
  had -- and corrected when [#45] moved that constant.

### Added

- **The config format and the report format are published as JSON Schemas** ([#84]).
  `schemas/v1/config.schema.json` defines every key `-ConfigFile` understands, what it means and
  what it must hold -- the definition a PSMutant config is written against. Name it with a
  `"$schema"` key and the config becomes self-describing, so a mistake surfaces while it is
  being written rather than several minutes into a run.

  `schemas/v1/report.schema.json` defines the report format, covering both shapes: a full run,
  and the partial run `-RecheckFrom` writes. Anything reading a report -- a dashboard, a
  ratchet, a merge tool -- can now validate one without reading this repo's tests, which
  were the only description of the format that existed, and were three hand-maintained lists
  inside Pester assertions.

  Both ship with the module, and the package smoke test fails if they do not arrive.

  A recheck report **may not carry `mutationScore` at all**. Worth encoding in the format
  rather than leaving to the printed caveat: a partial number quoted as a real one is the
  failure this project is organised around, and a reader who ignores prose cannot ignore a
  validation error.

  Two findings from building it. `ConvertFrom-Json` re-types the ISO-8601 `generatedAt` into
  a `[datetime]`, so the schema has to be applied to the **file** -- the string it describes
  is already gone once PowerShell hands back an object. And `Test-Json` silently **ignores
  the `not` keyword**, so the obvious way to spell "a recheck carries no score" is a rule
  that can never fail; it is written as a boolean-`false` property schema instead, which is
  honoured. Every keyword relied on was checked that way, because a schema rule that cannot
  fire is indistinguishable from one that passes.

  Extra properties are permitted deliberately: `schemaVersion` changes when a field changes
  meaning or disappears, never when one is added, so a validating reader survives a release
  that records more. The exact field lists stay pinned in the tests, because that is a
  different claim -- the schema states the guaranteed minimum for consumers, the lists keep
  *widening* deliberate on our side.

  Two enforcements of one format invite drift, so the agreement is asserted rather than
  maintained by hand: the schema's keys, threshold keys, operator vocabulary and required
  keys are all compared against the code. That test earned its keep immediately -- the first
  config schema refused `"break": null`, which the module has always accepted.
- **Every report records how it was produced** ([#34]): `schemaVersion`, `producedBy`
  (module and version), `generatedAt` in UTC, and `durations` covering the baseline, the whole
  run, and the per-mutant timeout. Both report shapes carry the same block, so a consumer reads
  provenance one way rather than learning two conventions.

  `schemaVersion` exists so a reader can branch on a number instead of guessing from which keys
  are present. That guessing was already happening: reconciling the full and recheck shapes by
  hand was part of [#20], and merging them is what [#4] will have to do. It changes when a field
  changes meaning or disappears, not when one is added.

  `durations` is not decoration. [#1] is a large, risky change to the runner justified entirely
  by speed, and until now the only way to evaluate it was timing two runs by hand on one
  machine. [#7] is likewise invisible as a trend -- nothing recorded that a suite was drifting
  toward its timeout bound until it crossed. The timeout is written beside the baseline it was
  derived from, which is what makes the comparison meaningful.

  The compatibility guard now names the schema when a report has one. Its old message said
  "predates source-hash recording" to anyone chaining a recheck, when the real reason was that
  recheck reports carried no hashes at all -- a version number is what lets it tell "too old"
  from "not that kind of report".

  Worth knowing when reading a report from PowerShell: `ConvertFrom-Json` recognises the
  ISO-8601 `generatedAt` string and hands back a `[datetime]`, so the text is only visible in
  the file itself. The file is the contract, and that is what the tests assert against.

- **Three opt-in operators that reach decisions no expression operator can touch**
  ([#5]). Code whose logic lives in structure rather than in an expression produced
  ZERO mutants and therefore a vacuous 100% -- a phase guard (`if ($SyncUsers) { ... }`)
  or a reference-fallback chain (`if ($Ref.Value) { return ... }`) holds no comparison,
  no literal and no negation, so nothing in the default set could perturb it.
  - `ConditionForcing` -- an `if`/`elseif` condition forced to `$true` and to `$false`.
    This is the one that reaches the bare guards above. Loop conditions are excluded:
    forcing `while (X)` to `$true` is an unconditional hang, not a finding.
  - `ConditionalBoundary` -- `-gt` <-> `-ge`, `-lt` <-> `-le`. The classic off-by-one,
    which `BinaryOperator` cannot produce because it maps `-gt` to `-le` (a negation,
    not a boundary shift).
  - `ReturnValue` -- `return <expr>` -> `return $null`, for a result nothing asserts on.

  All three are **opt-in**, like `StringLiteral`: switching one on roughly doubles the
  mutant count and lowers the score, so a repo gating on `thresholds.break` would go red
  purely from upgrading. Adding an operator also renumbers mutants, so an existing report
  can no longer seed a `-RecheckFrom` run -- the operator set is recorded in the report,
  and the mismatch is refused rather than guessed at.

### Fixed

- **A config value of the wrong type is now refused, instead of quietly breaking the run**
  ([#83]). `Assert-PSMutationConfig` checked key *names* and never types, so
  `"timeoutFactor": "four"` validated -- and then the timeout arithmetic yielded **nothing**,
  leaving an empty per-mutant deadline. A timeout expiry is scored as a **kill**, so the run
  reported a number it had not measured: the exact failure this tool exists to find in other
  people's code. `"coveredLinesOnly": "yes please"` was milder and the same absence of
  checking -- any non-empty string is `$true`.

  **The schema does the checking**, rather than a second table of types written in
  PowerShell. The module reads `schemas/v1/config.schema.json` at run time -- key names,
  threshold sub-keys and every type come out of it -- so adding a config key means editing
  one file, not four. An explicit `null` is never a fault, because absence is meaningful:
  `thresholds.break` unset means report-only.

  What stays in code is what a schema cannot say, and each gives a better answer than the
  schema would: the nearest valid name for a misspelled key, what `mutate` and `tests` are
  *for* when one is missing, and the operator names, which come from the operator map
  itself. The order those run in is the message quality.

  One new failure mode, handled: the schema can be absent from a partially copied
  installation, and a validator that skipped in that case would accept every config. It
  throws, naming the path, and the package smoke test asserts both schemas ship.
- **`Get-Help Invoke-PSMutation` served the wrong documentation.** PowerShell treats a `<# #>`
  block sitting immediately before the `function` keyword as that function's comment-based
  help, so this file's header shadowed the help written inside the body. Anyone running
  `Get-Help` got a one-line architecture note, no parameter descriptions and no examples,
  while the real documentation sat unreachable a few lines below. Nothing in the source looked
  wrong -- and the source was not wrong; only the resolution was.

  File headers in `src/` are `#` line comments now, and the suite asserts the public help
  resolves to the real thing: every parameter documented and described, examples present and
  non-empty. The audit that found this was itself fooled first, reading the shadowing block and
  concluding the help was complete, which is how `-Quiet` turned out to be undocumented.

  The help is also fuller than it was: five worked examples including the recheck loop, and a
  written `.PARAMETER` for every parameter.
- **The recheck loop now narrows** ([#14], [#20]). Its whole purpose is not paying for mutants
  you are not working on -- several hundred mutants with a handful of survivors should not mean
  re-running the set to report on those few -- and it was leaving two kinds of work on the table.

  **A recheck re-ran declared equivalents.** They appear in `survivors` legitimately: they
  survived, they were merely excluded from the denominator. But the config states in writing
  that no test can kill them, so re-evaluating one is guaranteed-wasted work -- 16 of 20 mutants
  in the case that prompted the issue, and it grows exactly as a repo gets more disciplined
  about declaring. They are skipped now, in both key forms.

  **A recheck report could not seed another recheck**, so every round after the first went back
  to the full report and re-ran what the previous round had already killed. Five survivors, kill
  two, and the next round evaluated five again -- with the waste compounding as you approach
  done, which is when the loop should be fastest. Now: five, then three, then one.

  Two things were needed, and the issue named only the first. Carrying `sourceHashes` and
  `operators` forward lets the compatibility gate accept a recheck report -- but
  `Select-PSMutationRecheckCandidate` reads `$Report.survivors`, and a recheck report wrote that
  list as `stillSurviving`. Provenance alone would have produced a report the gate **accepts**
  and selection then finds nothing in: `Recheck: 0 of 0 previous survivor(s) now killed`, a
  confident "you are done", which is a worse failure than the honest refusal it replaced. The
  list is now `survivors`, and an end-to-end test chains two rounds and asserts the second
  evaluates exactly what the first left alive.

  `Get-PSMutationRecheckReportPath` is idempotent, so rounds overwrite one scratch report
  instead of growing `report.recheck.recheck.json` and worse. The guarantee that matters is
  untouched: a partial run still can never overwrite the full report CI reads.
- **An equivalence declaration no longer goes stale when an unrelated line moves** ([#3]).
  Keys were `file:line:description`, so editing anything **above** a declared mutant -- a
  comment, an import, another function entirely -- invalidated the declaration although the
  mutant itself was untouched. That happened on the very first run after the feature shipped,
  and twice more while fixing [#28]: once when doc comments moved a mutant from line 126 to
  140, and again when extracting a function moved it to 165. Neither edit changed any
  behaviour.

  The key is now `file:function:description`, stable under every edit that does not move the
  mutant out of its function. The report's mutant rows carry a `Function` field to make that
  possible -- a deliberate widening of the contract [#48] pinned, which is what the pinning
  test is for; it failed when the field was added.

  `file:line:description` is **still accepted**, so existing configs keep working: a fix for
  key churn that invalidated every key would be a poor trade. It is also the only form
  available for code outside any function, which has no name to be addressed by.

  Worth knowing before reaching for the new form: **it is not universally more specific.** A
  function containing three `if ($isDeclared)` guards makes
  `Get-PSMutationScore:$isDeclared -> $true` match all three, so [#28]'s check refuses it as
  ambiguous and such a declaration has to stay keyed by line. Keeping both forms is what makes
  that case expressible at all.

  One of this repo's four equivalence declarations **retired** rather than moving. It argued
  that counting undeclared keys into `$matched` could not be observed, because `$matched` is
  only read for keys that are declared. That was true when written, and stopped being true
  here: the key is now `$null` for an undeclared mutant, `$matched[$null]` throws, and the
  suite kills all three of those mutants outright. A declaration is a checkable claim, and
  this is what it looks like when one stops being needed.
- **One equivalence declaration could silently exclude every mutant sharing its line and
  description** ([#28]). The key is `File:Line:Description`, and four operators emitted a
  description that said nothing about what was mutated -- `remove negation`,
  `return value -> $null`, `condition -> $true`, `string -> ''`. Two `-not` removals on a line,
  or two forced conditions, produced identical keys, so a declaration written about one of
  them excluded all of them. Stale-detection could not notice, because the key still matched
  something.

  That turns `equivalents` into precisely the mute button it was designed not to be. Measured
  over this repo's own source with every operator enabled: **84 mutants were reachable by an
  over-broad declaration, and one key covered 8 of them.**

  Two changes, because the first is not sufficient on its own:
  - **Descriptions are derived, not supplied.** `New-PSMutationCandidate` now builds
    `<original> -> <mutated>` itself and no longer takes a `-Description`, so a new operator
    cannot reintroduce a non-discriminating one -- which is what the old arrangement left
    entirely to whoever wrote the call. `remove negation` becomes `-not $done -> $done`;
    `condition -> $false` becomes `$ref.Value -> $false`. Whitespace is collapsed so a
    multi-line construct stays on one line, and the text is truncated at 120 characters --
    chosen by measurement, since 120 yields exactly as many distinct descriptions as no
    truncation at all over this repo, while 80 loses a few and 60 noticeably more.
  - **A declaration matching more than one mutant fails the run**, on the same footing as one
    that matches nothing or gets killed. This is the part that closes the hole: descriptions
    alone still leave **nine** colliding keys in this repo, because
    `[math]::Min($prev[$j] + 1, $curr[$j - 1] + 1)` legitimately puts two `1 -> 2` mutants on
    one line.

  The issue proposed failing whenever *any two candidates* share a key. That was tried and
  rejected on evidence: it would fail this repo's own run over those nine harmless ties, none
  of which is declared. Failing only when a **declaration** is ambiguous refuses exactly the
  unsound case and leaves undeclared ties alone. Genuine ties still cannot be declared at all;
  an occurrence index is the follow-up if anyone ever needs one, and the error now says so
  instead of silently over-excluding.

  Consequences worth knowing: descriptions appear in reports and console output, so existing
  equivalence declarations for those four operators need re-keying -- this repo's own two
  `ConditionForcing` declarations did. The console heading is now `INVALID equivalence
  declarations` rather than `STALE`, since ambiguity is not staleness.
- **A 0% mutation score no longer prints in green** ([#40]). The console summary compared the
  score against `$Thresholds.high` and `$Thresholds.low` straight off the parsed config, and
  in PowerShell any number `-ge $null` is `$true` -- so with no `thresholds` at all, or with
  the entirely reasonable `{"thresholds":{"break":80}}`, the first branch always won and
  **every** score rendered green. `Mutation score: 0%  (0 killed / 42)`, in green, in a
  report-only run that exits 0.

  It appeared in exactly the situation a new adopter is in -- minimal config, bands not tuned
  yet -- so the first impression of a tool built to expose flattering numbers was a green
  zero. The bands are now resolved in `PSMutation.Config.ps1` like every other config value
  (defaults 85 / 70, which the README documented only by example), and the colour is decided
  by a pure `Get-PSMutationScoreColour` taking resolved numbers, so the null cannot reach the
  comparison. `thresholds.high` and `thresholds.low` are now documented rows in the README
  config table, pinned by the same tests that pin every other documented default.

  The resolver tests `$null -ne` rather than truthiness, unlike its neighbours: a band of `0`
  is a meaningful setting -- never colour this red -- and `0` is falsy, so a truthiness test
  would have quietly substituted the default for it.

### Internal

- **Output has a seam: deciding what to say is separated from saying it** ([#47], [#60], [#61]).
  Twenty `Write-Host` calls were spread across four files, each picking its own
  `-ForegroundColor`. There is **one** now, in `Write-PSMutationOutput`, and
  `tests/Layering.Tests.ps1` asserts that count -- a second one anywhere in `src/` fails a
  test naming the renderer it should have gone through. PSScriptAnalyzer cannot do that job,
  since `PSAvoidUsingWriteHost` is excluded repo-wide for the gate scripts in `tools/`.

  Everything above the seam returns **lines**, each carrying a *role* rather than a colour --
  `Banner`, `Good`, `Warn`, `Bad`, `Detail`, `Muted`, `Rule`. CI annotations and markdown
  become a second renderer instead of a conditional at twenty call sites. A survivor line
  also carries the mutant row in `-Data`, so a renderer has the file and line as values
  rather than parsing them back out of formatted text.

  Nothing a consumer sees changes: same text, same colours.

  **This is why the output tests were the way they were.** Every one either mocked
  `Write-Host` or captured the information stream and pattern-matched prose, so rewording a
  line broke tests. They now assert on roles and text returned by a function. One file still
  mocks `Write-Host` -- `tests/Output.Tests.ps1`, where the emitting *is* the subject.

  **`-Quiet` has one implementation** ([#61]). It was enforced two ways: as a switch some
  functions honoured, and as an `if (-not $Quiet)` wrapper the caller had to remember --
  including around the two functions holding most of the output, which had no `-Quiet`
  parameter at all. There are zero caller-side guards now; callers always render and pass
  the switch to `Write-PSMutationOutput`, the only place it is honoured. A new emitter
  inherits the contract by signature instead of by copying whichever pattern it read first.

  **Two files no longer claim to be pure while printing** ([#60]). `Report.ps1` and
  `Recheck.ps1` were labelled Pure in the layout table while holding 15 `Write-Host` calls
  and 4 file writes between them. The console half is gone; the JSON write is not, and the
  table now says so rather than being edited to match a compromise.
- **The dependency direction between `src/` files is enforced** ([#52]). Every other gate is
  blind to it: a shortcut call from `Operators.ps1` into `Report.ps1` still reaches full
  coverage and still survives self-mutation. `tests/Layering.Tests.ps1` holds an allowlist of
  file-to-file relationships -- one entry per pair, not per call site -- and fails in both
  directions, since an allowlist describing edges the code dropped silently readmits them
  later. It also asserts the graph is acyclic, which the allowlist alone cannot give: two
  edges each reasonable on their own review make a cycle between them.

  Written now rather than earlier because this change adds four edges, and an allowlist is
  worth most written just beside the code that would violate it. Its two blind spots are
  stated in the file: the child-runspace script is a here-string, and the operator map is
  dispatched through `& $fn`.

  It found one thing already: there are **no** cross-file `$script:` reads left, so the
  locality rule now holds mechanically rather than by convention.
- **A scoped self-mutation config for the development loop.**
  `tools/New-PSMutantScopedConfig.ps1` narrows the real config to the files the current
  change touched: one file is about 80 mutants and half a minute, against 400-odd and
  several minutes for the whole set. Maintainer tooling -- nothing shipped changes.

  It is built so a scoped run cannot be mistaken for the gate, because that is the only way
  it could do harm: its score describes the files it mutated and can be a confident 100%
  over a change that broke something two files away. So the generated config is untracked,
  writes to its own `reportPath` rather than the artifact CI reads, prints the files it left
  out **by name**, and carries the warning in a `_comment` key.

  Two narrowing decisions earn their tests. A changed *test* file pulls in the source it
  covers, since writing the assertion that kills a survivor is the edit whose effect you
  most want to see. And declarations are subset with the files -- carrying the full set into
  a narrowed run leaves every out-of-scope declaration matching no mutant, which fails the
  run for a reason unrelated to the change.
- The rules that closed issues were supposed to leave behind are now actually written down,
  and two workflows gained the guard [#42] only ever applied to one of them. An audit of the
  nine issues closed so far found four gaps:
  - `publish.yml` had no `concurrency` group and `code-scanning.yml` had no `timeout-minutes`.
    #42 fixed `ci.yml` and stopped there, and nothing said a workflow needs both, so the other
    two each kept missing one. `publish.yml` deliberately sets `cancel-in-progress: false` --
    a superseded CI run is waste, but a half-finished publish is a gallery version that cannot
    be withdrawn -- so its group serialises releases instead of cancelling them.
    `code-scanning.yml` is a **required** check, so a wedged runner there held every merge
    behind a pending status for the six-hour default.
  - **The lesson of [#31] was never recorded**, and it is the sharpest one available: a
    predicate can sit at 100% coverage and survive every mutant while the pipeline stage that
    *calls* it is deleted and the suite stays green. Coverage watched the predicate's lines
    run; self-mutation mutated the predicate's logic; neither gate can see that the caller
    ignores the answer. The rule is to exercise a filter through its real entry point with one
    item kept and one dropped in the same call. A second rule came out of the same issue: the
    test titled "does NOT sweep the sandbox of a concurrently running process" never called
    the sweep, so a title claimed coverage the body did not provide.
  - CLAUDE.md's "Practices to adopt" section, which says of itself that every entry is an open
    gap with a tracked issue, held two entries that were finished work -- the `pins.env` rule
    ([#33]) and the `GateDecisions.ps1` rule ([#27], cited by number after it closed). Both
    moved to "Practices to preserve", and the rule for next time is to move a rule across in
    the same PR that closes its issue.
  - `code-scanning.yml` installed its two pinned modules unconditionally with
    `Install-Module -Force`, where `ci.yml` skips the install when the runner image already
    has the pinned version and then asserts it is present. The unconditional form collides
    with the PSScriptAnalyzer the image ships: the install warns "currently in use" and
    continues, and `Invoke-ScriptAnalyzer` then dies with a bare "Object reference not set to
    an instance of an object" naming neither a file nor a rule. This surfaced by failing the
    **required** check on a green branch; a re-run with no code change passed. Same class as
    [#33] -- two workflows agreeing on a version but not on how they obtain it.
  - The Gates table documented `ci.yml` only. The publish path had grown real gates from [#26]
    and [#37] and the required code-scanning check was absent entirely, so the file described
    a project whose one irreversible action looked ungated -- which is what #26 was about. The
    mutant count is no longer quoted exactly; keeping a number like that in step by hand is
    how the coverage figures here became folklore.
- Each source file now holds what its docstring says it holds ([#45]), and no file reaches
  into another's module state ([#38]). Nothing here changes behaviour; the point is that the
  repo's own rule for where new logic goes -- "put the decision in a pure unit, keep the
  entry point wiring" -- was only followable while the file names meant something, and four
  files had drifted from their own synopses.
  - **`src/PSMutation.Pester.ps1` is new** and owns the boundary with Pester: which one is
    loaded, its path, the version guard, and the script a child runspace imports it under.
    `Assert-PSMutationPester` and `Get-PSMutationPesterPath` were writing out the same
    `Get-Module | Sort-Object | Select-Object -First 1` in two files that had no reason to be
    read together -- one validating a version, the other handing a path to every child. If
    they had ever diverged the process would have validated one Pester and mutated under
    another, which is #16 reproduced from the inside. They now share one
    `Get-PSMutationLoadedPester`.
  - `Invoke-PSMutation.ps1` is one function. The Pester guard, a message constant and a
    second complete orchestrator for the recheck mode used to live there under a synopsis
    that said "public entry point". The recheck orchestrator moved to
    `PSMutation.Recheck.ps1`, which now holds the whole feature instead of only its pure
    half -- the old split was by purity rather than by feature, which is why two test files
    each owned half of one behaviour.
  - `PSMutation.Config.ps1` is resolvers only: `Assert-PSMutationBaselineGreen` moved beside
    `Invoke-PSMutationBaseline`, whose output it is the only reader of, and
    `ConvertTo-PSMutationRunResult` joined `PSMutation.Report.ps1`, which already owns the
    other contract a consumer's CI reads. The rule this settles -- a guard lives with its
    subject, not in a file grouped by grammatical form -- is recorded in CLAUDE.md, because
    "someone adding a third guard has no basis for choosing" was the original complaint.
  - The two cross-file `$script:` reads are gone, in opposite directions on purpose.
    `$script:PSMutationDefaultOperators` stayed in `PSMutation.Operators.ps1` and
    `Get-PSMutationOperatorList` moved to it, because `Get-PSMutationCandidate` is exported
    with that constant as a parameter default and moving it would break the public promise.
    The sandbox subtree default had no such claim on it, so it became
    `$script:PSMutationDefaultSubtrees` in `PSMutation.Config.ps1` beside its only reader,
    and `New-PSMutationSandbox -Subtrees` is now mandatory -- what to copy is a config
    decision, and every caller already passed one.
  - `Get-PSMutationBinaryCandidate` and `Get-PSMutationBoundaryCandidate` were the same
    twelve lines twice, differing only in map and operator name; they now delegate to one
    `Get-PSMutationSwapCandidate`, so the loop-condition guard and the `ErrorPosition` trick
    cannot be fixed in one and missed in the other.
  - `Get-PSMutationSandboxPlan` deliberately did **not** move to `PSMutation.Sandbox.ps1` as
    #45 proposed. The stated reason for moving it -- that it would remove the cross-file
    subtree read -- was wrong: that read was in `Get-PSMutationSubtree`, not in the plan
    builder. It takes the parsed config as input, so it is config resolution, and
    `Sandbox.ps1` is the one file that cannot be self-mutated, so moving it there would have
    quietly dropped it from the mutation gate.
  - `README.md` documented the `sandboxSubtrees` default as `["tools","test","setup"]`, which
    the code has never had. Corrected to `["src","tests"]` here because this change moves that
    exact constant, per the rule about grepping the docs when a default moves. The broader
    documented-defaults audit is still [#25].
  - The four equivalence declarations in `psmutant.self.config.json` were re-keyed. They are
    identified by `file:line:description`, so adding lines to a docstring *above* one shifts
    its key and the declaration stops matching -- the run then fails, correctly, reporting the
    mutant as a survivor rather than silently ignoring a stale claim. Worth recording as a live
    instance of [#3]: nothing here changed about the mutants or the arguments for them.
- The fix for #2 is now actually tested ([#31]). Deleting the
  `Where-Object { Test-PSMutationSandboxAbandoned ... }` stage from
  `Clear-PSMutationStaleSandbox` reverts the module to #2 -- a concurrent run's files pulled
  out from under it -- and the entire 246-test suite still passed. The predicate was well
  covered; the sweep APPLYING it was not. The existing test titled "does NOT sweep the
  sandbox of a concurrently running process" never called the sweep at all, which is how the
  gap hid; it is retitled to say what it really checks. The new test starts a real second
  process, since the predicate treats our own process id as reclaimable by design, and
  asserts one sandbox spared and another reclaimed in the same sweep -- the pairing being
  what proves a filter rather than an inert pipeline stage.
- The CI gates' pass/fail decisions are now pure functions with tests ([#27]). The scripts
  asserting "100% coverage", "the package works" and "Pester >= 5 still works" had no tests,
  no coverage and no mutants -- so an inverted comparison or a lowered default would have
  left every gate green while the numbers became fiction. `tools/GateDecisions.ps1` holds the
  three judgements, `tests/GateDecisions.Tests.ps1` pins them, and the package gate and the
  compatibility guard now share one "is this mutation result sane" decision instead of
  duplicating it. The orchestration around them is deliberately not tested or mutated: three
  of the four scripts are side effects end to end, so every mutant would cost a full gate run
  and `tools/` is not copied into the sandbox at all. That reasoning is recorded in CLAUDE.md
  rather than left implicit.
- Every pinned dependency now comes from one committed file, `.github/pins.env` ([#33]).
  `ci.yml` pinned its modules, `code-scanning.yml` installed PSScriptAnalyzer and
  ConvertToSARIF unpinned, and `publish.yml` hardcoded the Pester version twice and used an
  unpinned `actions/checkout` -- in the one workflow holding the Gallery API key. So the lint
  gate and the required code-scanning check could analyse with different analyzers, and the
  release path could run a different Pester than the test estate is written against, which is
  the drift class that hid #16. Each workflow now loads the file after checkout and asserts
  every key arrived, so a missing pin fails loudly instead of becoming an empty version
  string. `PSSA_PATHS` is shared too: the two analyzer gates previously agreed only because
  PSScriptAnalyzer ignores non-PowerShell files. Action SHAs cannot live in the file --
  `uses:` does not expand variables -- but all five references across the three workflows are
  now SHA-pinned.
- A release-consistency gate ([#37]). ModuleVersion, the newest CHANGELOG heading and the
  Gallery release notes are three descriptions of one release and nothing compared them --
  0.2.2 shipped while its entry was still under Unreleased, and the heading was renamed by
  hand afterwards. `tools/Test-PSMutantRelease.ps1` now refuses to publish unless the
  manifest's version has its own heading, that heading is the newest versioned one, and its
  section is not empty; it warns when entries are left stranded under Unreleased. It also
  captures that section, and the publish workflow applies it to the *staged* manifest, so
  the Gallery notes are derived from the changelog rather than transcribed into the manifest
  by hand. The decisions are pure functions with unit tests, per the rule that a tools/
  pass-or-fail decision belongs behind a tested function.
- Publishing is gated properly ([#26]). It used to run one of the seven gates that guard a
  merge, and the package it pushed had never been loaded by anything -- the first execution
  of that exact folder happened on a consumer's machine, and a Gallery version cannot be
  replaced or withdrawn. Now: the workflow refuses unless CI **passed for that exact commit**
  (stronger than re-running a subset, and it covers coverage, complexity, self-mutation and
  the Pester compatibility guard, none of which ran on this path); staging happens in its own
  step so the artifact can be inspected before it ships; and `tools/Test-PSMutantPackage.ps1`
  loads the staged package in a fresh process, asserts every name in `FunctionsToExport`
  resolves, checks that every `src/*.ps1` shipped is actually dot-sourced by the manifest's
  root module, and runs a real mutation over a deliberately under-asserted fixture that must
  leave survivors.
- CI gained a concurrency group, a job timeout and a module cache ([#42]). A superseded
  push no longer runs the full chain to completion, a wedged runner is bounded at 25
  minutes rather than the 6-hour default, and the four pinned modules are restored from
  cache instead of downloaded on every run -- so a PowerShell Gallery blip no longer reds
  a build that has nothing wrong with it. The cache key names the exact pinned versions,
  with no `restore-keys`: a partial restore would hand the run a different version set
  than the one asked for, which is the class of failure #16 was. All four pins now live
  in one `env:` block, and the install step skips what the cache already provided and
  then asserts every required version is present.

## [0.2.2] - 2026-08-18
### Fixed
- **A run on a machine with two Pester versions reported a fake 100%** ([#16]). Mutants
  are evaluated in a child runspace, and that runspace resolved `Pester` by *name* --
  getting the newest version installed rather than the one the process had already
  loaded. Assemblies are per-process, so the child died on an incompatible `Pester.dll`,
  returned no verdict, and a mutant with no verdict was classified `Killed`. The result
  was a silent, perfect score over tests that never ran: no error, no failed test,
  nothing to notice. The child is now handed the loaded module's *path*, and a child
  that returns no verdict fails the run instead of counting as a kill.
- `Assert-PSMutationPester` no longer re-imports Pester when a suitable one is already
  loaded. `Import-Module Pester -MinimumVersion 5.0.0` is not the no-op it looks like:
  PowerShell re-resolves the name to the newest installed version and collides with the
  assembly already in the process, which aborted the run before the first mutant.

### Internal
- Config resolution (subtree/operator defaults, the per-mutant timeout, the
  baseline-green guard, the run-result shape) moved out of `Invoke-PSMutation` into a
  pure `PSMutation.Config.ps1`. No behaviour change; an empty `operators: []` still falls
  back to the defaults. The sandbox path plan moved there too, and gained unit tests.
- Line coverage is **100% for every source file**, measured in one whole-directory pass
  and enforced in CI by `tools/Measure-PSMutantCoverage.ps1`. The orchestrator was
  previously documented as unmeasurable; that diagnosis was wrong. Pester 6 defaults
  coverage to the Profiler tracer, a nested Pester run destroys it, and everything
  discovered afterwards reports near-zero. Breakpoints survive, so the gate sets
  `CodeCoverage.UseBreakpoints = $true`.
- Self-mutation now covers `PSMutation.Runner.ps1` and `Invoke-PSMutation.ps1` as well,
  and is 100% over 103 mutants. `tests/Runner.Tests.ps1` gained mocked equivalents of the
  per-mutant execution tests so it can cover the runner on its own: mutating a timeout
  mechanism produces mutants that *disable* the timeout, and against the real child
  runspace in `tests/Mutant.Tests.ps1` each of those ran to the outer deadline -- minutes
  apiece. The gate went from over twenty minutes to under three.
  `PSMutation.Sandbox.ps1` remains excluded, with the real reason recorded: its covering
  suite calls `Clear-PSMutationStaleSandbox`, and a baseline runs in-process, so the
  sweep reclaims the live run's own sandbox and turns the baseline red.
- The test estate is pinned to Pester **6.1.0** in `ci.yml` and `publish.yml`, and every
  CI step imports that exact version instead of letting the name resolve. CI previously
  pinned 5.8.0 while development happened on 6.1.0. `RequiredModules` still asks only for
  Pester >= 5.0.0 -- that is a promise about the *consumer's* Pester, and it is now
  checked by `tools/Test-PSMutantPesterCompatibility.ps1`, which runs a real mutation
  under the version the suite does not use and fails if nothing survives.
- The suite's assertions were migrated to the Pester 6 `Should-*` commands, and
  `Should.DisableV5` is now set so the classic syntax is an error rather than a
  convention. v6 has no `Should-NotThrow` by design -- an unhandled exception fails a
  test on its own -- so the five `Should -Not -Throw` sites now call the command
  directly and assert what it actually did (which branch it took, or its
  postcondition). The here-string fixtures written out as a consumer's test files stay
  on classic syntax deliberately: the compatibility guard runs one of them under Pester
  5.8.0, where `Should-*` does not exist, and `DisableV5` cannot reach them because each
  is executed by its own configuration built inside the module.
- `coverage.xml` is no longer tracked; it was committed by accident and shipped in 0.2.1.

## [0.2.1] - 2026-08-18
### Fixed
- **Concurrent runs no longer destroy each other's sandbox** ([#2]). The startup sweep
  deleted every `psmut-sandbox-*` directory in temp, so starting a second run pulled the
  first run's source files out from under it -- which surfaced later as a confusing
  missing-file error rather than as a concurrency problem. A sandbox is now reclaimed
  only when its owning process is gone, including the case where the process id has been
  recycled onto an unrelated process.

## [0.2.0] - 2026-08-17
### Added
- **`-RecheckFrom <report>`** — re-run only the mutants a previous report recorded as
  survivors, for the write-assertions-and-retry loop. It reports counts rather than a
  score (a filtered set has no denominator worth quoting), writes to
  `<report>.recheck.json` so a partial run can never overwrite the baseline, and
  applies no thresholds. Sound only for *additive* test changes — editing a test can
  revive a mutant a recheck never evaluates — and the console says so on every run.
- Reports now record `operators` and a `sourceHashes` map (SHA256 per mutated file).
  `-RecheckFrom` refuses to run when either has changed, because mutant ids are
  AST-walk positions: matching them against moved code would confidently recheck the
  wrong mutants.
- **`equivalents`** config map (`file:line:description` → reason) for mutants that
  provably cannot change behaviour, excluded from the denominator so
  `thresholds.break: 100` means "every catchable fault is caught". A declaration is a
  checkable claim, not a mute button: a blank reason is ignored, and the run **fails**
  if a declared mutant is killed or no longer exists — regardless of thresholds,
  including report-only mode. The exclusion count is printed beside the score and
  stored as `declaredEquivalent`, so a declared 100% never reads as an earned one.

### Fixed
- `Invoke-PSMutationLoop` threw on an empty candidate set. Reachable whenever a mutate
  file contributes no covered candidates, and on every recheck whose previous
  survivors are all dead.

### Changed
- CI now gates complexity using the **PSComplexity** module (a faithful cognitive
  metric), replacing the bundled `tools/Get-PSComplexity.ps1`. The two Fortigi modules
  dogfood each other: PSMutant's CI uses PSComplexity for its complexity gate, and
  PSComplexity's CI uses PSMutant to mutation-test itself.
- Pinned CI tooling (Pester 5.8.0, PSScriptAnalyzer 1.25.0) and SHA-pinned actions.

## [0.1.0] - 2026-07-03
### Added
- Initial release.
- AST-based mutation operators: binary operators (`-eq`↔`-ne`, `-and`↔`-or`,
  `+`↔`-`, …), boolean literals (`$true`↔`$false`), integer literals (`N`→`N+1`),
  quoted strings (`→ ''`, opt-in), and negation removal (`-not X`→`X`).
- Sandboxed execution — mutants run against a throwaway temp copy, so tracked source
  is never modified even if the run is killed.
- Per-mutant wall-clock timeout (cancellable runspace): a non-terminating mutant —
  e.g. a mutated loop body that defeats a guarded loop — is cut off and counted Killed
  instead of hanging the run. The loop-condition guard is a speed optimisation on top.
- Covered-lines-only filtering (Pester code coverage), per-file test mapping.
- JSON report + console summary; report-only or `thresholds.break` gating.
- `Invoke-PSMutation`, `Get-PSMutationCandidate`, `Set-PSMutationText` exported.
