# The report

What one run of one case returns to its caller: one JSON object and nothing around it, not even a
code fence: the first character is `{` and the last is `}`. The skill's `assets/report.schema.json`
is the same contract as a JSON Schema. Every key is always there, with `null` (or `[]` for a list)
where it doesn't apply.

```json
{
  "schema": 3,
  "status": "passed",
  "case": "swipe-delete",
  "platform": "ios",
  "backend": "moq",
  "versions": { "amoo": "<cli.commit from amoo doctor --json>", "ui_test_agent": "<commit, else uita --version>",
                "moqserver": "<commit or version>" },
  "flow": "flows/ios/swipe-delete.moq.amoo.json",
  "bundle_changes": ["mocks/example.moqproj/<file>"],
  "lint": { "errors": 0, "warnings": 0 },
  "repeat": { "runs": 14, "passed": 14, "failure_reasons": [] },
  "generated_test": {
    "file": "apps/ios/UITests/SwipeDeleteMockedTest.swift",
    "framework": "xcuitest",
    "run": { "devices": 2, "passed": 2 },
    "hand_edits": {
      "counts": { "selectors": 0, "waits": 1, "timeouts": 0, "names": 0, "setup": 0, "isolation": 0, "lint": 0 },
      "items": [
        { "category": "waits", "flow_step": 6, "step_tool": "tap_element", "occurrences": 1,
          "generated": "<at most 15 lines, as amoo wrote them>",
          "expected": "<what the app's reviewer would write instead>",
          "fix_in": "amoo", "evidence": "<path under output_dir>" }
      ]
    }
  },
  "findings": [
    { "kind": "app", "summary": "<one sentence>", "evidence": "<path>", "evidence_level": null }
  ],
  "blocked_by": null
}
```

## Fields

- `case`: the case's name (its file name without `.md`). `platform`: `ios` or `android`.
  `backend`: `real` or `moq`. Each is `null` only when the input lacked it.
- `versions`, each read from the tool, never from memory: `amoo` is `cli.commit` from
  `amoo doctor --json`; `ui_test_agent` is the commit of the ui-test-agent checkout the tools were
  built from, when the run can see it (`git rev-parse --short HEAD` there), else what
  `uita --version` prints; `moqserver`, for a mocked case, is the `commit` (else `version`)
  moqserver's `GET /_admin/version` answers, never the client pin in the app's project. `null`
  when a tool gives none, as a moqserver built from source does, and `moqserver` is `null` on the
  real backend.
- `flow`: the flow's path in the app's repo; `null` when none was written.
- `bundle_changes`: the mock bundle's files that changed, from `git status` in the app's repo. A
  caller whose moqserver serves that bundle reloads or restarts it before running the test itself.
- `lint`: the error and warning counts from the final flow's last `uita lint --json`: the
  `--for-generation` run, or the plain one when the run stopped before generation; `null` if lint
  never ran.
- `repeat`: `runs` and `passed` from `uita repeat`'s summary; `null` if it never ran. Take `passed` as
  printed, never from exit statuses: a run that exits 0 without a passing `report.json` didn't pass.
  `failure_reasons` says why the other runs failed: one `{"reason", "runs"}` for each `failure.reason`
  among the failed `outcomes`, with how many runs had it, and `"reason": null` for runs whose `failure`
  has none or is absent. It is `[]` when every run passed. The reasons are `setup`, `missing_evidence`,
  `unsupported_capability`, `assertion`, `timeout` and `cleanup` (`SKILL.md`, step 4); only `assertion`
  says the app, or what the flow expects of it, is wrong. Two runs that failed a check and one that met a
  system dialog give `[{"reason": "assertion", "runs": 2}, {"reason": "setup", "runs": 1}]`.
- `generated_test`: `null` when no test was generated. `file` is its path, `framework` is
  `xcuitest`, `compose` or `espresso`, `run` is how many devices ran it and on how many it passed
  (`null` if it never ran), and `hand_edits` is below. Once the file exists it is reviewed, even
  when it never ran.
- `findings`: what a person or a tool's owner should know, each with the path of its evidence.
- `blocked_by`: one sentence on what blocked the run, `null` unless `status` is `blocked`.

Never report a count you didn't read from a tool's output. The skill's `scripts/validate_report.py`,
run from `app_repo`, checks the JSON against the schema and the status rules below, and compares
the lint and repeat counts, failure reasons included, with the saved `uita lint --for-generation
--json` and `uita repeat --json` output for the same flow. Use `--require-summaries` for caller runs.
It requires the corresponding file for each non-null summary and checks repeat numbering,
exit statuses, pass totals and failure reasons. A passing run needs exit status 0 and no `failure`; a run
that exited 0 without passing needs a `failure` saying why, and a `timeout` needs exit status 124. A
command that stops without JSON leaves its field null and needs an explanation in findings. Use `--require-native` and the device arguments in step 6.
The validator checks the generated class and compares native outcomes with the reported counts.
Use a fresh result directory. Android serials come from the caller's command mapping and cannot
be independently recovered from instrumentation stdout.

