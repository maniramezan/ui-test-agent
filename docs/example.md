# The example

`examples/` is the public end-to-end target: one API (`openapi.yaml`), a real local backend (`server/`), a mock
bundle (`mocks/example.moqproj`), an id catalog (`ids.json`), flows (`flows/<platform>/`) and app implementations
side by side under `apps/`. Each case declares which backends it supports. `<case>.real.amoo.json` runs against the backend with no
mocks, `<case>.moq.amoo.json` against a moqserver session with request checks.

Restated in: the `writing-ui-tests` skill (steps 2, 4 and 5) and the `onboarding-an-app` skill ("What the app
must do" 3, "Small screenshots", "Devices"). Change them in the same commit.

How to start the servers, build the apps and run a flow is under "Commands" in [AGENTS.md](../AGENTS.md).

To rebuild the entire suite without editing the checked-in tests, export the tools as in the
[README](../README.md) and run from the repository root. The output directory must be new.
The script copies tracked example inputs, excludes native tests and the backend, lints all
flows and generates each test from a fresh plan. Start the servers from the original checkout.

```bash
scratch=$(mktemp -d)
python3 scripts/generate-example.py "$scratch/example"
(cd "$scratch/example/apps/android" && ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest)
(cd "$scratch/example/apps/ios" && xcodegen generate && xcodebuild build-for-testing \
  -scheme ExampleApp -derivedDataPath "$scratch/derived" -destination 'generic/platform=iOS Simulator')
```

These builds establish compilation only. Run the generated tests on the requested devices
and check the per-device results separately.

- The backend keeps its data in memory, one seeded data set per `X-Test-Session` value plus a shared one for
  requests without the header. A real-backend flow gets its own session from `amoo-ext-auth` (`test-routes`
  provider) and the app joins it through `APP_TEST_SESSION`, so real-backend runs are as independent as mocked
  ones and both kinds run in parallel. `POST /_test/reset` puts a data set's seed back, and
  `DELETE /_test/sessions/<id>` drops one.
- `mocks/example.moqproj` is `moq-author import openapi` of `openapi.yaml` (moqserver `7f0d309` or later, which
  maps the bearer-plus-cookie security, copies a response header that has an `example`, names variants after
  their status (`ok`, `unauthorized`, `notFound`) and turns the query parameters' `enum`, `minimum` and
  `maximum` into value rules), then `moq-author addon enable --id jwt-claims` with `trace_claims: [sub, iat]`,
  plus the variants a spec can't describe: `openOnly` and `doneOnly` matched on the `status` query, `empty`,
  `slow`, `malformed`, `serverError` and `serviceUnavailable`. Sign-in and refresh answer different fixture
  tokens, issued an hour apart (`iat`), so a retry after a refresh sends a newer token than the first call.
- `amoo.config.json` sets `screenshots.scale` to 0.25, so every capture a flow or a failed step saves is
  small enough for a model to read cheaply. amoo finds it by walking up from where it runs, so run amoo
  from `examples/`.
- `cases/<case>.md` is a case as a developer, or their agent, hands it over: a title, `Platforms`, `Backends`
  (`real`, `moq` or both), `Sign-in`, numbered `Steps` in plain language and `Expected` results. The flows and
  generated tests of the same name are what the agent makes of it.
- `apps/android/` is the same app in Kotlin and Compose, with the same ids as test tags published as resource
  ids (`testTagsAsResourceId`; a dialog or bottom sheet is its own window and sets it again). Launch keys arrive
  as intent extras, and the development machine is `10.0.2.2`, so its flows in `flows/android/` set
  `base_url` to `http://10.0.2.2:8081`. Its two differences from iOS are platform habits: a swipe deletes the
  row outright, and an alert's buttons are reported once. That swipe travels `distance_fraction` 0.8 of the
  row, since the dismiss threshold is a share of the row's width, which a fixed `distance` misses on a wide
  screen. The app targets API 36 on purpose: Android 17 keeps
  an app that targets 37 off local-network addresses, which include `10.0.2.2`, until a permission is granted,
  and every request then times out.
- `apps/android/app/src/androidTest/kotlin/` holds the Compose tests amoo generated from `flows/android/`,
  unedited (`amoo generate test --ui-toolkit compose`). Generate directly under the staged
  `src/androidTest/kotlin/` root to keep the default package. To select one test, pass its bare
  class name, for example `-e class FilterMockedTest`. Rebuild after generation. Install both APKs and run them on each device in
  parallel; name the devices, since `connectedAndroidTest` would also use emulators that belong to someone else:

  ```bash
  adb -s <serial> install -r app/build/outputs/apk/debug/app-debug.apk
  adb -s <serial> install -r app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
  adb -s <serial> shell am instrument -w -e MOQ_PORT <port> \
    com.example.app.test/androidx.test.runner.AndroidJUnitRunner
  ```
- Cases so far, each as a flow on both platforms and as a generated test: `swipe-delete`
  (real, moq), `filter` (real, moq: the query string is checked by the bundle's value rules and by `query` on
  `moq.assert_request`), `delete-all` (real, moq: Edit, the confirmation alert, the empty state), `account-disabled`
  (real: `auth.disable_user` mid-session), `load-failure` (moq: a one-shot 500, then Try Again) and `token-refresh`
  (moq: a one-shot 401, then one refresh; `body` checks what sign-in sent, and the two list calls must carry
  `distinct` tokens with an `increasing` `iat`, which holds only because the fixtures were issued apart).
  The two one-shot variants are selected after launch and before sign-in, when the list cannot yet
  have been requested, so the flows and their generated tests keep the same order with any amoo the
  skills accept.
  The mocked delete-all case verifies zero deletes while the alert is open, marks immediately before
  confirmation, then verifies one delete since the mark and one in the entire session.
  `pull-to-refresh` (moq): after a mark, `swipe_in_direction` `down` on `tasks.list` with `distance_fraction`
  0.7 over 800 ms pulls the list down, from 15% to 85% of its height, so the pull fits any screen size. Then one
  list request with a Bearer token, exactly one list request in all, and no refused request. The first check
  waits for the request, so a retry has happened before the count.
- iOS reports each button of a SwiftUI alert twice, with the same id. A tap on one names its pick
  (`"first": true`). A tap that should bring the alert up states its outcome as the alert's text
  (`expect_contains_text`), not as a button's id: the id matches two elements, and the flow and the generated
  test both settle for the first, so the check doesn't show which one appeared. Let an alert settle
  (`wait_for` with `idle: true`) before tapping it.
- An accessibility identifier on a container such as `ContentUnavailableView` lands on every child, so a
  selector for it matches several elements. The app combines the container into one element first
  (`.accessibilityElement(children: .combine)`).
- `apps/ios/UITests/` holds the XCUITests amoo generated from the flows, unedited. Regenerate one with
  `amoo generate plan --from-flow <flow> --out <dir>`, then
  `amoo generate test --plan <dir>/plan.json --test-name <Name> --out <dir>/UITests`, run from `examples/`
  with `AMOO_EXTENSION_PATH` set. Use a fresh directory. Replace the corresponding file in
  `apps/ios/UITests` only after generation succeeds. The target takes moqserver's `MoqTestSupport`
  product by repository URL, pinned to a commit until moqserver tags releases.

  ```bash
  TEST_RUNNER_MOQ_PORT=<port> xcodebuild test -project ExampleApp.xcodeproj -scheme ExampleApp \
    -derivedDataPath build \
    -destination 'platform=iOS Simulator,id=<udid-1>' -destination 'platform=iOS Simulator,id=<udid-2>' \
    -destination 'platform=iOS Simulator,id=<udid-3>' \
    -parallel-testing-enabled YES -parallel-testing-worker-count 3
  ```

  Both servers must be running: the mocked tests use moqserver, the others the backend on port 8081.
- Planted faults: the apps take `APP_FAULT=<name>` at launch (four faults, listed in each app's
  `LaunchSettings`), and every flow passes `${app_fault}`, so `uita faults` can measure which faults the flows
  catch: `omit-cookie`, `ignore-filter` and `skip-delete-confirmation` on both backends, and
  `drop-authorization-on-refresh` only in `pull-to-refresh`, which is mocked only. To measure all four, pass
  `uita faults` the `*.moq.amoo.json` flows.
- **"Save Password?" on iOS simulators.** Once an XCUITest has typed into a password field on a simulator, iOS can
  offer to save the password after every sign-in there, for amoo flows too. Not every app gets the offer, so a run
  that never meets the sheet proves nothing either way. An iOS flow that signs in sets `"dismiss_system_dialogs":
  true` at the top. amoo then finds the sheet in the process that draws it and presses Not Now. It does so after a
  failed step, and runs the step once more; a tap that landed isn't sent again, only its `expect_*` is checked
  again. It also looks before a `tap_element` taps, and waits up to 2 s when the sheet's process is in front with no
  sheet up yet. Before a gesture with no element (swipe, `swipe_in_direction`, scroll, drag, tap, pinch) it answers
  the sheet, waits for it to clear (`system_dialog_precheck.settle_ms`), and looks again once the gesture is sent. A
  swipe, scroll, drag or pinch that finds a sheet only then fails with `system_dialog_after_gesture` and is never
  sent twice; running the step again reaches the app. A sheet that comes up after that second look hasn't been seen
  yet. The test generated from that flow looks for the sheet 2 s into a wait, before a wait for an element to be
  hittable when Safari's view service runs, and before a gesture (`answerSystemPasswordPrompt`). From amoo
  `57c7946` on it looks at the same points for an Apple Account prompt that SpringBoard draws ("Apple Account
  Verification"), and before a wait for hittability whether or not Safari's view service runs. It presses Not Now,
  once more if the sheet stays, and records each answer as an activity, `Answered "<title>" with <button>`, with a
  screenshot. Regenerate the plan and the test after setting the flag. Never tap the sheet in a step: it comes up
  only on some simulators, and a tap while it slides in can be dropped. Generated Android tests don't answer system
  dialogs.

  A flow also checks what sign-in shows in the sign-in tap (`expect_id` with `expect_contains_text`), not in an
  `assert_visible` after it, which the sheet can cover. This lowers the risk only: during a tap's wait amoo looks
  for the sheet just after the wait times out.

  Leave AutoFill on, as users' devices have it. When measuring a flow against the sheet, run `uita repeat
  --expect-system-dialog`: a pass with no answered sheet says nothing about the sheet.
