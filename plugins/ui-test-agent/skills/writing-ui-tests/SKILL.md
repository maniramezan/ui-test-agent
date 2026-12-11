---
name: writing-ui-tests
description: Turn a UI test case for an iOS or Android app into an amoo flow that passes repeatedly and the XCUITest or Compose/Espresso test generated from it, using uita lint, uita repeat and amoo generate. Use when asked to write, automate or generate a UI test from steps and expected results, with or without a mock server.
---

# From a case to a flow and a generated test

A **flow** (`*.amoo.json`) is the step list `amoo flow` runs on a device. A **generated test** is the
XCUITest or Compose/Espresso code `amoo generate test` writes from that flow. Write the flow, make it
stable, then generate; never hand-write the test.

Work in the app's repo. Its per-app config (the example calls it `moq.json`) says how flows reach the
backend or the mock server. If there is none, use the `onboarding-an-app` skill first. For a mocked
case, also load `mocking-with-moqserver`.

## 1. Read before touching a device

- The case: steps and expected results. Each expected result becomes a step that can fail.
- The data the screens will show: the local backend's seed data, or the mock bundle's fixtures
  for the variants the flow selects. An expected result about a count, a total or a list's contents
  needs the value it should have.
- The app's code for the screens involved: accessibility ids (or the id catalog), control types,
  alerts and sheets, what each action requests from the backend.
- A sibling flow for the same app, when one exists: copy its launch and sign-in steps.

## 2. Write the flow

- Name it `flows/<platform>/<case>.real.amoo.json` or `<case>.moq.amoo.json`, after the case file.
- A tool takes only its own arguments, and amoo fails a step on any other: read them with
  `amoo capabilities --tool <tool>` before using a tool the first time. `tap_element` taps by id
  and states its outcome; `tap` takes only coordinates.
- Launch with `device_launch_app`; set `"terminate_app_at_end": true`.
- iOS, a flow that signs in: set `"dismiss_system_dialogs": true` at the top. Never tap the Save
  Password sheet in a step.
- If the app takes planted faults at launch, set `"app_fault": ""` in `vars` and add the app's fault
  key with `${app_fault}` to every launch's `environment` (one `K=V` per line), so `uita faults` can
  measure which faults the flows catch.
