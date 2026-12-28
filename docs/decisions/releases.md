# Conventions, versions and release notes

## Conventions

- Branches: `feature/<name>` or `bugfixes/<name>`, PR into `main`. One issue per branch.
- **Version**: bump `ModuleVersion` in `PSMutant.psd1` in the PR. `publish.yml` refuses
  to publish when the git tag and `ModuleVersion` disagree. Bugfix → patch, new surface
  → minor.
- **Unless the change ships nothing, in which case it takes neither a bump nor a CHANGELOG
  entry.** `publish.yml` stages `PSMutant.psd1`, `PSMutant.psm1`, `src`, `schemas`, `LICENSE`
  and `README.md`. A branch touching only `.github/`, `tools/`, `tests/`, a config or this file
  leaves the repo at version N building a module byte-identical to the gallery's N, so there is
  nothing for a consumer to observe. The release gate refuses entries under `[Unreleased]` above
  a published `ModuleVersion` and is right to -- that is two people installing "N" and getting
  different code -- but its advice to bump applies when something SHIPPED changed. Otherwise
  drop the entry rather than claim a release. A pin bump is the usual case.

  This rule was learned here, on the 0.5.0 parallel-workers branch, as a commit that dropped a
  changelog entry for a change that shipped nothing; the reasoning reached the sibling's
  CLAUDE.md before it reached this one.

  **A change to `README.md` alone takes no bump either**, although `README.md` is staged. Nothing a
  consumer runs is different, and a version that moves for a sentence tells every consumer to
  upgrade for nothing. The packaged README catches up at the next release that ships code. This is
  decided the same way in both Fortigi modules, which gate each other; a rule one states and the
  other contradicts is the drift the parity rules exist to stop for workflows.

  **A change to comments in `src/` alone takes no bump either**, although `src/` is staged, and for
  the same reason: nothing a consumer runs is different. The packaged files catch up at the next
  release that ships code. A comment-only change has no `### For consumers` entry to write, and the
  gate would force one that says nothing.
- `CHANGELOG.md` is maintained by hand here (unlike some projects, where automation owns
  it).
- **ASCII only** in `src/`, `tests/` and `tools/`. Non-ASCII without a BOM trips
  `PSUseBOMForUnicodeEncodedFile` and fails the lint gate.
- Keep each function under the complexity ceiling; the gate is per unit, not per file.
- **A ternary where it fits on ONE line, an `if`/`else` where it does not.** `$score = $total -gt 0
  ? [math]::Round(100.0 * $killed / $total, 1) : 0` reads better than the four-line form; the same
  conversion spread over three lines does not, and is worth refusing on readability alone.

  It is also worth refusing because **a multi-line ternary without backtick continuations is not a
  ternary**. `?` is an alias for `Where-Object`, so

  ```powershell
  $x = $c
      ? 'a'
      : 'b'
  ```

  parses cleanly as THREE statements with zero `TernaryExpressionAst` nodes. Verified against the
  AST rather than assumed from the fact that it compiled -- which is the whole problem with it, and
  the reason the one-line rule is the safe one rather than merely the tidy one.

- **A cut release that never ships keeps absorbing work, and nothing notices.** 0.5.0 had its
  heading dated and the manifest bumped, then fifteen commits landed under `## [Unreleased]` while
  it was never tagged -- so `v0.5.0` would have published a build whose notes described a sixth of
  it. Every gate passed throughout: `Test-PSMutantRelease.ps1` compares the manifest against the
  NEWEST NAMED section and is blind to an `Unreleased` above it, which is exactly the state to be
  blind to. Before adding to `Unreleased`, check that the version below it is on the gallery.

  **A release note is not a concatenation of PR summaries.** The block had reached 16254 characters
  against a 10600 gallery limit, and the per-PR notes that make a good pull request read as
  repetition end to end. The limit is the forcing function; `-Apply` regenerates the manifest field
  from the changelog, so the changelog is the only place to edit.

  **The gallery gets the HEADLINES, not the block.** It prints `ReleaseNotes` as plain text -- line
  breaks kept, no Markdown -- so the block arrived there as literal `**` and backticks broken
  mid-sentence. `ReleaseNotes` now holds each consumer entry's bold opening sentence, one line
  apiece, and a link to the GitHub release, whose body `publish.yml` takes from the same CHANGELOG
  section where GitHub renders it. An entry is a paragraph that OPENS bold; the gate refuses a block
  that does not, because its first entry would vanish from the list. The sibling repo does the same.
