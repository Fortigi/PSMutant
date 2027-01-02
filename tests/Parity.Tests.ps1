# The CI parity gate's decisions.
#
# This file exists because of the shape of the thing it guards: every rule in ParityDecisions.ps1
# is a claim about text that is nearly always compliant, so a rule that stopped being able to fire
# would look exactly like a repository that passes. Each rule therefore gets a compliant fixture
# AND one that breaks precisely that rule -- the pairing this repo already requires of every
# "this is filtered" assertion, for the same reason.

BeforeAll {
    . (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'tools/shared/ParityDecisions.ps1')

    # A workflow that satisfies every rule. Single-quoted so ${{ matrix.os }} and $env: survive: in
    # a double-quoted here-string PowerShell reads ${ as the start of a variable name, and the
    # fixture would stop resembling the file it stands in for.
    function script:GoodCi {
        $t = @'
name: CI
concurrency:
  group: ci-ref
  cancel-in-progress: true
permissions:
  contents: read
jobs:
  test:
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - name: Load pinned versions
        run: |
          if (-not $pins[$k]) { throw ".github/pins.env is missing a value for $k" }
      - name: Install pinned modules
        run: |
          Install-Module Pester -RequiredVersion $env:PESTER_VERSION -Force -Scope CurrentUser
      - name: Tests
        run: |
          $cfg = New-PesterConfiguration
          $cfg.Should.DisableV5 = $true
      - name: Self-mutation
        if: steps.plan.outputs.selfmutation == 'true'
        run: ./gate.ps1
'@
        return @($t -split "`r?`n")
    }

    function script:GoodPublish {
        $t = @'
name: Publish
concurrency:
  group: publish
  cancel-in-progress: false
permissions:
  contents: read
jobs:
  publish:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
'@
        return @($t -split "`r?`n")
    }

    # One line changed, everything else compliant: a fixture that breaks two rules cannot tell you
    # which one fired. Contains, not -like -- an anchor here holds `os: [ubuntu-latest, ...]`, and
    # in a wildcard those brackets are a character class matching a single character, so the anchor
    # would silently match nothing and the test would assert against an unmodified file.
    function script:Broken {
        param([string[]]$Line, [string]$Find, [string]$Replace)
        $hit = $false
        $out = foreach ($l in $Line) {
            if (-not $hit -and $l.Contains($Find)) { $hit = $true; $l.Replace($Find, $Replace) } else { $l }
        }
        if (-not $hit) { throw "fixture anchor '$Find' not found -- the test would assert against an unchanged file" }
        return @($out)
    }

    function script:CiFact { param([string[]]$Line) Get-GateWorkflowFact -Name 'ci.yml' -Line $Line }
    function script:PubFact { param([string[]]$Line) Get-GateWorkflowFact -Name 'publish.yml' -Line $Line }

    function script:Faults {
        param([string[]]$Ci, [string[]]$Pub)
        $c = if ($Ci) { $Ci } else { GoodCi }
        $p = if ($Pub) { $Pub } else { GoodPublish }
        return @(Get-GateParityFault -Fact @((CiFact $c), (PubFact $p)))
    }
}

Describe 'Get-GateWorkflowCode' {
    It 'drops a trailing comment' {
        (Get-GateWorkflowCode -Line @('  timeout-minutes: 30 # generous')) -join '' |
            Should-Be '  timeout-minutes: 30'
    }

    It 'drops a whole-line comment' {
        (Get-GateWorkflowCode -Line @('   # Invoke-ScriptAnalyzer is NOT called here')).Trim() |
            Should-Be ''
    }

    It 'keeps a hash that opens no comment' {
        # The kept half. Without it a stripper that deleted every line from the first hash would
        # satisfy the two cases above, and every rule would then read a truncated workflow.
        (Get-GateWorkflowCode -Line @("if (`$t.StartsWith('#')) { continue }")) -join '' |
            Should-BeLikeString '*continue*'
    }
}

