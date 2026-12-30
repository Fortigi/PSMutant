# Unit tests for config resolution -- the "what did the user ask for, and what do we do
# when they didn't say" decisions, and the validator that refuses a config asking for
# something this module does not understand.
#
# Also the covering suite for self-mutating src/PSMutation.Config.ps1 - keep it
# self-contained: the sandbox copies only src/ and tests/, so anything reaching for a file
# at the repo root proves nothing and leaves the file silently unmutated.

BeforeAll {
    $src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    foreach ($f in 'PSMutation.Operators.ps1', 'PSMutation.Sandbox.ps1', 'PSMutation.Config.ps1') {
        . (Join-Path $src $f)
    }
}

Describe 'Get-PSMutationSandboxPlan' {
    BeforeAll {
        $script:planRoot = Join-Path $TestDrive 'repo'
        $script:sb = Join-Path $TestDrive 'sandbox'
        # Two mutate files with DIFFERENT mappings, one of them naming two test files.
        # A plan that merged the entries, or kept only the last, would still look
        # right against the single-file config every other fixture here uses.
        $script:cfg = [pscustomobject]@{
            mutate = @('src/a.ps1', 'src/b.ps1')
            tests  = [pscustomobject]@{
                'src/a.ps1' = @('tests/a.Tests.ps1')
                'src/b.ps1' = @('tests/b1.Tests.ps1', 'tests/b2.Tests.ps1')
            }
        }
        $script:plan = Get-PSMutationSandboxPlan -Cfg $script:cfg -SourceRoot $script:planRoot -SandboxRoot $script:sb
    }

    It 'points every mutate path at the sandbox copy, never the tracked file' {
        # The headline guarantee of the tool. Hand back repo paths and the runner
        # splices mutants into tracked source, so a hard kill mid-run leaves a
        # mutated file staged in git.
        $expected = @('src/a.ps1', 'src/b.ps1') |
            ForEach-Object { [System.IO.Path]::GetFullPath((Join-Path $script:sb $_)) }
        $script:plan.Mutate | Should-BeCollection $expected
        $script:plan.Mutate | Should-NotContainCollection ([System.IO.Path]::GetFullPath((Join-Path $script:planRoot 'src/a.ps1')))
    }

    It 'keys the per-file test map by the SANDBOXED source path' {
        # Invoke-PSMutationLoop looks the mapping up by the candidate's file, which is
        # a sandbox path. Keyed by repo path every lookup misses, every file falls
        # back to the whole suite, and a run that should take minutes takes hours --
        # while still reporting the right score, so nothing looks wrong.
        $keyA = [System.IO.Path]::GetFullPath((Join-Path $script:sb 'src/a.ps1'))
        $keyB = [System.IO.Path]::GetFullPath((Join-Path $script:sb 'src/b.ps1'))
        $script:plan.TestsByFile.Keys | Should-ContainCollection $keyA
        $script:plan.TestsByFile[$keyA] |
            Should-BeCollection @([System.IO.Path]::GetFullPath((Join-Path $script:sb 'tests/a.Tests.ps1')))
        $script:plan.TestsByFile[$keyB] | Should-BeCollection -Count 2
    }

    It 'gathers every mapped test file into AllTests' {
        # AllTests is what the baseline runs. Drop one and the lines it covers are
        # never recorded, so with coveredLinesOnly on that source file yields no
        # candidates at all -- a vacuous 100% over code nothing mutated.
        $script:plan.AllTests | Should-BeCollection -Count 3
        $script:plan.AllTests |
            Should-ContainCollection ([System.IO.Path]::GetFullPath((Join-Path $script:sb 'tests/b2.Tests.ps1')))
    }

    It 'accepts a single covering test written as a bare string' {
        # ConvertFrom-Json yields a bare string rather than a one-element array when
        # the config names exactly one test, which is the common case.
        $cfg = [pscustomobject]@{
            mutate = @('src/a.ps1')
            tests  = [pscustomobject]@{ 'src/a.ps1' = 'tests/a.Tests.ps1' }
        }
        $plan = Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $script:planRoot -SandboxRoot $script:sb
        $key = [System.IO.Path]::GetFullPath((Join-Path $script:sb 'src/a.ps1'))
        $plan.TestsByFile[$key] |
            Should-BeCollection @([System.IO.Path]::GetFullPath((Join-Path $script:sb 'tests/a.Tests.ps1')))
        $plan.AllTests | Should-BeCollection -Count 1
    }
}


Describe 'Get-PSMutationSubtree' {
    BeforeAll {
        # Set HERE rather than at file level. A top-level $script: assignment runs during
        # DISCOVERY and never reaches the run phase, so this Describe was silently reading
        # whatever a sibling's BeforeAll had left in $script:tempRoot -- a fake repo under
        # TestDrive, not the temp path it names. It passed only because these assertions
        # check the FILE NAME and never the root, and it failed the moment the block was
        # run on its own.
        $script:tempRoot = [System.IO.Path]::GetTempPath()
    }
    It 'uses the subtrees the config names' {
        Get-PSMutationSubtree -SourceRoot $script:tempRoot -Cfg ([pscustomobject]@{ sandboxSubtrees = @('lib', 'spec') }) |
            Should-BeCollection @('lib', 'spec')
    }
    It 'falls back to the module convention when the config is silent' {
        # A consuming repo whose layout is src/ + tests/ should not have to say so.
        Get-PSMutationSubtree -SourceRoot $script:tempRoot -Cfg ([pscustomobject]@{}) | Should-BeCollection @('src', 'tests')
    }
    It 'wraps a single subtree as a list' {
        # JSON gives a bare string for a one-element array; the caller indexes it.
        Get-PSMutationSubtree -SourceRoot $script:tempRoot -Cfg ([pscustomobject]@{ sandboxSubtrees = 'onlysrc' }) |
            Should-BeCollection @('onlysrc')
    }
}

Describe 'Get-PSMutationTimeout' {
    It 'scales the budget with the baseline duration' {
        # 10s baseline x the default factor of 4.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{}) -BaselineSeconds 10 -Workers 1 | Should-Be 40
    }

    It 'never drops below the floor, however fast the baseline is' {
        # THE case this floor exists for. A 0.2s suite x 4 is under a second; as an
        # int budget that is 0, every mutant is cut off on time rather than on
        # behaviour, and the run reports a perfect score against tests that never
        # finished. The floor is what stops a fast suite scoring 100% for free.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{}) -BaselineSeconds 0.2 -Workers 1 | Should-Be 15
    }

    It 'refuses a budget the unmutated suite could not itself meet' {
        # The floor above prevents this for a DEFAULT config. Nothing prevented it for a
        # configured one: floor and factor both small resolve to 0, every mutant expires on
        # the clock, an expiry is scored as a kill, and the run reports 100% over tests that
        # never finished. Both configs below are taken from a run that did exactly that.
        $cfg = [pscustomobject]@{ timeoutFactor = 0.5; timeoutFloorSeconds = 0.5 }
        { Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 0.6 -Workers 1 } |
            Should-Throw -ExceptionMessage '*resolves to 0s*below the 0.6s*'
    }

    It 'names both keys and the consequence when it refuses' {
        # The reader has to know which of the two numbers to change, and why a budget that
        # looks merely small is actually fatal.
        $cfg = [pscustomobject]@{ timeoutFactor = 0.001; timeoutFloorSeconds = 0.5 }
        { Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 0.6 -Workers 1 } |
            Should-Throw -ExceptionMessage "*scored as a kill*'timeoutFloorSeconds' (currently 0.5)*'timeoutFactor' (currently 0.001)*"
    }

    It 'allows a budget exactly equal to the baseline' {
        # The boundary, and the whole difference between -lt and -le. A mutant given exactly
        # as long as the unmutated suite took is tight but not fatal; one given less is.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{ timeoutFactor = 1; timeoutFloorSeconds = 1 }) `
            -BaselineSeconds 30 -Workers 1 | Should-Be 30
    }

    It 'allows a one-second budget when the baseline is faster than a second' {
        # The lower arm of the same guard, and the case that fixes its constant in place.
        # With a sub-second baseline the minimum is 1, not the baseline -- so a budget of
        # exactly 1 is allowed. Raise that minimum to 2 and this config starts being refused
        # for no reason, which is a mutant nothing else here can catch.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{ timeoutFactor = 1; timeoutFloorSeconds = 1 }) `
            -BaselineSeconds 0.5 -Workers 1 | Should-Be 1
    }

    It 'reports the baseline to one decimal place' {
        # 0.66 rounds to 0.7 at one decimal and stays 0.66 at two, so this pins the
        # precision rather than merely the presence of a number. A message quoting
        # 0.66000000001s would be technically true and useless to read.
        $cfg = [pscustomobject]@{ timeoutFactor = 0.1; timeoutFloorSeconds = 0.1 }
        { Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 0.66 -Workers 1 } |
            Should-Throw -ExceptionMessage '*below the 0.7s*'
    }

    It 'still gives at least one second when the baseline is faster than a second' {
        # A sub-second baseline must not license a 0s budget just because it is larger than
        # the baseline: 0 is never a budget, whatever the arithmetic says.
        $cfg = [pscustomobject]@{ timeoutFactor = 0.1; timeoutFloorSeconds = 0.1 }
        { Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 0.2 -Workers 1 } | Should-Throw
    }

    It 'honours a configured factor and floor' {
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{ timeoutFactor = 10 }) -BaselineSeconds 10 -Workers 1 | Should-Be 100
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{ timeoutFloorSeconds = 60 }) -BaselineSeconds 1 -Workers 1 | Should-Be 60
    }

    It 'takes whichever of floor and scaled-baseline is larger' {
        # Both configured, so neither default can mask a wrong comparison: the floor
        # wins for a quick baseline and the scaled value wins for a slow one.
        $cfg = [pscustomobject]@{ timeoutFactor = 2; timeoutFloorSeconds = 30 }
        Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 5   -Workers 1 | Should-Be 30   # floor
        Get-PSMutationTimeout -Cfg $cfg -BaselineSeconds 100 -Workers 1 | Should-Be 200  # scaled
    }

    It 'multiplies the budget by the worker count' {
        # #62, and the direction is what matters. The baseline is measured ONCE, ALONE; N mutants
        # sharing the machine are slower for reasons that have nothing to do with the fault in
        # them, and an overrun is scored KILLED -- so a budget sized for a solo run turns
        # contention into kills and the score goes UP. A repo adopting parallelism to make the
        # gate affordable would watch its score improve with no way to tell that from better
        # tests.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{}) -BaselineSeconds 10 -Workers 4 | Should-Be 160
    }

    It 'does not scale the FLOOR with the worker count' {
        # The floor exists for suites so fast that the factor gives a near-zero budget, and a
        # fast suite is still fast under contention. Scaled, eight workers would give a 0.2s
        # suite two minutes per mutant and a wedged one would sit there for all of it.
        Get-PSMutationTimeout -Cfg ([pscustomobject]@{}) -BaselineSeconds 0.2 -Workers 8 | Should-Be 15
    }

    It 'returns whole seconds' {
        # The value is handed to a job timeout that expects an int.
        $t = Get-PSMutationTimeout -Cfg ([pscustomobject]@{ timeoutFloorSeconds = 1 }) -BaselineSeconds 2.6 -Workers 1
        $t | Should-HaveType ([int])
        $t | Should-Be 10
    }
}

Describe 'Get-PSMutationEditDistance' {
    # A table rather than one case per It: every arithmetic constant in the DP is a mutant,
    # and only a spread of exact distances tells a correct +1 from a +2.
    It 'measures <From> against <To> as <Expected>' -ForEach @(
        @{ From = 'mutate'; To = 'mutate';  Expected = 0 }   # identical
        @{ From = '';       To = 'abc';     Expected = 3 }   # pure insertion, and the empty-left path
        @{ From = 'abc';    To = '';        Expected = 3 }   # pure deletion, and the empty-right path
        @{ From = '';       To = '';        Expected = 0 }
        @{ From = 'mutat';  To = 'mutate';  Expected = 1 }   # the dropped letter from #24
        @{ From = 'brake';  To = 'break';   Expected = 2 }   # the transposition from #24
        @{ From = 'break';  To = 'brake';   Expected = 2 }   # symmetric, so neither side is privileged
        @{ From = 'kitten'; To = 'sitting'; Expected = 3 }   # the textbook case
        # Each a first character the other string repeats later: a loop started at 0 rather than
        # 1, or a row seeded at its far end, reads the string's last character as though it came
        # before the first, and these are the pairs where that changes the answer (#260).
        @{ From = 'a';      To = 'aab';     Expected = 2 }
        @{ From = 'ab';     To = 'b';       Expected = 1 }
        @{ From = 'aab';    To = 'a';       Expected = 2 }
    ) {
        Get-PSMutationEditDistance -From $From -To $To | Should-Be $Expected
    }
}

Describe 'Get-PSMutationNearestName' {
    It 'suggests the key a transposition came from' {
        # `brake` for `break` is THE motivating typo: it makes the break gate unable to
        # fail, and the two differ by a transposition, which costs two edits.
        Get-PSMutationNearestName -Name 'brake' -Candidates @('high', 'low', 'break') | Should-Be 'break'
    }

    It 'suggests the key a dropped letter came from' {
        Get-PSMutationNearestName -Name 'mutat' -Candidates @('mutate', 'tests') | Should-Be 'mutate'
    }

    It 'suggests nothing when nothing is close' {
        # A wrong guess is worse than none: it sends the reader off to change a key that
        # was never the problem. Three edits is already a different word.
        Should-BeNull -Actual (Get-PSMutationNearestName -Name 'zzzzzz' -Candidates @('mutate', 'tests'))
    }

    It 'prefers the closer of two plausible candidates' {
        # Discriminates "returns the first thing within range" from "returns the nearest".
        Get-PSMutationNearestName -Name 'tent' -Candidates @('tests', 'test') | Should-Be 'test'
    }

    It 'ignores case when matching' {
        Get-PSMutationNearestName -Name 'Mutate' -Candidates @('mutate', 'tests') | Should-Be 'mutate'
    }

    It 'suggests nothing at exactly the cutoff, so "near" stays near' {
        # kitten/sitting is three edits. Three is the first distance that must NOT produce
        # a suggestion, and it is the only input that tells `-lt 3` from `-le 3` or from a
        # cutoff of 4 -- every closer pair passes under all three.
        Should-BeNull -Actual (Get-PSMutationNearestName -Name 'kitten' -Candidates @('sitting'))
    }

    It 'suggests nothing when there are no candidates at all' {
        Should-BeNull -Actual (Get-PSMutationNearestName -Name 'mutate' -Candidates @())
    }
}

Describe 'Get-PSMutationUnknownKeyMessage' {
    It 'accepts a key that is known' {
        Should-BeNull -Actual (Get-PSMutationUnknownKeyMessage -Name 'mutate' -Known @('mutate', 'tests') -Where 'config')
    }

    It 'accepts an underscore-prefixed key as a comment' {
        # JSON has no comments. Both examples/psmutant.config.json and this repo's own
        # config use _comment / _operators / _timeout, so rejecting them would make the
        # validator reject the configs it ships with.
        Should-BeNull -Actual (Get-PSMutationUnknownKeyMessage -Name '_comment' -Known @('mutate') -Where 'config')
    }

    It 'rejects an unknown key, naming it, the suggestion and the valid set' {
        $why = Get-PSMutationUnknownKeyMessage -Name 'brake' -Known @('high', 'low', 'break') -Where 'thresholds'
        $why | Should-BeLikeString "*thresholds key 'brake'*"
        $why | Should-BeLikeString "*Did you mean 'break'?*"
        # The valid set matters as much as the suggestion: it is what makes the message
        # actionable when there is no near match to offer.
        $why | Should-BeLikeString '*break, high, low*'
    }

    It 'omits the suggestion when nothing is near, rather than guessing' {
        $why = Get-PSMutationUnknownKeyMessage -Name 'zzzzzz' -Known @('mutate') -Where 'config'
        $why | Should-BeLikeString "*config key 'zzzzzz'*"
        $why | Should-NotBeLikeString '*Did you mean*'
    }
}

