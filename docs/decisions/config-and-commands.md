# Config values, parameters and refusals

- **An unrecognised config key is an error, and the message names the key.** Every key is
  checked against `$script:PSMutationConfigKeys`, every `thresholds` sub-key and every
  operator name likewise, and the message offers the nearest valid name within two edits --
  two being what a transposition costs, beyond which a suggestion is a guess that sends the
  reader to fix a key that was never the problem.

  An **error**, never a warning: a warning in a CI log is indistinguishable from silence,
  and every failure in this class made the gate weaker while the run stayed green.
  `thresholds.brake` left the break gate unable to fail; a misspelled operator was dropped
  and then written into the report as though it had run, handing back the vacuous score #5
  exists to prevent. `_`-prefixed keys are exempt, because JSON has no comments and the
  shipped configs use them.

  **The type is checked too, and the schema is what checks it.** A wrong type does not
  error in PowerShell, it produces a confident wrong answer: a non-numeric `timeoutFactor`
  makes the timeout arithmetic yield *nothing*, and a timeout expiry is scored as a
  **kill**. `coveredLinesOnly` is milder and the same shape of bug -- any non-empty string
  is `$true`.

  **A `tests` key is checked differently, because the schema cannot check it.** Its keys are
  arbitrary file paths, so `additionalProperties` describes their VALUES and says nothing about
  their names -- and `"_comment": "prose"` is schema-VALID, because a bare string is a legal
  single test file. JSON Schema also cannot say "this key must appear in that array". So the rule
  lives in code and only in code: a `tests` key must name a file in `mutate`.

  It earns that place by what it catches. A key matching nothing was accepted, and did three
  quiet things: its test files still joined the baseline's set, its entry covered no mutant, and
  whichever file it was MEANT to name had no entry -- so every one of that file's mutants fell
  back to running the whole suite. Nothing failed. The run just got slower while the score stayed
  believable, which is #141's cost arriving by accident and unseen.

  It is checked in `Get-PSMutationSandboxPlan` rather than `Assert-PSMutationConfig`, beside the
  duplicate-mutate check and for the same recorded reason: the validator sees config STRINGS, and
  two spellings of one path are only equal once resolved.

  A `_`-prefixed key gets its own sentence in the message. Those are comments at the **top level**
  only -- somebody who has just written `_comment` beside `mutate` has no reason to expect the
  rule to change one level down, and this was found by doing exactly that.

  **Adding a key means editing `schemas/v1/config.schema.json`, and that is the whole list.**
  The key names, the threshold sub-keys and every type are read back out of the schema at
  run time, so there is no PowerShell copy to keep in step. Update the README table in the
  same commit; that one is still on you. (#24, #83, #84)

- **Never compare a raw config value; compare a resolved one.** Both of PowerShell's
  null coercions fail *open* -- `$anyNumber -ge $null` is `$true`, and `[bool]$null` is
  `$false` -- so an unresolved config value does not produce an error, it produces a
  confident wrong answer in whichever direction flatters the run.

  Both have already shipped. `[bool]$cfg.coveredLinesOnly` silently meant "mutate uncovered
  lines too" (#25), and `$Summary.Score -ge $Thresholds.high` printed **every** score green,
  `0%` included, for any config without colour bands (#40). Each config value gets a resolver
  in `PSMutation.Config.ps1` with a documented default. The one legitimate exception is a
  value whose *absence is meaningful* -- `thresholds.break` being unset means report-only --
  and that one guards with an explicit `$null -ne` before it compares.

  A corollary worth stating separately: a resolver tests `$null -ne`, not truthiness, whenever
  `0` or `''` is a legal setting. `Get-PSMutationScoreBand` has to, because a band of `0`
  means "never colour this red"; `Get-PSMutationOperatorList` deliberately does not, because
  an empty operator list means "use the defaults".

- **A documented default is pinned by a test, not by prose.** `tests/Config.Tests.ps1` has a
  Describe asserting every default the README config table claims, so the table cannot drift
  from the resolvers again. It had drifted twice: `sandboxSubtrees` was documented as a value
  the code never had, and `coveredLinesOnly` was documented `true` while the code had no
  resolver at all and `[bool]$null` gave `$false`.

  This is the enforceable half of "check the docs against the code". The rest still is not
  enforced -- when you change a threshold, an operator set or a message, grep `README.md`,
  `CLAUDE.md` and `examples/psmutant.config.json` in the same commit. (#25)

- **A default of FALSE needs no absent-key guard, and writing one is a survivor waiting to happen.**
  `Get-PSMutationCoveredLinesOnly` defaults TRUE, so it must branch to tell an absent key from an
  explicit `false`. `Get-PSMutationRecordEveryKiller` defaults false, and `[bool]$null` is already
  false -- so the same guard there is a branch whose two arms return the same value. Self-mutation
  reported it as a survivor on the first run.

- **A config is a declaration of intent; a baseline is recorded state.** The baseline lives in its
  own file, named by a config KEY rather than fixed, so a monorepo can keep one per package. A tool
  that rewrites its own config makes the user's hand-authored file something the machine edits, and
  then nobody can tell which lines a person meant.

- **A preview must not answer a different question than the run.** `-ListOnly` skips the baseline
  only when `coveredLinesOnly` is off, because that filter is part of what a run would actually
  mutate -- and it defaults to TRUE, so the ordinary preview does pay for one suite run. Two
  consequences worth keeping: the result carries `BaselineMeasured` rather than letting a caller
  infer it from the numbers, and a fixture that OMITS `coveredLinesOnly` is exercising the covered
  case, not the cheap one. The first version of that test proved the no-baseline path against a
  config that does not take it.

- **A changed file is matched by its real path, against every directory its name can be relative to.**
  Those are `-SourceRoot`, each directory above it that holds `.git`, and the same for the real path of
  `-SourceRoot`. The text of a name does not say which was meant, and a wrong choice is a pass over the
  file that changed; matching one too many only mutates a file that did not. The nearest `.git` alone is
  not enough: in a submodule that is the submodule's own.

  Links are followed the way each system does it, because `..` in a symbolic link's target means two things.
  Linux and macOS follow the links in front of it first. Windows takes `..` out of the text first, and reads
  the target from the name the link's folder was reached under: a junction keeps its name there, a symbolic
  link does not. Measured on windows-latest over 26 combinations of links, against the file Windows opens.
  .NET's `ResolveLinkTarget` would ask Windows itself, but PowerShell 7.0 and 7.1 do not have it.

  A junction can name its volume by an id, and a drive mounted in a folder always does. `Get-Item` gives that
  target without the `\\?\` in front, so it looks relative. The drive letter comes from `Win32_Volume`: an
  ordinary user can read it, and the registry's list of volumes leaves some of them out. A volume without a
  letter keeps its id. A file that is there and seems to lead to nowhere is refused, because a link was then
  read wrong, and a run that passes over it says nothing.

  A name that is no file is said and not refused, because a diff lists deleted files. More checks on the
  text would always leave gaps; asking the disk shows all of them. PSComplexity matches the same way.

  A PowerShell file that exists on another drive or share is refused. No link says that `X:` is
  `C:\repo`, so it cannot be matched, and said only in the output, `-Quiet` would hide it. PSComplexity
  first compares the sizes of the two drives; here every other drive counts, except one that a mutated file
  is really on. A file of another project is then refused too, which is loud and easy to fix.
  `\\?\C:\repo\a.ps1` is refused as well. A file on a drive that is not connected cannot be told from a
  deleted one, so it is only listed.

  The other way round, `mutate` can reach the project itself through a link to such a drive. The changed name is
  then right and matches nothing. It is not refused but matched, by name and content: two files that
  differ are never the same file, and one taken in wrongly only costs time. PSComplexity refuses there. A
  refusal here would also hit every project with a link to a really different drive. The file is mutated
  whole, because with two equal copies nobody can say whose changed lines count.

- **The line about names that are no file is shown with `-Quiet`** (Taeke, 2026-12-30, #398). For a damaged name
  or a submodule it is the only sign that nothing was checked, and runs in CI are often quiet. An optional
  field in the report was the other choice; nobody reads that of a run that passes.

- **A file twice in `mutate`, once through a folder link, is refused when both are paths and left out when a
  pattern found it** (#436). A path can be taken out of the config; a pattern cannot skip a link.
  A drive made with `subst` is no link, so there a file counts as the same one when it is on another drive and
  its name, both its times and its content are equal (#445). Content alone would leave out a file of a
  project with two equal copies. A copy on another drive that keeps both times, as robocopy makes, counts as the
  same file too. Its content is equal, so little is lost, and the run says so. A `tests` key with the name left out is refused, not moved to the kept name:
  both names can have a key.

- **Two files whose paths differ only in capitals are refused in `mutate`** (#447). Settings, equivalents and reports
  compare paths without looking at capitals, so a config means the same on Windows and Linux. Two such files would
  share one entry. A pattern used to take one of them in silence. In a list of tests both work, so both run.
  Whether they are two is asked of the disk, because a folder on Windows can tell capitals apart too.

- **A subtree that is a link to the top of a drive, or to the project or above, is refused** (#437). One copied
  384 GB to the temp folder before it was stopped. A limit on the size was considered: counting first costs
  time on every run, and any limit is wrong for some project. Links deeper in a subtree are not judged,
  because a package manager may put a link to the project there. The top of a network share is allowed: it
  is often an ordinary folder. Through a `subst` drive, the project and the folders above it are known by
  their two times (#445). When the project itself is on such a drive, the folders above the drive's own are
  not in its path. `subst` is then asked where the drive leads (#450), only for a subtree that is a link. It is
  asked again until the path stays the same, because that folder can be on such a drive too (#452).
  On a Dutch Windows an `é` is read back as another letter, because `subst` writes in another code page than the
  console's, and `subst` itself writes `a` for `ā` and `?` for a Japanese letter. The path then leads nowhere and
  nothing tells what the link holds, so it is refused, a harmless one too. PowerShell itself gives the folder
  behind a drive only for a network share. Windows' `QueryDosDevice` gives every name right, but needs C# through `Add-Type`, about 275 ms.

- **`-ChangedFile`, never `-ChangedSince <ref>`.** A diff is not a fact this module can compute:
  it needs a base, and every failure -- shallow clone, detached HEAD, wrong merge base -- happens
  in the CALLER's environment, several layers from where it can be fixed. The sibling module
  refused the same parameter for the same reason, and the two must not disagree.

  What earns its place is refusing an **empty list**: a `git diff` that fails prints nothing and
  exits 0, which taken at face value is a confident pass over zero mutants. A list holding files
  that are simply not in `mutate` is a docs-only pull request and passes, saying so. Conflating the
  two either fails every documentation change or passes every broken diff.

  That second case is also what a name **nobody could match** looks like, so three ways a real change
  read as a docs-only one are closed. A name git quoted is decoded. A `.ps1` or `.psm1` name outside
  ASCII, or with a `?`, that matches no file is refused: a console with another code page damaged it.
  Other missing files pass, because the documented command lists deleted files; PSComplexity refuses
  every missing PowerShell file and documents `--diff-filter=d` instead. And each name is read from the
  repository root as well as from `-SourceRoot`, because git prints it from the root and a package in
  a subfolder matched nothing. The root is found by looking for `.git`, without running git. Where a
  name fits both readings both files are mutated: choosing the wrong one would skip the change.

  Such a run scores 0 over 0, so `Get-PSMutationFailureReason` needs an explicit empty-scope arm
  before the threshold check, or a break threshold fails a pull request for having nothing to say.

- **Argument refusals are ONE ordered decision, not a run of guards** (`Get-PSMutationInputFault`).
  Three separate `if`s put the body over the complexity ceiling, and worse, left the order between
  them wherever somebody happened to write them. `-SourceRoot` is judged first because every other
  answer is relative to it: reporting a mode conflict first sends the reader to argue about
  switches while the root is the actual fault. Same shape as the sibling's `Get-PSCxScanFault`.

- **Probe a proposed parameter shape before adopting it.** The issue's suggested binding looked
  right and has a trap: piping FILES binds `-ConfigFile` by value AND `-SourceRoot` from the same
  object's `FullName`, so `Get-ChildItem *.json | Invoke-PSMutation` points the root at the config
  file. Ten lines in a throwaway function found it; reading the parameter attributes did not.

  A file as `-SourceRoot` was already refused -- by the sandbox check several steps later, naming
  a temp directory the reader has never seen. `Get-PSMutationSourceRootFault` names it at the
  source, which is the same misdiagnosis this module exists to end.

  `PSPath` is not aliased, for the reason the sibling records: it is provider-qualified, and every
  config path resolves against `-SourceRoot`.