- Real backend: declare `"extensions": ["auth"]` at the top and set `auth_config` (the per-app
  config's path) in `vars`, so the run gets its own data set on a backend that supports sessions.
  Mocked: set `moq_config` in `vars`, and `moq_port` on the command line (`--var moq_port=<port>`).
  A flow's top level takes only amoo's own keys (`platform`, `vars`, `extensions`, `steps`,
  `terminate_app_at_end`, `dismiss_system_dialogs`, …); amoo refuses any other key.
- An `auth.*` step (disable, enable, delete, revoke) acts only on an account no other run uses: on
  the emulator, `${<name>_email}` of a `runAccounts` entry in the auth config, signed in with
  `${<name>_password}`; on a backend, one whose config has a `sessionHeader`. `uita lint` refuses
  anything else (`shared-account-changed`): `uita repeat` runs copies of the flow at once. Declare
  the variables empty in `vars` (`"deleted_email": ""`, `"deleted_password": ""`); the run fills them.
  For its generated test, map those variables in the app's amoo test context (`varExpressions`) to
  the harness code that creates the test's own account, and give each `auth.*` step an
  `auth.generatedTests` template in the per-app config (`{{email}}` takes the code); without both,
  `amoo generate` refuses the flow. Never put a fixture value there instead.
- Sign-in: a test account that exists only in a backend on this machine or in the mock bundle (seed
  data, fixtures) goes in `vars` (`email`, `password`) and is typed with `fill_field`, so the flow and
  its generated test run unattended. An account on any shared or real system never goes in a flow:
  sign in with an amoo credential profile (`credential="<profile>#password"`), which a person adds
  once with `amoo credentials add`; without one, report the case as blocked.
- Select by accessibility id. Use visible text only for system-owned controls.
- Check an expected result by its value, not its presence: "the cart shows only in-stock items"
  is `assert_visible` with `contains_text` on the count the data gives (or `assert_value` with
  `expected`), not `assert_visible` on the count's id, which passes whatever it says. Ask of each
  check: would it fail if the app got this result wrong?
- Every tap states its outcome (`expect_id`, `expect_contains_text`, `expect_absent: true` for
  something that should close) or is followed by an assertion.
- A dialog, alert or sheet: `wait_for` with `idle: true` before tapping inside it.
- Pull to refresh: `swipe_in_direction` `down` on the list (`element_id`) with `distance_fraction`
  0.7 and `duration_ms` 800, then a step that observes the refresh (`moq.assert_request` with
  `timeout_ms`). A share of the list's height fits every screen size, where a fixed `distance`
  doesn't. A scroll view's frame can reach under the navigation bar, and a pull that starts there
  moves nothing. From amoo `b440aab` iOS refuses such a start before sending anything
  (`failure_kind` `start_covered`) and gives the largest clear fraction as
  `suggested_distance_fraction`: use that. With an older amoo the swipe reports dispatched and the
  refresh check fails; use 0.5 (25% to 75%). Needs amoo `1b74c93` or later; `amoo generate test`
  refuses a coordinate `swipe`.
- iOS reports each alert button twice: pick with `"first": true`.
- Mocked: put `moq.assert_session_reached` after the app's first request and before any other
  request check; end with `moq.assert_no_rejected_requests`, `moq.assert_no_unmatched_requests` and
  `moq.assert_all_requests_carry_session`. Check what a step sent with `moq.assert_request`
  (`headers`, `query`, `body`, `distinct`, `claims`, `since` a `moq.mark`).

## 3. Check it without a device

```bash
uita lint <flow> [--bundle <bundle.moqproj>] [--amoo <path>] [-- --var <name>=<value>]
```

Give it `--amoo <path>` when the runs use an amoo other than the one on `PATH`, and
`AMOO_EXTENSION_PATH` as for a run: lint runs that amoo's `flow check` (amoo `7978ba4` or later),
which reports unknown keys, tools and arguments, refused values and undefined variables (rule
`amoo-check`). A variable you pass only with `--var` at run time needs a default in `vars`, or the same
`-- --var name=value` on the lint command. Fix
every error; each is a run amoo would refuse or a step that would fail. A warning needs a reason to
stay. For a
tool's arguments, `amoo capabilities --tool <tool>`; for a `moq.*` or `auth.*` step, the
`unknown-argument` finding lists them, and `invalid-argument` names a value the extension would
refuse (a `headers` or `query` object where a list of items goes).

## 4. Make it pass, then prove it is stable

```bash
amoo env up --platform ios --device <udid> --app <build> --app-id <id> --json
uita repeat <flow> --failure-rate 0.2 --runtime-id <id> [--runtime-id <id2>] --output-dir <dir> \
  [-- --var moq_port=<port>]
amoo env down --runtime-id <id>
```

Run every `amoo` and `uita` command from the app's repo, even for a scratch flow kept in the
output directory: amoo finds `amoo.config.json`, and with it the screenshot scale, by walking up
from the working directory. From amoo `f3b3077`, `env up` calls started together each get their
own device and port; with an older amoo, start runtimes one at a time.

`--failure-rate 0.2` runs 14 times; use 0.1 (29 runs) for a flow that will gate merges. Several
`--runtime-id` values run in parallel. Read the summary: failures are grouped by step, tool and
failure kind. Open one failing run's `report.json` (the failed step's message and result), fix the
cause, and repeat the whole count. Do not add sleeps or retries to hide a failure.

Look at the screen as text, not as an image: `amoo device get_screen_context`, `describe_screen`,
`find_elements` or `get_view_hierarchy` give the ids, labels and alerts a flow needs. Open a
screenshot only when the text can't explain a failure, and only one at scale 0.5 or less (the app's
`amoo.config.json` sets `screenshots.scale`; see `onboarding-an-app`). Flow screenshot steps are
evidence for people reading a run, not input for you.

To measure a flow against a system dialog (the Save Password sheet on a simulator with AutoFill
on), add `--expect-system-dialog`: the command fails unless amoo answered one in at least one run.
The flow must set `"dismiss_system_dialogs": true`, or the command refuses it. The summary says
in how many runs it was answered and in which a step failed with it in front. Don't use it on a
simulator started with `--disable-password-autofill`: no sheet comes up, so it always fails.