Describe 'Assert-PSMutationConfig' {
    BeforeAll {
        # The smallest config that must pass. Tests below take this and break one thing,
        # so anything that fails is attributable to the change rather than the fixture.
        $script:valid = '{ "mutate": ["src/a.ps1"], "tests": { "src/a.ps1": ["tests/a.Tests.ps1"] } }'
    }

    It 'accepts a minimal valid config' {
        Assert-PSMutationConfig -Cfg ($script:valid | ConvertFrom-Json)
    }

    It 'accepts every key the README documents' {
        # Pairs with the rejection tests below: without a config exercising the whole key
        # set, a validator that rejected a legitimate key would still look correct.
        $all = '{ "mutate": ["a"], "tests": { "a": ["t"] }, "operators": ["BinaryOperator"],
                  "coveredLinesOnly": true, "sandboxSubtrees": ["src"], "timeoutFactor": 4,
                  "timeoutFloorSeconds": 15, "equivalents": {}, "reportPath": "r.json", "sarifPath": "r.sarif", "workers": 4,
                  "thresholds": { "high": 85, "low": 70, "break": 100 } }'
        Assert-PSMutationConfig -Cfg ($all | ConvertFrom-Json)
    }

    It 'refuses thresholds.brake, which otherwise makes the gate unable to fail' {
        # The sharpest case in #24. Get-PSMutationExitCode reads $Thresholds.break, so
        # `brake` returns exit 0 for a run with survivors -- a gate that can never fail,
        # and nothing said so.
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": { "a": ["t"] }, "thresholds": { "brake": 100 } }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*thresholds key 'brake'*Did you mean 'break'?*"
    }

    It 'refuses a misspelled top-level key, which otherwise fails somewhere unrelated' {
        # `mutat` used to surface as "Access to the path '...psmut-sandbox-16372' is
        # denied", which mentions neither the config nor the key.
        { Assert-PSMutationConfig -Cfg ('{ "mutat": ["a"], "tests": { "a": ["t"] } }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*config key 'mutat'*Did you mean 'mutate'?*"
    }

    It 'refuses a misspelled operator, which otherwise restores the vacuous score' {
        # The case that defeats #5: opt into ConditionForcing, misspell it, and the old
        # score comes back while the report records an operator that never ran.
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": { "a": ["t"] }, "operators": ["ConditionForceing"] }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*operators key 'ConditionForceing'*Did you mean 'ConditionForcing'?*"
    }

    It 'refuses a config with no mutate list' {
        { Assert-PSMutationConfig -Cfg ('{ "tests": { "a": ["t"] } }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*'mutate'*"
    }

    It 'refuses a mutate list that is present but empty' {
        # Distinct from the missing case: an empty list parses fine and produces a run
        # that evaluates nothing and scores a vacuous 100%.
        { Assert-PSMutationConfig -Cfg ('{ "mutate": [], "tests": { "a": ["t"] } }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*'mutate'*"
    }

    It 'refuses a config with no tests map' {
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"] }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*'tests'*"
    }

    It 'refuses a tests map that is present but empty' {
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": {} }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*'tests'*"
    }

    It 'accepts a config carrying underscore comment keys, as the shipped ones do' {
        # Kept inline rather than reading psmutant.self.config.json from the repo root:
        # the self-mutation sandbox copies only src/ and tests/, so a covering suite that
        # reaches outside them turns the baseline red. The real files are validated in
        # EndToEnd.Tests.ps1, which already imports the manifest and is deliberately not
        # a covering suite.
        $commented = '{ "_comment": "why", "_operators": "note", "mutate": ["a"],
                        "tests": { "a": ["t"] }, "_equivalentsComment": "note" }'
        Assert-PSMutationConfig -Cfg ($commented | ConvertFrom-Json)
    }
}

Describe 'Get-PSMutationIgnoreCall (#263)' {
    It 'is the logging commands when the config sets nothing' {
        # Assigned first: the comma-wrap that keeps an empty list whole nests when piped straight on.
        foreach ($json in '{}', '{ "ignoreCalls": null }') {
            $list = Get-PSMutationIgnoreCall -Cfg ($json | ConvertFrom-Json)
            $list | Should-BeCollection @('Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Host', 'Write-Progress')
        }
    }

    It 'is the list the config sets, and an empty list for []' {
        $list = Get-PSMutationIgnoreCall -Cfg ('{ "ignoreCalls": ["Write-Log"] }' | ConvertFrom-Json)
        $list | Should-BeCollection @('Write-Log')
        $none = Get-PSMutationIgnoreCall -Cfg ('{ "ignoreCalls": [] }' | ConvertFrom-Json)
        Should-BeTrue -Actual ($none -is [string[]])
        $none.Count | Should-Be 0
    }

    It 'refuses a list holding something other than a command name' {
        foreach ($bad in '[1]', '[""]', '"Write-Host"') {
            { Assert-PSMutationConfig -Cfg ("{ ""mutate"": [""a""], ""tests"": { ""a"": [""t""] }, ""ignoreCalls"": $bad }" | ConvertFrom-Json) } |
                Should-Throw -ExceptionMessage '*schema*'
        }
    }
}

Describe 'testsByConvention (#265)' {
    It 'lets tests be empty when it is on, and only then' {
        Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": {}, "testsByConvention": true }' | ConvertFrom-Json)
        foreach ($json in '{ "mutate": ["a"], "tests": {} }', '{ "mutate": ["a"], "tests": {}, "testsByConvention": false }') {
            { Assert-PSMutationConfig -Cfg ($json | ConvertFrom-Json) } |
                Should-Throw -ExceptionMessage "Config must set 'tests'*or {} with testsByConvention."
        }
    }

    It 'refuses a value that is not a boolean' {
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": { "a": ["t"] }, "testsByConvention": "yes" }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage '*schema*'
    }
}

Describe 'Get-PSMutationCoveredLinesOnly' {
    It 'defaults to true when the config omits it' {
        # The #25 defect. There was no resolver at all: the orchestrator cast the raw
        # value inline and [bool]$null is $false, so omitting the key silently opted into
        # mutating uncovered lines -- whose mutants are guaranteed survivors -- against a
        # README that has always promised true.
        Should-BeTrue -Actual (Get-PSMutationCoveredLinesOnly -Cfg ('{ "mutate": ["a"] }' | ConvertFrom-Json))
    }

    It 'honours an explicit false' {
        # Pairs with the default above: a resolver hardcoded to $true would pass that
        # test and fail this one.
        Should-BeFalse -Actual (Get-PSMutationCoveredLinesOnly -Cfg ('{ "coveredLinesOnly": false }' | ConvertFrom-Json))
    }

    It 'honours an explicit true' {
        Should-BeTrue -Actual (Get-PSMutationCoveredLinesOnly -Cfg ('{ "coveredLinesOnly": true }' | ConvertFrom-Json))
    }
}

Describe 'Get-PSMutationTimeoutRule' {
    It 'is the factor and the floor a config sets, or 4 and 15' {
        $r = Get-PSMutationTimeoutRule -Cfg ('{}' | ConvertFrom-Json)
        $r.Factor | Should-Be 4
        $r.Floor | Should-Be 15
        $r = Get-PSMutationTimeoutRule -Cfg ('{ "timeoutFactor": 2, "timeoutFloorSeconds": 9 }' | ConvertFrom-Json)
        $r.Factor | Should-Be 2
        $r.Floor | Should-Be 9
    }
}

Describe 'a config that still has killersFirst' {
    It 'stops with what to do about it, whether it says <Value>' -ForEach @(@{ Value = 'true' }, @{ Value = 'false' }) {
        # Ignored, the run would be right but the reader would believe the setting still works.
        Get-PSMutationNameFault -Cfg ("{ `"mutate`": [`"a.ps1`"], `"tests`": {}, `"killersFirst`": $Value }" | ConvertFrom-Json) |
            Should-Be "The config key 'killersFirst' no longer exists: it could count a surviving mutant as killed. Remove it. Every mutant now runs against its whole test files."
    }
}

Describe 'the defaults the README documents' {
    BeforeAll {
        # Set HERE rather than at file level. A top-level $script: assignment runs during
        # DISCOVERY and never reaches the run phase, so this Describe was silently reading
        # whatever a sibling's BeforeAll had left in $script:tempRoot -- a fake repo under
        # TestDrive, not the temp path it names. It passed only because these assertions
        # check the FILE NAME and never the root, and it failed the moment the block was
        # run on its own.
        $script:tempRoot = [System.IO.Path]::GetTempPath()
    }
    # Turns the README config table into a checkable claim. It has drifted twice: the table
    # said coveredLinesOnly defaulted to true when the code had no resolver at all, and
    # sandboxSubtrees to ["tools","test","setup"], a value the code never had.
    It 'defaults coveredLinesOnly to true' {
        Should-BeTrue -Actual (Get-PSMutationCoveredLinesOnly -Cfg ('{}' | ConvertFrom-Json))
    }

    It 'defaults sandboxSubtrees to src and tests' {
        Get-PSMutationSubtree -SourceRoot $script:tempRoot -Cfg ('{}' | ConvertFrom-Json) | Should-BeCollection @('src', 'tests')
    }

    It 'defaults timeoutFactor to 4 and timeoutFloorSeconds to 15' {
        # Read off one call each: the floor wins for a fast baseline, the factor for a slow one.
        Get-PSMutationTimeout -Cfg ('{}' | ConvertFrom-Json) -BaselineSeconds 0.5 -Workers 1 | Should-Be 15
        Get-PSMutationTimeout -Cfg ('{}' | ConvertFrom-Json) -BaselineSeconds 100 -Workers 1 | Should-Be 400
    }

    It 'defaults the colour bands to high 85 and low 70' {
        $band = Get-PSMutationScoreBand -Cfg ('{}' | ConvertFrom-Json)
        $band.High | Should-Be 85
        $band.Low | Should-Be 70
    }

    It 'defaults operators to the four expression operators' {
        Get-PSMutationOperatorList -Cfg ('{}' | ConvertFrom-Json) |
            Should-BeCollection @('BinaryOperator', 'BooleanLiteral', 'NumberLiteral', 'NegationRemoval')
    }
}

Describe 'Get-PSMutationScoreBand' {
    It 'defaults to 85 / 70 when the config has no thresholds at all' {
        # THE #40 case. These used to be read straight into the comparison, and any number
        # `-ge $null` is $true in PowerShell, so every score printed green -- including
        # `Mutation score: 0%` in a run that exits 0.
        $band = Get-PSMutationScoreBand -Cfg ('{ "mutate": ["a"] }' | ConvertFrom-Json)
        $band.High | Should-Be 85
        $band.Low | Should-Be 70
    }

    It 'defaults both when thresholds carries only break' {
        # The realistic shape, and the one a new adopter writes first: gating configured,
        # colours not. A resolver keyed on "is thresholds present" would pass the test
        # above and fail here.
        $band = Get-PSMutationScoreBand -Cfg ('{ "thresholds": { "break": 80 } }' | ConvertFrom-Json)
        $band.High | Should-Be 85
        $band.Low | Should-Be 70
    }

    It 'honours bands the config does set' {
        $band = Get-PSMutationScoreBand -Cfg ('{ "thresholds": { "high": 95, "low": 60 } }' | ConvertFrom-Json)
        $band.High | Should-Be 95
        $band.Low | Should-Be 60
    }

    It 'honours a band of zero rather than treating it as unset' {
        # Zero is falsy, so a truthiness test -- which is what every other resolver here
        # uses -- would silently substitute 85/70 for a deliberate "never colour this red".
        $band = Get-PSMutationScoreBand -Cfg ('{ "thresholds": { "high": 0, "low": 0 } }' | ConvertFrom-Json)
        $band.High | Should-Be 0
        $band.Low | Should-Be 0
    }

    It 'resolves each band independently' {
        # Pairs a set value with an unset one in a single config: a resolver that decided
        # both from one key would still pass every test above.
        $band = Get-PSMutationScoreBand -Cfg ('{ "thresholds": { "low": 40 } }' | ConvertFrom-Json)
        $band.High | Should-Be 85
        $band.Low | Should-Be 40
    }
}


Describe 'the schema the validator reads' {
    # Moving the config format into a data file buys one source of truth and costs a new
    # failure mode: the file can be absent. These pin that it fails LOUDLY, because a
    # validator that quietly skips when its schema is missing passes every config -- and the
    # configs it would have caught are the ones that report a number nobody measured.
    It 'looks for the schema beside src/, where the package puts it' {
        (Get-PSMutationConfigSchemaPath) | Should-BeLikeString '*schemas*config.schema.json'
    }

    It 'reads the schema once and remembers it' {
        # Not a performance assertion. The cache is the only thing standing between one file
        # read and one per config key checked, and a mutant that disables it is invisible in
        # every other test -- identical answers, quietly re-reading the file each time.
        $script:PSMutationConfigSchema = $null
        Mock Get-Content { '{ "type": "object" }' }
        Get-PSMutationConfigSchema | Out-Null
        Get-PSMutationConfigSchema | Out-Null
        Should-Invoke Get-Content -Exactly 1
    }

    It 'throws, naming the path, when the schema is not there' {
        $script:PSMutationConfigSchema = $null
        Mock Test-Path { $false } -ParameterFilter { "$Path" -like '*config.schema.json' }
        { Get-PSMutationConfigSchema } | Should-Throw -ExceptionMessage '*config schema is missing*config.schema.json*'
    }

    AfterEach {
        # The cache is module state, so a test that emptied it must not leave it empty for
        # the next one -- which would pass anyway, and hide that this one had any effect.
        $script:PSMutationConfigSchema = $null
    }
}

Describe 'a config value of the wrong type' {
    # Both of PowerShell's coercions fail OPEN, so a wrong type does not error -- it
    # produces a confident wrong answer in whichever direction flatters the run. These pin
    # the refusal for the kinds where that is true, and pin the ACCEPTANCE of the correct
    # value beside each, because a validator that refused everything would pass a
    # refusal-only test just as happily.
    BeforeAll {
        $script:ok = '{ "mutate": ["src/a.ps1"], "tests": { "src/a.ps1": ["tests/a.Tests.ps1"] } }'
        function Get-TestCfg { param([string]$Extra)
            $body = if ($Extra) { $script:ok -replace '}$', ", $Extra }" } else { $script:ok }
            return $body | ConvertFrom-Json
        }
    }

    It 'refuses a string where a number belongs, naming the key and what it found' {
        # The headline case. Get-PSMutationTimeout computes max(floor, baseline * factor);
        # with a non-numeric factor the multiplication yields NOTHING, so the per-mutant
        # deadline is empty -- and a timeout expiry is scored as a KILL. The run reports a
        # number it never measured, which is the failure this project exists to prevent.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"timeoutFactor": "four"') } |
            Should-Throw -ExceptionMessage "*schema*should be `"number, null`"*'/timeoutFactor'*"
    }

    It 'accepts a real number for the same key' {
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg (Get-TestCfg '"timeoutFactor": 2.5'))
    }

    It 'refuses a non-empty string where a boolean belongs' {
        # [bool]'yes please' is $true, so this silently means "mutate uncovered lines too"
        # -- the opposite of what someone typing "yes please" was reaching for is not even
        # the risk; the risk is that they get an answer and never learn it was not theirs.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"coveredLinesOnly": "yes please"') } |
            Should-Throw -ExceptionMessage "*schema*should be `"boolean, null`"*'/coveredLinesOnly'*"
    }

    It 'refuses 1 and 0 where a boolean belongs' -ForEach @(
        @{ Literal = '1' }
        @{ Literal = '0' }
    ) {
        # Both, because they are the two a JSON writer coming from another language reaches
        # for, and they coerce in opposite directions.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg "`"coveredLinesOnly`": $Literal") } |
            Should-Throw -ExceptionMessage "*schema*should be `"boolean, null`"*'/coveredLinesOnly'*"
    }

    It 'accepts a real boolean for the same key' -ForEach @(
        @{ Literal = 'true' }
        @{ Literal = 'false' }
    ) {
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg (Get-TestCfg "`"coveredLinesOnly`": $Literal"))
    }

    It 'refuses a string where the tests map belongs' {
        # A [string] has properties, so `"tests": "src/a.ps1"` passes the non-empty check
        # and then maps its Length as though it were a file.
        { Assert-PSMutationConfig -Cfg ('{ "mutate": ["a"], "tests": "src/a.ps1" }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*schema*should be `"object, null`"*'/tests'*"
    }

    It 'refuses a string inside thresholds' {
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"thresholds": { "break": "100" }') } |
            Should-Throw -ExceptionMessage "*schema*'/thresholds/break'*"
    }

    It 'still allows a threshold to be absent, which means report-only' {
        # Absence is meaningful here and must not be confused with a wrong type: an unset
        # thresholds.break is the documented way to ask for a report without a gate.
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg (Get-TestCfg '"thresholds": { "high": 85 }'))
    }

    It 'still allows an explicit null, for the same reason' {
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg (Get-TestCfg '"timeoutFactor": null'))
    }

    It 'still allows a single file written without a list' {
        # Every reader wraps with @(), so a one-file `"mutate": "src/a.ps1"` has always
        # worked. Type checking must not break configs that were never ambiguous.
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg ('{ "mutate": "src/a.ps1", "tests": { "src/a.ps1": ["t.ps1"] } }' | ConvertFrom-Json))
    }

    It 'refuses an object where a list belongs, which no wrapping rescues' {
        { Assert-PSMutationConfig -Cfg ('{ "mutate": { "a": 1 }, "tests": { "a": ["t"] } }' | ConvertFrom-Json) } |
            Should-Throw -ExceptionMessage "*schema*'/mutate'*"
    }

    It 'ignores the type of an _-prefixed key' {
        # JSON has no comments, so the shipped configs use _-prefixed keys for prose. They
        # are exempt from the unknown-key check and must be exempt from this one too.
        Should-BeNull -Actual (Assert-PSMutationConfig -Cfg (Get-TestCfg '"_comment": 42'))
    }

    It 'refuses a boolean where a number belongs, and says so' {
        # $true is not an [int] in PowerShell, so the numeric test would reject this on its
        # own -- but only by accident of type identity. The guard is explicit because a
        # later widening of that test ("accept anything that casts to a number") would
        # otherwise let `true` through as 1 and silently halve or double the timeout.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"timeoutFactor": true') } |
            Should-Throw -ExceptionMessage "*schema*should be `"number, null`"*'/timeoutFactor'*"
    }

    It 'refuses a list where a scalar belongs, and says so' {
        # Named as a list rather than as System.Object[], because the reader is looking for
        # square brackets in a file, not for a .NET type name.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"coveredLinesOnly": [true, false]') } |
            Should-Throw -ExceptionMessage "*schema*should be `"boolean, null`"*'/coveredLinesOnly'*"
    }

    It 'still checks the operators after a thresholds block that is fine' {
        # The two checks are separate loops, and the second only runs if the first falls
        # through. A first loop that returned on its opening property -- valid or not --
        # would swallow this operator, and a dropped operator is exactly how a file scores a
        # vacuous 100%: nothing mutates it, so nothing can survive.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"thresholds": { "high": 85 }, "operators": ["Nonsense"]') } |
            Should-Throw -ExceptionMessage "*Unknown operators key 'Nonsense'*"
    }

    It 'checks every operator in the list, not just the first' {
        # A valid name in front of an invalid one, because a loop that stops after the first
        # entry answers correctly for a single-operator config and silently drops the rest.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"operators": ["BinaryOperator", "Nonsense"]') } |
            Should-Throw -ExceptionMessage "*Unknown operators key 'Nonsense'*"
    }

    It 'reports a misspelled key as a misspelling, not as a wrong type' {
        # Order matters: an unknown key has no expected kind to be measured against, so
        # checking types first would answer a question the reader did not ask.
        { Assert-PSMutationConfig -Cfg (Get-TestCfg '"timeoutFacter": "four"') } |
            Should-Throw -ExceptionMessage '*timeoutFacter*timeoutFactor*'
    }
}

Describe 'the schema walk that words a config fault on every PowerShell (#289)' {
    # Test-Json on 7.6.7 writes no message for a fault inside a nested object or a list, so the
    # module finds the faults itself and words them as 7.5's Test-Json did. Each message below is
    # the one 7.5 gives for the same document, compared when this was written.
    BeforeAll {
        $script:schemaObj = Get-PSMutationConfigSchema | ConvertFrom-Json
        function script:Walk { param([string]$Json) @(Get-PSMutationSchemaFault -Value ($Json | ConvertFrom-Json) -Schema $script:schemaObj -Pointer '') }
        $script:base = '"mutate": ["a"], "tests": {}'
    }

    It 'names the JSON type of <Why>' -ForEach @(
        @{ Why = 'nothing'; V = $null; T = 'null' }
        @{ Why = 'a string'; V = 'x'; T = 'string' }
        @{ Why = 'a date-shaped string, which ConvertFrom-Json makes a [datetime]'; V = [datetime]::Now; T = 'string' }
        @{ Why = 'a boolean'; V = $false; T = 'boolean' }
        @{ Why = 'a list'; V = @(1); T = 'array' }
        @{ Why = 'an empty list'; V = [object[]]@(); T = 'array' }
        @{ Why = 'an object'; V = [pscustomobject]@{}; T = 'object' }
        @{ Why = 'a whole number'; V = [long]3; T = 'integer' }
        @{ Why = 'a whole number held as a double'; V = 2.0; T = 'integer' }
        @{ Why = 'a fraction'; V = 1.5; T = 'number' }
    ) {
        Get-PSMutationJsonType -Value $V | Should-Be $T
    }

    It 'escapes a key in a pointer as JSON pointers do' {
        Get-PSMutationSchemaPointer -Pointer '/tests' -Step 'src/a~b.ps1' | Should-Be '/tests/src~1a~0b.ps1'
    }

    It 'words <Why>' -ForEach @(
        @{ Why = 'a string inside thresholds, the case 7.6.7 left blank'; J = '"thresholds": { "break": "80" }'; M = @("Value is `"string`" but should be `"number, null`" at '/thresholds/break'") }
        @{ Why = 'a wrong type in a list in a map'; J = '"tests": { "src/a~b.ps1": [1] }'; M = @("Value is `"integer`" but should be `"string`" at '/tests/src~1a~0b.ps1/0'") }
        @{ Why = 'a fraction where an integer belongs'; J = '"workers": 1.5'; M = @("Value is `"number`" but should be `"integer, null`" at '/workers'") }
        @{ Why = 'an unknown key, at the top and in thresholds'; J = '"bogus": 1, "thresholds": { "brake": 1 }'; M = @("All values fail against the false schema at '/bogus'", "All values fail against the false schema at '/thresholds/brake'") }
        @{ Why = 'a key differing only in case, which is another key'; J = '"Workers": 1'; M = @("All values fail against the false schema at '/Workers'") }
        @{ Why = 'an operator not in the enum, which is case-sensitive'; J = '"operators": ["Nope", "BinaryOperator", "binaryoperator"]'; M = @("Value should match one of the values specified by the enum at '/operators/0'", "Value should match one of the values specified by the enum at '/operators/2'") }
        @{ Why = 'an empty string where one is required'; J = '"ignoreCalls": ["x", ""], "equivalents": { "k": "" }'; M = @("Value should be at least 1 characters at '/ignoreCalls/1'", "Value should be at least 1 characters at '/equivalents/k'") }
        @{ Why = 'a number under its minimum'; J = '"workers": -1'; M = @("-1 should be at least 0 at '/workers'") }
        @{ Why = 'a number at an exclusive minimum'; J = '"timeoutFactor": 0, "timeoutFloorSeconds": -2.5'; M = @("0 should be greater than 0 at '/timeoutFactor'", "-2.5 should be greater than 0 at '/timeoutFloorSeconds'") }
    ) {
        Walk "{ $($script:base), $J }" | Should-BeCollection $M
    }

    It 'names every missing required key at once, and judges no further a value of the wrong type' {
        Walk '{}' | Should-BeCollection @("Required properties [`"mutate`",`"tests`"] are not present at ''")
        Walk '{ "mutate": 5, "tests": ["x"] }' | Should-BeCollection @("Value is `"integer`" but should be `"array, string, null`" at '/mutate'", "Value is `"array`" but should be `"object, null`" at '/tests'")
        Walk '"just a string"' | Should-BeCollection @("Value is `"string`" but should be `"object`" at ''")
    }

    It 'names a single missing required key' {
        Walk '{ "mutate": ["a"] }' | Should-BeCollection @("Required properties [`"tests`"] are not present at ''")
    }

    It 'follows JSON Schema where the config schema has no example: <Why>' -ForEach @(
        # Shapes the config schema does not contain today, so the walk is right for the next key
        # that adds one -- and so each rule is judged by a test rather than by luck.
        @{ Why = 'minLength judges strings only'; V = '3'; S = '{ "minLength": 5 }' }
        @{ Why = 'additionalProperties true admits any key'; V = '{ "x": 1 }'; S = '{ "type": "object", "additionalProperties": true }' }
        @{ Why = 'no rule for a key admits it'; V = '{ "x": 1 }'; S = '{ "type": "object" }' }
        @{ Why = 'an array without items admits any item'; V = '[1, "a", null]'; S = '{ "type": "array" }' }
    ) {
        @(Get-PSMutationSchemaFault -Value ($V | ConvertFrom-Json -NoEnumerate) -Schema ($S | ConvertFrom-Json) -Pointer '').Count | Should-Be 0
    }

    It 'judges a key by the pattern it matches, before additionalProperties' {
        # The config schema's one pattern admits anything, so only a pattern with a rule shows the
        # rule is applied rather than skipped.
        $schema = '{ "type": "object", "patternProperties": { "^n_": { "type": "number" } }, "additionalProperties": false }' | ConvertFrom-Json
        Get-PSMutationSchemaFault -Value ('{ "n_a": "x", "n_b": 2 }' | ConvertFrom-Json) -Schema $schema -Pointer '' |
            Should-Be "Value is `"string`" but should be `"number`" at '/n_a'"
        # Matched case-sensitively, as a JSON Schema pattern is: N_c is not an n_ key.
        Get-PSMutationSchemaFault -Value ('{ "N_c": 2 }' | ConvertFrom-Json) -Schema $schema -Pointer '' |
            Should-Be "All values fail against the false schema at '/N_c'"
    }

    It 'judges a key two patterns match by the first of them' {
        $schema = '{ "type": "object", "patternProperties": { "^n_": { "type": "number" }, "^n_s": { "type": "string" } } }' | ConvertFrom-Json
        Get-PSMutationSchemaFault -Value ('{ "n_s": "x" }' | ConvertFrom-Json) -Schema $schema -Pointer '' |
            Should-Be "Value is `"string`" but should be `"number`" at '/n_s'"
    }

    It 'counts a required key as missing when only a key differing in case is there' {
        Walk '{ "Mutate": ["a"], "tests": {} }' |
            Should-BeCollection @("Required properties [`"mutate`"] are not present at ''", "All values fail against the false schema at '/Mutate'")
    }

    It 'wants at least one item where the schema says so, and no more' {
        Walk '{ "mutate": [], "tests": {} }' | Should-BeCollection @("Value should have at least 1 items at '/mutate'")
        @(Walk '{ "mutate": ["a"], "tests": {} }').Count | Should-Be 0
    }

    It 'accepts every value at its boundary, a comment key, and a whole number written as a fraction' {
        @(Walk "{ $($script:base), `"workers`": 0, `"timeoutFactor`": 0.000001, `"ignoreCalls`": [`"x`"], `"_note`": 1, `"`$schema`": `"s`", `"runTimeoutSeconds`": 2.0, `"reportPath`": `"2026-01-01T00:00:00`" }").Count | Should-Be 0
    }

    It 'gives the same verdict as Test-Json on every document here, on any PowerShell' {
        # Messages differ by version; the VERDICT does not, so that is what the two are held to.
        $schemaText = Get-PSMutationConfigSchema
        # Before PowerShell 7.4 Test-Json does not take 2.0 for a whole number, where the walk does.
        $whole = @(if (Test-Json -Json '2.0' -Schema '{ "type": "integer" }' -ErrorAction Ignore) { '{ "mutate": ["a"], "tests": {}, "workers": 2.0 }' })
        foreach ($j in $whole + @(
                '{ "mutate": ["a"], "tests": {} }', '{}', '{ "mutate": [], "tests": {} }', '{ "mutate": ["a"], "tests": {}, "workers": 1.5 }'
                '{ "mutate": ["a"], "thresholds": { "break": "80" }, "tests": {} }'
                '{ "mutate": ["a"], "tests": {}, "Workers": 1 }', '{ "mutate": ["a"], "tests": {}, "_x": 1 }'
                '{ "mutate": ["a"], "tests": { "a": [1] } }', '{ "mutate": ["a"], "tests": {}, "timeoutFactor": 0 }')) {
            $valid = Test-Json -Json $j -Schema $schemaText -ErrorAction SilentlyContinue
            (@(Walk $j).Count -eq 0) | Should-Be $valid -Because $j
        }
    }

    It 'refuses on the walk''s word alone, in the walk''s words' {
        Mock Test-Json { $true }
        Get-PSMutationConfigTypeFault -Cfg ('{ "mutate": ["a"], "tests": {}, "workers": -1 }' | ConvertFrom-Json) |
            Should-Be "The config does not match the PSMutant config schema: -1 should be at least 0 at '/workers'"
    }

    It 'falls back to Test-Json''s words for a fault the walk does not model, and passes when both do' {
        Mock Get-PSMutationSchemaFault { }
        Mock Test-Json { Write-Error 'The JSON is not valid with the schema: something else at ''/x'''; $false }
        Get-PSMutationConfigTypeFault -Cfg ('{ "mutate": ["a"], "tests": {} }' | ConvertFrom-Json) |
            Should-Be "The config does not match the PSMutant config schema: something else at '/x'"
        Mock Test-Json { $true }
        Should-BeNull -Actual (Get-PSMutationConfigTypeFault -Cfg ('{ "mutate": ["a"], "tests": {} }' | ConvertFrom-Json))
    }
}

Describe 'a config path answers for itself before anything uses it' {
    BeforeAll {
        # Set HERE rather than at file level. A top-level $script: assignment runs during
        # DISCOVERY and never reaches the run phase, so this Describe was silently reading
        # whatever a sibling's BeforeAll had left in $script:tempRoot -- a fake repo under
        # TestDrive, not the temp path it names. It passed only because these assertions
        # check the FILE NAME and never the root, and it failed the moment the block was
        # run on its own.
        $script:tempRoot = [System.IO.Path]::GetTempPath()
    }
    # Every other config value got a resolver; paths did not, so each failed in its own place
    # and its own way -- and none of the messages named the key that caused it.

    It 'refuses an empty path, naming the key' -ForEach @(
        @{ Value = '' }
        @{ Value = '   ' }
    ) {
        Get-PSMutationPathFault -Value $Value -Key 'reportPath' | Should-MatchString "reportPath"
    }

    It 'refuses a null path, naming the key' {
        # Outside the -ForEach on purpose. A $null in a Pester case hashtable does not bind
        # the variable, so `@{ Value = $null }` runs the body with $Value unset -- which tests
        # the empty-string arm a second time and leaves the null arm unexercised. The
        # self-mutation gate found it: `-or` flipped to `-and` and nothing failed.
        Get-PSMutationPathFault -Value $null -Key 'reportPath' | Should-MatchString "reportPath"
    }

    It 'refuses a path that is not a string' {
        Get-PSMutationPathFault -Value 42 -Key 'reportPath' | Should-MatchString 'must be a string'
    }

    It 'refuses a wildcard metacharacter, naming it' -ForEach @(
        @{ Path = 'sr[c]' }
        @{ Path = 'reports/m*.json' }
        @{ Path = 'a?b.ps1' }
    ) {
        # `[a]` is a character class that matches nothing, so Pester finds no files and the
        # run dies far away with a message naming neither the key nor the cause.
        Get-PSMutationPathFault -Value $Path -Key 'mutate' | Should-MatchString 'wildcard'
    }

    It 'accepts an ordinary path' {
        # The kept case. Without it a resolver that refused EVERY path would pass all of the
        # above, and no config would run at all.
        Should-BeNull -Actual (Get-PSMutationPathFault -Value 'src/Calc.ps1' -Key 'mutate')
    }

    It 'sees a path that escapes its root' {
        Should-BeTrue -Actual (Test-PSMutationPathOutsideRoot -Path '../outside' -Root (Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'))
    }

    It 'sees an escape in a path that resolves to exactly the parent' {
        # EXACTLY '..', not '../something'. The check is three clauses joined by -or, and
        # '../outside' satisfies the StartsWith clause on its own -- so it passes even when
        # the clauses are joined wrongly, and only a path whose relative form IS '..' can
        # tell the difference. A config naming the directory above the root lands here.
        Should-BeTrue -Actual (Test-PSMutationPathOutsideRoot -Path '..' -Root (Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'))
    }

    It 'does not see an escape in an absolute path that is inside the root' {
        # The kept half of the absolute pair. Without it, a resolver that called EVERY rooted
        # path an escape would pass the case below -- and refuse a config that names its files
        # by full path, which is a legal thing to write.
        $root = Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'
        Should-BeFalse -Actual (Test-PSMutationPathOutsideRoot -Path (Join-Path $root 'src/a.ps1') -Root $root)
    }

    It 'sees an escape in an absolute path that leaves the root behind entirely' {
        # The first clause on its own: an absolute path elsewhere is not under the root at
        # all, so relative-ising it returns something ROOTED rather than a '..' chain.
        # This failed on Linux and passed on Windows before the fix: the check joined an
        # already-rooted path onto the root, so /tmp/elsewhere/x.ps1 became
        # /tmp/anchor/tmp/elsewhere/x.ps1 and relativised to something INSIDE. An absolute
        # path in a config is legal, so that was a real hole, not a fixture artefact.
        $elsewhere = Join-Path ([System.IO.Path]::GetTempPath()) 'somewhere-else/x.ps1'
        Should-BeTrue -Actual (Test-PSMutationPathOutsideRoot -Path $elsewhere -Root (Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'))
    }

    It 'does not see an escape in a path that resolves back inside' {
        # `src/../src` is `src`. Matching on '..' as a string would reject a config that was
        # never ambiguous, which is why this asks for the resolved position instead.
        Should-BeFalse -Actual (Test-PSMutationPathOutsideRoot -Path 'src/../src' -Root (Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'))
    }

    It 'does not see an escape in a folder named .. and an invisible character' {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) 'anchor'
        Test-PSMutationPathOutsideRoot -Path "..$([char]0xAD)/a.ps1" -Root $root | Should-BeFalse
        Test-PSMutationPathOutsideRoot -Path '../a.ps1' -Root $root | Should-BeTrue
    }

    It 'refuses a sandboxSubtree that escapes the source root' {
        { Get-PSMutationSubtree -Cfg ([pscustomobject]@{ sandboxSubtrees = @('src', '../outside') }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage '*resolves outside the source root*'
    }

    It 'refuses a subtree that is a link to <Target>' -ForEach @(
        @{ Target = 'the project'; To = 'p' }
        @{ Target = 'a folder above the project'; To = '.' }
    ) {
        $base = [System.IO.Path]::GetFullPath((Join-Path $TestDrive "above-$([System.Guid]::NewGuid().ToString('N'))"))
        New-Item -ItemType Directory -Path (Join-Path $base 'p') | Out-Null
        $target = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($To, $base))
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $base 'p/all') -Target $target | Out-Null
        try {
            { Get-PSMutationSubtree -Cfg ([pscustomobject]@{ sandboxSubtrees = @('all/') }) -SourceRoot (Join-Path $base 'p') } |
                Should-Throw -ExceptionMessage "Config key 'sandboxSubtrees' names 'all/', a link to '$target'.*holds the project itself*or name that folder."
        }
        # Pester lists TestDrive through links, and would go round.
        finally { (Get-Item -LiteralPath (Join-Path $base 'p/all')).Delete() }
    }

    It 'judges a link that leads to <Real>' -ForEach @(
        @{ Real = 'P:\'; Refused = $true }
        # What a link to a volume without a drive letter leads to.
        @{ Real = '\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\'; Refused = $true }
        @{ Real = '\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\lib'; Refused = $false }
        # An ordinary shared folder can be a share of its own.
        @{ Real = '\\server\lib'; Refused = $false }
        @{ Real = 'P:\lib'; Refused = $false }
    ) {
        # Mocked, because a drive with a letter exists on Windows only.
        $root = [System.IO.Path]::GetFullPath($TestDrive)
        $script:leadsTo = $Real
        Mock Get-PSMutationRealPath { $Path }
        Mock Get-PSMutationRealPath { $script:leadsTo } -ParameterFilter { $Path -like '*lnk' }
        [bool](Get-PSMutationLinkAboveFault -Subtree 'lnk' -SourceRoot $root) | Should-Be $Refused
    }

    It 'refuses a link to <Case> through a drive made with subst' -ForEach @(
        @{ Case = 'the project'; Same = 'w/proj'; Other = 'X:'; Refused = $true }
        @{ Case = 'a folder above it'; Same = 'w'; Other = 'X:'; Refused = $true }
        @{ Case = 'neither'; Same = 'none'; Other = 'X:'; Refused = $false }
        # On one drive a folder has one path, so there equal times are chance.
        @{ Case = 'neither, with equal times,'; Same = 'w'; Other = 'C:'; Refused = $false }
    ) {
        # Mocked, because subst exists on Windows only.
        $script:base = [System.IO.Path]::GetFullPath($TestDrive)
        $script:sameAs, $script:drive = [System.IO.Path]::GetFullPath($Same, $script:base), $Other
        Mock Get-PSMutationRealPath { $Path }
        Mock Get-PSMutationRealPath { 'X:\proj' } -ParameterFilter { $Path -like '*lnk' }
        Mock Get-PSMutationPathRoot { $Path -eq 'X:\proj' ? $script:drive : 'C:' }
        Mock Get-PSMutationStamp { $Path -in 'X:\proj', $script:sameAs ? 'equal' : $Path }
        [bool](Get-PSMutationLinkAboveFault -Subtree 'lnk' -SourceRoot (Join-Path $script:base 'w/proj')) | Should-Be $Refused
    }

    It 'judges a link to <Case> when the project is opened through a drive made with subst' -ForEach @(
        @{ Case = 'a folder above the one the drive stands for'; Link = 'top'; Refused = $true }
        @{ Case = 'a folder beside it'; Link = 'top/lib'; Refused = $false }
    ) {
        # Mocked, because subst exists on Windows only.
        $base = [System.IO.Path]::GetFullPath($TestDrive)
        $script:leadsTo, $script:behind = [System.IO.Path]::GetFullPath($Link, $base), [System.IO.Path]::GetFullPath('top/w/proj', $base)
        Mock Get-PSMutationRealPath { $Path }
        Mock Get-PSMutationRealPath { $script:leadsTo } -ParameterFilter { $Path -like '*lnk' }
        Mock Get-PSMutationSubstPath { $script:behind }
        [bool](Get-PSMutationLinkAboveFault -Subtree 'lnk' -SourceRoot (Join-Path $base 'x/proj')) | Should-Be $Refused
    }

    It 'gives <Path> as <Expected>' -ForEach @(
        @{ Path = 'X:\proj\src'; Expected = 'C:\top\w\proj\src' }
        @{ Path = 'x:\proj'; Expected = 'C:\top\w\proj' }
        @{ Path = 'Y:\proj'; Expected = 'D:\proj' }
        @{ Path = 'Z:\proj'; Expected = '\\server\share\proj' }
        @{ Path = 'C:\proj'; Expected = 'C:\proj' }
        @{ Path = '/x/proj'; Expected = '/x/proj' }
    ) {
        function script:FakeSubst { 'Y:\: => D:\', 'X:\: => C:\top\w', 'Z:\: => UNC\server\share' }
        Get-PSMutationSubstPath -Path $Path -Command 'FakeSubst' | Should-Be $Expected
    }

    It 'gives a path as it is on a system without subst' {
        Get-PSMutationSubstPath -Path 'X:\proj' -Command 'no-such-command' | Should-Be 'X:\proj'
    }

    It 'takes a subtree that is <Case>' -ForEach @(
        @{ Case = 'the project itself, without a link'; Subtree = '.' }
        @{ Case = 'a folder, written with a separator behind it'; Subtree = 'src/' }
        @{ Case = 'a link to a folder beside the project'; Subtree = 'lib' }
        @{ Case = 'not there'; Subtree = 'gone' }
    ) {
        $base = [System.IO.Path]::GetFullPath((Join-Path $TestDrive "beside-$([System.Guid]::NewGuid().ToString('N'))"))
        New-Item -ItemType Directory -Path (Join-Path $base 'p/src'), (Join-Path $base 'lib') | Out-Null
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $base 'p/lib') -Target (Join-Path $base 'lib') | Out-Null
        Get-PSMutationLinkAboveFault -Subtree $Subtree -SourceRoot (Join-Path $base 'p') | Should-Be ''
    }

    It 'says the WHOLE refusal, from its first word to its advice' {
        # Anchored at both ends, and that is the point. The message is four strings joined with
        # `+`, and turning one `+` into `-` does not lose the text: string minus string fails with
        # "Cannot convert value \"<the joined text so far>\" to type System.Int32", which QUOTES the
        # message -- so a `*fragment*` pattern matches the conversion error and the mutant survives.
        { Get-PSMutationSubtree -Cfg ([pscustomobject]@{ sandboxSubtrees = @('src', '../outside') }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage "Config key 'sandboxSubtrees' names '../outside', which resolves outside the source root.*the directory that contains them all."
    }

    It 'applies the documented default when reportPath is absent' {
        # Documented optional and, until this resolver, mandatory in practice: Join-Path with
        # $null returns the root itself, so the run failed at the very end trying to write a
        # report over a directory.
        (Get-PSMutationReportPath -Cfg ([pscustomobject]@{}) -SourceRoot $script:tempRoot) |
            Should-MatchString ([regex]::Escape('ps-mutation.json'))
    }

    It 'uses the configured reportPath when it is given' {
        # Paired with the case above: a resolver that ALWAYS returned the default would pass
        # that one and silently ignore every consumer's setting.
        (Get-PSMutationReportPath -Cfg ([pscustomobject]@{ reportPath = 'out/mine.json' }) -SourceRoot $script:tempRoot) |
            Should-MatchString ([regex]::Escape('mine.json'))
    }

    It 'honours an ABSOLUTE reportPath instead of rebasing it under the source root' {
        # PowerShell's Join-Path concatenates rather than letting a rooted right-hand side win, so
        # '/var/artifacts/r.json' used to resolve to '<SourceRoot>/var/artifacts/r.json' -- the
        # report written somewhere the caller did not ask for, with no error, and INSIDE the tree
        # the sandbox exists to keep clean. Observed for real: a run built a directory chain under
        # the repo being mutated.
        #
        # Built with GetTempPath rather than a literal '/var/...' so the assertion is about
        # rootedness rather than about Unix, and still means something on Windows where an absolute
        # path starts with a drive letter.
        $absolute = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-abs-report.json'
        (Get-PSMutationReportPath -Cfg ([pscustomobject]@{ reportPath = $absolute }) -SourceRoot $script:tempRoot) |
            Should-Be ([System.IO.Path]::GetFullPath($absolute))
    }

    It 'still resolves a RELATIVE reportPath against the source root' {
        # The other half, and the one that fails if the guard is written the wrong way round. A
        # test for the absolute case alone would pass just as well if every path were now taken
        # literally, which would break every existing config.
        # A root of its own: against the temp folder, a run started there passes on the working directory.
        $root = Join-Path $script:tempRoot "psmut-root-$([System.Guid]::NewGuid().ToString('N'))"
        Get-PSMutationReportPath -Cfg ([pscustomobject]@{ reportPath = 'out/mine.json' }) -SourceRoot $root |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $root 'out/mine.json')))
    }

    It 'still resolves a path that climbs ABOVE the source root' {
        # Documented as reasonable -- a shared artifacts directory beside the repo -- and it was
        # never the broken case. Pinned so the fix for the rooted form cannot quietly take it away.
        $resolved = Get-PSMutationReportPath -Cfg ([pscustomobject]@{ reportPath = '../shared/r.json' }) -SourceRoot $script:tempRoot
        $resolved | Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:tempRoot '../shared/r.json')))
        $resolved | Should-NotMatchString ([regex]::Escape([System.IO.Path]::Combine($script:tempRoot, 'shared')))
    }

    It 'throws through the reportPath resolver, not just the primitive' {
        # Through the resolver, because a fault function can be correct in both arms while
        # the caller ignores what it returns -- the caller is one line that deletes clean.
        { Get-PSMutationReportPath -Cfg ([pscustomobject]@{ reportPath = 'out/m[1].json' }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage '*wildcards*'
    }

    It 'writes no SARIF when sarifPath is absent, null or blank' {
        # Opt-in, so all three spellings of "not set" mean off -- and none of them is refused,
        # because the schema accepts each one.
        Should-BeNull -Actual (Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{}) -SourceRoot $script:tempRoot)
        Should-BeNull -Actual (Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = $null }) -SourceRoot $script:tempRoot)
        Should-BeNull -Actual (Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = '  ' }) -SourceRoot $script:tempRoot)
    }

    It 'resolves sarifPath against the source root, or as given when rooted' {
        # The same resolver as reportPath, so the two cannot come to disagree about a path.
        Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = 'out/m.sarif' }) -SourceRoot $script:tempRoot |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:tempRoot 'out/m.sarif')))
        $absolute = Join-Path ([System.IO.Path]::GetTempPath()) 'psmut-abs.sarif'
        Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = $absolute }) -SourceRoot $script:tempRoot |
            Should-Be ([System.IO.Path]::GetFullPath($absolute))
    }

    It 'puts a scoped run''s SARIF beside the project one, and leaves a whole-tree run alone' {
        # Both arms in one test, so a resolver that always or never scoped fails here.
        Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = 'out/m.sarif' }) -SourceRoot $script:tempRoot -Scoped $true |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:tempRoot 'out/m.changed.sarif')))
        Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = 'out/m.sarif' }) -SourceRoot $script:tempRoot -Scoped $false |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:tempRoot 'out/m.sarif')))
    }

    It 'reads the key it is given, so the mutation testing report resolves as SARIF does' {
        $cfg = [pscustomobject]@{ sarifPath = 'out/m.sarif'; mutationTestingReportPath = 'out/m.mte.json' }
        Get-PSMutationOptionalOutputPath -Key 'mutationTestingReportPath' -Cfg $cfg -SourceRoot $script:tempRoot |
            Should-Be ([System.IO.Path]::GetFullPath((Join-Path $script:tempRoot 'out/m.mte.json')))
        { Get-PSMutationOptionalOutputPath -Key 'mutationTestingReportPath' -Cfg ([pscustomobject]@{ mutationTestingReportPath = 'a[1].json' }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage "*'mutationTestingReportPath'*wildcards*"
    }

    It 'throws through the sarifPath resolver, naming the key' {
        { Get-PSMutationOptionalOutputPath -Key 'sarifPath' -Cfg ([pscustomobject]@{ sarifPath = 'out/m[1].sarif' }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage "*'sarifPath'*wildcards*"
    }

    It 'throws through the subtree resolver for a bracketed subtree' {
        { Get-PSMutationSubtree -Cfg ([pscustomobject]@{ sandboxSubtrees = @('sr[c]') }) -SourceRoot $script:tempRoot } |
            Should-Throw -ExceptionMessage '*wildcards*'
    }

    It 'names the paths that did not survive into the sandbox, and what decides that' {
        $gone = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-absent-$([guid]::NewGuid())/Public/Get-Grade.ps1"
        $why = Get-PSMutationMissingSandboxPath -Paths @($gone) -Subtrees @('src', 'tests')
        $why | Should-MatchString ([regex]::Escape('Get-Grade.ps1'))
        # The cause, not just the symptom: sandboxSubtrees is what decides, and a repo laid
        # out any other way copies nothing the config points at.
        $why | Should-MatchString 'sandboxSubtrees'
    }

    It 'names a hidden test file that is named itself, and nothing that is visible, a folder or gone' {
        $box = Join-Path $script:tempRoot "psmut-hidden-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path "$box/tests/.dir" -Force | Out-Null
        foreach ($f in 'a.Tests.ps1', '.b.Tests.ps1') { Set-Content -LiteralPath "$box/tests/$f" -Value 'x' }
        try {
            # A name with a dot is hidden by itself on Linux only.
            foreach ($f in '.b.Tests.ps1', '.dir') { [System.IO.File]::SetAttributes("$box/tests/$f", [System.IO.FileAttributes]::Hidden) }
            $all = [string[]]@(foreach ($f in 'a.Tests.ps1', '.b.Tests.ps1', '.dir', 'gone.Tests.ps1') { [System.IO.Path]::Combine($box, 'tests', $f) })
            { Assert-PSMutationVisibleTest -Tests $all -SandboxRoot $box } |
                Should-Throw -ExceptionMessage "'tests' names hidden test files: tests/.b.Tests.ps1. Pester does not open a hidden file by its own path. Name the folder it is in instead, or make the file visible."
            Should-BeNull -Actual (Assert-PSMutationVisibleTest -Tests @($all[0], $all[2]) -SandboxRoot $box)
        }
        finally { Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'says nothing when every path is present' {
        Should-BeNull -Actual (Get-PSMutationMissingSandboxPath -Paths @($PSCommandPath) -Subtrees @('src'))
    }
}

Describe 'the mutate list answers for itself' {
    BeforeAll {
        # Set HERE rather than at file level. A top-level $script: assignment runs during
        # DISCOVERY and never reaches the run phase, so this Describe was silently reading
        # whatever a sibling's BeforeAll had left in $script:tempRoot -- a fake repo under
        # TestDrive, not the temp path it names. It passed only because these assertions
        # check the FILE NAME and never the root, and it failed the moment the block was
        # run on its own.
        $script:tempRoot = [System.IO.Path]::GetTempPath()
    }
    # Two config mistakes with no symptom. One doubles every published count and the run; the
    # other silently runs the entire suite for every mutant of the file it affects.

    It 'refuses the same file listed twice, naming it' {
        $why = Get-PSMutationDuplicateMutateFault -Name 'src/a.ps1', 'src/b.ps1', 'link/a.ps1' -Real '/r/src/a.ps1', '/r/src/b.ps1', '/r/SRC/a.ps1'
        # The consequence, not just the fact: (File, Id) is what -RecheckFrom matches on.
        $why | Should-BeLikeString "The 'mutate' list names the same file more than once: src/a.ps1 and link/a.ps1. Every mutant in it *-RecheckFrom matches on."
    }

    It 'refuses two spellings that resolve to one file' {
        # The reason this asks the RESOLVED list rather than the config strings. A validator
        # comparing raw text would pass this, and the run would still be doubled.
        $cfg = [pscustomobject]@{ mutate = @('src/a.ps1', 'src/../src/a.ps1'); tests = [pscustomobject]@{} }
        { Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $script:tempRoot -SandboxRoot (Join-Path $script:tempRoot 'sb') } |
            Should-Throw -ExceptionMessage '*more than once: src/a.ps1 and src/../src/a.ps1.*'
    }

    It 'refuses a file named directly and through a folder link' {
        $root = [System.IO.Path]::GetFullPath((Join-Path $TestDrive "twice-$([System.Guid]::NewGuid().ToString('N'))"))
        New-Item -ItemType Directory -Path (Join-Path $root 'src') | Out-Null
        foreach ($f in 'a.ps1', 'b.ps1') { Set-Content -LiteralPath (Join-Path $root "src/$f") -Value '1' }
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $root 'link') -Target (Join-Path $root 'src') | Out-Null
        $sb = Join-Path $root 'sb'
        $cfg = [pscustomobject]@{ mutate = @('src/a.ps1', 'link/a.ps1'); tests = [pscustomobject]@{} }
        { Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $root -SandboxRoot $sb } | Should-Throw -ExceptionMessage '*more than once: src/a.ps1 and link/a.ps1.*'
        $cfg.mutate = @('src/a.ps1', 'link/b.ps1')
        (Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $root -SandboxRoot $sb).Mutate.Count | Should-Be 2
    }

    It 'refuses a file named through two drives' {
        # A hard link is one file under two paths, as a file on a drive made with subst is.
        $root = [System.IO.Path]::GetFullPath((Join-Path $TestDrive "drives-$([System.Guid]::NewGuid().ToString('N'))"))
        New-Item -ItemType Directory -Path (Join-Path $root 'src'), (Join-Path $root 'sub') | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'src/a.ps1') -Value '1'
        New-Item -ItemType HardLink -Path (Join-Path $root 'sub/a.ps1') -Target (Join-Path $root 'src/a.ps1') | Out-Null
        Mock Get-PSMutationPathRoot { $Path -like '*sub*' ? 'X:' : 'C:' }
        $cfg = [pscustomobject]@{ mutate = @('src/a.ps1', 'sub/a.ps1'); tests = [pscustomobject]@{} }
        { Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $root -SandboxRoot (Join-Path $root 'sb') } |
            Should-Throw -ExceptionMessage '*more than once: src/a.ps1 and sub/a.ps1.*'
    }

    It 'says that two files differ only in capitals, and what to do' {
        # Mocked, because an ordinary folder on Windows cannot hold both.
        Mock Get-PSMutationEntryName { 'src', 'Src' }
        Get-PSMutationDuplicateMutateFault -Name 'b.ps1', 'src/a.ps1', 'Src/a.ps1' -Real '/r/b.ps1', '/r/src/a.ps1', '/r/Src/a.ps1' |
            Should-BeLikeString "'mutate' has src/a.ps1 and Src/a.ps1, two files whose paths differ only in capitals. PSMutant compares*mix up*Rename one*which finds both."
    }

    It 'says nothing when every file appears once' {
        # The kept half: a check that fired on any list would refuse every valid config.
        Should-BeNull -Actual (Get-PSMutationDuplicateMutateFault -Name 'src/a.ps1', 'src/b.ps1' -Real '/r/src/a.ps1', '/r/src/b.ps1')
    }

    It 'throws through the plan, not just the predicate' {
        # The predicate can be right in both arms while the caller ignores what it returns --
        # and the caller is one line that deletes clean with every other test still green.
        $cfg = [pscustomobject]@{
            mutate = @('src/a.ps1', 'src/a.ps1')
            tests  = [pscustomobject]@{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
        }
        { Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $script:tempRoot -SandboxRoot (Join-Path $script:tempRoot 'sb') } |
            Should-Throw -ExceptionMessage '*more than once*'
    }

    It 'builds a plan when every mutate file appears once' {
        # Paired: a plan that threw on any list would refuse every valid config, and the test
        # above would still pass.
        $cfg = [pscustomobject]@{
            mutate = @('src/a.ps1', 'src/b.ps1')
            tests  = [pscustomobject]@{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
        }
        $plan = Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot $script:tempRoot -SandboxRoot (Join-Path $script:tempRoot 'sb')
        $plan.Mutate.Count | Should-Be 2
    }

    It 'names a mutate file with no tests entry' {
        $unmapped = Get-PSMutationUnmappedMutateFile -MutateFiles @('/r/src/a.ps1', '/r/src/b.ps1') `
            -TestsByFile @{ '/r/src/a.ps1' = @('/r/tests/a.Tests.ps1') }
        $unmapped | Should-Be '/r/src/b.ps1'
    }

    It 'names nothing when every mutate file is mapped' {
        # Paired: a check that named every file would put a warning on every correct config,
        # which is the fastest way to make people stop reading warnings.
        $unmapped = Get-PSMutationUnmappedMutateFile -MutateFiles @('/r/src/a.ps1') `
            -TestsByFile @{ '/r/src/a.ps1' = @('/r/tests/a.Tests.ps1') }
        $unmapped.Count | Should-Be 0
    }
}

Describe 'Get-PSMutationOrphanTestsFault' {
    # A key in `tests` IS a mutate file. One that matches nothing was accepted, and did three
    # wrong things quietly: its test files joined the baseline's set, its entry covered no
    # mutant, and whichever file it was meant to name fell back to the whole suite per mutant.
    # None of that fails -- it just makes the run slower while the score stays believable.

    It 'says nothing when every key names a mutate file' {
        Get-PSMutationOrphanTestsFault -Raw @('src/a.ps1') -Resolved @('/sb/src/a.ps1') `
            -Mutate @('/sb/src/a.ps1') | Should-BeNull
    }

    It 'says nothing about an empty tests map' {
        # Paired with the case above rather than left out: a config with no `tests` at all is
        # legal, and a check that treated "no keys" as "no keys matched" would refuse it.
        Get-PSMutationOrphanTestsFault -Raw @() -Resolved @() -Mutate @('/sb/src/a.ps1') |
            Should-BeNull
    }

    It 'names a key that matches no mutate file' {
        Get-PSMutationOrphanTestsFault -Raw @('src/typo.ps1') -Resolved @('/sb/src/typo.ps1') `
            -Mutate @('/sb/src/a.ps1') | Should-BeLikeString '*src/typo.ps1*'
    }

    It 'names the key AS WRITTEN, not the path it resolved to' {
        # The reader has to go and edit the config, and the resolved path is a temp directory
        # that appears nowhere in it.
        $fault = Get-PSMutationOrphanTestsFault -Raw @('src/typo.ps1') `
            -Resolved @('/tmp/psmut-sandbox-1/src/typo.ps1') -Mutate @('/sb/src/a.ps1')
        $fault | Should-BeLikeString '*src/typo.ps1*'
        $fault | Should-NotBeLikeString '*psmut-sandbox-1*'
    }

    It 'matches case-insensitively' {
        # A config that fails on one platform and not the other is worse than one that fails on
        # both: Windows would accept SRC/A.ps1 against src/a.ps1 and Linux would refuse it.
        Get-PSMutationOrphanTestsFault -Raw @('SRC/A.ps1') -Resolved @('/sb/SRC/A.ps1') `
            -Mutate @('/sb/src/a.ps1') | Should-BeNull
    }

    It 'reports every orphan, not just the first' {
        # Fixing a config should cost one round trip rather than one per key.
        Get-PSMutationOrphanTestsFault -Raw @('src/x.ps1', 'src/y.ps1') `
            -Resolved @('/sb/src/x.ps1', '/sb/src/y.ps1') -Mutate @('/sb/src/a.ps1') |
            Should-BeLikeString '*src/x.ps1, src/y.ps1*'
    }

    It 'tells a _-prefixed key where comments actually go' {
        # Those ARE comments one level up -- JSON has none of its own and every config here
        # relies on them -- so somebody who has just written `_comment` beside `mutate` has no
        # reason to expect the rule to change inside `tests`.
        Get-PSMutationOrphanTestsFault -Raw @('_note') -Resolved @('/sb/_note') `
            -Mutate @('/sb/src/a.ps1') | Should-BeLikeString '*TOP level*'
    }

    It 'does NOT offer that advice when no key is a comment' {
        # The paired half. Without it the sentence could be unconditional and every ordinary
        # typo would be told about comment placement, which is not what went wrong.
        Get-PSMutationOrphanTestsFault -Raw @('src/typo.ps1') -Resolved @('/sb/src/typo.ps1') `
            -Mutate @('/sb/src/a.ps1') | Should-NotBeLikeString '*TOP level*'
    }
}

Describe 'the sandbox plan refuses a tests key that covers nothing' {
    # Through the real entry point, with a kept case beside the refused one. A fixture that only
    # ever fails proves nothing about the plan a good config still produces.
    It 'builds a plan when every key names a mutate file' {
        $cfg = [pscustomobject]@{
            mutate = @('src/a.ps1')
            tests  = [pscustomobject]@{ 'src/a.ps1' = @('tests/a.Tests.ps1') }
        }
        (Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot (Join-Path $TestDrive 'r2') `
                -SandboxRoot (Join-Path $TestDrive 's2')).AllTests | Should-BeCollection -Count 1
    }

    It 'throws before the baseline when a key names nothing, naming the key' {
        # Before the baseline on purpose: afterwards the run has already paid for the extra test
        # files the orphan contributed, and the only symptom is a suite that took too long.
        $cfg = [pscustomobject]@{
            mutate = @('src/a.ps1')
            tests  = [pscustomobject]@{
                'src/a.ps1'   = @('tests/a.Tests.ps1')
                '_why-a-note' = 'prose, which would be looked for as a file'
            }
        }
        { Get-PSMutationSandboxPlan -Cfg $cfg -SourceRoot (Join-Path $TestDrive 'r3') `
                -SandboxRoot (Join-Path $TestDrive 's3') } |
            Should-Throw -ExceptionMessage '*_why-a-note*TOP level*'
    }
}

Describe 'Get-PSMutationRecordEveryKiller' {
    It 'defaults to false, so no consumer pays for data it did not ask for' {
        # The expensive direction is the one that must be opt-in. Recording every killer forfeits
        # Pester's early stop: measured over this repo's Operators.ps1, 118 mutants all killed,
        # 50s becomes 73s for the same 118 verdicts.
        Should-BeFalse -Actual (Get-PSMutationRecordEveryKiller -Cfg ([pscustomobject]@{}))
    }

    It 'honours the config either way' -ForEach @(
        @{ Value = $true; Expected = $true }
        @{ Value = $false; Expected = $false }
    ) {
        # Both arms, because a resolver that ignored the key would satisfy the default test
        # above and silently never turn the feature on.
        (Get-PSMutationRecordEveryKiller -Cfg ([pscustomobject]@{ recordAllKillers = $Value })) |
            Should-Be $Expected
    }
}

Describe 'Get-PSMutationSurvivorBaselinePath' {
    BeforeAll { $script:sbRoot = [System.IO.Path]::GetTempPath().TrimEnd([System.IO.Path]::DirectorySeparatorChar) }

    It 'returns nothing when the config names no baseline, so the gate stays off' {
        # The presence of the key IS the switch. There is no separate enable flag, because two
        # settings that can disagree are two somebody has to reconcile -- and the disagreement is
        # silent in the direction that matters: a path with the feature off enforces nothing.
        Should-BeNull -Actual (Get-PSMutationSurvivorBaselinePath -Cfg ([pscustomobject]@{}) -SourceRoot $script:sbRoot)
    }

    It 'resolves a relative path against the source root' {
        # So the same config works from any working directory, exactly as reportPath does.
        # A root of its own, because the working directory can be the temp folder itself.
        $root = Join-Path $script:sbRoot "psmut-root-$([System.Guid]::NewGuid().ToString('N'))"
        (Get-PSMutationSurvivorBaselinePath -Cfg ([pscustomobject]@{ survivorBaseline = '.psmutant-survivors.json' }) `
                -SourceRoot $root) |
            Should-Be (Join-Path $root '.psmutant-survivors.json')
    }

    It 'honours an ABSOLUTE path instead of rebasing it under the source root' {
        # PowerShell's Join-Path concatenates rather than letting a rooted right-hand side win, so
        # an absolute path would otherwise be silently rewritten to sit inside the tree being
        # mutated -- the same trap reportPath documents.
        $abs = Join-Path $script:sbRoot 'shared-baseline.json'
        (Get-PSMutationSurvivorBaselinePath -Cfg ([pscustomobject]@{ survivorBaseline = $abs }) -SourceRoot '/elsewhere') |
            Should-Be $abs
    }

    It 'treats an empty or whitespace value as "no baseline", not as a path' {
        # Whitespace is how a key gets half-deleted. Reading it as a path would resolve to the
        # source root itself and then try to write a baseline over a directory.
        foreach ($v in '', '   ') {
            Should-BeNull -Actual (Get-PSMutationSurvivorBaselinePath -Cfg ([pscustomobject]@{ survivorBaseline = $v }) `
                    -SourceRoot $script:sbRoot)
        }
    }

    It 'routes a bad path through the shared rule rather than growing its own opinion' {
        # Every other config path is checked by Get-PSMutationPathFault; a second opinion here
        # would be a second place for the two to disagree about what a path may be.
        # A wildcard metacharacter, which the shared rule refuses because PowerShell's path
        # cmdlets would glob it rather than treat it as a name -- naming neither the key nor the
        # cause when it then matches nothing.
        { Get-PSMutationSurvivorBaselinePath -Cfg ([pscustomobject]@{ survivorBaseline = 'base[1].json' }) `
                -SourceRoot $script:sbRoot } | Should-Throw -ExceptionMessage '*survivorBaseline*'
    }
}

Describe 'Get-PSMutationWorkerCount' {
    It 'is ONE when the config says nothing' {
        # Not a missing default. Parallel evaluation runs the consumer's covering suite N times
        # concurrently, and a suite that binds a fixed port or an absolute temp path is not
        # parallel-safe -- so turning it on by default would fail such a gate for a reason that
        # is not about the tests' quality.
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{}) -ProcessorCount 24 | Should-Be 1
    }

    It 'takes the number the config asks for' {
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 6 }) -ProcessorCount 24 | Should-Be 6
    }

    It 'reads ZERO as this machine, leaving one core for the host running them' {
        # The sentinel. A run with no workers evaluates nothing, so zero has no other possible
        # meaning here -- which is what lets one integer key express "auto" without a type union
        # the config schema would have to spend a oneOf on.
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 0 }) -ProcessorCount 24 | Should-Be 23
    }

    It 'still gives one worker on a single-core machine' {
        # The floor, and it is reachable: ProcessorCount - 1 is 0 on one core, and a config
        # asking for "this machine" wants a run rather than an error about its own hardware.
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 0 }) -ProcessorCount 1 | Should-Be 1
    }

    It 'never asks for more workers than WaitAny can wait on' {
        # The framework's ceiling, not a taste. The scheduler blocks on WaitHandle.WaitAny, which
        # throws above 64 handles -- measured: 70 gives "The number of WaitHandles must be less
        # than or equal to 64." Without this a 128-core machine asking for "this machine" would
        # resolve to 127 and die at the first wait, on the largest machine anybody pointed it at.
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 0 }) -ProcessorCount 128 | Should-Be 64
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 500 }) -ProcessorCount 8 | Should-Be 64
    }

    It 'pins the ceiling to the number the framework actually enforces' {
        # Pinned rather than left to whatever the constant says, because the test above is written
        # in terms of the behaviour and would follow the constant anywhere. 64 is WaitAny's limit;
        # raising it does not raise WaitAny's.
        $script:PSMutationMaxWorkers | Should-Be 64
    }

    It 'asks the machine when nothing tells it otherwise' {
        # The default the injected parameter replaces. Asserted against the same API the code
        # reads rather than a number, because the point is that it asks at all -- a default of
        # any literal would be a machine this test happens to run on.
        Get-PSMutationWorkerCount -Cfg ([pscustomobject]@{ workers = 0 }) |
            Should-Be ([math]::Max(1, [math]::Min([Environment]::ProcessorCount - 1, 64)))
    }
}

Describe 'Get-PSMutationWorkerSandboxCount' {
    It 'needs no extra sandbox for a serial run' {
        # Worker 0 mutates the primary sandbox, so one worker means nothing extra is copied --
        # which is what keeps a serial run costing exactly what it did before workers existed.
        Get-PSMutationWorkerSandboxCount -Workers 1 -CandidateCount 100 | Should-Be 0
    }

    It 'copies the tree once per worker past the first' {
        Get-PSMutationWorkerSandboxCount -Workers 4 -CandidateCount 100 | Should-Be 3
    }

    It 'never makes a sandbox no mutant can be dispatched into' {
        # The -RecheckFrom case. Two surviving mutants on a 24-core machine would otherwise copy
        # the tree 23 times to leave 21 workers idle, and a full subtree copy is not free.
        Get-PSMutationWorkerSandboxCount -Workers 24 -CandidateCount 2 | Should-Be 1
    }

    It 'copies nothing at all when there are no mutants' {
        # The floor, and it is reachable: a scoped run over a docs-only change selects nothing,
        # and Min(workers, 0) - 1 is negative.
        Get-PSMutationWorkerSandboxCount -Workers 8 -CandidateCount 0 | Should-Be 0
    }
}

Describe 'Get-PSMutationRunDeadlineBudget' {
    It 'derives the bound that can be known before the run' {
        # Baseline plus three times one per-mutant budget for every mutant: one is for a second run
        # after a timeout. The x2 of the first run covers per-mutant
        # work outside the bounded child -- reading and splicing the file, restoring it -- and a
        # baseline measured once on a warm machine. Deliberately loose: this exists to end an
        # overnight hang, not to trim a run having a bad day, and a bound that fired on a
        # slow-but-working run would be switched off within a week.
        Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{}) -CandidateCount 10 `
            -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 1 | Should-Be 470
    }

    It 'lets an explicit setting win, including a small one' {
        # A caller who knows their run's shape can tighten it. Asserted with a value FAR below
        # the derived one, so this cannot pass by the derivation happening to agree.
        Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{ runTimeoutSeconds = 42 }) `
            -CandidateCount 10 -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 1 | Should-Be 42
    }

    It 'treats zero as disabled rather than as absent' {
        # The distinction that makes the key usable: a consumer whose harness already kills
        # wedged jobs should be able to say so, not tune a number they do not care about. Read as
        # absent, zero would silently re-derive the bound they asked not to have.
        Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{ runTimeoutSeconds = 0 }) `
            -CandidateCount 10 -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 1 | Should-Be 0
    }

    It 'DIVIDES the bound by the worker count, except for the second runs' {
        # The other half of the same arithmetic. The per-mutant budget already carries a factor
        # of Workers, so leaving this undivided would let a parallel run take N^2 times the
        # patience of the serial one it replaced -- a bound that has stopped bounding anything.
        # A second run after a timeout is alone, so for those there is no more than one worker.
        # 20 + (10 x 15 x 2 / 4) + (10 x 15) = 20 + 75 + 150.
        Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{}) -CandidateCount 10 `
            -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 4 | Should-Be 245
    }

    It 'scales with the mutant count, not just the budget' {
        # A run of 1000 mutants is legitimately longer than one of 10, and a bound that ignored
        # the count would fire on every large repo.
        $small = Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{}) -CandidateCount 10 -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 1
        $large = Get-PSMutationRunDeadlineBudget -Cfg ([pscustomobject]@{}) -CandidateCount 1000 -TimeoutSeconds 15 -BaselineSeconds 20 -Workers 1
        $large | Should-BeGreaterThan $small
    }
}

Describe 'Test-PSMutationBaselineNeeded' {
    It 'always measures for a real run' -ForEach @(
        @{ Covered = $true }
        @{ Covered = $false }
    ) {
        # A run needs a green suite to mutate against and a duration to size the timeout from,
        # whatever the coverage filter is doing. Both rows, so this cannot pass by the function
        # simply returning the coverage flag.
        Test-PSMutationBaselineNeeded -ListOnly $false -CoveredLinesOnly $Covered | Should-BeTrue
    }

    It 'skips it for a preview with nothing to filter' {
        # The only reason a preview would pay for a suite run is the coverage it produces. With
        # no filter to satisfy, the preview is a parse.
        Test-PSMutationBaselineNeeded -ListOnly $true -CoveredLinesOnly $false | Should-BeFalse
    }

    It 'measures for a preview that DOES filter on coverage' {
        # The case that decides whether the preview is honest. coveredLinesOnly is part of what
        # the config would actually mutate, so a preview that skipped it would answer a
        # different question than the run does -- confidently, and low.
        Test-PSMutationBaselineNeeded -ListOnly $true -CoveredLinesOnly $true | Should-BeTrue
    }
}

Describe 'Get-PSMutationConflictName' {
    It 'says nothing when the switch it is asking about is absent' {
        # The guard that lets the caller ask three times without three nested conditions. Extracted
        # because the complexity gate said so: the lists were nine `if`s and -ResumeFrom would have
        # made twelve, against a ceiling of fifteen.
        Get-PSMutationConflictName -When $false -Against @(@{ Name = '-A'; On = $true }) | Should-Be ''
    }

    It 'says nothing when nothing it is asked about is present' {
        Get-PSMutationConflictName -When $true -Against @(
            @{ Name = '-A'; On = $false }
            @{ Name = '-B'; On = $false }) | Should-Be ''
    }

    It 'keeps the ORDER of the list, which is why it takes a list and not a map' {
        # The messages read in a fixed order, and a hashtable would enumerate in whatever order it
        # liked -- so the same conflict would be described differently between runs, and the
        # existing assertions on those messages would be pinning luck.
        Get-PSMutationConflictName -When $true -Against @(
            @{ Name = '-RecheckFrom'; On = $true }
            @{ Name = '-ResumeFrom'; On = $false }
            @{ Name = '-UpdateBaseline'; On = $true }) | Should-Be '-RecheckFrom or -UpdateBaseline'
    }
}

Describe 'Get-PSMutationModeFault' {
    It 'permits every combination when -ListOnly is absent' {
        # The switches it refuses are legitimate together WITHOUT -ListOnly: a recheck folding
        # its verdicts back into the baseline is the documented -MergeIntoBaseline flow.
        Get-PSMutationModeFault -ListOnly $false -Recheck $true -UpdateBaseline $true `
            -MergeIntoBaseline $true | Should-Be ''
    }

    It 'permits -ResumeFrom with the switches it does not conflict with' {
        # -UpdateBaseline is legitimate: a resumed run is COMPLETE, so its survivor set is the
        # whole one and recording it as accepted debt records nothing it did not measure.
        Get-PSMutationModeFault -ListOnly $false -Recheck $false -UpdateBaseline $true `
            -MergeIntoBaseline $false -Resume $true | Should-Be ''
    }

    It 'refuses -ResumeFrom with a switch that names a different prior run' -ForEach @(
        @{ R = $true; M = $false; Named = '-RecheckFrom' }
        @{ R = $false; M = $true; Named = '-MergeIntoBaseline' }
    ) {
        # Each names a PRIOR REPORT of a different kind, for a different purpose: one re-runs
        # recorded survivors, the other continues an interrupted run. -MergeIntoBaseline belongs
        # to the recheck, so it goes with it.
        Get-PSMutationModeFault -ListOnly $false -Recheck $R -UpdateBaseline $false `
            -MergeIntoBaseline $M -Resume $true | Should-MatchString "cannot be combined with $Named"
    }

    It 'permits -Incremental with -UpdateBaseline, and on its own (#255)' {
        # An incremental run is complete -- every mutant has a verdict -- so recording its
        # survivors records nothing it did not answer for.
        Get-PSMutationModeFault -ListOnly $false -Recheck $false -UpdateBaseline $true `
            -MergeIntoBaseline $false -Incremental $true | Should-Be ''
    }

    It 'refuses -Incremental with a switch that names another run, naming every one (#255)' -ForEach @(
        @{ R = $true; Rs = $false; M = $false; C = $false; L = $false; Named = '-RecheckFrom' }
        @{ R = $false; Rs = $true; M = $false; C = $false; L = $false; Named = '-ResumeFrom' }
        @{ R = $false; Rs = $false; M = $true; C = $false; L = $false; Named = '-MergeIntoBaseline' }
        @{ R = $false; Rs = $false; M = $false; C = $true; L = $false; Named = '-ChangedFile' }
        @{ R = $false; Rs = $false; M = $false; C = $false; L = $true; Named = '-ListOnly' }
        @{ R = $true; Rs = $true; M = $false; C = $false; L = $false; Named = '-RecheckFrom or -ResumeFrom' }
    ) {
        Get-PSMutationModeFault -ListOnly $L -Recheck $R -UpdateBaseline $false -MergeIntoBaseline $M -Changed $C `
            -Resume $Rs -Incremental $true |
            Should-Be "-Incremental reuses the previous full report's verdicts and writes the next one, so it cannot be combined with $Named. Drop -Incremental, or the other switch."
    }

    It 'passes -Incremental through to the mode check' {
        Get-PSMutationInputFault -SourceRoot ([System.IO.Path]::GetTempPath()) -ListOnly $true -Recheck $false `
            -UpdateBaseline $false -MergeIntoBaseline $false -Changed $false -Incremental $true |
            Should-MatchString '^-Incremental reuses'
    }

    It 'refuses -ChangedFile with -ResumeFrom' {
        # A scoped resume of a whole-tree partial is not a thing: the partial's rows cover files
        # this run would not touch, so carrying them over would report a whole-tree score for a
        # run that measured part of one.
        Get-PSMutationModeFault -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true -Resume $true |
            Should-MatchString '-ChangedFile scopes the run.*-ResumeFrom'
    }

    It 'refuses -ListOnly with -ResumeFrom' {
        Get-PSMutationModeFault -ListOnly $true -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Resume $true |
            Should-MatchString '-ListOnly evaluates no mutants.*-ResumeFrom'
    }

    It 'permits -ListOnly on its own' {
        Get-PSMutationModeFault -ListOnly $true -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false | Should-Be ''
    }

    It 'refuses -ListOnly with a switch that acts on verdicts, naming it' -ForEach @(
        @{ R = $true; U = $false; M = $false; Named = '-RecheckFrom' }
        @{ R = $false; U = $true; M = $false; Named = '-UpdateBaseline' }
        @{ R = $false; U = $false; M = $true; Named = '-MergeIntoBaseline' }
    ) {
        # NAMED, not merely refused. A caller who asked for a baseline update and got a preview
        # would read exit code 0 as a run that updated nothing, which is the silence this
        # module exists to remove -- and a message that does not say which pair is the problem
        # sends them to read the parameter list.
        $fault = Get-PSMutationModeFault -ListOnly $true -Recheck $R -UpdateBaseline $U -MergeIntoBaseline $M
        $fault | Should-MatchString ([regex]::Escape($Named))
        $fault | Should-MatchString '-ListOnly'
    }

    It 'names every offending switch when more than one is present' {
        # One at a time would send the caller round the loop three times.
        $fault = Get-PSMutationModeFault -ListOnly $true -Recheck $true -UpdateBaseline $true -MergeIntoBaseline $true
        foreach ($n in '-RecheckFrom', '-UpdateBaseline', '-MergeIntoBaseline') {
            $fault | Should-MatchString ([regex]::Escape($n))
        }
    }
}

Describe 'Test-PSMutationCoverageNeeded' {
    It 'instruments only a run that will actually read a covered line' -ForEach @(
        # The full run the filter exists for.
        @{ Covered = $true;  Recheck = $false; Needed = $true }
        # coveredLinesOnly off: nothing downstream reads coverage, so the tracer is pure
        # surcharge -- measured at +24% on this repo's own baseline suite.
        @{ Covered = $false; Recheck = $false; Needed = $false }
        # A recheck evaluates the mutants a prior report listed, matched on (File, Id), and ids
        # are assigned before the filter removes anything -- so an unfiltered selection is a
        # superset and the intersection is identical. The round where the loop has narrowed to
        # two survivors is exactly where this fixed cost dominates.
        @{ Covered = $true;  Recheck = $true;  Needed = $false }
        @{ Covered = $false; Recheck = $true;  Needed = $false }
    ) {
        Test-PSMutationCoverageNeeded -CoveredLinesOnly $Covered -Recheck $Recheck | Should-Be $Needed
    }
}

Describe 'Get-PSMutationChangedFileFault' {
    It 'refuses an empty list, and says why a diff producing nothing is suspect' {
        # `git diff --name-only` against a ref that was never fetched prints nothing and exits 0.
        # Read as a pass, that is a green per-PR gate that measured no mutants at all.
        $f = Get-PSMutationChangedFileFault -ChangedFile @()
        $f | Should-MatchString 'empty list'
    }

    It 'refuses a list of nothing but blanks' {
        # The same broken pipeline arriving through a shell that emitted empty lines.
        Get-PSMutationChangedFileFault -ChangedFile @('', $null) | Should-MatchString 'empty list'
    }

    It 'accepts a list that holds a file, whether or not it is in mutate' {
        # A pull request touching only documentation is an ordinary event and must pass. Only the
        # EMPTY list indicates a broken pipeline, and conflating the two would either fail every
        # docs-only change or pass every broken diff.
        Get-PSMutationChangedFileFault -ChangedFile @('README.md') | Should-Be ''
    }
}

Describe 'Get-PSMutationDamagedNameFault' {
    BeforeAll {
        $script:dnRoot = Join-Path $TestDrive 'dn'
        New-Item -ItemType Directory -Path (Join-Path $script:dnRoot 'src') -Force | Out-Null
        # Built from code points, because this file holds ASCII only.
        $script:dnReal = 'src/caf{0}.ps1' -f [char]0xE9
        $script:dnDamaged = 'src/caf{0}{1}' -f [char]0x251C, [char]0xAE
        '1' | Set-Content -LiteralPath (Join-Path $script:dnRoot $script:dnReal)
        function script:NameFault {
            param([string[]]$Files)
            Get-PSMutationDamagedNameFault -ChangedFile $Files -SourceRoot $script:dnRoot
        }
    }

    It 'refuses a name outside ASCII that matches no file, and says how to have git escape it' -ForEach @(
        @{ Extension = '.ps1' }
        @{ Extension = '.psm1' }
        @{ Extension = '.PS1' }
        @{ Extension = '.PSM1' }
    ) {
        # The bytes of a real name, read in code page 850. Taken for a file outside mutate, it
        # would pass over the file that did change.
        $name = "$script:dnDamaged$Extension"
        $f = NameFault -Files @($name)
        $f | Should-BeLikeString "-ChangedFile names '$name', and there is no such file under '$script:dnRoot'. Its name holds*"
        $f | Should-BeLikeString '*changes on the way here, so the file*pass unchecked. Let git escape such names, with*a file the change deleted then passes too.'
    }

    It 'refuses a damaged name that git quoted for another reason' {
        # With core.quotepath off, a quote in the name is escaped and the rest is left as it is.
        NameFault -Files @("`"$script:dnDamaged\`"x.ps1`"") | Should-BeLikeString '-ChangedFile names*'
    }

    It 'refuses a name a plain ASCII console wrote with question marks' {
        NameFault -Files @('src/caf??.ps1') | Should-BeLikeString "-ChangedFile names 'src/caf`?`?.ps1'*"
    }

    It 'refuses a name that lost the dot before its extension as well' {
        # The bytes of a name ending in U+00DF, read in code page 932: the last byte takes the dot along.
        NameFault -Files @("src/stra$([char]0xFF83)$([char]0x30FB)ps1") | Should-BeLikeString '-ChangedFile names*'
    }

    It 'finds the damaged name behind entries that are fine' {
        NameFault -Files @('', 'src/gone.ps1', $script:dnReal, "$script:dnDamaged.ps1") |
            Should-BeLikeString "-ChangedFile names '$script:dnDamaged.ps1'*"
    }

    It 'accepts <Why>' -ForEach @(
        @{ Why = 'a deleted file with an ordinary name'; Name = 'src/gone.ps1' }
        @{ Why = 'a deleted file whose name git escaped'; Name = '"src/gon\303\251.ps1"' }
        # Ignoring case, .NET matches these letters with the Kelvin sign and the dotted capital I.
        @{ Why = 'a deleted file with a k or an i in its name'; Name = 'pkg/src/kiKI.ps1' }
        @{ Why = 'a missing file that is not PowerShell'; Name = "docs/caf$([char]0xE9).md" }
        @{ Why = 'a name that only contains the extension'; Name = "docs/caf$([char]0xE9).ps1.md" }
        @{ Why = 'a changed file outside ASCII that is there'; Name = "src/caf$([char]0xE9).ps1" }
    ) {
        # The diff in the documented command lists deleted files, so a missing file is ordinary.
        NameFault -Files @($Name) | Should-Be ''
    }
}

Describe 'Select-PSMutationScopedMutateFile' {
    BeforeAll {
        $script:sbRootScope = Join-Path $TestDrive 'sb'
        $script:srcRootScope = Join-Path $TestDrive 'repo'
        $script:mutateScope = @(
            (Join-Path $script:sbRootScope 'src/a.ps1')
            (Join-Path $script:sbRootScope 'src/b.ps1')
            (Join-Path $script:sbRootScope 'src/c.ps1')
        )
    }

    It 'keeps only the mutate files the diff touched' {
        $out = Select-PSMutationScopedMutateFile -Mutate $script:mutateScope `
            -ChangedFile @('src/b.ps1') -SourceRoot $script:srcRootScope -SandboxRoot $script:sbRootScope
        @($out).Count | Should-Be 1
        $out[0] | Should-Be (Join-Path $script:sbRootScope 'src/b.ps1')
    }

    It 'drops a changed file that is not in mutate, without comment' {
        # The ordinary shape of a pull request: source, tests and documentation together, and
        # only the first is this module's business.
        $out = Select-PSMutationScopedMutateFile -Mutate $script:mutateScope `
            -ChangedFile @('src/a.ps1', 'tests/a.Tests.ps1', 'README.md') `
            -SourceRoot $script:srcRootScope -SandboxRoot $script:sbRootScope
        @($out).Count | Should-Be 1
    }

    It 'keeps the ORDER of mutate, not of the diff' {
        # A scoped report that listed files in diff order would sort differently from a full one
        # over the same repository.
        $out = Select-PSMutationScopedMutateFile -Mutate $script:mutateScope `
            -ChangedFile @('src/c.ps1', 'src/a.ps1') -SourceRoot $script:srcRootScope -SandboxRoot $script:sbRootScope
        @($out) | Should-BeCollection @(
            (Join-Path $script:sbRootScope 'src/a.ps1'), (Join-Path $script:sbRootScope 'src/c.ps1'))
    }

    It 'ignores a blank entry sitting beside a real one' {
        # `git diff --name-only` piped through a shell readily yields a trailing empty line, and
        # the whole list must not be refused for it -- that refusal is reserved for a list with
        # nothing in it at all. The real file beside the blank is what makes this a skip rather
        # than the empty-list case.
        $out = Select-PSMutationScopedMutateFile -Mutate $script:mutateScope `
            -ChangedFile @('', 'src/a.ps1', $null) -SourceRoot $script:srcRootScope -SandboxRoot $script:sbRootScope
        @($out).Count | Should-Be 1
        $out[0] | Should-Be (Join-Path $script:sbRootScope 'src/a.ps1')
    }

    It 'returns an ARRAY when nothing matched, never $null' {
        # -is [array], not .Count. A function returning an empty array unrolls it to $null, and
        # the caller then pipes it -- where $null runs the body once with $_ = $null. That pair
        # is exactly how the docs-only pull request first crashed.
        $out = Select-PSMutationScopedMutateFile -Mutate $script:mutateScope `
            -ChangedFile @('README.md') -SourceRoot $script:srcRootScope -SandboxRoot $script:sbRootScope
        $out -is [array] | Should-BeTrue
        @($out).Count | Should-Be 0
    }
}

Describe 'Get-PSMutationOneDrivePath' {
    BeforeAll {
        $script:oneRoot = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'one'))
        New-Item -ItemType Directory -Path (Join-Path $script:oneRoot 'c'), (Join-Path $script:oneRoot 'x') | Out-Null
        foreach ($f in 'c/a.ps1', 'c/b.ps1') { Set-Content -LiteralPath (Join-Path $script:oneRoot $f) -Value '1' }
        foreach ($f in 'x/a.ps1', 'x/other.ps1') {
            New-Item -ItemType HardLink -Path (Join-Path $script:oneRoot $f) -Target (Join-Path $script:oneRoot 'c/a.ps1') | Out-Null
        }
        # The name and the content of c/b.ps1, made at another moment.
        Set-Content -LiteralPath (Join-Path $script:oneRoot 'x/b.ps1') -Value '1'
        [System.IO.File]::SetLastWriteTimeUtc((Join-Path $script:oneRoot 'x/b.ps1'), [datetime]::UnixEpoch)
        function script:OnOne {
            param([string[]]$Name)
            $one = Get-PSMutationOneDrivePath -Real @(foreach ($n in $Name) { Join-Path $script:oneRoot $n })
            [string[]]@(foreach ($p in $one) { [System.IO.Path]::GetRelativePath($script:oneRoot, $p).Replace('\', '/') })
        }
    }
    BeforeEach { Mock Get-PSMutationPathRoot { [System.IO.Path]::GetFileName([System.IO.Path]::GetDirectoryName($Path)) } }

    It 'gives a file on two drives its first path, and leaves the others' {
        OnOne -Name 'c/a.ps1', 'c/b.ps1', 'x/a.ps1', 'x/b.ps1', 'x/other.ps1' |
            Should-BeCollection @('c/a.ps1', 'c/b.ps1', 'c/a.ps1', 'x/b.ps1', 'x/other.ps1')
    }

    It 'keeps both when only the times and the name agree' {
        Mock Get-PSMutationStamp { 'equal' }
        Set-Content -LiteralPath (Join-Path $script:oneRoot 'x/c.ps1') -Value '2'
        Set-Content -LiteralPath (Join-Path $script:oneRoot 'c/c.ps1') -Value '3'
        OnOne -Name 'c/c.ps1', 'x/c.ps1' | Should-BeCollection @('c/c.ps1', 'x/c.ps1')
    }

    It 'gives an empty array for an empty list' {
        $none = Get-PSMutationOneDrivePath -Real @()
        Should-HaveType -Actual $none -Expected ([string[]])
    }
}

Describe 'Get-PSMutationStamp' {
    It 'changes with either time, and is empty for what is not there' {
        $file = Join-Path $TestDrive 'stamp.txt'
        Set-Content -LiteralPath $file -Value '1'
        $before = Get-PSMutationStamp -Path $file
        $before | Should-MatchString '^\d+ \d+$'
        [System.IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddDays(1))
        $written = Get-PSMutationStamp -Path $file
        $written | Should-NotBe $before
        [System.IO.File]::SetCreationTimeUtc($file, [datetime]::UtcNow.AddDays(-1))
        Get-PSMutationStamp -Path $file | Should-NotBe $written
        Get-PSMutationStamp -Path (Join-Path $TestDrive 'none.txt') | Should-Be ''
        Get-PSMutationStamp -Path $TestDrive | Should-MatchString '^\d+ \d+$'
    }
}

Describe 'Test-PSMutationCaseTwin' {
    BeforeAll {
        $script:caseRoot = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'capitals'))
        New-Item -ItemType Directory -Path (Join-Path $script:caseRoot 'one') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:caseRoot 'one/a.ps1') -Value '1'
        function script:Twin { param([string]$A, [string]$B) Test-PSMutationCaseTwin -Path (Join-Path $script:caseRoot $A) -Other (Join-Path $script:caseRoot $B) }
    }

    It 'says no for one file written in two ways: <A> and <B>' -ForEach @(
        @{ A = 'one/a.ps1'; B = 'one/a.ps1' }
        @{ A = 'one/a.ps1'; B = 'ONE/a.ps1' }
        @{ A = 'ONE/A.ps1'; B = 'one/a.ps1' }
    ) {
        Twin $A $B | Should-BeFalse
    }

    It 'says no for one drive written in two ways' {
        # Up to the top, where no folder is left to look in.
        Test-PSMutationCaseTwin -Path '/no-such-folder/a.ps1' -Other '/NO-such-folder/a.ps1' | Should-BeFalse
    }

    It 'says yes when the folder holds both names, and no when it holds one' {
        # Mocked, because an ordinary folder on Windows cannot hold both.
        $script:held = 'two', 'Two'
        Mock Get-PSMutationEntryName { $script:held }
        Twin 'two/a.ps1' 'Two/a.ps1' | Should-BeTrue
        foreach ($script:held in 'two', 'Two') { Twin 'two/a.ps1' 'Two/a.ps1' | Should-BeFalse }
    }

    It 'says yes for two files: <A> and <B>' -Skip:$IsWindows -ForEach @(
        @{ A = 'two/a.ps1'; B = 'Two/a.ps1' }
        @{ A = 'Two/A.ps1'; B = 'Two/a.ps1' }
        @{ A = 'Two/deep/a.ps1'; B = 'two/deep/a.ps1' }
    ) {
        foreach ($f in $A, $B) { New-Item -ItemType File -Path (Join-Path $script:caseRoot $f) -Force | Out-Null }
        Twin $A $B | Should-BeTrue
        Twin $B $A | Should-BeTrue
    }
}

Describe 'a changed file on another drive than the project' {
    # Drives stand in as folders of $TestDrive, because a second one cannot be made on every system.
    BeforeAll {
        $script:odRoot = [System.IO.Path]::GetFullPath($TestDrive)
        foreach ($f in 'c/repo/src/a.ps1', 'x/src/a.ps1', 'x/src/a.PSM1', 'x/notes.md', 'd/lib/b.ps1') {
            New-Item -ItemType File -Path (Join-Path $script:odRoot $f) -Force | Out-Null
        }
        $script:odSb = Join-Path $script:odRoot 'sb'
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $script:odRoot 'c/repo/lib') `
            -Target (Join-Path $script:odRoot 'd/lib') | Out-Null
        $script:odMutate = [string[]]@(foreach ($f in 'src/a.ps1', 'lib/b.ps1') { [System.IO.Path]::GetFullPath((Join-Path $script:odSb $f)) })
        function script:OtherDrive {
            param([string[]]$Name)
            Select-PSMutationScopedMutateFile -Mutate $script:odMutate -ChangedFile $Name -SourceRoot (Join-Path $script:odRoot 'c/repo') -SandboxRoot $script:odSb
        }
    }

    BeforeEach {
        Mock Get-PSMutationPathRoot { [System.IO.Path]::GetRelativePath($script:odRoot, $Path).Split([System.IO.Path]::DirectorySeparatorChar)[0] }
    }

    It 'is refused, also beside a file that is found: <_>' -ForEach 'x/src/a.ps1', 'x/src/a.PSM1' {
        # Both drives can be one folder, and the run would pass over the file that changed.
        $name = Join-Path $script:odRoot $_
        { OtherDrive -Name 'src/a.ps1', $name } | Should-Throw -ExceptionMessage "-ChangedFile names '$name', which starts with another drive*"
    }

    It 'names the source root, also when the project is reached another way' {
        $name = Join-Path $script:odRoot 'x/src/a.ps1'
        $base = [string[]]@((Join-Path $script:odRoot 'c/repo'), (Join-Path $script:odRoot 'c'))
        Get-PSMutationOtherDriveFault -ChangedFile @($name) -Base $base -Key @() | Should-BeLikeString "*than the project in '$($base[0])'. Both can*"
    }

    It 'answers with an empty text when there is nothing to refuse' {
        $repo = Join-Path $script:odRoot 'c/repo'
        Get-PSMutationOtherDriveFault -ChangedFile @('src/a.ps1') -Base @($repo) -Key @() | Should-Be ''
    }

    It 'is accepted when <Why>' -ForEach @(
        @{ Why = 'it is no PowerShell file'; Name = 'x/notes.md' }
        @{ Why = 'it is deleted, which the output lists'; Name = 'x/src/gone.ps1' }
    ) {
        $out = OtherDrive -Name (Join-Path $script:odRoot $Name)
        $out.Count | Should-Be 0
    }

    It 'finds a changed file that mutate reaches through another drive, by its name and content' {
        # The drive can be the project itself, made with subst.
        $changed = Join-Path $script:odRoot 'c/repo/pkg/b.ps1'
        New-Item -ItemType File -Path $changed -Force | Out-Null
        (OtherDrive -Name 'pkg/b.ps1') | Should-BeCollection @($script:odMutate[1])
        Set-Content -LiteralPath $changed -Value 'another file'
        (OtherDrive -Name 'pkg/b.ps1').Count | Should-Be 0
        Remove-Item -LiteralPath $changed
        (OtherDrive -Name 'pkg/b.ps1').Count | Should-Be 0
    }

    It 'passes over what cannot be the same file, and goes on to one that can: <Why>' -ForEach @(
        @{ Why = 'a changed file with another name'; First = 'c/repo/pkg/other.ps1' }
        @{ Why = 'one on the same drive, where a file has one real path'; First = 'd/pkg/b.ps1' }
        @{ Why = 'one that is deleted'; First = 'c/repo/gone/b.ps1' }
    ) {
        foreach ($f in 'c/repo/pkg/other.ps1', 'd/pkg/b.ps1', 'c/repo/twin/b.ps1') { New-Item -ItemType File -Path (Join-Path $script:odRoot $f) -Force | Out-Null }
        $key = Join-Path $script:odRoot 'd/lib/b.ps1'
        $one = Join-Path $script:odRoot $First
        Test-PSMutationOtherDriveTwin -Key $key -Changed @($one) | Should-BeFalse
        Test-PSMutationOtherDriveTwin -Key $key -Changed @($one, (Join-Path $script:odRoot 'c/repo/twin/b.ps1')) | Should-BeTrue
        # A file of `mutate` that is not there is reported elsewhere, and is nobody's twin.
        Remove-Item -LiteralPath (Join-Path $script:odRoot 'd/none') -Recurse -Force -ErrorAction Ignore
        Test-PSMutationOtherDriveTwin -Key (Join-Path $script:odRoot 'd/none/b.ps1') -Changed @((Join-Path $script:odRoot 'c/repo/twin/b.ps1')) | Should-BeFalse
    }

    It 'finds a file by its full path on the drive behind a link in the project' {
        $out = OtherDrive -Name (Join-Path $script:odRoot 'd/lib/b.ps1')
        $out | Should-BeCollection @($script:odMutate[1])
    }
}

Describe 'Get-PSMutationPathRoot' {
    It 'gives the drive a path is on' {
        $root = $IsWindows ? 'C:\' : '/'
        Get-PSMutationPathRoot -Path "${root}a/b.ps1" | Should-Be $root
    }
}

Describe 'Get-PSMutationScopedReportPath' {
    It 'writes beside the project report, never over it' {
        Get-PSMutationScopedReportPath -ReportPath (Join-Path 'reports' 'r.json') |
            Should-Be (Join-Path 'reports' 'r.changed.json')
    }

    It 'does not grow a second suffix' {
        # A scoped run seeded from a scoped path would otherwise reach r.changed.changed.json.
        Get-PSMutationScopedReportPath -ReportPath (Join-Path 'reports' 'r.changed.json') |
            Should-Be (Join-Path 'reports' 'r.changed.json')
    }
}

Describe 'Get-PSMutationModeFault with -ChangedFile' {
    It 'refuses a scoped run combined with a switch that acts on the whole project' -ForEach @(
        @{ R = $true; U = $false; M = $false; Named = '-RecheckFrom' }
        @{ R = $false; U = $true; M = $false; Named = '-UpdateBaseline' }
        @{ R = $false; U = $false; M = $true; Named = '-MergeIntoBaseline' }
    ) {
        $fault = Get-PSMutationModeFault -ListOnly $false -Recheck $R -UpdateBaseline $U `
            -MergeIntoBaseline $M -Changed $true
        $fault | Should-MatchString ([regex]::Escape($Named))
        $fault | Should-MatchString '-ChangedFile'
    }

    It 'PERMITS -ChangedFile with -ListOnly' {
        # The one combination here that is not a conflict: previewing what a pull request would
        # mutate is the cheapest use either has.
        Get-PSMutationModeFault -ListOnly $true -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true | Should-Be ''
    }

    It 'permits a scoped run on its own' {
        Get-PSMutationModeFault -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true | Should-Be ''
    }
}

Describe 'Test-PSMutationCoverageNeeded with nothing to mutate' {
    It 'skips the tracer when the scope matched no file' {
        # Nothing to instrument, and Pester would be handed an empty coverage target.
        Test-PSMutationCoverageNeeded -CoveredLinesOnly $true -Recheck $false -HasMutateFile $false |
            Should-BeFalse
    }

    It 'still instruments when there IS something, all else equal' {
        # The pair, so the row above cannot pass by the function ignoring its other arguments.
        Test-PSMutationCoverageNeeded -CoveredLinesOnly $true -Recheck $false -HasMutateFile $true |
            Should-BeTrue
    }
}

Describe 'Get-PSMutationSandboxPlan ConfigByPath' {
    BeforeAll {
        $script:planRoot = Join-Path $TestDrive 'planrepo'
        $script:planSb = Join-Path $TestDrive 'plansb'
        $script:planCfg = [pscustomobject]@{
            mutate = @('src/a.ps1', 'src/b.ps1')
            tests  = [pscustomobject]@{ 'src/a.ps1' = @('tests/a.Tests.ps1'); 'src/b.ps1' = @('tests/b.Tests.ps1') }
        }
    }

    It 'maps EVERY mutate file back to the spelling the config used' {
        # Every one, starting at the first. A loop beginning at index 1 leaves the first file
        # unmapped, and a run scoped to exactly that file then names its scope $null -- which is
        # how a declaration about it would be judged against nothing.
        $plan = Get-PSMutationSandboxPlan -Cfg $script:planCfg -SourceRoot $script:planRoot -SandboxRoot $script:planSb
        $plan.ConfigByPath.Count | Should-Be 2
        $plan.ConfigByPath[$plan.Mutate[0]] | Should-Be 'src/a.ps1'
        $plan.ConfigByPath[$plan.Mutate[1]] | Should-Be 'src/b.ps1'
    }
}

Describe 'Get-PSMutationSourceRootFault' {
    BeforeAll {
        $script:srRoot = Join-Path $TestDrive 'sr'
        New-Item -ItemType Directory -Path $script:srRoot -Force | Out-Null
        $script:srFile = Join-Path $script:srRoot 'c.json'
        '{}' | Set-Content $script:srFile
    }

    It 'accepts a directory, which is the ordinary case' {
        Get-PSMutationSourceRootFault -SourceRoot $script:srRoot | Should-Be ''
    }

    It 'refuses a path that is not there, and says what the root is for' {
        $f = Get-PSMutationSourceRootFault -SourceRoot (Join-Path $script:srRoot 'nope')
        $f | Should-MatchString 'does not exist'
        $f | Should-MatchString 'resolved against it'
    }

    It 'refuses a FILE, and names the pipeline case that produces one' {
        # It was already refused, but by the sandbox check several steps later, whose message
        # names a temp directory the reader has never seen. Pipeline binding turns this from a
        # typo into a likely mistake: a file object binds -ConfigFile by value AND -SourceRoot
        # from the same object's FullName.
        $f = Get-PSMutationSourceRootFault -SourceRoot $script:srFile
        $f | Should-MatchString 'is a file, not a directory'
        $f | Should-MatchString 'binds BOTH'
    }
}

Describe 'Get-PSMutationInputFault' {
    BeforeAll {
        $script:ifRoot = Join-Path $TestDrive 'if'
        New-Item -ItemType Directory -Path $script:ifRoot -Force | Out-Null
        $script:ifFile = Join-Path $script:ifRoot 'c.json'
        '{}' | Set-Content $script:ifFile
        function script:Fault {
            param([string]$Root = $script:ifRoot, [bool]$ListOnly = $false, [bool]$Recheck = $false,
                [bool]$Update = $false, [bool]$Merge = $false, [bool]$Changed = $false, [string[]]$Files = @())
            Get-PSMutationInputFault -SourceRoot $Root -ListOnly $ListOnly -Recheck $Recheck `
                -UpdateBaseline $Update -MergeIntoBaseline $Merge -Changed $Changed -ChangedFile $Files
        }
    }

    It 'says nothing about arguments that are fine' {
        Fault | Should-Be ''
    }

    It 'reports the SOURCE ROOT first, because everything else is relative to it' {
        # Both faults are present. A mode conflict reported first would send the reader to argue
        # about switches while the root -- which every config path resolves against -- is what
        # is actually wrong.
        $f = Fault -Root $script:ifFile -ListOnly $true -Recheck $true
        $f | Should-MatchString 'is a file, not a directory'
    }

    It 'reports a mode conflict before an empty -ChangedFile' {
        # Both present again. The empty list is the narrower statement -- it says the caller's
        # diff produced nothing -- and is only worth making once the run is otherwise coherent.
        $f = Fault -Recheck $true -Changed $true -Files @()
        $f | Should-MatchString '-ChangedFile scopes the run'
    }

    It 'reports an empty -ChangedFile when nothing else is wrong' {
        Fault -Changed $true -Files @() | Should-MatchString 'empty list'
    }

    It 'asks whether -ChangedFile was BOUND, not whether it holds anything' {
        # An omitted -ChangedFile is a whole-tree run; an empty one is a broken pipeline. $null
        # and @() are indistinguishable once bound to [string[]], so the caller passes the answer.
        Fault -Changed $false -Files @() | Should-Be ''
        Fault -Changed $true -Files @() | Should-MatchString 'empty list'
    }

    It 'reports an empty -ChangedFile before a -ChangedLine key it cannot hold' {
        # The key matches nothing in an empty list, but the empty list is the cause.
        Get-PSMutationInputFault -SourceRoot $script:ifRoot -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true -ChangedFile @() -ChangedLine @{ 'src/a.ps1' = @(1) } |
            Should-MatchString 'empty list'
    }

    It 'reports a damaged -ChangedFile name before the -ChangedLine key that differs from it' {
        # Only one of the two arrived damaged. The key is right, so naming it would mislead.
        $name = 'src/caf{0}{1}.ps1' -f [char]0x251C, [char]0xAE
        Get-PSMutationInputFault -SourceRoot $script:ifRoot -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true -ChangedFile @($name) -ChangedLine @{ 'src/b.ps1' = @(1) } |
            Should-BeLikeString "-ChangedFile names '$name'*"
    }

    It 'reports a -ChangedLine fault when nothing else is wrong' {
        Get-PSMutationInputFault -SourceRoot $script:ifRoot -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true -ChangedFile @('src/a.ps1') -ChangedLine @{ 'src/b.ps1' = @(1) } |
            Should-MatchString "names 'src/b.ps1', which is not in -ChangedFile"
    }

    It 'accepts a -ChangedLine map that refines -ChangedFile' {
        Get-PSMutationInputFault -SourceRoot $script:ifRoot -ListOnly $false -Recheck $false -UpdateBaseline $false `
            -MergeIntoBaseline $false -Changed $true -ChangedFile @('src/a.ps1') -ChangedLine @{ 'src/a.ps1' = @(1) } |
            Should-Be ''
    }
}

Describe 'Get-PSMutationChangedLineFault' {
    BeforeAll {
        $script:clRoot = Join-Path $TestDrive 'cl'
        New-Item -ItemType Directory -Path $script:clRoot -Force | Out-Null
        function script:LineFault {
            param($Map, [bool]$Changed = $true, [string[]]$Files = @('src/a.ps1', 'src/b.ps1'))
            Get-PSMutationChangedLineFault -ChangedLine $Map -Changed $Changed -ChangedFile $Files -SourceRoot $script:clRoot
        }
    }

    It 'says nothing when -ChangedLine was not given' {
        LineFault -Map $null -Changed $false | Should-Be ''
    }

    It 'says nothing about a map whose keys -ChangedFile names, with whole numbers from 1 up' {
        # A [long] as well as an [int]: ConvertFrom-Json hands a JSON number back as [long].
        LineFault -Map @{ 'src/a.ps1' = @(1, [long]40); 'src/b.ps1' = @() } | Should-Be ''
    }

    It 'accepts a single number given without an array' {
        LineFault -Map @{ 'src/a.ps1' = 7 } | Should-Be ''
    }

    It 'refuses -ChangedLine without -ChangedFile, and says to pass the files' {
        # It names no file of its own; read as a scope, it would make the keys the scope.
        $f = LineFault -Map @{ 'src/a.ps1' = @(1) } -Changed $false -Files @()
        $f | Should-MatchString 'was given without -ChangedFile'
        $f | Should-MatchString 'pass the same files to -ChangedFile'
    }

    It 'refuses even an empty map without -ChangedFile' {
        LineFault -Map @{} -Changed $false -Files @() | Should-MatchString 'without -ChangedFile'
    }

    It 'refuses a key that no -ChangedFile entry names, and names the key' {
        $f = LineFault -Map @{ 'src/c.ps1' = @(1) }
        $f | Should-MatchString "names 'src/c.ps1', which is not in -ChangedFile"
        $f | Should-MatchString 'Add the file to -ChangedFile, or drop the key'
    }

    It 'matches a key spelled differently from its -ChangedFile entry when both name one file' {
        # The case and the path form differ; the sandbox-path resolution makes them equal.
        LineFault -Map @{ 'SRC/./A.ps1' = @(2) } -Files @('src/a.ps1') | Should-Be ''
    }

    It 'matches a key given relative to a source root that is itself relative' {
        Push-Location $TestDrive
        try {
            Get-PSMutationChangedLineFault -ChangedLine @{ 'src/a.ps1' = @(2) } -Changed $true -ChangedFile @('src/a.ps1') -SourceRoot 'cl' |
                Should-Be ''
        }
        finally { Pop-Location }
    }

    It 'refuses a line number that is <Name>, naming the number and the file' -ForEach @(
        @{ Name = 'zero'; Bad = 0; Shown = '0' }
        @{ Name = 'negative'; Bad = -3; Shown = '-3' }
        @{ Name = 'a text'; Bad = '3-5'; Shown = '3-5' }
        @{ Name = 'a fraction'; Bad = 2.5; Shown = '2.5' }
        @{ Name = 'null'; Bad = $null; Shown = '' }
    ) {
        $f = LineFault -Map @{ 'src/a.ps1' = @(4, $Bad) }
        $f | Should-MatchString ([regex]::Escape("gives '$Shown' as a line of 'src/a.ps1'"))
        $f | Should-MatchString 'whole number from 1'
    }

    It 'checks the line numbers of a key after the key itself' {
        # Both wrong: the key is the more basic fault, and its numbers mean nothing without it.
        LineFault -Map @{ 'src/c.ps1' = @(0) } | Should-MatchString 'not in -ChangedFile'
    }

    It 'refuses a bad line number of the last key it reads, after keys whose numbers are good' {
        # A hashtable enumerates in an order that changes from one process to the next, and also
        # when the value of a key is set again. So the order comes from a map built the same way,
        # and the bad number goes into a new map, on the key that is read last.
        $keys = 'src/a.ps1', 'src/b.ps1'
        $probe = @{}
        foreach ($k in $keys) { $probe[$k] = @(1) }
        $last = @($probe.Keys)[-1]
        $map = @{}
        foreach ($k in $keys) { $map[$k] = ($k -eq $last) ? @(3, 0) : @(1) }
        @($map.Keys)[-1] | Should-Be $last -Because 'the bad number must be on the key read last, or a stop after the first key passes'
        LineFault -Map $map | Should-MatchString ([regex]::Escape("gives '0' as a line of '$last'"))
    }
}

Describe 'Get-PSMutationLineNumberFault' {
    It 'returns an empty text for <Name>' -ForEach @(
        @{ Name = 'whole numbers from 1 up'; Value = @(1, [long]9) }
        @{ Name = 'an empty list'; Value = @() }
    ) {
        Get-PSMutationLineNumberFault -File 'src/a.ps1' -Value $Value | Should-Be ''
    }
}

Describe 'Test-PSMutationLineNumber' {
    It 'is true for <Name>' -ForEach @(
        @{ Name = 'one, the first line'; Value = 1 }
        @{ Name = 'a larger [int]'; Value = 250 }
        @{ Name = 'a [long]'; Value = [long]3 }
        @{ Name = 'a digit text, as a pattern reads it from a diff'; Value = '5' }
        @{ Name = 'a whole [double]'; Value = [double]5 }
        @{ Name = 'the largest [int]'; Value = [long][int]::MaxValue }
    ) {
        Test-PSMutationLineNumber -Value $Value | Should-BeTrue
    }

    It 'is false for <Name>' -ForEach @(
        @{ Name = 'zero'; Value = 0 }
        @{ Name = 'a negative [long]'; Value = [long]-1 }
        @{ Name = 'a range text'; Value = '3-5' }
        @{ Name = 'a fraction'; Value = 1.5 }
        @{ Name = 'a number beyond [int]'; Value = [long][int]::MaxValue + 1 }
        @{ Name = 'null'; Value = $null }
    ) {
        Test-PSMutationLineNumber -Value $Value | Should-BeFalse
    }
}

Describe 'ConvertTo-PSMutationScopedChangedLine' {
    BeforeAll {
        $script:sclSb = Join-Path $TestDrive 'sb'
        $script:sclRoot = Join-Path $TestDrive 'repo'
        $script:sclA = [System.IO.Path]::GetFullPath((Join-Path $script:sclSb 'src/a.ps1'))
        $script:sclB = [System.IO.Path]::GetFullPath((Join-Path $script:sclSb 'src/b.ps1'))
        function script:Scoped { param([string[]]$Mutate, [hashtable]$Map)
            ConvertTo-PSMutationScopedChangedLine -Mutate $Mutate -ChangedLine $Map -SourceRoot $script:sclRoot -SandboxRoot $script:sclSb
        }
    }

    It 'keys each mutate file by its own sandbox path, with its lines as a set' {
        $out = Scoped -Mutate @($script:sclA, $script:sclB) -Map @{ 'src/a.ps1' = @(3, 5) }
        @($out.Keys) | Should-BeCollection @($script:sclA)
        $out[$script:sclA].Contains(3) | Should-BeTrue
        $out[$script:sclA].Contains(5) | Should-BeTrue
        $out[$script:sclA].Count | Should-Be 2
    }

    It 'reads a digit text as the number it names' {
        # The selection compares numbers, so a line kept as text would match no candidate.
        $out = Scoped -Mutate @($script:sclA) -Map @{ 'src/a.ps1' = @('12', 12, '3') }
        (@($out[$script:sclA] | Sort-Object) -join ',') | Should-Be '3,12'
    }

    It 'leaves out a key whose file is not in the scoped mutate set' {
        # A changed test or document can carry lines too; only a file this run mutates is filtered.
        $out = Scoped -Mutate @($script:sclA) -Map @{ 'src/a.ps1' = @(1); 'tests/a.Tests.ps1' = @(2) }
        @($out.Keys) | Should-BeCollection @($script:sclA)
    }

    It 'joins the lines of two keys that name one file' {
        $out = Scoped -Mutate @($script:sclA) -Map @{ 'src/a.ps1' = @(1); 'src/./a.ps1' = @(9) }
        @($out[$script:sclA] | Sort-Object) | Should-BeCollection @(1, 9)
        $out[$script:sclA].Count | Should-Be 2
    }

    It 'keeps an empty list as an entry with no line, not as no entry' {
        # No entry would mutate the file whole; an empty set mutates none of it.
        $out = Scoped -Mutate @($script:sclA) -Map @{ 'src/a.ps1' = @() }
        $out.ContainsKey($script:sclA) | Should-BeTrue
        $out[$script:sclA].Count | Should-Be 0
    }
}

Describe 'ConvertTo-PSMutationChangedLineRecord' {
    BeforeAll {
        $script:recA = 'C:/sb/src/a.ps1'
        $script:recB = 'C:/sb/src/b.ps1'
        $script:recC = 'C:/sb/src/c.ps1'
        $script:recMap = @{ $script:recA = 'src/a.ps1'; $script:recB = 'src/b.ps1'; $script:recC = 'src/c.ps1' }
    }

    It 'names each file as the config does, in mutate order, with its lines ascending' {
        $lines = @{
            $script:recC = [System.Collections.Generic.HashSet[int]]@(9, 2)
            $script:recA = [System.Collections.Generic.HashSet[int]]@(30, 4, 17)
        }
        $out = ConvertTo-PSMutationChangedLineRecord -ChangedLines $lines -Mutate @($script:recA, $script:recB, $script:recC) -ConfigByPath $script:recMap
        # The joined text, because the order is part of the claim.
        (@($out.Keys) -join ',') | Should-Be 'src/a.ps1,src/c.ps1'
        ($out['src/a.ps1'] -join ',') | Should-Be '4,17,30'
        ($out['src/c.ps1'] -join ',') | Should-Be '2,9'
    }

    It 'records an empty list as an empty array' {
        $out = ConvertTo-PSMutationChangedLineRecord -ChangedLines @{ $script:recB = [System.Collections.Generic.HashSet[int]]::new() } `
            -Mutate @($script:recA, $script:recB) -ConfigByPath $script:recMap
        @($out.Keys) | Should-BeCollection @('src/b.ps1')
        $out['src/b.ps1'] -is [array] | Should-BeTrue
        $out['src/b.ps1'].Count | Should-Be 0
    }
}

Describe 'Get-PSMutationScopedRunText' {
    It 'says what a -ChangedFile run measured and where it reports' {
        Get-PSMutationScopedRunText -ChangedCount 3 -InScopeCount 1 -ChangedLines $null -ReportLeaf 'r.changed.json' |
            Should-Be '  SCOPED run: 3 changed file(s) given, 1 of them in mutate. The score covers those only, and the report goes to r.changed.json.'
    }

    It 'adds how many files -ChangedLine limited, even when it limited none' {
        Get-PSMutationScopedRunText -ChangedCount 3 -InScopeCount 2 -ChangedLines @{ a = 1 } -ReportLeaf 'r.changed.json' |
            Should-Be '  SCOPED run: 3 changed file(s) given, 2 of them in mutate, 1 of those limited to their changed lines. The score covers those only, and the report goes to r.changed.json.'
        Get-PSMutationScopedRunText -ChangedCount 1 -InScopeCount 0 -ChangedLines @{} -ReportLeaf 'r.json' |
            Should-MatchString ([regex]::Escape(', 0 of those limited to their changed lines.'))
    }
}

Describe 'ConvertFrom-PSMutationGitPath' {
    # The names are built from code points, because this file is ASCII only.
    It 'reads <Path> as the name on disk' -ForEach @(
        @{ Path = '"src/caf\303\251.ps1"'; Expected = "src/caf$([char]0xE9).ps1" }
        # One character of four bytes, and a digit after it that is no part of the escape.
        @{ Path = '"\360\237\230\2001.ps1"'; Expected = "$([char]::ConvertFromUtf32(0x1F600))1.ps1" }
        # An escaped backslash followed by digits is not an octal escape.
        @{ Path = '"a\\303.ps1"'; Expected = 'a\303.ps1' }
        @{ Path = '"a\tb\"c.ps1"'; Expected = "a`tb`"c.ps1" }
        # With core.quotepath off, git still quotes for the double quote and writes the letter itself.
        @{ Path = "`"caf$([char]0xE9)\`".ps1`""; Expected = "caf$([char]0xE9)`".ps1" }
        # Not escapes git writes: a Windows path that a caller put in quotes.
        @{ Path = '"C:\Users\Test.ps1"'; Expected = 'C:\Users\Test.ps1' }
        @{ Path = '""'; Expected = '' }
    ) {
        ConvertFrom-PSMutationGitPath -Path $Path | Should-Be $Expected
    }

    It 'leaves <Path> alone, which git did not quote' -ForEach @(
        @{ Path = 'src/a.ps1' }
        @{ Path = 'src\303.ps1' }
        @{ Path = '"\303\251.ps1' }
        @{ Path = '\303\251.ps1"' }
        @{ Path = '"' }
        @{ Path = '' }
    ) {
        ConvertFrom-PSMutationGitPath -Path $Path | Should-Be $Path
    }
}

Describe 'Get-PSMutationChangedRoot' {
    BeforeAll {
        $script:rrBase = Join-Path $TestDrive 'rr'
        New-Item -ItemType Directory -Path (Join-Path $script:rrBase 'clone/.git'), (Join-Path $script:rrBase 'clone/a/b'),
            (Join-Path $script:rrBase 'clone/tree/c'), (Join-Path $script:rrBase 'none') -Force | Out-Null
        # A worktree and a submodule hold a FILE of that name.
        'gitdir: elsewhere' | Set-Content (Join-Path $script:rrBase 'clone/tree/.git')
        # A junction, because a symbolic link needs extra rights on Windows.
        New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $script:rrBase 'link') `
            -Target (Join-Path $script:rrBase 'clone/a') | Out-Null
    }

    It 'gives <Expected> for <From>' -ForEach @(
        @{ From = 'clone'; Expected = , 'clone' }
        @{ From = 'clone/a/b'; Expected = 'clone/a/b', 'clone' }
        @{ From = 'clone/tree/c'; Expected = 'clone/tree/c', 'clone/tree', 'clone' }
        @{ From = 'none'; Expected = , 'none' }
        # The repository is above the folder the link points to, and not above the link.
        @{ From = 'link/b'; Expected = 'link/b', 'clone/a/b', 'clone' }
    ) {
        $out = Get-PSMutationChangedRoot -SourceRoot ([System.IO.Path]::GetFullPath((Join-Path $script:rrBase $From)))
        $wanted = [string[]]@(foreach ($e in $Expected) { [System.IO.Path]::GetFullPath((Join-Path $script:rrBase $e)) })
        $out.Base | Should-BeCollection $wanted
    }
}

Describe 'Get-PSMutationRealPath' {
    BeforeAll {
        $script:rpBase = Join-Path $TestDrive 'rp'
        New-Item -ItemType Directory -Path (Join-Path $script:rpBase 'real/sub') -Force | Out-Null
        '1' | Set-Content -LiteralPath (Join-Path $script:rpBase 'real/sub/a.ps1')
        $script:rpKind = $IsWindows ? 'Junction' : 'SymbolicLink'
        New-Item -ItemType $script:rpKind -Path (Join-Path $script:rpBase 'one') -Target (Join-Path $script:rpBase 'real') | Out-Null
        New-Item -ItemType $script:rpKind -Path (Join-Path $script:rpBase 'two') -Target (Join-Path $script:rpBase 'one/sub') | Out-Null
        function script:RealPath {
            param([string]$Path)
            $full = [System.IO.Path]::GetFullPath((Join-Path $script:rpBase $Path))
            $out = Get-PSMutationRealPath -Path $full -Known ([System.Collections.Generic.Dictionary[string, object]]::new())
            [System.IO.Path]::GetRelativePath($script:rpBase, $out).Replace('\', '/')
        }
    }

    It 'gives <Expected> for <Path>' -ForEach @(
        @{ Path = 'real/sub/a.ps1'; Expected = 'real/sub/a.ps1' }
        @{ Path = 'one/sub/a.ps1'; Expected = 'real/sub/a.ps1' }
        # A link to a path that goes through a link.
        @{ Path = 'two/a.ps1'; Expected = 'real/sub/a.ps1' }
        # A deleted file is not there, and is an ordinary entry in a diff.
        @{ Path = 'one/gone/b.ps1'; Expected = 'real/gone/b.ps1' }
    ) {
        RealPath -Path $Path | Should-Be $Expected
    }

    It 'follows a link that is written relative to its own folder' -Skip:$IsWindows {
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:rpBase 'real/up') -Target '../real/sub' | Out-Null
        RealPath -Path 'real/up/a.ps1' | Should-Be 'real/sub/a.ps1'
    }

    It 'comes back from links that lead round in a circle' -Skip:$IsWindows {
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:rpBase 'x') -Target (Join-Path $script:rpBase 'y') | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $script:rpBase 'y') -Target (Join-Path $script:rpBase 'x') | Out-Null
        RealPath -Path 'x/a.ps1' | Should-MatchString '^[xy]/a\.ps1$'
    }

    It 'takes an answer that is already known, instead of asking the disk again' {
        $known = [System.Collections.Generic.Dictionary[string, object]]::new()
        $path = Join-Path $script:rpBase 'real'
        $known[$path] = [pscustomobject]@{ Real = $script:rpBase }
        Get-PSMutationRealPath -Path $path -Known $known | Should-Be $script:rpBase
    }
}

Describe 'a link that names a volume by its id' {
    # Any junction can be made that way, and a mounted folder always is. Windows only.
    It 'turns <Target> into <Path>' -ForEach @(
        @{ Target = 'Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src\a'; Path = 'D:\src\a' }
        @{ Target = 'Volume{0123abcd-0000-11AA-8f00-0123456789ab}\'; Path = 'D:\' }
        @{ Target = '\\?\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src'; Path = 'D:\src' }
        # No letter: only its id names it.
        @{ Target = 'Volume{99999999-0000-11AA-8f00-0123456789ab}\src'; Path = '\\?\Volume{99999999-0000-11AA-8f00-0123456789ab}\src' }
        @{ Target = 'C:\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src'; Path = 'C:\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\src' }
        # Folders that are called that, and no ids: a relative link can lead to one.
        @{ Target = 'Volume{old}\src'; Path = 'Volume{old}\src' }
        @{ Target = 'Volume{0123abcd-0000-11AA-0123456789ab}\src'; Path = 'Volume{0123abcd-0000-11AA-0123456789ab}\src' }
        @{ Target = '..\src'; Path = '..\src' }
    ) {
        Mock Get-PSMutationVolumeLetter { $Volume -eq '\\?\Volume{0123abcd-0000-11AA-8f00-0123456789ab}\' ? 'D:' : $null }
        Resolve-PSMutationVolumeTarget -Target $Target | Should-Be $Path
    }

    It 'asks Windows for the letter' {
        # Not a command on Linux, so there is nothing to mock without this.
        Set-Item -Path function:Get-CimInstance -Value { [CmdletBinding()] param($ClassName, $Property) $null = $ClassName, $Property }
        Mock Get-CimInstance {
            [pscustomobject]@{ DeviceID = '\\?\Volume{0}\'; DriveLetter = 'C:' }
            [pscustomobject]@{ DeviceID = '\\?\Volume{1}\'; DriveLetter = 'D:' }
            [pscustomobject]@{ DeviceID = '\\?\Volume{2}\'; DriveLetter = $null }
        }
        Get-PSMutationVolumeLetter -Volume '\\?\Volume{1}\' | Should-Be 'D:'
        Get-PSMutationVolumeLetter -Volume '\\?\Volume{2}\' | Should-BeFalsy
        Get-PSMutationVolumeLetter -Volume '\\?\Volume{3}\' | Should-BeFalsy
        Should-Invoke Get-CimInstance -Exactly 3 -ParameterFilter { $PesterBoundParameters['ErrorAction'] -eq 'Stop' }
    }

    It 'says what it asked and what helps, when Windows does not answer' {
        Set-Item -Path function:Get-CimInstance -Value { [CmdletBinding()] param($ClassName, $Property) $null = $ClassName, $Property }
        Mock Get-CimInstance { throw 'Access denied' }
        { Get-PSMutationVolumeLetter -Volume '\\?\Volume{1}\' } |
            Should-Throw -ExceptionMessage "Cannot ask Windows which drive letter '*' has.*by their real path, not through the link. Windows says: Access denied"
    }

    It 'follows one <Case> on this disk' -Skip:(-not $IsWindows) -ForEach @(@{ Case = 'by its letter' }, @{ Case = 'without a letter' }) {
        $root = [System.IO.Path]::GetFullPath((New-Item -ItemType Directory -Path (Join-Path $TestDrive "id-$([System.Guid]::NewGuid().ToString('N'))")).FullName)
        # The link is beside the folder and not in it: Pester lists TestDrive through links, and would go round.
        $byId = "$root-byId"
        $folder = Join-Path $root 'inner'
        New-Item -ItemType Directory -Path $folder | Out-Null
        'x' | Set-Content -LiteralPath (Join-Path $folder 'a.ps1')
        $drive = $root.Substring(0, 2)
        $id = (Get-CimInstance -ClassName Win32_Volume | Where-Object DriveLetter -EQ $drive).DeviceID
        New-Item -ItemType Junction -Path (Join-Path $root 'plain') -Target $folder | Out-Null
        cmd /c mklink /J $byId "$id$($root.Substring(3))" | Out-Null
        if ($Case -eq 'without a letter') { Mock Get-PSMutationVolumeLetter { } }
        # Through a second link behind the id, so a folder named by an id can be looked in too.
        $named = [System.IO.Path]::Combine($byId, 'plain', 'a.ps1')
        [System.IO.File]::ReadAllText($named).Trim() | Should-Be 'x'
        Get-PSMutationRealPath -Path $named -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) | Should-Be (Join-Path $folder 'a.ps1')
        $behind = [System.IO.Path]::Combine($byId, 'inner', 'a.ps1')
        Get-PSMutationRealPath -Path $behind -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) |
            Should-Be ($Case -eq 'by its letter' ? (Join-Path $folder 'a.ps1') : "$id$($folder.Substring(3))\a.ps1")
    }
}

Describe 'a link that was read wrong' {
    BeforeAll {
        $script:wrongLink = Join-Path $TestDrive "wrong-$([System.Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:wrongLink | Out-Null
        Mock Get-PSMutationPlace { [pscustomobject]@{ Real = "$Path-elsewhere" } }
    }

    It 'refuses a file that is there and seems to lead to nothing' {
        { Get-PSMutationRealPath -Path $script:wrongLink -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) } |
            Should-Throw -ExceptionMessage "Cannot tell where '$($script:wrongLink)' really is.*seems to lead to '$($script:wrongLink)-elsewhere'*"
    }

    It 'takes a deleted file, which is nowhere under either name' {
        Get-PSMutationRealPath -Path "$($script:wrongLink)-gone" -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) | Should-Be "$($script:wrongLink)-gone-elsewhere"
    }
}

Describe 'a link whose target has .. in it' {
    # Each system reads one its own way. The same links for both blocks below; J marks a junction, which
    # only Windows has.
    BeforeAll {
        $script:linked = [ordered]@{
            'hop'         = @{ Target = 'real/deep' }
            'hopJ'        = @{ Target = '*/real/deep'; J = $true }
            'pkg'         = @{ Target = 'hop/../x' }
            'pkgJ'        = @{ Target = 'hopJ/../x' }
            'far/a/b/up'  = @{ Target = '../x' }
            'near/S'      = @{ Target = '*/far/a/b' }
            'near/J'      = @{ Target = '*/far/a/b'; J = $true }
            'near/JJ'     = @{ Target = '*/near/J'; J = $true }
            'near/SJ'     = @{ Target = 'J' }
            'near/chain'  = @{ Target = 'J/up' }
            'near/toUp'   = @{ Target = '*/near/J/up'; J = $true }
            'far/a/b/sub' = @{ Target = 'in' }
            'far/a/b/in/up' = @{ Target = '../x' }
        }
        $script:linkedFolder = 'real/deep', 'real/x', 'x', 'far/a/b/in', 'far/a/b/x', 'far/a/x', 'near/x'
    }

    It 'steps back from where a link leads where the links are followed first, and stays at the top' {
        $sep = [System.IO.Path]::DirectorySeparatorChar
        $top = [System.IO.Path]::GetPathRoot($TestDrive)
        $known = [System.Collections.Generic.Dictionary[string, object]]::new()
        $known["${top}l"] = [pscustomobject]@{ Named = "${top}r${sep}d"; Real = "${top}r${sep}d" }
        (Get-PSMutationPlace -ByText $false -Path "${top}l${sep}..${sep}.${sep}gone-x" -Known $known).Real | Should-Be "${top}r${sep}gone-x"
        (Get-PSMutationPlace -ByText $false -Path "$top..${sep}gone-x" -Known $known).Real | Should-Be "${top}gone-x"
    }

    Context 'by the rule of either system' {
        BeforeAll {
            # A full path that is not there, so only the mocked links are links.
            $script:ruleRoot = Join-Path $TestDrive 'rule'
            Mock Get-PSMutationLink {
                $name = [System.IO.Path]::GetRelativePath($script:ruleRoot, $Path).Replace('\', '/')
                # A link in a folder is also there under the name of a junction to that folder.
                foreach ($junction in 'near/JJ/', 'near/J/') {
                    if ($name.StartsWith($junction)) { $name = 'far/a/b/' + $name.Substring($junction.Length) }
                }
                $link = $script:linked[$name]
                if ($link) { [pscustomobject]@{ Target = $link.Target.Replace('*', $script:ruleRoot); Junction = [bool]$link.J } }
            }
            function script:Place {
                param([string]$Path, [bool]$ByText)
                $full = [System.IO.Path]::GetFullPath((Join-Path $script:ruleRoot $Path))
                $real = (Get-PSMutationPlace -Path $full -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) -ByText $ByText).Real
                return [System.IO.Path]::GetRelativePath($script:ruleRoot, $real).Replace('\', '/')
            }
        }

        It 'sees <Path> as <Text> where .. is read as text' -ForEach @(
            @{ Path = 'pkg/a.ps1'; Text = 'x/a.ps1' }
            @{ Path = 'pkgJ/a.ps1'; Text = 'x/a.ps1' }
            # The same link, reached through a symbolic link and through a junction.
            @{ Path = 'near/S/up/a.ps1'; Text = 'far/a/x/a.ps1' }
            @{ Path = 'near/J/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/JJ/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/SJ/up/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/chain/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/toUp/a.ps1'; Text = 'near/x/a.ps1' }
            @{ Path = 'near/J/sub/up/a.ps1'; Text = 'far/a/b/x/a.ps1' }
        ) {
            Place $Path $true | Should-Be $Text
        }

        It 'sees <Path> as <Followed> where the links are followed first' -ForEach @(
            @{ Path = 'pkg/a.ps1'; Followed = 'real/x/a.ps1' }
            @{ Path = 'near/S/up/a.ps1'; Followed = 'far/a/x/a.ps1' }
        ) {
            Place $Path $false | Should-Be $Followed
        }
    }

    Context 'on this disk' {
        BeforeDiscovery {
            # Windows makes a symbolic link only for an administrator or in developer mode.
            $probe = Join-Path ([System.IO.Path]::GetTempPath()) "psmut-link-$([System.Guid]::NewGuid().ToString('N'))"
            # Sent away by cmd itself: 7.0 and 7.1 make a terminating error of what PowerShell redirects.
            if ($IsWindows) { cmd /c "mklink /D $probe . >nul 2>&1" }
            $canLink = -not $IsWindows -or (Test-Path -LiteralPath $probe)
            if ($IsWindows -and $canLink) { [System.IO.Directory]::Delete($probe) }
        }

        BeforeAll {
            $script:disk = Join-Path $TestDrive 'disk'
            foreach ($folder in $script:linkedFolder) {
                [void][System.IO.Directory]::CreateDirectory((Join-Path $script:disk $folder))
                [System.IO.File]::WriteAllText(([System.IO.Path]::Combine($script:disk, $folder, 'a.ps1')), $folder)
            }
            foreach ($name in $script:linked.Keys) {
                $link = $script:linked[$name]
                $path = [System.IO.Path]::GetFullPath((Join-Path $script:disk $name))
                $target = $link.Target.Replace('*', $script:disk)
                if ($link.J) {
                    New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $path -Target ([System.IO.Path]::GetFullPath($target)) | Out-Null
                }
                # Not New-Item, which on Windows looks for a relative target in the current directory to
                # tell whether it is a folder.
                elseif ($IsWindows) { cmd /c mklink /D $path $target.Replace('/', '\') | Out-Null }
                else { New-Item -ItemType SymbolicLink -Path $path -Target $target | Out-Null }
            }
        }

        It 'finds the file the system opens for <_>' -Skip:(-not $canLink) -ForEach @(
            'pkg', 'pkgJ', 'near/S/up', 'near/J/up', 'near/JJ/up', 'near/SJ/up', 'near/chain', 'near/toUp', 'near/J/sub/up'
        ) {
            $named = [System.IO.Path]::GetFullPath(([System.IO.Path]::Combine($script:disk, $_, 'a.ps1')))
            $folder = [System.IO.File]::ReadAllText($named)
            Get-PSMutationRealPath -Path $named -Known ([System.Collections.Generic.Dictionary[string, object]]::new()) | Should-Be ([System.IO.Path]::GetFullPath(([System.IO.Path]::Combine($script:disk, $folder, 'a.ps1'))))
        }
    }
}

Describe 'Get-PSMutationLink' {
    It 'gives nothing for <Name>, without asking for an item' -ForEach @(
        # Asking for an item that is not there is an error, and a deleted file is ordinary in a diff.
        @{ Name = 'a path that is not there'; Leaf = 'gone' }
        # A long diff asks this about every file and folder in it, and an item costs more than its attributes.
        @{ Name = 'a file that is no link'; Leaf = 'plain' }
    ) {
        '1' | Set-Content -LiteralPath (Join-Path $TestDrive 'plain')
        Mock Get-Item { throw 'asked for an item' }
        Get-PSMutationLink -Path (Join-Path $TestDrive $Leaf) | Should-BeNull
    }

    Context 'for a link' {
        BeforeAll {
            $script:aLink = Join-Path $TestDrive 'a-link'
            $script:aFolder = Join-Path $TestDrive 'a-folder'
            New-Item -ItemType Directory -Path $script:aFolder | Out-Null
            New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $script:aLink -Target $script:aFolder | Out-Null
        }

        It 'tells a <Type> from the other kind, and gives where it points' -ForEach @(
            @{ Type = 'Junction'; Junction = $true }
            @{ Type = 'SymbolicLink'; Junction = $false }
        ) {
            Mock Get-Item { [pscustomobject]@{ Target = 'there'; LinkType = $Type } }
            $link = Get-PSMutationLink -Path $script:aLink
            $link.Target | Should-Be 'there'
            $link.Junction | Should-Be $Junction
        }

        It 'gives nothing for a reparse point that leads nowhere, such as a file kept in the cloud' {
            Mock Get-Item { [pscustomobject]@{ Target = $null; LinkType = $null } }
            Get-PSMutationLink -Path $script:aLink | Should-BeNull
        }
    }
}

Describe 'Test-PSMutationChangedFile' {
    It 'is true for a file under any of the directories, and false for a folder or a missing name' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'cf/sub') -Force
        '1' | Set-Content -LiteralPath (Join-Path $folder 'a.ps1')
        $base = @((Join-Path $TestDrive 'cf'), $folder.FullName)
        Test-PSMutationChangedFile -Name 'a.ps1' -Base $base | Should-BeTrue
        Test-PSMutationChangedFile -Name 'sub' -Base $base | Should-BeFalse
        Test-PSMutationChangedFile -Name 'b.ps1' -Base $base | Should-BeFalse
    }
}

Describe 'Resolve-PSMutationChangedName' {
    BeforeAll {
        $script:cnBase = Join-Path $TestDrive 'cn'
        New-Item -ItemType Directory -Path (Join-Path $script:cnBase 'src') -Force | Out-Null
        foreach ($n in 'test.ps1', "caf$([char]0xE9).ps1") { '1' | Set-Content -LiteralPath (Join-Path $script:cnBase "src/$n") }
    }

    It 'reads <Path> as <Expected>' -ForEach @(
        @{ Path = 'src/test.ps1'; Expected = 'src/test.ps1' }
        @{ Path = '"src/test.ps1"'; Expected = 'src/test.ps1' }
        # To git the \t is a tab. The caller who put a Windows path in quotes meant a folder.
        @{ Path = '"src\test.ps1"'; Expected = 'src\test.ps1' }
        @{ Path = '"src/caf\303\251.ps1"'; Expected = "src/caf$([char]0xE9).ps1" }
        # There in neither reading, as a deleted file is: git is what lists those.
        @{ Path = '"src/gon\303\251.ps1"'; Expected = "src/gon$([char]0xE9).ps1" }
        @{ Path = ''; Expected = '' }
    ) {
        Resolve-PSMutationChangedName -Path $Path -Base $script:cnBase | Should-Be $Expected
    }

    It 'finds the file in any of the directories a name is read against' {
        Resolve-PSMutationChangedName -Path '"src\test.ps1"' -Base (Join-Path $script:cnBase 'none'), $script:cnBase |
            Should-Be 'src\test.ps1'
    }
}

Describe 'Get-PSMutationMissingNameText' {
    BeforeAll {
        $script:mnRepo = Join-Path $TestDrive 'mn'
        $script:mnRoot = Join-Path $script:mnRepo 'pkg'
        New-Item -ItemType Directory -Path (Join-Path $script:mnRepo '.git'), $script:mnRoot, (Join-Path $script:mnRepo 'module') -Force | Out-Null
        '1' | Set-Content -LiteralPath (Join-Path $script:mnRoot 'test.ps1')
        '1' | Set-Content -LiteralPath (Join-Path $script:mnRepo 'README.md')
    }

    It 'names the entries that are no file, a folder among them, and none of the others' {
        # git lists a changed submodule as its folder, which matches no mutate file and passed unseen.
        $text = Get-PSMutationMissingNameText -ChangedFile 'pkg/test.ps1', 'gone.ps1', '', '"pkg\test.ps1"', 'module', 'README.md' -SourceRoot $script:mnRoot
        $text | Should-Be ('  -ChangedFile names no file on disk, so nothing is checked, for: gone.ps1, module. ' +
                'That is right for a deleted file, and not for a submodule, which git lists as its folder.')
    }

    It 'says nothing when every entry is a file' {
        @(Get-PSMutationMissingNameText -ChangedFile 'pkg/test.ps1', '' -SourceRoot $script:mnRoot).Count | Should-Be 0
        @(Get-PSMutationMissingNameText -ChangedFile $null -SourceRoot $script:mnRoot).Count | Should-Be 0
    }
}

Describe 'a changed file that is reached another way than git names it' {
    # Each of these matched nothing, and the run passed with no mutant.
    BeforeAll {
        $script:rwBase = Join-Path $TestDrive 'rw'
        $script:rwSb = Join-Path $TestDrive 'rw-sb'
        New-Item -ItemType Directory -Path (Join-Path $script:rwBase 'repo/.git'), (Join-Path $script:rwBase 'repo/sub/pkg/src'),
            (Join-Path $script:rwBase 'repo/shared') -Force | Out-Null
        # A submodule: a repository of its own inside the one that made the list.
        'gitdir: elsewhere' | Set-Content (Join-Path $script:rwBase 'repo/sub/.git')
        '1' | Set-Content (Join-Path $script:rwBase 'repo/sub/pkg/src/test.ps1')
        '1' | Set-Content (Join-Path $script:rwBase 'repo/shared/c.ps1')
        foreach ($link in @{ Path = 'outside'; Target = 'repo/sub/pkg' }, @{ Path = 'repo/inside'; Target = 'repo/sub/pkg' },
            @{ Path = 'repo/sub/pkg/lib'; Target = 'repo/shared' }) {
            New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $script:rwBase $link.Path) `
                -Target (Join-Path $script:rwBase $link.Target) | Out-Null
        }
        $script:rwMutate = [string[]]@(foreach ($f in 'src/test.ps1', 'lib/c.ps1', 'src/other.ps1') {
                [System.IO.Path]::GetFullPath((Join-Path $script:rwSb $f)) })
    }

    It 'finds <Name> with the source root <Root>' -ForEach @(
        @{ Name = 'sub/pkg/src/test.ps1'; Root = 'repo/sub/pkg'; Index = 0 }
        @{ Name = 'pkg/src/test.ps1'; Root = 'repo/sub/pkg'; Index = 0 }
        @{ Name = 'SUB/pkg/src/TEST.ps1'; Root = 'repo/sub/pkg'; Index = 0 }
        @{ Name = '"sub\pkg\src\test.ps1"'; Root = 'repo/sub/pkg'; Index = 0 }
        @{ Name = 'sub/pkg/src/test.ps1'; Root = 'outside'; Index = 0 }
        @{ Name = 'sub/pkg/src/test.ps1'; Root = 'repo/inside'; Index = 0 }
        @{ Name = 'inside/src/test.ps1'; Root = 'repo/inside'; Index = 0 }
        # A folder of the package that is a link: git lists the file under its real name.
        @{ Name = 'shared/c.ps1'; Root = 'repo/sub/pkg'; Index = 1 }
    ) {
        $where = @{ SourceRoot = Join-Path $script:rwBase $Root; SandboxRoot = $script:rwSb }
        $out = Select-PSMutationScopedMutateFile -Mutate $script:rwMutate -ChangedFile @($Name) @where
        $out | Should-BeCollection @($script:rwMutate[$Index])
        Get-PSMutationChangedLineFault -ChangedLine @{ $Name = 4 } -Changed $true -ChangedFile @($Name) -SourceRoot $where.SourceRoot |
            Should-Be ''
        $lines = ConvertTo-PSMutationScopedChangedLine -Mutate $script:rwMutate -ChangedLine @{ $Name = 4 } @where
        @($lines.Keys) | Should-BeCollection @($script:rwMutate[$Index])
        @($lines[$script:rwMutate[$Index]]) | Should-BeCollection @(4)
    }

    It 'finds a file given by its full path' {
        $out = Select-PSMutationScopedMutateFile -Mutate $script:rwMutate -SourceRoot (Join-Path $script:rwBase 'outside') `
            -SandboxRoot $script:rwSb -ChangedFile @((Join-Path $script:rwBase 'repo/sub/pkg/src/test.ps1'))
        $out | Should-BeCollection @($script:rwMutate[0])
    }
}

Describe 'a package in a subfolder of the repository' {
    # git names every file from the repository root, so read against the package alone each of these
    # matches nothing and the run passes with no mutant.
    BeforeAll {
        $script:pkRepo = Join-Path $TestDrive 'pk'
        $script:pkRoot = Join-Path $script:pkRepo 'pkg'
        $script:pkSb = Join-Path $TestDrive 'pk-sb'
        New-Item -ItemType Directory -Path (Join-Path $script:pkRepo '.git'), $script:pkRoot, (Join-Path $script:pkRepo 'other') -Force | Out-Null
        $script:pkA = [System.IO.Path]::GetFullPath((Join-Path $script:pkSb 'src/a.ps1'))
        $script:pkB = [System.IO.Path]::GetFullPath((Join-Path $script:pkSb 'src/b.ps1'))
        $script:pkElsewhere = 'other/caf{0}.ps1' -f [char]0xE9
        '1' | Set-Content -LiteralPath (Join-Path $script:pkRepo $script:pkElsewhere)
    }

    It 'scopes to a file named <From>, and not to the same file of another package' -ForEach @(
        @{ From = 'from the repository root'; Name = 'pkg/src/a.ps1' }
        @{ From = 'from the package, as git diff --relative does'; Name = 'src/a.ps1' }
    ) {
        $out = Select-PSMutationScopedMutateFile -Mutate @($script:pkA, $script:pkB) -ChangedFile @('other/src/b.ps1', $Name) `
            -SourceRoot $script:pkRoot -SandboxRoot $script:pkSb
        $out | Should-BeCollection @($script:pkA)
    }

    It 'finds the lines of a key named <Key> with the file named <File>' -ForEach @(
        @{ Key = 'pkg/src/a.ps1'; File = 'pkg/src/a.ps1' }
        @{ Key = 'pkg/src/a.ps1'; File = 'src/a.ps1' }
        @{ Key = 'src/a.ps1'; File = 'pkg/src/a.ps1' }
    ) {
        Get-PSMutationChangedLineFault -ChangedLine @{ $Key = 4 } -Changed $true -ChangedFile @($File) -SourceRoot $script:pkRoot |
            Should-Be ''
        $lines = ConvertTo-PSMutationScopedChangedLine -Mutate @($script:pkA) -ChangedLine @{ $Key = 4, 5 } `
            -SourceRoot $script:pkRoot -SandboxRoot $script:pkSb
        @($lines[$script:pkA]) | Should-BeCollection @(4, 5)
    }

    It 'still refuses a key for the same file of another package' {
        Get-PSMutationChangedLineFault -ChangedLine @{ 'other/src/a.ps1' = 4 } -Changed $true -ChangedFile @('pkg/src/a.ps1') `
            -SourceRoot $script:pkRoot | Should-BeLikeString "-ChangedLine names 'other/src/a.ps1', which is not in -ChangedFile*"
    }

    It 'does not call a name damaged when the file is in another package' {
        Get-PSMutationDamagedNameFault -ChangedFile @($script:pkElsewhere) -SourceRoot $script:pkRoot | Should-Be ''
        Get-PSMutationDamagedNameFault -ChangedFile @("pkg/$script:pkElsewhere") -SourceRoot $script:pkRoot |
            Should-BeLikeString "*there is no such file under '$script:pkRepo'*"
    }
}

Describe 'per-file deadlines (#253)' {
    It 'sizes each file by the same rule as the run-wide deadline, from its own suite''s time' {
        # Factor 4, floor 15: 10s -> 40, 0.2s -> the floor. The rule is not restated here; these
        # are the same numbers Get-PSMutationTimeout gives for those baselines with one worker.
        $map = Get-PSMutationTimeoutByFile -Cfg ([pscustomobject]@{}) -FileSeconds @{ 'a.ps1' = 10.0; 'b.ps1' = 0.2 }
        "$($map['a.ps1'])/$($map['b.ps1'])" | Should-Be '40/15'
    }

    It 'gives a file its measured seconds times the factor, which already hold the load of the workers (#310)' {
        # The run-wide deadline is times the workers, because its baseline ran alone. These seconds
        # ran in every worker at once; the orchestrator's test with two workers shows the wiring.
        (Get-PSMutationTimeoutByFile -Cfg ([pscustomobject]@{ timeoutFactor = 2 }) -FileSeconds @{ 'a.ps1' = 30.0 })['a.ps1'] |
            Should-Be 60
    }

    It 'is empty when nothing was measured' {
        (Get-PSMutationTimeoutByFile -Cfg ([pscustomobject]@{}) -FileSeconds @{}).Count | Should-Be 0
    }

    It 'reports the largest deadline given, or the run-wide one when no file was measured' {
        Get-PSMutationLargestTimeout -TimeoutByFile @{ 'a.ps1' = 40; 'b.ps1' = 15; 'c.ps1' = 22 } -Fallback 99 | Should-Be 40
        Get-PSMutationLargestTimeout -TimeoutByFile @{} -Fallback 99 | Should-Be 99
    }
}