Describe 'Get-GateWorkflowFact' {
    It 'counts one job per runs-on' {
        (CiFact (GoodCi)).JobCount | Should-Be 1
    }

    It 'reads the matrix from the os list, not from every mention of a runner' {
        # `if: matrix.os == 'ubuntu-latest'` names a platform without adding a leg. Counting
        # mentions would read a Linux-only workflow with one conditional step as a matrix over two.
        $f = CiFact (Broken -Line (GoodCi) -Find 'os: [ubuntu-latest, windows-latest]' -Replace 'os: [ubuntu-latest]')
        $f.MatrixOs -join ',' | Should-Be 'ubuntu-latest'
    }

    It 'judges a uses: line before comments are stripped' {
        # The version comment is part of what that rule REQUIRES, so reading the stripped text
        # would report every correctly pinned action as unpinned.
        (CiFact (GoodCi)).UnpinnedUses.Count | Should-Be 0
    }

    It 'accepts a workflow of this repository without a pin, and not one of another' {
        # GitHub takes the first from the commit of the run, and refuses a pin on it.
        (CiFact (@(GoodCi) + '    uses: ./.github/workflows/other.yml')).UnpinnedUses.Count | Should-Be 0
        (CiFact (@(GoodCi) + '    uses: owner/repo/.github/workflows/other.yml@v1')).UnpinnedUses.Count | Should-Be 1
    }
}

Describe 'the guards every workflow owes' {
    It 'accepts a compliant workflow' {
        @(Get-GateWorkflowGuardFault -Fact (CiFact (GoodCi))).Count | Should-Be 0
    }

    It 'catches a job with no timeout' {
        @(Get-GateWorkflowGuardFault -Fact (CiFact (Broken -Line (GoodCi) -Find 'timeout-minutes: 30' -Replace 'x: 30'))) -join ' ' |
            Should-BeLikeString '*timeout-minutes*'
    }

    It 'catches a missing concurrency group' {
        @(Get-GateWorkflowGuardFault -Fact (CiFact (Broken -Line (GoodCi) -Find 'concurrency:' -Replace 'x:'))) -join ' ' |
            Should-BeLikeString '*concurrency group*'
    }

    It 'catches a missing permissions block' {
        @(Get-GateWorkflowGuardFault -Fact (CiFact (Broken -Line (GoodCi) -Find 'permissions:' -Replace 'x:'))) -join ' ' |
            Should-BeLikeString '*permissions block*'
    }

    It 'reports a file with no job once, and stops' {
        # Every other rule passes over a file this gate cannot read, so the one fault has to be the
        # shape failure rather than a silent clean bill.
        $f = @(Get-GateWorkflowGuardFault -Fact (CiFact @('name: nothing')))
        $f.Count | Should-Be 1
        $f[0] | Should-BeLikeString '*declares no job*'
    }
}

