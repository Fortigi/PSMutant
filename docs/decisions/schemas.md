# The published schemas and their versions

## The two published schemas

`schemas/` holds the formats this module exchanges with the outside world, and both ship in
the package -- the staging `Copy-Item` in `publish.yml` is the single place that decides
whether they travel, and `tools/Test-PSMutantPackage.ps1` fails if they do not arrive.

- **`config.schema.json` is the config format** -- and not a description of it. The module
  READS it: `Get-PSMutationConfigKey` takes the key names and the threshold sub-keys from
  it, and `Get-PSMutationConfigTypeFault` validates against it with `Test-Json`. There is no
  second copy in PowerShell to fall out of step, because there is no second copy.
- **`report.schema.json` is the report format**, covering both shapes.

**What stays in code is only what a schema cannot say**, and each earns its place by giving
a better answer than the schema would:

| In code | Because the schema would say |
|---|---|
| nearest-name suggestion for an unknown key | "property not allowed" -- which does not say `break` when you wrote `brake` |
| `mutate` / `tests` missing or empty | "required properties are not present" -- true, and it teaches nothing |
| operator names, checked against the operator map | it would need the vocabulary copied out of the map, which is the drift this move removed |

**The ORDER those run in is the message quality**, so do not reshuffle
`Assert-PSMutationConfig` casually: name, then missing-or-empty, then the schema. Absence
and emptiness come before the type check because they are about the *value*, not its kind;
an object in `mutate` falls through to the schema and is named as a type error, which is the
better answer for that one.

**The module now depends on a data file at run time**, which nothing in `src/` did before.
Two consequences, both handled and both easy to undo by accident:

- `Get-PSMutationConfigSchema` **throws, naming the path**, when the schema is absent. A
  validator that skips when it cannot find its schema accepts every config, including the
  ones this exists to catch. The package smoke test asserts both schemas ship.
- `psmutant.self.config.json` copies `schemas` into the sandbox. A sandboxed `src/` that
  cannot find the schema refuses every config and turns the baseline red before a mutant is
  tried.

Three things about the schemas worth knowing before editing either:

- **Validate the FILE, not a parsed object**, for reports. `ConvertFrom-Json` re-types the
  ISO-8601 `generatedAt` into a `[datetime]`, so the string the schema describes is gone by
  the time PowerShell hands you an object. The config path re-serialises instead, because
  the caller holds an object and a config has no field that survives the round trip badly.
- **`Test-Json` silently ignores `not`.** The obvious spelling of "a recheck must not carry
  a mutationScore" is a clause that can never fire. It is written as
  `"properties": { "mutationScore": false }`, which NJsonSchema does honour. Verify any new
  keyword the same way -- a schema rule that cannot fire looks exactly like one that passes.
- **Prefer a type union to `oneOf`.** `oneOf` reports a failure in every branch as a
  sub-error, so an unrelated mistake elsewhere in the file drags a bogus complaint about
  this key along with it and points the reader at a line that is fine. `"type": ["array",
  "string", "null"]` with `items` says the same thing with one accurate error.

Additional properties are permitted in the **report** schema on purpose: `schemaVersion`
changes when a field changes meaning, disappears or becomes required, never when an optional one is added, so a consumer
validating against it survives a release that records more. That is also why the exact field
lists stay pinned in the tests -- the schema states the guaranteed **minimum** for
consumers, and the literal lists keep *widening* a deliberate act on our side. The **config**
schema is the opposite: `additionalProperties: false`, because an unrecognised key there is
a typo that would otherwise weaken the run in silence.

Two things about the report schema worth knowing before editing it:

- **Validate the FILE, not a parsed object.** `ConvertFrom-Json` re-types the ISO-8601
  `generatedAt` into a `[datetime]`, so the string the schema describes no longer exists by
  the time PowerShell hands you an object.
- **`Test-Json` silently ignores `not`.** The obvious spelling of "a recheck must not carry
  a mutationScore" is a clause that can never fail. It is written as
  `"properties": { "mutationScore": false }` instead, which NJsonSchema does honour --
  verified, because a schema rule that cannot fire is exactly the kind of quiet
  non-enforcement this repo exists to distrust. Check any new keyword the same way.

Additional properties are permitted in the report schema on purpose. `schemaVersion` changes
when a field changes meaning or disappears, never when one is added, so a consumer
validating against it survives a release that records more. That is also why the exact
field lists stay pinned in the tests: the schema states the guaranteed **minimum** for
consumers, and the literal lists keep *widening* a deliberate act on our side. Two
assertions, two different claims.

