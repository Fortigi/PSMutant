# Running the self-mutation gate while developing

## Running the self-mutation gate while developing

The gate is several hundred mutants and a handful of minutes, nearly all of it re-proving
files nobody edited. `tools/New-PSMutantScopedConfig.ps1` narrows the real config to the
files in the current change and writes an untracked `psmutant.scoped.config.json`:

```powershell
./tools/New-PSMutantScopedConfig.ps1 -Run          # vs main, committed and uncommitted
./tools/New-PSMutantScopedConfig.ps1 -Since HEAD   # uncommitted only, the tightest loop
```

One file scopes to about 80 mutants and half a minute, against 400-odd and several minutes
for the whole set.

**The full set need not run locally.** CI runs it over several machines, faster than one machine
can, and a pull request cannot pass without it. A survivor outside the changed files then shows up
in CI and costs another push; that is accepted. Locally there are three cheaper answers, and they are
not interchangeable:

| Situation | Use | Cost |
|---|---|---|
| changed a file, want to know if it is still clean | `New-PSMutantScopedConfig.ps1 -Since HEAD` | ~80 mutants, ~30s |
| just fixed a survivor, want to know if it is dead | `-RecheckFrom <report>` | the survivors only, seconds |
| about to push, or opening a PR | `New-PSMutantScopedConfig.ps1 -Run` | every file the branch changed |

The middle row is the one that gets forgotten, and it is the one this module exists to
provide. A recheck seeded from the last report evaluates **only** what survived, skips
declared equivalents -- no test can kill those, so re-evaluating them is guaranteed-wasted
work -- and answers in seconds. Measured on this repo: 4 survivors in the report, 1 actually
re-evaluated, **19.2s**, against **~9 minutes** for the full sweep that answers the same
question.

Verifying one mutant does not need the whole suite either. The config maps each source file
to one covering suite, so `Config.Tests.ps1` is 101 tests in 4.6s where the whole `tests/`
directory is 546 in 49s. Apply the mutant by hand, run that one file, restore.

**Run the suite the way CI runs it, which means `$ErrorActionPreference = 'Stop'`.**

```powershell
$ErrorActionPreference = 'Stop'
Invoke-Pester -Configuration $cfg
```

A developer shell defaults to `Continue`; the workflow steps run under `Stop`, and the difference
is not cosmetic. Under `Stop` a failing `Import-Module` in a `BeforeAll` becomes terminating, so
Pester marks every test in the block Failed and attaches the error to the **container** rather than
to the test -- which means `$test.ErrorRecord` is EMPTY, and any code reading a reason off it gets
nothing. That is a real difference in behaviour, not in formatting.

It cost three pushes to find. A fixture went red on both CI legs while passing locally, and the
first two fixes each addressed a different plausible cause -- Pester's wording, then a leading blank
line -- without reaching it. One line in front of `Invoke-Pester` reproduces both legs on the
machine you are standing on.

The general shape, which is worth more than the specific bug: **the environment differences that
matter are the ones that change control flow**, not the ones that change text. `$ErrorActionPreference`,
`$PSNativeCommandUseErrorActionPreference` and strict mode all belong on that list; a locale or a
console width does not.

**CI is the LAST gate, not the first.** It exists to catch what local checking cannot see --
the other operating system, the pinned dependency set, and the interaction between gates. A
Linux-only defect shipped green from a Windows machine this way: a hard-coded backslash in a
path normaliser, which is a no-op on Linux and therefore invisible to the very gate that would
have caught it. None of that is reproducible here.

So do not push in order to find out whether something works. A red CI should be a surprise
worth investigating, not a step in the loop -- `publish.yml` requires CI green for the exact
commit, and a signal that fires routinely stops being a signal. Run the cheap local checks
always, the scoped mutation run before a pull request, and expect CI green.

The corollary is a gap worth knowing: when CI's mutation gate does fail, it prints
`Self mutation score: 99.8% (532/533)` and nothing else. `-Quiet` is all-or-nothing and the
run result carries no survivor list, so the one number a backstop produces cannot say what
failed. That is #54's subject, and until it is fixed the answer is a local `-RecheckFrom`.

**A scoped run is never the gate, and every part of this is built to keep that true.** Its
score describes the files it mutated, not this project, so it can be a confident 100% over
a change that broke something two files away. The output is untracked, it writes to its own
`reportPath` so it cannot overwrite the artifact CI reads, it prints the files it left out
by name, and the generated config says so in a `_comment`. The real config runs in CI, on every pull request
that can change a verdict.

Two narrowing decisions are worth knowing. A changed **test** file pulls in the source it
covers, because writing the assertion that kills a survivor is exactly the edit whose effect
you want to see. And declarations are subset with the files -- carrying the full set into a
narrowed run means every declaration for an out-of-scope file matches no mutant, which fails
the run for a reason that has nothing to do with the change.

The narrowing itself is a pure function in `tools/ScopedConfig.ps1` with tests, for the same
reason the gate decisions are: `tools/` is outside `sandboxSubtrees` and is never mutated, so
tests are the only thing standing between a scoping bug and a fast green run that measured
less than it claimed.