Describe 'how a workflow gets its tools' {
    It 'accepts a compliant workflow' {
        @(Get-GateWorkflowToolingFault -Fact (CiFact (GoodCi))).Count | Should-Be 0
    }

    It 'catches an action pinned to a tag' {
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) `
                        -Find 'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1' -Replace 'actions/checkout@v7'))) -join ' ' |
            Should-BeLikeString '*40-character SHA*'
    }

    It 'catches a SHA pinned with no version comment' {
        # The comment is the only thing saying WHICH version a SHA is, and a pin nobody can read is
        # a pin nobody updates.
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) -Find ' # v7.0.1' -Replace ''))) -join ' ' |
            Should-BeLikeString '*trailing comment*'
    }

    It 'catches an install that never asserts the pins arrived' {
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) -Find 'throw ".github/pins.env' -Replace 'Write-Host "'))) -join ' ' |
            Should-BeLikeString '*pins.env*'
    }

    It 'leaves a workflow that installs nothing alone' {
        # The paired half: the publish fixture loads no pins and installs no module, and must not be
        # failed for it. A rule that fired on every workflow would satisfy the case above without
        # proving the condition works at all.
        @(Get-GateWorkflowToolingFault -Fact (PubFact (GoodPublish))).Count | Should-Be 0
    }

    It 'catches a version written out instead of read from the pins file' {
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) `
                        -Find '-RequiredVersion $env:PESTER_VERSION' -Replace '-RequiredVersion 6.1.0'))) -join ' ' |
            Should-BeLikeString '*names a version literally*'
    }

    It 'catches a lint gate spelled out inline' {
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) `
                        -Find 'Install-Module Pester' -Replace 'Invoke-ScriptAnalyzer -Path ./src #'))) -join ' ' |
            Should-BeLikeString '*committed script*'
    }

    It 'catches a Pester configuration that does not disable the classic syntax' {
        # The rule that found another repository's real gap: its publish gate ran the suite with
        # classic Should syntax still legal, while its merge gate forbade it.
        @(Get-GateWorkflowToolingFault -Fact (CiFact (Broken -Line (GoodCi) -Find '$cfg.Should.DisableV5 = $true' -Replace '$cfg.Run.Path = 1'))) -join ' ' |
            Should-BeLikeString '*DisableV5*'
    }
}

Describe 'the rules that depend on which workflow it is' {
    It 'accepts a compliant pair' {
        (Faults).Count | Should-Be 0
    }

    It 'refuses to pass over an empty set' {
        # An empty set satisfies every per-workflow rule, which is the vacuous green this gate
        # exists to prevent elsewhere.
        @(Get-GateParityFault -Fact @()) -join ' ' | Should-BeLikeString '*compared nothing*'
    }

    It 'catches a publish that cancels itself' {
        (Faults -Pub (Broken -Line (GoodPublish) -Find 'cancel-in-progress: false' -Replace 'cancel-in-progress: true')) -join ' ' |
            Should-BeLikeString '*cannot be withdrawn*'
    }

    It 'catches a publish whose cancel flag is an expression rather than the literal false' {
        # An expression is right for CI and wrong here, and it is the value a copy-paste from
        # ci.yml brings with it.
        (Faults -Pub (Broken -Line (GoodPublish) -Find 'cancel-in-progress: false' -Replace 'cancel-in-progress: ${{ true }}')) -join ' ' |
            Should-BeLikeString '*must be the literal false*'
    }

    It 'catches a single-platform matrix' {
        (Faults -Ci (Broken -Line (GoodCi) -Find 'os: [ubuntu-latest, windows-latest]' -Replace 'os: [ubuntu-latest]')) -join ' ' |
            Should-BeLikeString '*windows-latest*'
    }

    It 'catches a ci workflow filtered by path' {
        # Inserted under the trigger the fixture does not have, so the rule reads the KEY wherever
        # it is indented rather than one exact layout.
        # Re-split, because the replacement adds LINES and the rules read one line per element.
        $ci = @((Broken -Line (GoodCi) -Find 'name: CI' -Replace "name: CI`n  pull_request:`n    paths-ignore:") -join "`n" -split "`n")
        (Faults -Ci $ci) -join ' ' |
            Should-BeLikeString '*filters its triggers by path*'
    }

    It 'catches a ci workflow whose expensive gates ignore the plan' {
        (Faults -Ci (Broken -Line (GoodCi) -Find "if: steps.plan.outputs.selfmutation == 'true'" -Replace "if: matrix.os == 'ubuntu-latest'")) -join ' ' |
            Should-BeLikeString '*read a gate plan*'
    }

    It 'does not count a plan named only in a comment' {
        # The comment-stripped text is what the rule reads, so prose about a plan is not a plan.
        (Faults -Ci (Broken -Line (GoodCi) -Find "if: steps.plan.outputs.selfmutation == 'true'" -Replace "# steps.plan.outputs.selfmutation")) -join ' ' |
            Should-BeLikeString '*read a gate plan*'
    }

    It 'catches fail-fast left on' {
        (Faults -Ci (Broken -Line (GoodCi) -Find 'fail-fast: false' -Replace 'fail-fast: true')) -join ' ' |
            Should-BeLikeString '*fail-fast*'
    }

    It 'catches a missing publish workflow' {
        @(Get-GateParityFault -Fact @((CiFact (GoodCi)))) -join ' ' |
            Should-BeLikeString '*No publish.yml*'
    }

    It 'catches a missing ci workflow' {
        @(Get-GateParityFault -Fact @((PubFact (GoodPublish)))) -join ' ' |
            Should-BeLikeString '*No ci.yml*'
    }
}

Describe 'this repository, right now' {
    It 'holds every capability the shared rule set names' {
        # The gate itself, against the real files. The synthetic cases above prove the rules can
        # fire; this proves they are satisfied here, and it is the assertion that fails when
        # somebody edits a workflow rather than this file.
        $dir = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath '.github/workflows'
        $facts = foreach ($f in Get-ChildItem -LiteralPath $dir -Filter *.yml -File) {
            Get-GateWorkflowFact -Name $f.Name -Line @(Get-Content -LiteralPath $f.FullName)
        }
        @(Get-GateParityFault -Fact @($facts)) -join "`n" | Should-Be ''
    }
}
