---
name: onboarding-an-app
description: "Prepare an iOS or Android app's repo for flow-based UI tests with amoo, uita and optionally moqserver: the per-app config, launch keys, an id catalog, the UI test target's dependencies, backend test sessions and simulator or emulator settings. Use once per app, before writing its first flow, or when a flow fails for a setup reason."
compatibility: "macOS with Xcode for iOS or the Android SDK for Android; amoo at commit 752e412 or later (a source build until the release after 0.6.0); uita, amoo-ext-moq and amoo-ext-auth; moqserver when the app's tests use mocks. Works in the app's own repo."
---

# Onboarding an app

Everything here lives in the app's own repo. The tools' repos stay generic.

## Discover, then confirm

Read the app's UI test harness, its id catalog and its launch code first. Ask a person only what
the code can't settle, and show what you found for a yes or no; never ask what a grep answers. Ask
for the reason behind a constraint ("tests are synchronous because…"): it tells you what else is
unsafe. Each answer goes into one file, the one its reader uses, and nowhere else:

| Answer | File |
| --- | --- |
| Base class, who owns and launches the app, imports, selector, wait, assertion and timeout bindings, helpers, relaunch helper | amoo's test context (`amoo.md` fences; `amoo generate test --help`) |
| Server, launch keys per platform, auth provider and accounts, who opens the mock session in generated tests | the per-app config |
| Everything else below | the app's own docs, next to its UI tests |

Keep one source per reader: a second copy of a context goes stale and an agent will read it.

What to settle, because each one changes the generated code or whether a run can pass:

- **Harness.** Which base class mocked tests extend on each platform and what it does before the
  test body. Whether it owns the app object and launches it, and when. Which helpers a generated
  test may call (signatures, which throw). What teardown already checks. Whether tests are
  synchronous, async or main-actor isolated, and why.
- **Lifecycle.** What a relaunch is on each platform (see Platform facts), what state survives
  between tests and what resets it, how launch keys reach the app, and whether any key makes the
  app restart its process.
- **Selectors.** Where the id catalog is and whether a typed accessor exists per platform; how
  keyed ids (rows) are formed; which elements have no id and what the approved fallback is; which
  timeouts are named constants.