## Status

- `passed` needs a flow, no errors from `uita lint --for-generation`, every repeat run passing (two
  or more), and the generated test passing on every requested device (two or more). Count only
  runs that happened: a skipped or unselected test doesn't count.
- `blocked` when the run couldn't go on, with `blocked_by` saying why:
  - a repeat with `expectSystemDialog: true` and all runs passing but no dialog answered;
  - a missing input field, a tool missing at the preflight, or a real backend that doesn't answer;
  - a lint error you couldn't fix, a warning included when the app's config makes warnings errors,
    whether before any device run or at generation;
  - a requested device with no result, fewer than two devices, or a required accessibility check
    that can't run: a finding says what is missing. A repeat or test that failed makes it `failed`
    instead.
  - an amoo older than the minimum in the skill: `blocked_by` says to upgrade amoo;
  - an app without its per-app config: `blocked_by` says `onboarding-an-app` comes first, and the
    run doesn't start it;
  - the same step failing twice in the same way while you make the flow pass, before `uita repeat`;
  - a `moq.*` or `auth.*` step that must stay before the first launch, or might need to, with an
    amoo whose generated test would run it after the launch (`pre-launch-step`): `generated_test` is
    `null`, `blocked_by` asks for amoo to be upgraded, and a `tool` finding names the step;
  - `amoo generate test` refusing a step of a flow that passes: `generated_test` is `null`,
    `blocked_by` names the step, and a `tool` finding says what amoo refused;
  - generation stopped by a binding amoo's test context or the per-app config lacks (a
    `varExpressions` entry, an `auth.generatedTests` template): `generated_test` is `null`,
    `blocked_by` names the binding and its file, and an `app` finding says what to add;
  - on Android, a request check after a relaunch that only the app's once-per-process work can
    satisfy, or might (`since-across-relaunch`, or a check after a relaunch that amoo warns about):
    `generated_test` is `null`, `blocked_by` names the check, and a `flow` finding says it needs a
    new process, which a generated Android test can't start;
  - a generated iOS test that selects no test because the app's tracked Xcode project doesn't list
    its file: `blocked_by` names the file the project must add.
- `failed` otherwise: `uita repeat` or the generated test failed, whatever the reason: a repeat that
  failed only for `setup` is still `failed`, and `failure_reasons` tells the caller so. The repeat's
  grouped failures and the test's failures are findings.

Hand edits never change the status: a test that passes and needs a reviewer's edits still passed.

## Hand edits

Review the generated file as the app's reviewers would, against a hand-written test of the same
screens (`SKILL.md`, step 5), and list each edit they would ask for. Don't make it.

- `counts`: how many edits of each category. Each count is the sum of `occurrences` over that
  category's items, so one pattern repeated in twelve places is one item and twelve edits.
- `category`: `selectors`, `waits`, `timeouts`, `names`, `setup`, `isolation` or `lint`.
- `flow_step`: amoo's flat step number, as `uita lint` and `amoo flow check` print it; `null` for
  an edit that belongs to no step (imports, class setup). `step_tool`: that step's tool, or `null`.
- `generated`: the code as amoo wrote it, verbatim, at most 15 lines.
- `expected`: what the reviewer would write instead.
- `fix_in`: `amoo` when amoo's output is wrong for a context that has the binding it needs;
  `test-context` when amoo's test context lacks a binding; `app-config` when the per-app config
  does. A run for a caller leaves the last two as items; in a session where you may edit those
  files, add the binding and regenerate instead.
- `evidence`: a path under the output directory, such as a copy of the generated file or the
  linter's output.

An item with `fix_in` `amoo`, together with `versions.amoo`, is a complete codegen report for
amoo's owner, and it isn't repeated in `findings`. It holds the app's own names and ids, verbatim.
Whoever forwards it makes the generic copy, following `reporting-a-tool-gap.md` beside this file
(with `versions.ui_test_agent` as its ui-test-agent version), and reproduces it on ui-test-agent's
example app where possible.

## Findings

- `kind`: `app` (the app or its test setup: a bug, a missing accessibility id, a binding its test
  context or per-app config lacks), `flow`, `mock-data`, `tool` (amoo, moqserver or ui-test-agent)
  or `environment` (a device, a server, the machine).
- `evidence`: a path, or `null` when there is none.
- `evidence_level`, for a `tool` finding (else `null`): `reproduced-clean` (twice, from checked-in
  inputs and a fresh output directory), `reproduced-modified` (an input was edited to probe; the
  summary names the edit), `observed-once` or `inferred`.

A finding that turns out wrong is withdrawn by a retraction that names it, not corrected silently.
`reporting-a-tool-gap.md` has the full form for a gap sent on to a tool's owner.
