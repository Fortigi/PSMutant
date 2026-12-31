# Measuring coverage, and what counts as covered

## Measuring coverage

One invocation, the whole directory, no exclusions and no exempt files:

```powershell
./tools/Measure-PSMutantCoverage.ps1        # fails below 100%
```

**`CodeCoverage.UseBreakpoints = $true` is the load-bearing setting.** Pester 6 switched
coverage to the Profiler tracer by default, and a nested Pester run — which
`tests/EndToEnd.Tests.ps1` starts for real, because a full `Invoke-PSMutation` runs the
baseline suite — tears that tracer down. Every test file discovered after it then reports
almost nothing, which reads as a believable ~20% for files that are in fact fully
covered. Breakpoints survive the nested run.

It is a committed script rather than a snippet in `ci.yml` so that measuring by hand and
measuring in CI cannot drift. The figures here used to be folklore for exactly that
reason.

**This corrects two claims this file used to make.** Whole-directory coverage does *not*
mis-attribute across files, and `Invoke-PSMutation.ps1` is *not* unmeasurable. Both were
the same thing — the tracer being destroyed — observed on 6.1.0 while CI ran 5.8.0, which
only ever had breakpoints and so never saw it.

`src/PSMutation.Config.ps1` still exists for a good reason, just not that one: config
resolution is *decision* logic, and decisions are worth isolating, unit-testing and
self-mutating on their own terms. Keep new decisions there rather than in the body of
`Invoke-PSMutation`, which should stay wiring.

### Current state

| File | Coverage | Self-mutated |
|---|---|---|
| `PSMutation.Operators.ps1` | 100% | yes |
| `PSMutation.Report.ps1` | 100% | yes |
| `PSMutation.Sarif.ps1` | 100% | yes |
| `PSMutation.Recheck.ps1` | 100% | yes |
| `PSMutation.Pester.ps1` | 100% | yes |
| `PSMutation.Config.ps1` | 100% | yes |
| `PSMutation.Output.ps1` | 100% | yes |
| `PSMutation.Coverage.ps1` | 100% | yes |
| `PSMutation.Verdict.ps1` | 100% | yes |
| `PSMutation.Runner.ps1` | 100% | yes |
| `PSMutation.Preparation.ps1` | 100% | yes |
| `Invoke-PSMutation.ps1` | 100% | yes |
| `PSMutation.Sandbox.ps1` | 100% | yes |

`PSMutation.Sandbox.ps1` was for a long time the one file that could not be self-mutated, and this
table said so. Its covering suite calls `Clear-PSMutationStaleSandbox` for real, a self-mutation
baseline ran in-process and shared `$PID` with the sandbox it runs from, and the sweep used to
treat a directory holding its own process id as reclaimable -- so naming that suite deleted the live
run's sandbox mid-baseline. The carve-out is gone, a live sandbox survives its own sweep, and
`tests/Sandbox.Tests.ps1` and `tests/SandboxSweep.Tests.ps1` are its covering suites like any other.

- **A line is covered when the INNERMOST command spanning it ran** (#231). Pester attributes a
  command to the line it starts on, so with that alone every later line of a multi-line statement
  read as uncovered although the statement ran, and `coveredLinesOnly` dropped its mutants in
  silence. Measured on this repo before the fix: 24 skipped as uncovered, 23 of them on the
  continuation of a message built with `+`, while the coverage gate -- which counts commands --
  said 100%. After it: 6, every one a `param()` default.

  "Any command spanning it" would be the wrong fix, and the tempting one. A pipeline that ran spans
  the script block it hands to `ForEach-Object`, so that rule covers a body that never executed and
  hands its mutants to the loop to SURVIVE -- false survivors, which is worse than false skips
  because it sends someone to write a test for code that cannot be reached. The innermost command
  is the one whose verdict belongs to the line, which is why `Get-PSMutationCoveredLine` reads the
  MISSED commands as well as the executed ones. One pass with a stack, because extents from one
  parse nest or are disjoint: after popping what ended above a line, the top is its innermost
  command.

  The rule is proven against a REAL Pester coverage run in `EndToEndProjects.Tests.ps1`, not only against
  hand-built records in the covering suite -- the records are what make the covering suite cheap,
  and also what make it a claim about data Pester never produced. Confirmed it discriminates:
  restore the old collector and two of its four tests fail.

  **It surfaced four survivors the old rule had hidden**, all `+ -> -` on a continuation line of a
  thrown message, and all surviving for the same reason -- see the first trap under "Writing tests
  here". A `param()` default stays uncovered by design: no command spans it, so nothing Pester
  instruments can say whether it ran.

  **An argument of `[Parameter()]` or `[CmdletBinding()]` is the one exception, and it is read through the BODY.**
  `Mandatory = $true` sat on a line no command spans, so it was skipped as uncovered on every run
  and no test could change that -- 8 of the uncovered mutants in one consumer's run, all of them
  this. Not generating those candidates was the other option and was refused: they are real
  behaviour a test kills by calling without the parameter, and dropping them is the vacuous 100%
  in a new place. `Get-PSMutationParamAttributeRange` pairs each argument with its function's body
  lines, and `Test-PSMutantCovered` reads the argument as covered when one of those ran -- a call
  past parameter binding. Ids do not move, since the filter runs after numbering. It is an
  allowlist of those two because the binder reads them on every call. A validation attribute runs
  only when its parameter is BOUND -- measured: a call that omits the parameter never invokes it --
  so the body is no evidence, and counting `[ValidateRange(1, 10)]` as covered reported survivors of
  a check no test ran. A param DEFAULT was deliberately left alone, for
  the same reason -- it is evaluated only when its parameter is NOT bound.

- **One decision, read twice, when two answers cannot be allowed to differ.**
  `Test-PSMutationCoverageNeeded` drives both the baseline's tracer and the candidate filter. As
  two decisions they could disagree, and one disagreement is silent and fatal: a filter with no
  coverage behind it keeps NO candidate, so a recheck evaluates nothing and reports that none of
  the previous survivors are still alive. The waste this closes -- coverage nothing reads -- is
  the harmless disagreement; the other one is not.