- **A schema field may become REQUIRED without moving `schemaVersion` while that version has never
  shipped.** `testFiles` is required on a Partial report, and the rule that a field becoming
  required moves the number is about documents that would stop validating -- `v0.4.0` carried
  `schemas/v1` alone, so no v2 document exists anywhere and none can be invalidated. An unshipped
  schema is still being designed. Check `git ls-tree v<last tag> -- schemas/` before assuming
  otherwise; the first draft of this reasoned from the version number rather than from the tag and
  got it backwards.

  It caught something immediately, which is the argument for making it required rather than
  trusting the writer: a hand-built partial fixture in `EndToEnd.Tests.ps1`, doctored out of the
  recheck report, had no `testFiles` and stopped validating -- while a real partial report still
  did. That fixture is now the document a real interrupted run writes.

- **`Test-Json` reports the FIRST unsatisfied `if` among several branches, not the one that
  rejected.** The recorded trap was "a conditional schema reports the arm it did NOT take"; this is
  it one layer deeper. Measured: a report carrying `carriedOverUnverified` without `resumed` is
  refused by the branch requiring the pair, and the entire message is `Required properties
  ["mode"] are not present` -- an `if` every full report leaves unsatisfied, naming a field that
  is not the problem. Nothing about the new branch can fix that, so a test for such a rule asserts
  INVALIDITY and pairs it with a valid document; asserting on the message would be pinning noise.

- **A conditional schema reports the arm it did NOT take, so key it on the common shape.** The
  full/recheck split was `if` on the presence of `mode`; a full report missing any one disclosure
  failed the `else` and the validator reported the `if`'s requirement -- `Required properties
  ["mode"] are not present`, naming the one field whose presence would turn the document into a
  different kind of report. Following the message made things worse.

  Keyed on `mutationScore` instead, the same document reports the field that is actually missing.
  Measured both ways against `Test-Json`; the same documents are accepted and refused either way,
  only the diagnosis changes. This is the same defect CLAUDE.md already recorded one keyword along
  -- *"prefer a type union to `oneOf`, which reports a failure in every branch"* -- and the note was
  right about the principle while naming only one of the constructs that has it.

  **A test that a rule REFUSES something must start from a document the other rules accept.** The
  first version asserted that a partial carrying a score is refused, and it passed with the Partial
  rule deleted entirely -- the fixture was missing the full-run disclosures, so arm zero refused it
  first. Built from the real full report instead, the Partial rule is the only thing that can refuse
  it, and deleting the rule fails the test.

- **A schema `description` says what the field IS.** It is consumer-facing documentation shipped in
  the package, read by people validating a document who cannot see this repo. Design rationale goes
  in the code and the changelog. `filesMutated` shipped with 862 characters of argument in its
  description before this was noticed.

- **A new REQUIRED field is a schema version bump, not an addition.** The rule written in four
  places here said `schemaVersion` moves when a field changes meaning or disappears, never when one
  is added -- which is right for an optional field and wrong for a required one, because a document
  that was valid stops being valid. `filesWithNoCandidate` is the case: it belongs in the full-run
  disclosures on merit, so the version moved to 2 rather than the field being left optional to avoid
  moving it.

  `schemas/v1/report.schema.json` still ships beside v2 and `Test-PSMutantPackage.ps1` checks both,
  because an archived report says `schemaVersion: 1` and the schema shipped beside the new module is
  all a consumer who upgraded has. v2 sets `minimum: 2` rather than a const, so a v1 document fails
  on the VERSION -- the true reason -- while a future v3 still validates as long as it keeps these
  fields.

  The report's version and the survivor baseline's are independent constants. Bumping one must not
  re-version the other; a test pins the baseline at 1 while the report says 3.

  **Widening an ENUM is a version bump too** (v3, #252). A reader validating against the old schema
  rejects the new value, which is the same "valid document stops being valid" as a new required
  field. v2's mutant `Status` allowed `Killed | Survived` while the writer had always produced
  `TimedOut` for a timeout -- so every report with a timeout failed the schema shipped beside it,
  and no test fed one through `Test-Json`. v3 widened the enum once for everything the open issues
  needed (`CompileError`, `RuntimeError`, named as mutation-testing-elements names them), so the
  next status is not another bump. The lesson for the next schema edit: validate a document carrying
  EVERY value the writer can produce, not only the ones a happy-path fixture happens to contain.