What a failure usually means:

| Seen | Likely cause |
| --- | --- |
| A selector matches several elements | An id on a container that lands on its children, or an alert's doubled buttons. Fix the app's id, or name the match. |
| A step after sign-in can't find its element, the tree shows only the app element, or the first tap after sign-in is sent but its `expect_*` isn't met | The Save Password sheet is in front. Set `"dismiss_system_dialogs": true` at the top of the flow and use amoo `cf56c7e` or later; with an older amoo, turn AutoFill off on the simulator (see `onboarding-an-app`, Devices). |
| A request check finds 0 | The action didn't reach the app, the endpoint key is wrong, or the server isn't capturing headers or query. |
| Every request times out on Android | The app targets API 37 and is kept off local-network addresses. |
| Passes alone, fails in parallel | Runs share data. Use a mock session or a backend session per run. |

## 5. Generate the test and run it

```bash
amoo generate plan --from-flow <flow> --out <dir>
amoo generate test --plan <dir>/plan.json --test-name <Name> --out <test-dir> [--ui-toolkit compose]
```

Run from the directory the flow's config path is relative to, with `AMOO_EXTENSION_PATH` pointing
at `amoo-ext-moq` and `amoo-ext-auth`. amoo doesn't overwrite a file: delete the old one first.
amoo appends `Test` to the name: pass the case's name in UpperCamelCase, with `Mocked` for a mocked
case (`--test-name SwipeDeleteMocked` writes `SwipeDeleteMockedTest`). A Kotlin test takes its
`package` from the folders below `androidTest/kotlin/` (amoo `59aa5b1`): write it into the app's
package folder and run it as `-e class <package>.<Name>`. With an older amoo, which writes no
`package` line, write it to the root of `androidTest/kotlin/` and run it by its bare class name.
Commit the generated file unedited; if it needs a change, change the flow and regenerate.
`amoo generate test` refuses a step it can't compile, such as a coordinate `swipe` or `drag`
("could not be compiled"). Never pass `--allow-incomplete`: keep the flow, report no generated
test, and add a `tool` finding naming the step.

Run the generated tests in parallel on several devices, never one:

```bash
TEST_RUNNER_MOQ_PORT=<port> xcodebuild test -scheme <Scheme> \
  -destination 'platform=iOS Simulator,id=<a>' -destination 'platform=iOS Simulator,id=<b>' \
  -parallel-testing-enabled YES -parallel-testing-worker-count 2

adb -s <serial> shell am instrument -w -e MOQ_PORT <port> <test-package>/androidx.test.runner.AndroidJUnitRunner
```

A mocked test reads the moqserver port at run time and falls back to the config's port when it
gets none, so pass the port you serve on: `TEST_RUNNER_MOQ_PORT` in xcodebuild's environment (as
above, before the command, never as a build setting after it), `-e MOQ_PORT` to `am instrument`.

On Android, name each device; a bare `connectedAndroidTest` also runs on emulators that belong to
someone else.

Then review the generated file as the app's reviewers would, against a hand-written test of the
same screens: count the edits they would ask for, by category (`selectors`, `waits`, `timeouts`,
`names`, `setup`, `isolation`, `lint`). Don't make them. Each is either a missing binding in amoo's
test context or the per-app config (fix it there and regenerate) or a gap in a tool (a finding).
The count is the measure of how well generation fits the app.

## 6. Report

Say what was written, the lint result, the repeat counts, the generated test's result per device,
the hand-edit count, and each finding with its evidence path. A flow that passed once is not done;
neither is a generated test that compiled but did not run.

A finding about a tool says how far it was checked: `reproduced-clean` (twice, from checked-in
inputs and a fresh output directory), `reproduced-modified` (an input was edited to probe; list the
edit), `observed-once` or `inferred`. Read tool versions from the tools, never from memory. A
finding that turns out wrong is withdrawn by a retraction that names it, not corrected silently.
`reporting-a-tool-gap.md` next to this skill has the full form for a gap sent on to a tool's owner.