- **Accounts.** The product's account states and what the user sees on each change, so a case uses
  a state the product has. The identity provider and whether its SDK calls it directly. How the app
  decides a session is over. Which test accounts exist, which a test may change, and how parallel
  runs keep apart. Whether credentials exist only on this machine (they go in flow `vars` and the
  config's `accounts`) or are shared (an amoo credential profile). How a native test signs in.
- **Mocks.** Where the bundle is and how fixtures are made; which serve flags the suite needs;
  which third-party SDKs call live services in a mocked run and must never be driven (purchases,
  paid APIs).
- **Runs.** The exact build and single-test commands per platform, who starts the local services
  and on which ports, and where tool versions are pinned.
- **Boundaries.** What the agent may edit, what must never leave the repo, and who approves
  requests to tool owners.

## Platform facts

- **iOS (XCUITest).** The test runs in its own runner process and drives the app from there. A
  relaunch is a new app process; launch environment set before `launch()` reaches it. Generated XCUITest code configures
  the app on the main actor: the generated override is `@MainActor override func
  makeApplication()`, so a harness's hook (or its class) must be `@MainActor` too, or the test doesn't
  compile.
- **Android (instrumentation).** The test runs inside the app's own process, and a generated test
  never stops that process, so a relaunch keeps it and its in-memory state. The instrumentation
  lives in that process too: an app that restarts its own process (for a launch key, say) ends the
  test run. Generated Kotlin tests pass their launch keys as extras of the test's own launch (a
  harness's `launchWrapper` takes them through `{{extras}}`). With a wrapper without `{{extras}}`,
  or a `relaunchHelper`, an `ActivityLifecycleCallback` adds them before the Activity's
  `onCreate` reads its intent; a harness with its own callback for the same keys must say so.

## What the app must do

1. **Read where its backend is at launch.** iOS: launch environment. Android: string extras on the
   launch intent. A base URL key, plus for mocks a mock base URL and a mock session id sent as
   `X-Mock-Session` on every request.
2. **Refuse a half-configured launch.** A mock base URL without a session shows an error screen
   instead of the app. Otherwise the app talks to the mock server outside any session, or to its real
   backend, and every request check passes on an empty history.
3. **Expose stable ids.** iOS: `accessibilityIdentifier`. Compose: `testTag` under a root with
   `testTagsAsResourceId = true`, set again inside each dialog and bottom sheet, which are separate
   windows. One id per element: an id on a container lands on its children, so combine the container
   into one element. Keep a catalog of ids in the repo so flows and reviews share one list.
4. **Optional: record its traffic** for a bundle from a real run. Add the on-device network recorder
   ([mobile-network-recorder](https://github.com/ArjangConsulting/mobile-network-recorder))
   and turn it on only when the launch asks for a HAR file (`APITRACE_HAR_FILE`), with
   `captureRequestBodies` and `captureResponseBodies` in its `install`: an entry without its body
   can't be imported. Android also calls `APITraceHarFile.enableFromLaunchIntent(application)` in
   `Application.onCreate`, and takes the no-op artifact for release builds.

## The per-app config

One JSON file (the example's `examples/moq.json` shows the fields the example uses):

- `server`: moqserver's port, admin host, readiness path and timeout (at most 86400 seconds), admin auth
  by environment variable name. A host here or in `appHost` has no scheme or port; an IPv6 one goes in
  brackets (`[::1]`).
- `platforms.ios|android`: `appHost` (the machine as the device reaches it: `127.0.0.1` on a
  simulator, `10.0.2.2` on an Android emulator) and `launchEnvironment` with `{{baseURL}}` and
  `{{sessionId}}`. `requireSession` is advisory: for a strict server, the app's serve script passes
  `moqserver serve --require-session` (`mocking-with-moqserver`, "Serving it").
- `auth`: for account steps and backend sessions. `test-routes` calls the backend's own test routes
  on this machine; with `sessionHeader` each run gets its own data set. `firebase-emulator` acts on a
  running Firebase Auth emulator; its `accounts` (`email`, `password`, `claims`) are created at
  `flow_start` when missing, for signing in. An account a flow changes or deletes goes in
  `runAccounts` (`name`, `password`, `claims`): each run creates its own and the flow gets
  `${<name>_email}` and `${<name>_password}`. Nothing deletes them; restart the emulator to clear them.
  When the app signs in anonymously, or a flow changes accounts the run can't name by email, set
  `tenantPerRun: true`: each run then gets a tenant of its own, with `accounts` and `runAccounts` in it.
  Pass its id to the app (`"launchEnvironment": {"APP_AUTH_TENANT": "{{sessionId}}"}`), and have the app
  set it as Firebase Auth's tenant id before the first sign-in, in test launches only. A backend that looks
  users up through an admin SDK must look in the token's tenant.
  A run refuses a `kind` step without such a pool of its own (`tenantPerRun`, or `sessionHeader` with
  `test-routes`), but not an `email` or `uid` step on a shared account: only `uita lint` refuses that.
- Optional, when generated tests go into a test target with its own base class: `generatedTests`
  (`session: "harness"` and the harness's `client`, so the moq steps use the harness's session;
  `timeouts`, a recorded `timeout_ms` to the harness's timeout constant, seconds in Swift and
  milliseconds in Kotlin) and `auth.generatedTests` (a call to the app's own helper per `auth.*` step:
  `delete_user` takes `{{email}}`, `delete_user_by_uid` `{{uid}}`, `delete_user_by_kind` `{{kind}}`).
  A `_by_kind` template must also pass `authSession`, the generated test's own tenant or session id
  (`"try deleteTestAccounts(kind: {{kind}}, tenant: authSession)"`). Write that helper to act only in
  `authSession` and to fail the test when it changes no account. With `tenantPerRun`, the declared
  `accounts` don't exist in a generated test's tenant: harness code creates what the test signs in with, there.
  With a `launchEnvironment` in `auth`, an iOS test context with `harnessLaunchesApp: true` is refused, since
  the app would start without those keys, unless the harness owns the tenant or session: add `"session":
  "harness"` and `"sessionId": "<expression>"` (`"harness.authTenant"`, a plain `String`) to
  `auth.generatedTests.ios`. The harness then makes one id per test (letters, digits and `-`), passes every
  `auth.launchEnvironment` key to its own launch with that id, and calls the `release` route at the end, if
  there is one. `authSession` returns the harness's id. The same works on Android with a `launchWrapper`,
  under `android`. A step before the launch needs the id made before the harness calls its `preLaunchHook`
  or, on Android, before the wrapper runs. Don't name a member of the harness's base class `authSession`.
- Optional, when the team wants no lint warning left standing: `"lint": {"warningsAsErrors": true}`.
  `uita lint` then reports every warning about the flows that use this file as an error.

The auth launch template `{{baseURL}}` reaches the Mac through `10.0.2.2` on an Android emulator
in both flows and generated tests. Leave the auth config's own URL on loopback.
This mapping works for emulators only: a physical device can't reach the Mac at that address, and no
setting changes it.
Lint uses the same lookup as execution and generation. For moq, set `moq_config` or fall back to
`AMOO_EXT_MOQ_CONFIG`. For auth the order is `auth_config`, `moq_config`, then `AMOO_EXT_AUTH_CONFIG`.

Check it with `amoo-ext-moq config check --config <file>`, which also prints each platform's
generated-tests mode, and with `uita lint` on a flow that names it (rule `config-invalid`, both
sections at once). `config check` reads the moq sections only and refuses a config without them: check
one with just an `auth` section with `uita doctor --config <file>` (its `config` check) and `uita lint`.
Unknown keys are refused, so a misspelt key fails instead of leaving a default. For an editor, set
`"$schema"` to ui-test-agent's `schemas/app-config.schema.json` at a pinned commit (`uita config
schema` prints the same).

## Small screenshots

Put an `amoo.config.json` where amoo runs, with `{"version": 1, "screenshots": {"scale": 0.25}}`.
Every capture, a flow's own and the screen amoo saves when a step fails, is then a quarter of one
pixel per point:
enough to tell which screen it is, at a small part of the tokens a full-size image costs a model.
Check it with `amoo config validate --path amoo.config.json`.

## A real backend that tests can share

Runs in parallel need separate data. Give the local backend a header that selects a data set seeded
on first use, a route that drops one, and test routes for what a case must arrange (disable an
account). In the config, `auth.routes` names one per step and selector: `disable_user` with `{email}` in its
path, `disable_user_by_uid` with `{uid}`, `disable_user_by_kind` with `{kind}` (every such account of the
data set, so it needs `sessionHeader`; answer 404 when there is none). Keep those routes out of the API
spec so they never reach a mock bundle, and never expose them beyond this machine. The drop route (`release`) is optional: without it each run's data set stays
on the backend until the backend drops it.

## The UI test target

- iOS: add moqserver's `MoqTestSupport` product by repository URL, pinned to a commit until it tags
  releases. A test that checks request bodies or compares requests needs moqserver `3001d07` or
  later on both platforms. From moqserver `d15eb52` on, the package needs Swift 6.4.4 (Xcode 27.3)
  and iOS 15 or macOS 12. If only the app's minimum iOS is lower, raise the UI test target's
  deployment target alone. With an older Xcode, pin moqserver `5db59dd` (Swift tools 5.9, iOS 13),
  which has every call generated tests use. The pin is the client's only: the server can be newer.
- Android: add `com.github.ArjangConsulting:moqserver:<10-character sha>` from JitPack as
  `androidTestImplementation`, with `androidx.test:runner`, `androidx.test.ext:junit` and, for
  Compose, `ui-test-junit4`. From moqserver `4d1fe14` on, the client is compiled with Kotlin 2.5.0,
  which an app's Kotlin compiler reads from 2.4 on. With an older Kotlin, pin `5db59dd37f`
  (compiled with 2.4.21, so Kotlin 2.3 or later).
- Keep generated tests unedited in a folder of their own. A caller run never commits or pushes.

## Devices

- iOS: a flow that signs in sets `"dismiss_system_dialogs": true` at the top; amoo, and the test
  generated from the flow, answer the Save Password sheet with Not Now. Leave password AutoFill on,
  as users' devices have it.
- Android: an app that targets API 37 can't reach `10.0.2.2` on Android 17 until the local-network
  permission is granted; a test build that only talks to the development machine can target 36.
- Use devices no other session is using (`amoo env list`).

## Done when

`uita doctor --config <per-app config>` has no `fail` with the servers up; a `warn` needs a reason to
stay. And a flow that launches the app, signs in and asserts the first screen passes `uita lint --for-generation` and
`uita repeat` on two devices, once against the real backend and, if mocks are used, once against
moqserver.
