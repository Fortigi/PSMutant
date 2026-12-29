# The sandbox, and paths into and out of it

## The sandbox path is a security boundary, not just a scratch location

The sandbox used to be `$TMPDIR/psmut-sandbox-$PID`, and creating it began by removing whatever
was already there. On a shared machine that is a hole, and it was reproduced end to end rather
than argued about: another local user creates that path first as a symlink to a directory they
own, the victim's `Remove-Item` fails because the sticky bit protects the attacker's entry, the
failure is **non-terminating** so execution carries on, and `Copy-Item` writes the source through
the link.

`fs.protected_symlinks` does not save you here, which is the part worth remembering: it guards
only the **final** path component, and the planted symlink is an intermediate one. Confirmed with
two real users on a current kernel with the sticky bit set.

The exposure is larger than disclosure. The sandbox is where the tests **run from**, so whoever
controls that directory can substitute a source or test file between the copy and the run -- code
execution as the victim, from a directory they were merely allowed to create.

Three rules now, and none of them is decoration:

- **The name is unguessable.** `New-PSMutationSandboxName` appends 128 bits from
  `RandomNumberGenerator`, not `Get-Random` and not a GUID: those are about uniqueness, and the
  property needed is that an attacker cannot predict the next value. The process id stays in the
  name because the stale sweep identifies an owner by it.
- **An existing path is REFUSED, never cleared.** Clearing is what made the attack work. With an
  unguessable name a collision is not a case worth recovering from, so refusing is both safer and
  the more honest answer.
- **What was created is checked to be a plain directory.** A check followed by a create is a race;
  the post-creation check is what catches a path substituted inside it.

`Get-PSMutationSandboxOwnerId` still accepts the OLD `psmut-sandbox-<pid>` form, deliberately.
The suffix is what makes a name unguessable when it is *written*; reading one is a different
question, and refusing the legacy shape would orphan every sandbox left by a previous version the
moment this ships.

The sweep also skips reparse points now. Anyone can leave a symlink in temp named like a sandbox,
and recursively removing one asks the sweep to follow a path an attacker chose -- nothing this
module creates is ever a link, so skipping costs nothing and removes the sweep as a deletion
primitive.

**A temp folder with a wildcard character in its path is refused, not supported.** Measured with
Pester 6.3.0 on Linux and the temp folder `/tmp/t[1]`: under plain Pester, without PSMutant, a file
written to `TestDrive:` cannot be read back, so right tests fail there. Starting a worker process fails
too. Escaping every path of our own would still leave the first, and its red baseline blames the tests.

**Residual, and stated rather than left to be discovered:** the sandbox directory is created with
the process umask, so on a typical Unix box it is world-READABLE while the run lasts. Closing that
needs `File.SetUnixFileMode`, which is .NET 7 (PowerShell 7.3) and above this module's PowerShell 7.0 floor. The
unguessable name closes the write-through attack, which is the one with the proof of concept; a
reader still has to find the name first.

- **A folder is removed only when its name is that of a sandbox.** The removal deletes everything below its
  path. When a worker began to get a new copy during the run, one swapped comparison in that code, made by
  a mutant, passed it the temp folder that a test had named as the sandbox, and everything in temp was
  gone. The tests now use a folder of their own, and the removal refuses any other name.

- **Every path in a config is mapped into the sandbox, and the mapper checks where the path
  landed.** Not whether it contains `..` -- `src/../src/a.ps1` is `src/a.ps1` and was never
  ambiguous -- but whether the mapped result is still inside. The caller writes to whatever the
  mapper returns, so a path that escapes is mutated in the directory the sandbox exists to
  replace, and the promise that a hard kill cannot leave a mutant in tracked source then rests
  on a `finally` rather than on the real files never being opened for write.

  The check lives in the mapper because that is the single choke point both `mutate` and `tests`
  pass through, and because it runs before the baseline, so a bad path fails immediately instead
  of surfacing later as a red baseline.

- **Paths that leave the sandbox must be converted at ONE point, and the per-file tally is one of
  them.** `Select-PSMutationCandidate` works in the sandbox, so every `File` it reports is an
  absolute path under a temp directory whose name changes every run and which is deleted before a
  reader sees it. That value reached the report's `filesWithNoMutants` and the summary's uncovered
  caveat. `ConvertTo-PSMutationDisplayPerFile` converts once, in the wiring; the candidates keep
  their sandbox paths, because that is where the loop reads them.

- **Compare like with like when a key holds a path.** A baseline key is built from a result row's
  DISPLAY path -- repo-relative -- while the plan's mutate list is resolved to absolute sandbox
  paths. Comparing the two made every entry look like a file that had left the mutate list, so the
  scope-shrink fault fired on a completely clean run. Caught by an end-to-end run, not by any unit
  test, because every fixture on both sides used the same form.
