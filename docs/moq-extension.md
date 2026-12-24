# amoo-ext-moq

The moq extension (`Sources/AmooExtMoq`, `Sources/MoqBridge`, shared types in `Sources/ExtensionKit`). amoo
calls it for `moq.*` flow steps and for their generated test code.

Restated in: the `mocking-with-moqserver` skill ("Serving it", "In a flow"), the `writing-ui-tests` skill
("Running a case for a caller", steps 2, 4 and 5) and the `onboarding-an-app` skill ("Platform facts", "The
per-app config", "The UI test target"); the library note in README.md ("Status"). Change them in the same
commit.

The package also exposes `MoqBridge` as a library product. It carries no compatibility guarantee: its API can
change or go away in any commit or release, so pin an exact one or call `amoo-ext-moq` instead.

## What it does

- Steps: `moq.activate_scenario`, `moq.select_variant`, `moq.reset_variant`, `moq.mark`, `moq.assert_request`,
  `moq.assert_no_rejected_requests`, `moq.assert_no_unmatched_requests`, `moq.assert_all_requests_carry_session`,
  `moq.assert_session_reached`.
- Lifecycle: at flow start, attach to a running moqserver and create an isolated session
  (`POST /_admin/sessions`), returning launch-env keys amoo merges into app launches; release the session at
  flow end.
- Codegen: emit `MoqClient` calls for XCUITest (Swift) and for Espresso and Compose (Kotlin); names and
  predicates match moqserver's clients exactly.
- The wire contract with amoo is amoo's `docs/flow-extensions.md` (protocol 1): verbs `describe`,
  `flow_start`, `step`, `flow_end`, one JSON request on stdin and one reply on stdout. `describe` lists only
  implemented steps, so a flow using an unbuilt one fails before step 1.
- The `describe` reply comes from `StepCatalog` in `ExtensionKit`, for this extension and `amoo-ext-auth`: a
  `description` of the extension, and in `steps` an object per step with its `name`, a `description` and, for a
  check one more request could turn from pass to fail, a `check`. `assert_request` has
  `{"kind": "exact_count", "argument": "times"}`, and `"needs_settle_when": ["distinct", "increasing"]`, since a
  later request can fail those comparisons without `times`; `assert_no_rejected_requests`,
  `assert_no_unmatched_requests` and `assert_all_requests_carry_session` have `{"kind": "absence"}`. The other
  steps have none: `times` of `select_variant` sets something up, and `assert_session_reached` waits for a
  request. The text is static, never built from a config, since amoo prints it. An amoo that doesn't read the
  descriptions and checks takes the names and ignores the rest.
- Built: the four protocol verbs; attach (wait on the config's readiness path), one session per run, launch keys
  returned as `launch_environment` plus `${moq_session}`; all nine steps. The bridge never starts moqserver;
  the app's own serve script does. `session start|end` and `config check` remain for use outside amoo.
- Flows find the config through the flow variable `moq_config` (or `AMOO_EXT_MOQ_CONFIG`) and the port through
  `moq_port` (or `MOQ_PORT`). Relative paths resolve against amoo's working directory.

## The server

- moqserver's request assertions are frozen (server `6b6c130`, clients `5b2ecf7`): `POST /_admin/requests/query`,
  `POST /_admin/requests/mark`, and `times` on the variant route. Specs: its `docs/ADMIN_API.md` ("Request
  queries"), `server/MoqTestSupport/README.md` and `clients/kotlin/README.md`.
- Each request check sends the same query body as the `MoqClient` call of the same name, so a flow step and a
  generated test get the same verdict from the server. Keep it that way: never evaluate a predicate in the bridge.
  `assert_no_unmatched_requests` sends `{"unmatched": true, "times": 0}`, which needs moqserver `8091415` or later.
- At flow start the bridge reads moqserver's capabilities (`GET /_admin/version`, moqserver `748fae4`; a 404
  means none) and keeps them in the run state. `mark` and the `assert_*` steps need `request-query`;
  `select_variant` with `times` needs `limited-overrides`; `assert_request` needs `request-query-parameters` for
  `query`, `request-body-predicates` (moqserver `bcdfe6a`) for `body`, and `request-query-distinct` and
  `request-query-increasing` (moqserver `9e93779`) for those lists. A step whose capability is missing fails with
  the name and the first moqserver commit that has it, without calling the server, so an old server can't pass a
  check by matching nothing. Check capabilities, never the version: source builds report `version` and `commit`
  as null. `uita doctor` checks the same list before a run ([uita](uita.md), "doctor"). moqserver's
  `docs/NON_GOALS.md` lists what it won't do; read it before asking for a server feature.
- `endpoint` is a moqserver endpoint key as `GET /_admin/endpoints` lists it. From moqserver `543bd37` a
  trailing-slash difference resolves, and an unknown key answers 400 with the closest key, which fails the
  step, so a `times: 0` check can't pass on a typo. Older servers silently match nothing.

- A platform's `requireSession` in the per-app config is advisory: the bridge attaches to an already running
  server and can't set its flags, and `session start` only echoes the key. To reject mock requests that have no
  `X-Mock-Session` (428), the app's serve script starts it strict: `moqserver serve --project <bundle>
  --port <port> --require-session --capture-request-headers --capture-request-query
  --capture-request-bodies 65536`. A moqserver with the capability `server-settings` (`b924944`) reports how it
  was started at `GET /_admin/settings`; `uita doctor` reads it, the bridge doesn't.

## Step arguments

Snake_case; numbers and booleans may be strings after `${…}` substitution; unknown arguments fail the step.

- `select_variant {endpoint, variant, operation?, times?}`, where `times` makes a one-shot override.
- `reset_variant {endpoint, operation?}` and `activate_scenario {name}`.
- `mark {name}` stores the server time in the run state.
- `assert_request {endpoint?, times?, headers?, query?, body?, distinct?, increasing?, claims?, since?,
  timeout_ms?}`. Without `endpoint` it checks every request of the session, as `MoqClient.assertRequest`
  with no endpoint does, rejected and unmatched ones included (moqserver's `docs/ADMIN_API.md`), e.g. no
  request after a mark carried a token: `times: 0` with a `fingerprint_of` header. Each `headers` item is
  `{name}` plus exactly one of `present` (bool), `scheme`, `fingerprint_of` or `equals`, one-to-one with
  `MoqHeaderExpectation`. Each `query` item is `{name}` plus exactly one of `present` (bool), `equals` or
  `fingerprint_of`, one-to-one with `MoqQueryExpectation`; names are case-sensitive. `query` needs the
  capability `request-query-parameters` (moqserver `d9ba477`) and a server started with
  `--capture-request-query`; without capture the server answers 409 and the step fails with its reason.
  A failed check lists near misses with the query that was sent.
- Each `body` item is `{path}` plus at least one of `present` (bool), `equals` (any JSON), `in` (array),
  `contains`, `starts_with`, `ends_with`, `matches_regex`, `gt`/`gte`/`lt`/`lte` (number or string), `type`,
  `length` (whole number) or `fingerprint_of`, with the modifiers `ignore_case` (bool) and `quantifier` (`any`,
  `all`, `none`). It maps word for word to moqserver's `BodyPredicate` (`starts_with` → `startsWith`); `path`
  is RFC 9535 JSONPath. Values inside `body`, `headers`, `query`, `distinct` and `increasing` are never
  converted: `"5"` stays a string and `5` a number, since a body condition compares JSON types, and a `${…}`
  variable always arrives as a string. Numbers of 2^53 or more (or -2^53 or less) are refused, because the
  bridge carries numbers as doubles; a decimal of more than 17 significant digits is rounded, as the clients'
  literals round it. Only the shape is checked locally; the server checks the path, how operators combine and
  credential rules, and its 400 reason fails the step (server reasons name fields in camelCase). Compare a
  credential member with `fingerprint_of`. `body` needs a server started with `--capture-request-bodies
  <bytes>`; a truncated body leaves the row undecided, and the message names the size to raise the flag to.
- `distinct` and `increasing` are lists of keys, `header:<name>`, `query:<name>`, `claim:<name>` (listed
  under the `jwt-claims` add-on's `trace_claims`) or `body:<path>`, which the matched requests must all
  differ on, or strictly increase on in the order the server answered. Each needs `times` of 2 or more,
  or none, and the capture flag of its source (`body:` keys need `--capture-request-bodies`). A failed
  comparison ends the step at once, as in the clients, since recorded requests never change.
  `failedComparisons` and `undecided` reach `report.json` in the step's result, and the message has their
  lines. `distinct: ["header:Authorization"]` with `times: 2` proves a retry after a token refresh sent
  another token; don't also list `claim:sub`, which repeats for the same user. The Firebase Auth emulator can issue identical tokens within one second, so `distinct` can fail there on a correct app.
- `assert_no_rejected_requests {since?}`; `assert_no_unmatched_requests` takes none.
- `assert_all_requests_carry_session {claims?, include_unattributed?, since?}`.
- `assert_session_reached {timeout_ms?}` passes once any request reaches this run's session.
  Make it a required step after the app's first request and before other request checks. A launch
  without the session key can leave an empty history on which negative assertions pass. The step
  sends the same unfiltered query (`{}`) as `MoqClient.assertRequest()` with no endpoint.
- `since` is a mark name or Unix seconds on the server clock. A run looks a number-like text up as a
  mark first, a generated test reads it as seconds, so a mark meant for generation needs a letter.

## A failed step

A step that fails replies `ok: false` with a `failure_kind` in its `result`, from the closed list
`ExtensionFailureKind` in `ExtensionKit`; amoo keeps it in `report.json` and [`uita`](uita.md) turns it into the
run's failure reason. Nothing classifies on message text.

| `failure_kind` | The step |
| --- | --- |
| `request_check_failed` | moqserver answered the check with no. |
| `request_check_undecided` | It answered no with a non-empty `undecided` list: it couldn't check some request's body. |
| `capture_off` | It answered the check 409: it runs without the capture flag the check needs. |
| `missing_capability` | The server lacks a capability the step needs. |
| `usage_error` | An argument or the config is wrong. |
| `environment_error` | The server didn't answer, or refused the call (an unknown variant or endpoint included). |
| `tool_error` | The server's answer made no sense: our defect, or another server on the port. |

For the first two, `result` is moqserver's whole answer with the kind added; for the others it holds only the
kind. A `flow_end` that can't release the session sends its kind the same way, which amoo keeps in the
report's `teardown` (from `0866f86`; an older amoo drops it). The warning that no request reached the session
has none, since nothing is left behind. A `flow_start` that fails has none: amoo reads none there.

## Flow end

- Flows should set amoo's `"terminate_app_at_end": true`: an app left running keeps sending its released
  session id, and other runs' session checks on a shared server would see it. A flow with no `moq.*` step
  declares `"extensions": ["moq"]` to get a session; vars alone don't start the extension.
- Just before releasing the session, `flow_end` creates the output directory if needed and writes
  `<output_dir>/moq-session.json`. It contains `schema`, `session`, `requests`, `unmatched`, `rejected`,
  `app_terminated` and `apps_launched`. The counts come from the
  same query bodies the steps send; a failed query leaves its count `null`. amoo prints `flow_end`'s message
  as a note and `ok: false` as a teardown warning; neither changes pass/fail. The bridge warns when the run
  launched an app (`apps_launched`) and no request reached the session, and notes an app left running only
  when one was launched. A check that should fail the run belongs in a step (`assert_session_reached`).

## Generated tests

An extension step the flow has before the app's first launch stays before it in the generated test
from amoo `76d8d15` on, which reports `"codegen": {"pre_launch_steps": true}` in `amoo capabilities`:
in XCUITest's `setUp`, after every extension's setup lines and just before `app.launch()`; in Espresso
and Compose, in the test method before `ActivityScenario.launch` or the context's `launchWrapper`. A
`select_variant` there answers the app's first request, in the session that setup has already opened.
amoo refuses, naming the first such step: a built-in step before the launch; a context with
`harnessLaunchesApp`, unless on iOS it names the harness's `preLaunchHook` (amoo `4bd3729`,
`codegen.pre_launch_hook`), whose override then holds every extension's setup lines and the steps;
and async extension code: under `synchronousLifecycle` anywhere in the test, and under a hook
unless it is declared `async throws` (`moq.*` steps are never async). A mark before the launch is
set in `setUp` or the hook, in a property a later `since` reads. An older amoo writes every
extension step after the launch, and [`uita lint --for-generation`](uita.md) refuses a pre-launch
`moq.*` or `auth.*` step with such an amoo (`pre-launch-step`).

- `emit` is built for all three frameworks. For XCUITest, `amoo generate test` gets `import MoqTestSupport`,
  a `moqSession` member with a `moq()` accessor, setup lines that open one session per test and set the
  config's launch keys on `app`, a teardown line that closes it, and one `MoqClient` call per step.
  `body` items become `MoqBodyExpectation` chains (operators joined with `and`, then `all()`/`none()`, then
  `ignoringCase()`), and `distinct`/`increasing` keys become `MoqRequestKey`s, which need the clients from
  moqserver `3001d07` on. A `moq.mark` sets a property its step's reply declares (Swift
  `private var moqMarkBeforeDelete: Double?`, Kotlin `… = null`), and a later `since` unwraps it
  (`XCTUnwrap`, `checkNotNull`), so an unset mark fails instead of checking every request. A property
  leaves no local for amoo to keep with its uses when `codeStyle.maxBodyLines` splits the test into
  step functions, and a mark set in `setUp` or a pre-launch hook is read after the launch. XCTest
  and JUnit make a new test-class instance for each test, so a mark never reaches another test. The
  property is `moqMark` and the name's ASCII words in camelCase, any other ASCII character
  separating words (`before-delete`, `before_delete` and `beforeDelete` all become
  `moqMarkBeforeDelete`), so it matches `[a-z][A-Za-z0-9]*` as naming lint rules want. SwiftLint's
  default `identifier_name` still warns past 40 characters, so keep a name to about 30 letters and
  digits. A name with a character outside ASCII, no letter or digit, or that reads as a number (a
  generated `since` would take it as Unix seconds) is refused. `emit` sees one step at a time, so
  `uita lint --for-generation` refuses two marks that share a property, and one name set twice
  unless amoo reports `codegen.member_dedupe` (`752e412`), since an older amoo may declare the
  property twice (`mark-local`).
  `assert_session_reached` becomes `assertRequest(timeout:)` with no endpoint, which
  passes once any request reached the session (moqserver `d9ba477`). The config is found as `flow_start` finds
  it: through the flow variable `moq_config`, which amoo sends with `emit`, then `AMOO_EXT_MOQ_CONFIG`. The
  generated test reads `MOQ_PORT` at run time (`TEST_RUNNER_MOQ_PORT=<port> xcodebuild test`), defaulting to
  the config's port. The test target depends on moqserver's `MoqTestSupport` product, pinned by repository URL
  and commit (moqserver `96dcd23`, whose Swift package needs Swift 6.4.4 and iOS 15 or later; `body`, `distinct` and
  `increasing` need `3001d07` or later).
- For Espresso and Compose the same calls come out in Kotlin (`com.moqserver.testsupport.MoqClient`, from
  JitPack as `com.github.ArjangConsulting:moqserver:<10-character sha>`; from moqserver `4d1fe14` on it is
  compiled with Kotlin 2.5.0, so the app needs Kotlin 2.4 or later). The setup opens the session on the
  Android platform's `appHost`, which is where both the app and the test reach the server from a device,
  and reads the port from the instrumentation argument `MOQ_PORT`
  (`am instrument -e MOQ_PORT <port>`, or
  `-Pandroid.testInstrumentationRunnerArguments.MOQ_PORT=<port>` with Gradle).
  amoo's generated Kotlin test builds the launch intent itself. When amoo reads protocol 2 (`3068130`),
  setup keeps the per-test launch keys in a member map and returns them as `launch_environment`, which
  amoo adds to that intent as extras. With an older amoo, or a Compose `launchWrapper` without
  `{{extras}}`, an `ActivityLifecycleCallback` at `Stage.PRE_ON_CREATE` adds them instead, just before
  the activity's `onCreate` reads its intent, which works because instrumented tests run in the app's
  process. A context with a `relaunchHelper` keeps the callback too, since a relaunch through the app's
  helper may build a fresh intent. A relaunch in an Espresso or Compose test keeps the app's process,
  so a request the app sends once per process isn't sent again; `uita lint --for-generation` warns
  about a request check counting from a mark set before one ([uita](uita.md),
  `since-across-relaunch`). Two effects of `launch_environment`, both amoo's run-time rules: a key
  the flow's own launch sets wins over the extension's (a flow that writes the mock base URL literally
  keeps the port it was generated with), and the same key from both extensions stops generation.
  Kotlin needs no `requires`: the client's calls block, and a JUnit test can't suspend.

### A harness that owns the session

An app whose own test harness opens the session sets `"generatedTests": {"ios": {"session": "harness",
"client": "mockServer"}, "android": {…}}` in its per-app config. Setup and teardown then write nothing
but `import MoqTestSupport` (Swift), and every step calls the client expression instead of `moq()`.
The client must be the harness's blocking `MoqClient` for this test's session. An expression that isn't a
plain name, member or call chain is put in parentheses, and one that starts with `try` or `await` is
refused. The harness then owns the rest: the launch keys, `MOQ_PORT` and admin auth, one session per test
(or `times` counts and parallel runs break), and stopping the app before the session closes.

- It needs the harness to launch the app: a test context with `harnessLaunchesApp` (XCUITest) or a
  `launchWrapper` (Espresso or Compose; amoo `1da5c33` launches through it in both). Every phase refuses
  it otherwise, steps included, since amoo's `--allow-incomplete` drops a refused setup silently.
- Under `harnessLaunchesApp` the harness launches before any generated code runs. On iOS, a context
  that names the harness's `preLaunchHook` takes a step the flow has before the launch: amoo writes it
  in the hook's override, and it calls the client expression there, so the harness must have opened
  this test's session before it calls the hook. Setup adds no line to the hook, only the import.
  Without the hook, and always on Android, amoo refuses the step. A `launchWrapper` takes one, before
  the wrapper's call, as long as the harness has opened the session by then (in its `@Before`, not
  inside the wrapper): the step calls the harness's client.
- Without a `generatedTests.ios` entry, an XCUITest context with `harnessLaunchesApp` is refused at
  setup, because launch keys set there may come after the harness's launch. `"session": "test"` keeps
  the old setup anyway; with a `preLaunchHook`, its keys precede the launch only in a test whose flow
  has a step before the launch, since amoo uses the hook only then. Compose has no such check: the keys reach a wrapper's launch through `{{extras}}`, or
  the lifecycle callback without it (not run yet), but a harness that also opens a session then has two.
- `"timeouts": {"30000": "<code>"}` in a platform's entry, with either session owner, writes that code
  for a step's recorded `timeout_ms` of 30000 (`assert_session_reached`, `assert_request`), in the
  client's unit: a `TimeInterval` in seconds in Swift, a `Long` in milliseconds in Kotlin. A timeout
  the map lacks stays a literal; code that awaits is refused. The extension's own map, not amoo's
  `timeoutExpressions`, since the two clients take different units and amoo's Compose emitter doesn't read
  that map yet.
- `amoo-ext-moq config check` prints each platform's mode. An entry refuses unknown keys, a platform
  missing from `platforms`, and a client ending in `?`. A misspelt `generatedTests` key itself is refused
  like any other unknown key ([per-app config](app-config.md)). macOS XCUITest uses the `ios` entry, as its
  setup uses the `ios` platform.
- Every phase repeats the setup's check for a missing iOS entry, for the same `--allow-incomplete` reason.
- Not compiled against a real harness yet.
- This covers the moqserver session only. A harness that also owns the auth tenant or session says so in
  `auth.generatedTests` ([amoo-ext-auth](auth-extension.md)).

### Variables as code (protocol 2)

Protocol 2 of `emit` (amoo `3068130`, its `docs/flow-extensions.md` "Variables as code"): when the app's
test context maps a flow variable in `varExpressions`, a step's request names the argument values that
come from code, by JSON Pointer, with the code to write. Both extensions write that code where the
value's string literal would go (Swift `MoqJSONValue` slots, `equals`, `in` and the comparisons, as
`.string(…)`; `String` slots as it is), and answer `protocol: 2` whenever amoo reads it. A value the
step writes any other way (a mark's property name, part of a test-routes path, a number such as `times`,
a `distinct` key) is refused naming the argument, and so is a mapped `moq_config` or `auth_config`,
which the extensions read while the test is written. An `auth.*` step takes code only through its
`auth.generatedTests` template ([amoo-ext-auth](auth-extension.md)); a template's `requires` come from the
template, so code that awaits needs `await` in the template too. Kotlin launch keys use `launch_environment`
from setup, the other half of protocol 2 (above).
