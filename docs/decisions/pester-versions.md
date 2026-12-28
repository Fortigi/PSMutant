# Which Pester runs, and for whom

## Pester: one version for the estate, any version for consumers

Two different things. Conflating them is what caused #16.

- **The test estate** is pinned to exactly **6.3.0** — `ci.yml`, `publish.yml`, and local
  development. Every CI step runs `Import-Module Pester -RequiredVersion` rather than
  letting the name resolve, so CI and your machine cannot end up on different Pesters.
  Bumping it means changing `.github/pins.env`, this file and the README together -- every
  workflow loads its versions from that one file, but the two documents write the number out
  in prose. Both copies are checked against `PESTER_VERSION` by `tests/GateDecisions.Tests.ps1`,
  this one through the exact sentence above -- reword it and that test fails, which is the
  intent. Older Pesters named elsewhere in this file are measurements, and are left alone.
- **The module** promises `Pester >= 5.0.0` in its manifest and has to drive whatever the
  consuming repo already has. The pin above narrows nothing about that.

The second promise is the fragile one, because it only breaks when **two** versions are
installed. Everything below lives in `src/PSMutation.Pester.ps1`, which exists so that the
answer to "which Pester" is given **once**: the two functions used to resolve it separately,
in two files, and if they had ever disagreed the process would validate one version and
mutate under another -- this same bug, from the inside.

- A child runspace resolves `Pester` by **name** and gets the newest installed, not the
  one this process loaded. Assemblies are per-process, so a mismatch kills the child
  outright. Fixed by `Get-PSMutationPesterPath`, which hands the child the loaded
  module's **path** (from the shared `Get-PSMutationLoadedPester`); the child script itself
  lives in `Get-PSMutationBoundedPesterScript` so that contract sits in one named place.
- `Import-Module Pester -MinimumVersion 5.0.0` is **not** a no-op when a satisfying Pester
  is already loaded — PowerShell re-resolves the name to the newest installed and
  collides. Fixed by `Assert-PSMutationPester`, which accepts what is already loaded.
- **The manifest must not declare Pester in `RequiredModules`.** `ModuleVersion` there is a
  *minimum*, satisfied by importing the newest installed — at **import** time, before either
  guard above can run. So `Import-Module PSMutant` then
  `Import-Module Pester -RequiredVersion 5.7.1` died on an assembly collision and left the
  caller on 6.1.0, while the same two lines in the other order worked fine (#30). Pester is a
  **run-time** dependency and `Assert-PSMutationPester` is the single place that enforces it.
  The price is that `Install-Module PSMutant` does not pull Pester in; that is the right trade
  for a module whose whole promise is running under *your* Pester, and it is stated in the
  manifest description, the README and the error message.

**Why this mattered more than a red suite.** A dead child returns no verdict, and
`Invoke-PSMutant` reads anything-but-`Passed` as a kill. So on any machine with two
Pesters the *shipped* module scored **every** mutant Killed and reported a silent,
perfect, entirely fake 100% — no error, no failed test. `Invoke-PSBoundedPester` now
throws instead of returning nothing, and the compatibility guard exists to make that
particular lie impossible: it runs a real mutation over a fixture whose deliberately weak
test **must** leave survivors, and fails if everything comes back killed.
