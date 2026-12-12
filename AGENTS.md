# ui-test-agent

A UI test agent for iOS and Android apps, plus the bridge that lets [amoo](https://github.com/ArjangConsulting/amoo-ai)
flows drive a [moqserver](https://github.com/ArjangConsulting/moqserver) mock server. Given a feature or screen, the agent
reads the app's code, gets mock data, drives the app with amoo against an isolated moqserver session, asserts UI state,
requests and accessibility, and leaves a checked-in flow, a generated test, bundle changes and a compact JSON report.

This file is the shared instruction set for any coding agent working in this repo.

## Where things live

| Repo | Owns | Knows about the others? |
| --- | --- | --- |
| [amoo](https://github.com/ArjangConsulting/amoo-ai) | Device driving, flows, test generation, a general external-step hook (`prefix.step` → `amoo-ext-<prefix>`) | No |
| [moqserver](https://github.com/ArjangConsulting/moqserver) | Mock server, admin API, `MoqClient` (Swift, Kotlin), `moq-author` | No |
| **ui-test-agent** (this repo) | `amoo-ext-moq`, `amoo-ext-auth`, `uita`, the per-app config format, the agent + skills plugin, the eval | Yes: uses both, through their CLIs and public APIs only |
| Each app under test | Its own per-app config, mock bundle, flows and tests | Uses this repo's tools |

Rules that follow from this:

- Never vendor or copy amoo or moqserver code or docs here. Call their CLIs and read their `--help`.
- When this repo needs something from amoo or moqserver, ask that tool's owner for a feature framed as a general
  capability that helps the tool's standalone users too, not as a ui-test-agent special case. Each tool designs and
  ships it on its own terms; this repo adopts it once it lands.
- **This repo is public and generic.** Never put an app's name, its config, mock data, flows, findings, local paths
  or the names of agent sessions here, in code, docs, tests, examples or commit messages. App-specific material lives
  in the app's own repo. Examples and tests use the fictional app in `examples/`.
- App teams bring their gaps in amoo or moqserver here, or go straight to the owning tool. A gap comes as one
  self-contained item with its evidence level (`plugins/ui-test-agent/skills/writing-ui-tests/references/reporting-a-tool-gap.md`);
  this repo answers each with a verdict and the owner it went to. The user approves each batch sent to a tool's
  owner; a correction to an item already approved goes without asking.

## Pieces

All built but `uita triage` and the request renderer (piece 6).

1. **`amoo-ext-moq`** (Swift executable). amoo calls it for `moq.*` flow steps and for their generated test code:
   - Steps: `moq.activate_scenario`, `moq.select_variant`, `moq.reset_variant`, `moq.mark`, `moq.assert_request`,
     `moq.assert_no_rejected_requests`, `moq.assert_no_unmatched_requests`, `moq.assert_all_requests_carry_session`,
     `moq.assert_session_reached`.
   - Lifecycle: at flow start, attach to a running moqserver and create an isolated session
     (`POST /_admin/sessions`), returning launch-env keys amoo merges into app launches; release the session at
     flow end.
   - Codegen: emit `MoqClient` calls for XCUITest (Swift) and for Espresso and Compose (Kotlin); names and
     predicates match moqserver's clients exactly.
   - The wire contract with amoo is amoo's `docs/flow-extensions.md` (protocol 1, amoo `2579744`): verbs
     `describe`, `flow_start`, `step`, `flow_end`, one JSON request on stdin and one reply on stdout. `describe` lists
     only implemented steps, so a flow using an unbuilt one fails before step 1.
   - `emit` (amoo `508021a`) is built for all three frameworks. For XCUITest, `amoo generate test` gets `import
     MoqTestSupport`, a `moqSession` member with a `moq()` accessor, setup lines that open one session per test and
     set the config's launch keys on `app`, a teardown line that closes it, and one `MoqClient` call per step.
     `body` items become `MoqBodyExpectation` chains (operators joined with `and`, then `all()`/`none()`, then
     `ignoringCase()`), and `distinct`/`increasing` keys become `MoqRequestKey`s, which need the clients from
     moqserver `3001d07` on. A `moq.mark` becomes a local (`before-delete` → `moqMarkBeforeDelete`) that later
     `since` arguments name. `assert_session_reached` becomes `assertRequest(timeout:)` with no endpoint, which
     passes once any request reached the session (moqserver `d9ba477`). The config is found as `flow_start` finds
     it: through the flow variable `moq_config`, which amoo sends with `emit` from `7c425ac`, then
     `AMOO_EXT_MOQ_CONFIG`. The generated test reads `MOQ_PORT` at run time (`TEST_RUNNER_MOQ_PORT=<port> xcodebuild
     test`), defaulting to the config's port. The test target depends on moqserver's `MoqTestSupport` product,
     pinned by repository URL and commit (moqserver `5db59dd`; `body`, `distinct` and `increasing` need `3001d07`
     or later).
   - For Espresso and Compose the same calls come out in Kotlin (`com.moqserver.testsupport.MoqClient`, from
     JitPack as `com.github.ArjangConsulting:moqserver:<10-character sha>`). The setup opens the session on the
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
     helper may build a fresh intent. Two effects of `launch_environment`, both amoo's run-time rules: a key
     the flow's own launch sets wins over the extension's (a flow that writes the mock base URL literally
     keeps the port it was generated with), and the same key from both extensions stops generation.
     Kotlin needs no `requires`: the client's calls block, and a JUnit test can't suspend.
   - An app whose own test harness opens the session sets `"generatedTests": {"ios": {"session": "harness",
     "client": "mockServer"}, "android": {…}}` in its per-app config. Setup and teardown then write nothing
     but `import MoqTestSupport` (Swift), and every step calls the client expression instead of `moq()`.
     The client must be the harness's blocking `MoqClient` for this test's session. An expression that isn't a
     plain name, member or call chain is put in parentheses, and one that starts with `try` or `await` is
     refused. The harness then owns the rest: the launch keys, `MOQ_PORT` and admin auth, one session per test
     (or `times` counts and parallel runs break), and stopping the app before the session closes.
     - It needs the harness to launch the app: a test context with `harnessLaunchesApp` (XCUITest) or a
       `launchWrapper` (Espresso or Compose; amoo `1da5c33` launches through it in both). Every phase refuses
       it otherwise, steps included, since amoo's `--allow-incomplete` drops a refused setup silently.
     - A flow step that came before the launch (a one-shot `select_variant`) runs after the harness has
       launched the app: inside `launchApp { }`, or after `super.setUp()`.
     - Without a `generatedTests.ios` entry, an XCUITest context with `harnessLaunchesApp` is refused at
       setup, because launch keys set there may come after the harness's launch. `"session": "test"` keeps
       the old setup anyway. Compose has no such check: the keys reach a wrapper's launch through `{{extras}}`, or
       the lifecycle callback without it (not run yet), but a harness that also opens a session then has two.
     - `"timeouts": {"30000": "<code>"}` in a platform's entry, with either session owner, writes that code
       for a step's recorded `timeout_ms` of 30000 (`assert_session_reached`, `assert_request`), in the
       client's unit: a `TimeInterval` in seconds in Swift, a `Long` in milliseconds in Kotlin. A timeout
       the map lacks stays a literal; code that awaits is refused. The extension's own map, not amoo's `timeoutExpressions`, since the
       two clients take different units and amoo's Compose emitter doesn't read that map yet.
     - `amoo-ext-moq config check` prints each platform's mode. An entry refuses unknown keys, a platform
       missing from `platforms`, and a client ending in `?`. A misspelt `generatedTests` key itself is refused
       like any other unknown key (piece 3). macOS XCUITest uses the `ios` entry, as its setup uses the `ios`
       platform.
     - Every phase repeats the setup's check for a missing iOS entry, for the same `--allow-incomplete` reason.
     Checked with amoo `d0ecef0`: `generate test` from the `token-refresh` flows with a base class
     (`harnessOwnsApp`), on both platforms. Not compiled against a real harness yet.
   - Protocol 2 of `emit` (amoo `3068130`, its `docs/flow-extensions.md` "Variables as code"): when the app's
     test context maps a flow variable in `varExpressions`, a step's request names the argument values that
     come from code, by JSON Pointer, with the code to write. Both extensions write that code where the
     value's string literal would go (Swift `MoqJSONValue` slots, `equals`, `in` and the comparisons, as
     `.string(…)`; `String` slots as it is), and answer `protocol: 2` whenever amoo reads it. A value the
     step writes any other way (a mark's local name, part of a test-routes path, a number such as `times`,
     a `distinct` key) is refused naming the argument, and so is a mapped `moq_config` or `auth_config`,
     which the extensions read while the test is written. An `auth.*` step takes code only through its
     `auth.generatedTests` template (piece 2); a template's `requires` come from the template, so code
     that awaits needs `await` in the template too. Checked with amoo `3068130`: `token-refresh` with
     `email` and `password` mapped to code generates and compiles on both platforms, the code at the
     sign-in fills and in the `body` check's `equals`, `contains` and `fingerprint_of`. Kotlin launch keys use
     `launch_environment` from setup, the other half of protocol 2 (above).
   - moqserver's request assertions are frozen (server `6b6c130`, clients `5b2ecf7`): `POST /_admin/requests/query`,
     `POST /_admin/requests/mark`, and `times` on the variant route. Specs: its `docs/ADMIN_API.md` ("Request
     queries"), `server/MoqTestSupport/README.md` and `clients/kotlin/README.md`.
   - Built: the four protocol verbs; attach (wait on the config's readiness path), one session per run, launch keys
     returned as `launch_environment` plus `${moq_session}`; all nine steps. The bridge never starts moqserver;
     the app's own serve script does. `session start|end` and `config check` remain for use outside amoo.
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
     as null. moqserver's `docs/NON_GOALS.md` lists what it won't do; read it before asking for a server feature.
   - Step arguments (snake_case; numbers and booleans may be strings after `${…}` substitution; unknown arguments
     fail the step):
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
       another token; don't also list `claim:sub`, which repeats for the same user.
     - `assert_no_rejected_requests {since?}`; `assert_no_unmatched_requests` takes none.
     - `assert_all_requests_carry_session {claims?, include_unattributed?, since?}`.
     - `assert_session_reached {timeout_ms?}` passes once any request reaches this run's session; put it right after
       the app's launch. A launch without the session key sends the app to its real backend, and every other check
       would then pass on an empty history. It sends an unfiltered query (`{}`), as `MoqClient.assertRequest()` with
       no endpoint does.
     - `since` is a mark name or Unix seconds on the server clock.
   - `endpoint` is a moqserver endpoint key as `GET /_admin/endpoints` lists it. From moqserver `543bd37` a
     trailing-slash difference resolves, and an unknown key answers 400 with the closest key, which fails the
     step, so a `times: 0` check can't pass on a typo. Older servers silently match nothing.
   - Flows should set amoo's `"terminate_app_at_end": true` (amoo `638c4b8`): an app left running keeps sending its
     released session id, and other runs' session checks on a shared server would see it. A flow with no `moq.*`
     step declares `"extensions": ["moq"]` to get a session; vars alone don't start the extension.
   - Just before releasing the session, `flow_end` writes `<output_dir>/moq-session.json`:
     `{schema, session, requests, unmatched, rejected, app_terminated, apps_launched}`. The counts come from the
     same query bodies the steps send; a failed query leaves its count `null`. From amoo `d38b415`, `flow_end`'s
     message prints as a note and `ok: false` as a teardown warning; neither changes pass/fail. The bridge warns
     when the run launched an app (`apps_launched`, amoo `686317a`) and no request reached the session, and notes
     an app left running only when one was launched. A check that should fail the run belongs in a step
     (`assert_session_reached`).
   - Flows find the config through the flow variable `moq_config` (or `AMOO_EXT_MOQ_CONFIG`) and the port through
     `moq_port` (or `MOQ_PORT`). Relative paths resolve against amoo's working directory.
2. **`amoo-ext-auth`** (Swift executable): account fixtures for `auth.*` steps. Two providers sit behind the same
   steps: the Firebase Auth emulator (`firebase-emulator`), and the app backend's own test routes (`test-routes`).
   - Steps, each `{email}`: `auth.disable_user`, `auth.enable_user`, `auth.delete_user`, `auth.revoke_tokens`.
     An unknown email fails the step.
   - Prerequisite, for the `firebase-emulator` provider only: a running Firebase Auth emulator, which comes with the Firebase CLI
     (`brew install firebase-cli` or `npm install -g firebase-tools`; needs Node.js), started with
     `firebase emulators:start --only auth --project <projectId>`. `flow_start`'s failure message gives both
     commands. moqserver neither includes nor calls the emulator: its `jwt-claims` add-on only decodes the token
     the app sends. An app that doesn't sign in through Firebase uses `test-routes`.
   - The per-app config gains `"auth": {"provider": "firebase-emulator", "host": "127.0.0.1:9099",
     "projectId": "demo-example"}`. `host` is how this Mac reaches the emulator and falls back to
     `FIREBASE_AUTH_EMULATOR_HOST`; a Google host is refused, so these steps never touch a real project. The flow
     finds the config through the var `auth_config`, then `moq_config`, then `AMOO_EXT_AUTH_CONFIG`. `flow_start`
     fails if the emulator doesn't answer.
   - Declared accounts (`firebase-emulator` only): `"accounts": [{"email", "password", "claims"?}]` in the auth
     section. `flow_start` creates each missing one (admin sign-up, then `accounts:update` with the claims as
     custom attributes; the emulator ignores claims at sign-up) and fails if one that exists differs in password,
     claims or disabled state, naming the fields, never the values. Runs that start together may race to create
     one: `EMAIL_EXISTS` counts as present, and the run waits up to 2 s for the winner's claims. A claims update
     that fails deletes the new account. Created accounts stay; they are the app's fixtures. Unknown keys in an
     account are refused, passwords need 6 characters (the emulator's minimum), and emails are unique ignoring
     case. Only a run that starts the auth extension creates them, so a flow that finds the config through
     `moq_config` alone declares `"extensions": ["auth"]`, and generated tests create none. The emulator
     lowercases an email at sign-up and looks one up ignoring case.
   - Per-run accounts (`firebase-emulator` only): `"runAccounts": [{"name", "password", "claims"?}]` in the auth
     section. Every run that starts the auth extension creates each entry, used or not, with a fresh email:
     `<name>-<run id>@example.test`, `_` in the name written as `-` and the run id's letters and digits only (`.test`
     is reserved, so none is real). It sets the claims and returns `<name>_email` and `<name>_password` as flow variables (amoo's
     reply `vars`). A flow that changes or deletes an account acts on `${<name>_email}`, so parallel runs, `uita
     repeat` on several runtimes included, never share one. Steps on a run's own account record
     nothing to restore, and nothing deletes the account afterwards: clearing the emulator (a restart) is up to
     whoever runs it, by the user's decision. A name is lowercase letters, digits and `_`, at most 30 characters. The
     variables replace flow variables of the same name, so pick names no flow uses for anything else; a flow that
     uses them declares them empty in `vars` (`"deleted_email": ""`), which keeps amoo's `flow check` quiet. A creation that fails
     fails `flow_start` with the email. Checked through amoo on the emulator: four parallel runs of one flow that
     disables then deletes `${deleted_email}` each got their own account and passed. A generated test doesn't get
     these variables; map `<name>_email` and `<name>_password` in amoo's test context (`varExpressions`) to the
     harness code that creates the test's own account. The `auth.*` steps then need an
     `auth.generatedTests` template, which takes the code as `{{email}}`; the moq steps write it in place
     (piece 1, protocol 2).
   - Declared `accounts` are for signing in. A flow that changes one (and so could undo a parallel run's) is
     refused by `uita lint` (`shared-account-changed`); the tool keeps no lock or hold of its own. An app that
     still changes a declared account in parallel runs gets whatever the runs leave, until the next start
     recreates a deleted one or fails on a changed one.
     Checked against firebase-tools 15.18.0: creation, an untouched match, four parallel starts on a fresh
     emulator (one created, all passed), and a changed password and disabled state refused.
   - `flow_end` puts back every shared account a step changed, as the run first found it: re-enables or re-disables it, or
     recreates a deleted one with its id, fields and password (the emulator keeps the password readable in its
     fake hash). A revocation can't be undone; the next run signs in fresh.
   - Emulator differences, checked against firebase-tools 15.18.0: after `revoke_tokens`, ID tokens issued earlier
     fail, but the emulator still exchanges an old refresh token, unlike production. After `disable_user`, both
     sign-in and refresh fail with `USER_DISABLED`.
   - It calls the emulator's admin routes (`accounts:lookup`, `update`, `delete`, `batchCreate`) with the
     emulator's `owner` token. Shared protocol types live in `Sources/ExtensionKit`, which `MoqBridge` re-exports.
   - **`test-routes`** calls routes the backend offers for tests, for an app run against its real backend
     (`examples/moq.json` shows the section):
     `"auth": {"provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "sessionHeader": "X-Test-Session",
     "launchEnvironment": {"APP_TEST_SESSION": "{{sessionId}}"}, "routes": {"release": {"method": "DELETE",
     "path": "/_test/sessions/{session}"}, "disable_user": {"method": "PUT", "path":
     "/_test/accounts/{email}/disabled"}, …}}`.
     - `routes` maps a step name to `{method, path}`; `{email}` and `{session}` are percent-encoded into the
       path. A step with no route fails by name, and so does a route that doesn't answer 2xx. `baseURL` must be
       loopback: these routes change data, so they are never called on another machine.
     - With `sessionHeader`, `flow_start` makes an id for the run, sends it in that header on every route call
       and returns `launchEnvironment` (`{{sessionId}}`, `{{baseURL}}`) for amoo to merge into app launches. A
       backend that keeps one data set per id then lets real-backend runs go in parallel, as moqserver sessions
       do for mocked ones. `flow_end` calls the `release` route; a 404 there means nothing reached the session.
       A flow with no `auth.*` step declares `"extensions": ["auth"]` to get a session.
     - Without `sessionHeader` the run shares the backend's data, and `flow_end` undoes the first change to each
       account with the opposite route (`disable_user` ↔ `enable_user`); other steps can't be undone.
     - `emit` is built for this provider, in Swift for XCUITest and Kotlin for Espresso and Compose: a
       per-test `authSession` id, the launch keys, a `release` call in teardown that never fails the test, and
       `authExpect("<METHOD>", "<path>")` per step. The helpers call the backend with blocking calls, since
       neither a JUnit test nor amoo's Kotlin setup can suspend. The config is found through the flow variables
       `auth_config` and `moq_config`, then `AMOO_EXT_AUTH_CONFIG`. In Kotlin the launch keys reach the app the
       way the moq extension's do, and `baseURL`'s loopback host becomes `10.0.2.2`, the development machine
       as an Android emulator reaches it. The `firebase-emulator` provider writes nothing for setup and
       teardown, and answers `ok: false` for a step without a template.
     - A step can call the app's own test helper instead, with either provider: `"generatedTests": {"ios":
       {"delete_user": "try deleteTestAccount(email: {{email}})"}, "android": {"delete_user":
       "deleteTestAccount(email = {{email}})"}}` in the auth section. The template must use every argument the
       step takes (today `{{email}}`), unquoted: it is written as a string literal of the language (Kotlin
       escapes `$`). Swift steps require `throws` when the line has `try`, and `async` when it has `await`.
       Only templated steps change; setup, teardown and other steps stay as the provider writes them. Platforms
       other than `ios` and `android`, unknown steps and placeholders, and multi-line templates are refused when
       the config loads, so a bad template fails `flow_start` too. A binding of extension steps in amoo itself
       is requested, not built.
3. **Per-app config**, a JSON file kept in the app's repo (`examples/moq.json` shows the format). Its sections:
   `app` (a name for messages); `server` (port, admin host, readiness path and timeout, admin auth by env var
   name); `platforms.<platform>` (`appHost`, `requireSession`, `launchEnvironment`, whose values may use
   `{{baseURL}}`, built from `appHost`, e.g. `10.0.2.2` on an Android emulator, and `{{sessionId}}`);
   `generatedTests` (piece 1), who owns the session in generated tests; and `auth` (piece 2).
   `schemas/app-config.schema.json` describes every key. Add fields with the steps that use them.
   - Unknown keys are refused when a config loads, at any depth: `amoo-ext-moq` checks the top level and its
     sections, `amoo-ext-auth` the top level and `auth`, so a misspelt key can't leave a default in force. Each
     type describes its keys in `ConfigSchema` (`ExtensionKit`) through an exhaustive switch over its
     `CodingKeys`, so a key without a description doesn't compile. `$schema` is allowed at the top.
   - `uita config schema` prints the JSON Schema those descriptions make; it is checked in as
     `schemas/app-config.schema.json`, and a test fails until the file is regenerated after a change. An app
     points `$schema` at it by commit
     (`https://raw.githubusercontent.com/maniramezan/ui-test-agent/<commit>/schemas/app-config.schema.json`)
     until releases are tagged. It covers keys and types; the extensions' own checks stay in Swift.
   - Facts only the agent reads (lifecycle reasons, the product's account states, run commands, boundaries) stay
     as prose in the app's own AGENTS.md, and tool pins in the app's pin file: an app-profile file was proposed
     and declined, since most of it repeated amoo's context or this config and no tool would read the rest.
4. **The agent and lean skills**, packaged as a plugin. Discovery once; anything repeatable becomes an amoo flow that
   runs on the CLI at no model cost.
   - The plugin is `plugins/ui-test-agent/` (version `0.1.0`): one `skills/` folder, with a manifest per harness.
     Claude Code reads `.claude-plugin/plugin.json`, listed by `.claude-plugin/marketplace.json` at the repo root.
     Codex reads `plugin.json` at the plugin's root (a portable Agent Plugins 1.0.0 manifest, as amoo ships),
     listed by `.agents/plugins/marketplace.json`. Checked with Codex CLI
     0.177.1 in an isolated `CODEX_HOME`: it reads the Codex marketplace and the portable manifest first (with
     neither, the Claude files), installs the plugin and lists the skills as `ui-test-agent:<skill>`. There is no
     Codex agent file: a `codex exec` prompt asks for the skill by name. No case has been run through Codex
     yet. Other harnesses copy or link the skill folders.
     `PluginManifestTests` keeps the manifests' name, description and version (`ToolInfo.version`) equal and both
     marketplaces pointing at the plugin, and each skill's frontmatter in the spec's form (one key per line,
     `description` and `compatibility` in double quotes with no escapes, so a strict YAML parser loads them)
     with every file it names present. Check the Claude files with
     `claude plugin validate --strict plugins/ui-test-agent` and `claude plugin validate --strict .`, and the
     skills with the spec's reference validator, `agentskills validate <skill folder>` (skills-ref, pinned by
     hash in `.github/skills-ref-requirements.txt`).
   - The skills hold all of the agent's behaviour, so any harness that reads Agent Skills runs a case the
     same way. `skills/writing-ui-tests`: case → flow → `uita lint` → `uita repeat` → `amoo generate` → run
     in parallel → list the hand edits a reviewer would ask for, by category. Its "Running a case for a
     caller" section applies when a caller hands over one case (the fields of `examples/cases/<case>.md`),
     an app repo, a platform, a backend, a device hint and an output directory: preflight, ask nothing
     (an app without its per-app config is `blocked`, onboarding first), write only flows,
     generated tests, the mock bundle and the output directory (never app source, amoo's test context or
     the per-app config), and end with only the JSON report. `references/report.md` is that report
     (schema 2): `versions` (amoo's commit from `amoo doctor --json`), the flow, bundle changes, lint and
     repeat counts, one `generated_test` with its device result and `hand_edits` (counts by category and
     one item per edit: flow step, the code as amoo wrote it, what a reviewer would write, and whether it
     is fixed in amoo, the test context or the per-app config), findings, and the passed, failed and
     blocked rules. `assets/report.schema.json` is the same contract as a JSON Schema in the subset strict
     structured outputs take (every key required, `null` where it doesn't apply), so `codex exec
     --output-schema` can enforce it. An `amoo` item plus `versions` is a complete codegen report; whoever
     forwards it makes the generic copy. `references/reporting-a-tool-gap.md` is the item format for a gap
     sent on to a tool's owner, with evidence levels and retractions.
     `skills/mocking-with-moqserver`: a bundle from a spec, a recording or code, variants, and the `moq.*`
     checks. `skills/onboarding-an-app`: what an app and its repo need before the first flow, the questions only a person
     can settle (asked after reading the code, each answer kept in the one file its reader uses), and the
     platform facts a harness must state (XCUITest out of process, Android instrumentation inside it).
   - `agents/ui-test-agent.md` is the Claude Code subagent: a thin wrapper that loads `writing-ui-tests`,
     follows its caller section and outputs only the report. The one Claude-only rule, delegating a screen
     the code doesn't explain to amoo's own agent on a cheap model, lives there, not in the skills.
   - Keep the skills to what a run needs and what was verified on the example; when a rule here changes (a
     step's arguments, a tool's flag), change the skill in the same commit.
   - The eval (piece 5) ran on 2026-12-02; "What's next" 1 has how and what it found.

   Two mock-data paths:
   - Synthesize from the app's code or an OpenAPI spec with `moq-author`.
   - Record real traffic on the device with [mobile-network-recorder](https://github.com/arjangconsulting/mobile-network-recorder)
     (its `ios` and `android` submodules are the platform libraries), export a HAR, and import it with
     `moq-author import har`. The loop runs without app-specific export code:
     1. Launch with `APITRACE_HAR_FILE=1` (in `device_launch_app`'s `environment`). On Android the app
        also calls `APITraceHarFile.enableFromLaunchIntent(application)` once at startup. The recorder rewrites
        `apitrace.har` after each exchange. The app must turn on body capture (`captureRequestBodies` and
        `captureResponseBodies` in the recorder's `install`): it is off by default, and an entry without its
        body is refused by the import as "incomplete or failed capture". Both example apps capture, bodies
        included, only when launched with the key (`1`, `true` or `yes`, as the recorder reads it), so every
        other run sends what it would without the recorder. The iOS example links the debug recorder in
        every configuration; the Android one takes the no-op artifact for release builds.
     2. Run the scenario, then pull the file with amoo's `device_pull_app_file` (amoo `83ece1b`):
        iOS `{"app_id": "com.example.app", "path": "tmp/apitrace.har", "timeout_ms": "5000"}`;
        Android `{"app_id": "com.example.app", "container": "external", "path": "cache/apitrace.har",
        "timeout_ms": "5000"}`. It lands in the flow's `--output-dir`.
     3. `moq-author import har --project <bundle> --har-path <output-dir>/apitrace.har --infer-header-rules`,
        then review the bundle diff before committing it in the app's repo. Import into a new bundle
        (`moq-author project create`) to see what a recording holds: into an existing one it adds only
        endpoints the bundle lacks.

     Checked on both example apps on 2026-12-02 with recorder 1.6.0 (amoo running the real-backend `filter` flow
     plus a pull step): the flow passed with capture on, the import gave a bundle with `POST /v1/session` and `GET
     /v1/tasks` (two variants) that `moq-author project validate` passes, and no token, cookie or password reached
     it. What the review changes: the recording has no `Cookie` header, because the HTTP stack adds it below the
     recorder, so no cookie rule is inferred; `X-Test-Session` is inferred as required when the run used a backend
     test session (drop it); and variants are named `success`, `success 2`, for renaming.
   - moqserver has no record or pass-through (proxy) mode, by the user's decision, and this repo doesn't propose
     one. Recording belongs in the app, where it sees exactly what the app sends; moqserver stays "not a recorder".
5. **Eval**: run the agent on each case of the example, headless, and measure pass rate, cost, turns and wall
   time ("What's next" 1). A comparison with doing the cases by hand hasn't run.
6. **`uita`** (Swift executable over the `UitaKit` library): what the agent, or a person, runs around amoo with no
   model cost. It works on any flow, mocked or not.
   - `uita lint <flow>… [--bundle <bundle.moqproj>] [--moq-author <command>] [--amoo <command>] [--json]
     [-- <amoo flow check arguments>]` checks flows without a device. Errors exit 1; warnings don't. Run it
     from the directory amoo runs in. Rules:
     - `terminate-app-at-end`: an app is launched and not ended (error with a mock session, else warning).
     - `session-reached`: a mocked flow that launches an app has no `moq.assert_session_reached` (error), or runs
       a request check before it (warning).
     - `extension-not-started`: `moq_config`, `moq_port` or `auth_config` is set, but no step or `extensions`
       entry starts that extension.
     - `config-missing`: a config variable's path doesn't exist.
     - `shared-account-changed`: an `auth.*` step changes an account other runs can use: on the emulator, any
       `email` but a `runAccounts` entry's `${<name>_email}`; on a backend, any step when the auth section has
       no `sessionHeader`. Parallel runs of such a flow collide.
     - `config-invalid`: the config has an unknown key, or a problem either extension would refuse at start.
       Both sections are checked, whichever extensions the flow uses; a file both variables name is checked
       once.
     - `launch-key-conflict`: a `device_launch_app` or `start_session` environment, with its `${name}`s
       filled, sets a key that an extension the flow starts also sets (the moq config's
       `platforms.<platform>.launchEnvironment`, a `test-routes` auth section's `launchEnvironment`). The
       flow's value wins, at run time and in a generated test: an error when the extension's value is made
       per run (`{{sessionId}}`, `{{baseURL}}`), since the app would launch without the run's session or
       port, else a warning. Also an error when a flow starts both extensions and both set a key: one value
       silently wins in Swift, and amoo refuses to generate the Kotlin test.
     - `undefined-mark`: `since` names no earlier `moq.mark`.
     - `unknown-endpoint` (with `--bundle`): an `endpoint` isn't in the bundle, read with
       `moq-author endpoint list`; the message gives the closest key.
     - `tap-outcome` (warning): a `tap_element` has no `expect_*` and the next step doesn't observe anything.
     - `amoo-check`: whatever `amoo flow check --json` finds (amoo `7978ba4`): unknown top-level and
       step keys, unknown tools, arguments a tool doesn't take and values it would refuse, undefined
       `${name}`s, and steps an extension's `describe` doesn't list. amoo's own severity is kept (an
       undefined variable in a flow with an extension is a warning), and each message ends with amoo's
       code in parentheses. Give lint the amoo that runs the flows, with `AMOO_EXTENSION_PATH` set as
       for a run; an amoo without `flow check` fails lint. Arguments after `--` go to every `flow check`
       call: a `${name}` given only with `--var` at run time takes the same `-- --var name=value`, or
       a default in `vars`. An argument `flow check` doesn't take fails lint.
     - `unknown-argument`: a `moq.*` or `auth.*` step passes an argument it doesn't take, which the
       extension finds only when the step runs and amoo can't see. Checked against `StepCatalog` in
       `ExtensionKit`; a step that passes its catalog entry to `StepArguments` trips an assertion in
       tests when it reads an argument the catalog doesn't list.
     - `invalid-argument`: a `moq.*` or `auth.*` argument has a value its extension would refuse (a
       `headers` object where an array goes, `times: 0` on `select_variant`, an empty `email`). Each
       step is parsed by the extension's own code (`MoqArgumentCheck`, `AuthArgumentCheck`): a moq step
       runs against a stand-in server that refuses every call, so whatever parsing finds before the
       first call is what a run would find on a server with the step's capabilities. Only the first
       problem of a step is reported, as a run reports it. `${name}`s are filled from `vars` and any
       `--var` given after `--`, as amoo fills them (always as text, so a `${flag}` inside `headers`
       is the string `"true"`, which a run refuses too); a step with a `${name}` left is skipped.
       Unknown names and a `since` naming no mark are left to the rules above.
     - A flow with amoo `call` steps (amoo `64f59c7`) is checked as a run sees it: every rule reads the
       `expanded` steps `amoo flow check --json` prints (amoo `4a86f2f`), where a called flow's own
       variables are already filled in, and step numbers are amoo's flat ones. A called flow's
       `extensions` count too: uita takes `expanded.extensions` (amoo `28e54ad`), and with an older
       amoo reads them from the called files `groups` lists. `coverage` (which takes
       `--amoo` for this), `faults` and `repeat --expect-system-dialog` read flows the same way; a flow
       without a call step is read without asking amoo. When amoo gives no expanded flow (an older amoo,
       or a call it can't expand), lint skips uita's own rules for that flow with one
       `call-not-expanded` warning, and the other commands stop. amoo masks values in what it prints
       (amoo `6f53d77`): every `--var` value and every secret-named variable's value becomes
       `<redacted>` wherever its text appears. So uita takes the flow's own steps from its file, asks
       for the expansion without `--var`, and treats a value that still holds `<redacted>` as known
       only at run time.
     - The `<name>_email` and `<name>_password` of each `runAccounts` entry count as known only at run
       time, so `invalid-argument` skips a step that uses one, though the flow declares them empty.
     Add a rule when a mistake has cost a run; each one names what goes wrong, not a style.
   - `uita repeat <flow> (--runs <n> | --failure-rate <p>) --output-dir <dir> [--runtime-id <id>]… [--amoo <command>]
     [--json] [--expect-system-dialog] [-- <amoo flow arguments>]` runs the flow n times with `amoo flow`, one
     worker per runtime id in parallel, each run in `<dir>/run-NNN` with amoo's output in `amoo.log`. `amoo flow`
     takes `--runtime-id` only as proof of ownership, so uita looks each id up in `amoo env list --json` and passes
     its `--device` and `--port` too; an id that isn't listed as running fails before any run. `--failure-rate`
     works the count out: n ≥ ln(0.05) / ln(1 − p), at least 10 (0.2 → 14, 0.1 → 29). The summary gives the pass
     rate, flow times, the failure rate the passes rule out, and failures grouped by step, tool and amoo's
     `failure_kind`, never by message text. It also lists runs whose `moq-session.json` shows unmatched or refused
     requests, and, from each run's `report.json`, the runs where amoo answered a system dialog (a step's result has
     `dismissed_dialog`) and the runs where a step failed with one in front (`blocking_dialog`, on a step that
     didn't pass). From amoo `0eea4f5` an optional step that fails doesn't look for a dialog, so only a required
     step carries it. Either counts unless its `system` is false, which marks the app's own alert. A run can be in
     both; a run with no readable report is in neither. uita reads only that the field is there and its `system`
     value: a dialog's title and buttons stay in `report.json`, and neither count goes into telemetry. Exits 1
     unless every run passed. With `--expect-system-dialog` it also exits 1 unless amoo answered a system dialog in
     at least one run, since passes that never met the dialog say nothing about it, and says so on stderr. With the
     flag, a flow that never sets `dismiss_system_dialogs` is refused before any run. An invalid option exits 64.
   - `uita faults <flow>… --fault <name>… --output-dir <dir> [--fault-var <var>] [--runtime-id <id>]… [--amoo
     <command>] [--json] [-- <amoo flow arguments>]` measures the kill rate: which faults an app can be
     launched with that no flow notices. Every flow runs once with the fault variable empty
     (`<dir>/baseline/<folder>-<flow>`); one that fails there is left out. Each remaining flow then runs once
     per fault with `--var <var>=<fault>` (`<dir>/faults/<fault>/<folder>-<flow>`), spread over the runtimes
     like `repeat`. A fault survives when every flow passed with it. The variable defaults to `app_fault`;
     each flow sets it to `""` in `vars` and puts it in every `device_launch_app` environment under the app's
     own key, so uita never knows that key. Before any run it refuses a flow that never uses the variable
     (every fault would survive it), flows of more than one platform, and fault names other than letters,
     digits, `.`, `_` and `-`, and a runtime of another platform. A fault is `inconclusive` when no step
     failed but a run stopped before its first step (a runtime or server went away), since that run
     proves nothing. A misspelt fault name survives, because the app ignores names it doesn't know. One
     run per pair, so a flaky flow can catch a fault by chance: the summary
     names the failed step of every catch, and `repeat` on that flow tells a flake from a catch. Exits 1
     unless every flow passed its baseline and every fault was caught; a usage mistake exits 64. The
     generated Android tests predate the `APP_FAULT` launch key; an empty value is no fault, so they behave
     the same.
   - `uita coverage <flow>… --bundle <bundle.moqproj> [--moq-author <command>] [--amoo <command>] [--json]`
     lists the bundle's endpoint and variant pairs no flow selects or checks, with no device. A pair is covered when a flow
     selects it with `moq.select_variant` (by name or reference name, one-shot or not), or when it is the
     endpoint's default and a `moq.assert_request` expects at least one request while no untimed
     selection is in force for that endpoint; steps are walked in order, `reset_variant` clears a
     selection and `activate_scenario` all of them. The default is the declared one, else the first
     variant without a condition, as the server picks it. Variants the server serves on its own, by
     `request_match` or `call_count`, are listed apart and left out of the count unless selected,
     since coverage can't tell whether a run got them. Also lists endpoints no `moq.assert_request`
     names, selections the bundle doesn't have, steps with an endpoint or variant only known at run
     time, and `activate_scenario` steps, whose pairs aren't counted (`moq-author` can't list a
     scenario's variants yet). GraphQL operations of one endpoint count as one endpoint. The bundle is
     read with `moq-author endpoint list` and `endpoint get`; `${name}`s are filled from `vars`. Exits 0
     whatever the coverage. On the example's mocked flows (both platforms): 8 of 40 pairs, two
     request-matched variants, and 5 of 10 endpoints never checked.
   - Not built yet: triage and the request renderer.
7. **Telemetry and feedback** (`TelemetryKit`, used by all three tools). Anonymous, opt-in, about our tools
   only; it exists so we can see which commands, steps and failures matter and fix our own defects.
   - Off until `uita telemetry on` writes `{"schema": 1, "enabled": true}` to
     `${XDG_CONFIG_HOME:-~/.config}/uita/telemetry.json`. `OTEL_SDK_DISABLED=true` or `DO_NOT_TRACK=1`
     turn it off whatever else is set. `UITA_TELEMETRY`, when set, wins over the file: `1` (`true`,
     `on`, `yes`) turns it on, for CI; any other value off. `uita telemetry on|off` says when the
     environment keeps it the other way. The extensions read the same and never prompt or print about it.
   - One span per uita command or extension call, appended to
     `${XDG_STATE_HOME:-~/.local/state}/uita/telemetry/spans.jsonl` as one OTLP/JSON
     `ExportTraceServiceRequest` per line, under a file lock; past 1 MiB it becomes `spans.1.jsonl`
     (2 MiB in all). A record that can't get the lock within a second is dropped, never waited for.
     Reading or deleting with nothing stored creates nothing. `uita telemetry status|show|delete|off|export`.
   - Export happens only with consent and `OTEL_EXPORTER_OTLP_ENDPOINT` (or `…_TRACES_ENDPOINT`), as
     OTLP/HTTP JSON to `<endpoint>/v1/traces`, with `…_HEADERS` and `…_TIMEOUT` (default 2 s, not the
     spec's 10, and a hard deadline, not only an idle timeout). Another `…_PROTOCOL` than `http/json`,
     or `OTEL_TRACES_EXPORTER=none`, means no export. uita exports after each command, the extensions
     at `flow_end` only and after their reply is written, and the lock is never held while sending.
     Parallel `flow_end`s can send the same lines twice; a collector sees duplicate span ids. We run no
     collector. The exporter is ours (about 100 lines over `HTTPTransport`): opentelemetry-swift's
     package resolves swift-nio, grpc-swift and more, and reads none of these variables.
   - What a record can hold is closed in code: `AttributeKey` lists every key (a test pins the list),
     and `AttributeValue` has no case for free text. Names are `Name`, made only from string literals;
     amoo's tools and failure kinds and the extensions' steps are `Token`s from closed lists, anything
     else `_OTHER`. Resource: `service.name`, `service.version` (`ToolInfo.version`, `0.1.0`),
     `os.type`, `os.version`, `host.arch`. No install or user id. Leak tests plant a marker in every
     other input (paths, ids, vars, step names and arguments, configs, server bodies, the verb) and
     check the record and the feedback link.
   - Every error case of ours is `TelemetryClassified`: an exhaustive switch gives its name and its
     class: `tool` (our defect), `environment`, `usage`, or `verdict` for a failed check or run. File
     and system errors are `environment`; empty stdin is `usage`. Only `tool` (an unreadable request
     or tool output, a malformed server answer, an error that isn't ours) prints a feedback link, and
     its sentence allows that a malformed answer may come from the wrong server on the port: `uita` to stderr, the extensions in the reply's `message` and on stderr.
     The link opens `.github/ISSUE_TEMPLATE/tool-failure.yml` (labels `bug`, `tool-failure`) with a
     `diagnostics` field holding the tool, version, command, error name, step tool and OS, and a
     required `what-happened` the person writes. Nothing is sent until they submit it.
   - When amoo adds a tool or failure kind, add it to `Token`'s lists; until then it is `_OTHER`.
   - Checked through amoo on 2026-12-01: with `UITA_TELEMETRY=1`, two real-backend flows and a `uita lint`
     left one span per extension call (`step` carries `uita.step.tool`) and one for the command, and no
     path, device, runtime, flow or account name in any record. From amoo `7978ba4`, `uita lint` also
     leaves one `describe` span per extension each flow uses, since `amoo flow check` describes them.

## Commands

```bash
swift build
swift test --parallel
swift test --filter SessionLifecycleTests
swift test --filter AuthHandlerTests
swift test --filter "Telemetry|Leak"
swift test --filter PluginManifestTests
claude plugin validate --strict plugins/ui-test-agent && claude plugin validate --strict .
python3 -m venv <venv> && <venv>/bin/python -m pip install --require-hashes --only-binary :all: \
  -r .github/skills-ref-requirements.txt
for skill in plugins/ui-test-agent/skills/*/; do <venv>/bin/agentskills validate "$skill"; done
.build/debug/amoo-ext-moq config check --config examples/moq.json
.build/debug/uita config schema > schemas/app-config.schema.json
(cd examples && AMOO_EXTENSION_PATH=$PWD/../.build/debug ../.build/debug/uita lint flows/ios/*.amoo.json \
  --bundle mocks/example.moqproj --amoo <amoo build>)
(cd examples && ../.build/debug/uita coverage flows/*/*.moq.amoo.json --bundle mocks/example.moqproj)
(cd examples && ../.build/debug/uita repeat flows/ios/swipe-delete.moq.amoo.json --failure-rate 0.2 \
  --runtime-id <id-1> --runtime-id <id-2> --output-dir <dir> -- --var moq_port=<port>)
(cd examples && AMOO_EXTENSION_PATH=$PWD/../.build/debug ../.build/debug/uita faults flows/ios/*.real.amoo.json --fault omit-cookie --fault ignore-filter \
  --fault skip-delete-confirmation --fault drop-authorization-on-refresh \
  --runtime-id <id-1> --runtime-id <id-2> --output-dir <dir>)
.build/debug/uita telemetry status
.build/debug/amoo-ext-moq session start --config <app-repo>/moq.json --platform android --port <port>
.build/debug/amoo-ext-moq session end --config <app-repo>/moq.json --session <sessionId> --port <port>
```

`.github/workflows/ci.yml` runs `swift test --parallel`, the example server's tests, `claude plugin
validate --strict` (Claude Code pinned by npm version) and skills-ref's `agentskills validate` on each
skill (pinned by hash) on `macos-26`, for every push and pull request to `main`; each push to `main` gets a
run of its own.

The flows, generated tests and skills here need amoo `b440aab` or later. amoo 0.6.0, the current Homebrew
release (`d0ecef0`), predates `call` steps (`64f59c7`; uita reads them from `4a86f2f`, and a called flow's
`extensions` from `28e54ad`), protocol 2 of `emit` (`3068130`), the harness launch through `launchWrapper`
(`1da5c33`), the main-actor `makeApplication()` override (`df3c471`), the sized pull (`distance_fraction`,
`1b74c93`), answering the Save Password sheet before a gesture (`a73e279`, `743d2f2` in generated tests)
and the refused covered start (`start_covered`, `b440aab`). Until a newer release, build amoo from source
and pass the same build to every uita command with `--amoo <path>`, `uita lint` and `coverage` included:
lint runs that amoo's `flow check`, and tools gain arguments between versions.

In an amoo flow, point amoo at the local build and give the flow `moq_config` and `moq_port` vars:

```bash
AMOO_EXTENSION_PATH=$PWD/.build/debug amoo flow <flow.amoo.json> --output-dir <dir>
```

A flow made only of `moq.*` steps needs no device, which makes it the quickest end-to-end check. Run it against
`moqserver serve --project <bundle> --port <port> --capture-request-headers` on a spare port. Header capture needs
moqserver `2957465` or later; an older build exits with "Unknown option". Logs go to the unified log under
subsystem `UITestAgent`, so stdout stays JSON only.

## The example

`examples/` is the public end-to-end target: one API (`openapi.yaml`), a real local backend (`server/`), a mock
bundle (`mocks/example.moqproj`), an id catalog (`ids.json`), flows (`flows/<platform>/`) and app implementations
side by side under `apps/`. Each case exists as a pair: `<case>.real.amoo.json` runs against the backend with no
mocks, `<case>.moq.amoo.json` against a moqserver session with request checks.

```bash
swift build --package-path examples/server
examples/server/.build/debug/example-server --port 8081
moqserver serve --project examples/mocks/example.moqproj --port <port> --capture-request-headers \
  --capture-request-query --capture-request-bodies 65536

cd examples/apps/android && ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest

cd examples/apps/ios && xcodegen generate
xcodebuild build -project ExampleApp.xcodeproj -scheme ExampleApp -derivedDataPath build \
  -destination 'platform=iOS Simulator,id=<udid>'

cd examples
export AMOO_EXTENSION_PATH=$PWD/../.build/debug
amoo flow flows/ios/swipe-delete.real.amoo.json --device <udid> --port <amoo-port> --runtime-id <id> --output-dir <dir>
amoo flow flows/ios/swipe-delete.moq.amoo.json \
  --device <udid> --port <amoo-port> --runtime-id <id> --output-dir <dir> --var moq_port=<port>
```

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
  row outright, and an alert's buttons are reported once. The app targets API 36 on purpose: Android 17 keeps
  an app that targets 37 off local-network addresses, which include `10.0.2.2`, until a permission is granted,
  and every request then times out.
- `apps/android/app/src/androidTest/kotlin/` holds the Compose tests amoo generated from `flows/android/`,
  unedited (`amoo generate test --ui-toolkit compose`). Install both APKs and run them on each device in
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
  `pull-to-refresh` (moq): after a mark, `swipe_in_direction` `down` on `tasks.list` with `distance_fraction`
  0.7 over 800 ms pulls the list down, from 15% to 85% of its height, so the pull fits any screen size. Then one
  list request with a Bearer token, exactly one list request in all, and no refused request. The first check
  waits for the request, so a retry has happened before the count. It needs amoo `1b74c93` or later for
  `distance_fraction`.
- iOS reports each button of a SwiftUI alert twice, with the same id. A tap on one names its pick
  (`"first": true`). A tap that should bring the alert up states its outcome as the alert's text
  (`expect_contains_text`), not as a button's id: the flow accepts two matches of an `expect_id`, but the
  generated test's check for it needs exactly one. Let an alert settle (`wait_for` with `idle: true`) before
  tapping it.
- An accessibility identifier on a container such as `ContentUnavailableView` lands on every child, so a
  selector for it matches several elements. The app combines the container into one element first
  (`.accessibilityElement(children: .combine)`).
- `apps/ios/UITests/` holds the XCUITests amoo generated from the flows, unedited. Regenerate one with
  `amoo generate plan --from-flow <flow> --out <dir>`, then
  `amoo generate test --plan <dir>/plan.json --test-name <Name> --out apps/ios/UITests`, run from `examples/`
  with `AMOO_EXTENSION_PATH` set; the extensions find `moq.json` through the flow's own variables. amoo doesn't
  overwrite a generated file, so delete the old one first. The target takes moqserver's `MoqTestSupport`
  product by repository URL, pinned to a commit until moqserver tags releases.

  ```bash
  TEST_RUNNER_MOQ_PORT=<port> xcodebuild test -project ExampleApp.xcodeproj -scheme ExampleApp \
    -derivedDataPath build \
    -destination 'platform=iOS Simulator,id=<udid-1>' -destination 'platform=iOS Simulator,id=<udid-2>' \
    -destination 'platform=iOS Simulator,id=<udid-3>' \
    -parallel-testing-enabled YES -parallel-testing-worker-count 3
  ```

  Both servers must be running: the mocked tests use moqserver, the others the backend on port 8081.
- **"Save Password?" on iOS simulators.** On the example's simulators, once an XCUITest had typed into a password
  field, iOS offered to save the password after every sign-in there, for amoo flows too. Not every app gets
  the offer, so a run that never meets the sheet proves nothing either way. An iOS flow that signs in sets
  `"dismiss_system_dialogs": true` at the top. amoo then finds the sheet in the process that draws it and
  presses Not Now. It does so after a failed step, and runs the step once more; a tap that landed isn't sent
  again, only its `expect_*` is checked again. It also looks before a `tap_element` taps and before a gesture with no element (amoo `a73e279`), and waits up to 2 s
  when the sheet's process is in front with no sheet up yet (amoo `cf56c7e`). The test generated from that
  flow looks for the sheet 2 s into a wait, and before a wait for an element to be hittable when Safari's view
  service runs. It presses Not Now, once more if the sheet stays, and records each answer as an activity,
  `Answered "<title>" with <button>`, with a screenshot (amoo `fd1fa2b`). Regenerate the plan and the test
  after setting the flag. Never tap the sheet in a step: it comes up only on some simulators, and a tap while
  it slides in can be dropped. Generated Android tests don't answer system dialogs.

  Leave AutoFill on, as users' devices have it. Measured on the example with AutoFill on, amoo `cf56c7e`: 156
  of 158 flow runs passed (136 on `fd1fa2b`, 5 on `beca2db`). amoo answered the sheet once in each of the 156
  runs that reached sign-in: 143 times after a failed step, 12 before a tap, after waiting about 0.3 s for
  it, and once after the sign-in tap. No tap was taken by the sheet. Both failures were the email fill timing
  out before sign-in. The generated tests passed 72 of 72 runs on three simulators, each with one recorded
  answer. With an older amoo the first tap after sign-in can land on the sheet; turn AutoFill off there.
  `amoo env up --disable-password-autofill` does it before the simulator boots; a running simulator is left
  on and says so in `password_autofill` (`left_on`). Or set the `restrictedBool.allowPasswordAutoFill` value
  in the simulator's `UserSettings.plist` with it shut down. When re-measuring, run `uita repeat
  --expect-system-dialog`: a pass with no answered sheet says nothing about the sheet.

## What's next

In rough order. Each names where to start.

1. **Eval (piece 5).** Run on 2026-12-02, on Haiku 5.5 only. Each case, platform and backend ran as a headless
   session in a scratch copy of `examples/` with every flow and generated test removed:
   `claude -p "<case fields>" --plugin-dir plugins/ui-test-agent --agent ui-test-agent:ui-test-agent
   --model claude-haiku-5-5 --permission-mode auto --max-budget-usd 10 --output-format stream-json --verbose`,
   with `CLAUDE_CODE_SUBAGENT_MODEL=claude-haiku-5-5` and the tools on `PATH`. All 16 pairs ran, 18 runs
   with two reruns, for $1.76 in all: $0.04 to $0.24 a run, 3 to 10 minutes (one 21), 27 to 59 turns, and
   two images read across every run. 14 of the 16 pairs passed end to end: lint clean, 14 or 29 repeat
   runs, and the generated test passed on two devices; one of them only on a rerun, after its first run
   blocked on sign-in and the skill was fixed. Two reported `failed` honestly on one launch failure in 14
   or 29 (amoo's launch check after a cold boot, fixed in amoo `887063e`). One more run was lost to an
   emulator whose launcher wasn't responding, which a cold boot fixes. The skills were fixed as the runs
   showed gaps (`ea790f7` to `a198deb`): where `auth_config` goes, test accounts, flow and test names, the
   port a generated test needs, tool arguments, and running amoo from the app's repo so screenshots stay
   at 0.25. Lint missed two kinds of mistake in several runs, unknown step arguments and
   unknown top-level or step keys; `amoo-check` now catches all 11 from the eval, through amoo's
   `flow check`, which `amoo flow` also runs before step 1. `uita faults`
   on the agent's flows (2026-12-02, one run per pair on two devices): mocked, 3 of 4 on both
   platforms, the same faults at the same kinds of steps as the hand-written flows; Android real, 2
   of 4, since its `filter` flow leaves the done count unchecked and `ignore-filter` survives (after
   the skill's check-by-value rule, `095790b`, a re-run's `filter` flows assert the count on both
   backends and the real one catches `ignore-filter` at it); iOS
   real not comparable, as the agent's `filter` flow never took `app_fault` and `delete-all` failed
   its baseline on a device timeout.
2. **Kill rate.** `uita faults` measures it; the apps take `APP_FAULT=<name>` at launch (four faults, listed in each
   app's `LaunchSettings`) and every flow passes `${app_fault}`. On 2026-11-28 the real-backend flows caught 3 of 4
   on both platforms, as by hand: `omit-cookie` (every flow, at sign-in), `ignore-filter` (filter) and
   `skip-delete-confirmation` (delete-all); `drop-authorization-on-refresh` survives (the `pull-to-refresh` case,
   item 3, now catches it). iOS: 20 runs on two simulators in 216 s. Android: one emulator in 294 s, on a host at
   load 200 to 900, where a sign-in timeout in account-disabled counted as a catch by chance. On 2026-12-01, on a
   quiet host (load 5 to 25; amoo `322a4a1`, then `f8bada8` with the same result), the mocked flows caught the same
   3 of 4 on both platforms, at the same steps: `omit-cookie` at sign-in or the load-error check, `ignore-filter` at
   filter's "Only done tasks are counted", which comes before its `query` check, and `skip-delete-confirmation` at
   delete-all's "Delete All asks first". About 205 s per platform on one device each. On Android, swipe-delete's
   swipe sometimes leaves the row in place, with either backend, at "One task fewer" (real) or "Exactly one delete
   was sent" (mocked, no DELETE ever sent), and a fault then counts as caught by chance. It follows the swipe step's
   time, not the backend: 5 failures in 50 runs on amoo `322a4a1` and `f8bada8`, 20 in 40 on `cf56c7e`, where more
   swipe steps ran slow. On `cf56c7e` every swipe step of 3.0 s or more failed (18 of 18) and every one under 2.9 s
   passed (15 of 15), for the same 300-point, 400 ms gesture. The Android companion sent each move of a swipe and
   waited for a frame after it, so a 400 ms swipe ended too slowly for the row's dismiss velocity. From amoo
   `9e7c870` it sends them at the requested pace: the swipe step takes 0.5 to 0.75 s, and swipe-delete passed 40 of
   40 runs, 20 per backend. Rebuild the Android companion (`amoo companion build --platform android`) and start the
   runtime again to get it. From amoo `cf56c7e` a run may leave AutoFill on, since amoo answers the Save Password
   sheet; with an older amoo, start the simulator with `amoo env up --disable-password-autofill`, or the run
   measures the sheet, not the faults.
3. **A system dialog in front of a gesture.** Done from amoo `a73e279`. With `dismiss_system_dialogs` on,
   a gesture with no element (swipe, `swipe_in_direction`, scroll, drag, tap, pinch) answers the Save
   Password sheet first, waits for it to clear (`system_dialog_precheck.settle_ms`), and looks again once
   the gesture is sent. A swipe, scroll, drag or pinch that finds a sheet only then fails with
   `system_dialog_after_gesture` and is never sent twice; running the step again reaches the app. The
   generated test calls `answerSystemPasswordPrompt` before such a gesture (`743d2f2`). On two simulators
   with AutoFill on (2026-12-11): the iOS `pull-to-refresh` flow passed 14 of 14, the sheet answered
   before the pull every time with 462 to 949 ms of settling, and its generated test passed 10 of 10.
   Before `a73e279` the flow failed 14 of 14 there: the companion skips XCTest's wait for the app to go
   idle before an event, so a pull sent while the sheet was still sliding away was lost. A sheet that
   arrives after the second look hasn't been seen yet. Android passed 14 of 14, and its generated test 10
   of 10 on two emulators; `uita faults` caught `drop-authorization-on-refresh` on both platforms at "The
   pull asked for the list exactly once", as on 2026-12-02. From amoo `1b74c93` the pull is anchored to the
   list (`element_id` with `distance_fraction`), so the generated iOS test waits for the list to be hittable,
   and that wait answers the sheet. On 2026-12-11, with AutoFill on, the flow passed 14 of 14 on each platform,
   the sheet answered in every iOS run. The generated tests passed 10 of 10 on each platform on two devices,
   with one recorded answer in each iOS run.
4. **`uita triage`, the rest of `uita`.** Approved as `uita triage <run-dir>… [--json]`, stdout only, no
   files. A first design was checked against the example's failed runs from `repeat`, `faults` and the
   eval, and sent every planted-fault catch the wrong way: "the mock refused a request" read as a mock-data
   gap (all 21 were `omit-cookie` catches) and "the same step passed in another run" read as flow timing
   (every fault catch has a passing baseline). What the next design needs:
   - Siblings only among `run-NNN` dirs of one `uita repeat` with identical steps. Under `faults/`, apply
     only the environment rules and leave the verdict to `uita faults`.
   - `mock-data` only for `unmatched > 0`.
   - Classify on amoo's closed `result.code` before anything else (`invalid_argument`,
     `no_credentials`, … go to lint or setup), and a blocking dialog before "inconclusive".
   - Rename `flow-timing` to something like `intermittent` ("failed k of n at this step"), since the real
     cases were amoo's swipe pacing. The class names need the user's yes.
   - Requests for a tool's owner: closed `Token` lists for every field (a regex checks shape, not
     membership), plus `code`, `failure_scope` and `amoo_commit`. Drop extension steps until the
     bridge puts a closed error class in a failed reply's `result`.
   - Exit 0 when triage ran, like `coverage`.
5. **Recording path.** Works on both platforms with recorder 1.6.0 (piece 4 has what was checked). Left:
   no agent run has used it yet, and the third source, a bundle written from the app's code with
   `moq-author endpoint upsert`, is unexercised.
6. **Android loose ends.** The auth extension assumes an emulator when it turns the backend's loopback host
   into `10.0.2.2`; a physical device needs `adb reverse` and a way to say so. Launch keys from setup
   (protocol 2) are built for Kotlin and checked: the example's nine generated Compose tests passed on two
   emulators in parallel with no lifecycle callback. XCUITest still sets its keys on `app` in setup, which
   works without it. Both platforms' generated tests were last regenerated with amoo `f82f9d8` (strict
   duplicate checks, the text-input rule, lint-clean helpers) and passed 18 of 18 on each platform, two
   simulators and two API 37 emulators in parallel (2026-12-10).
7. **Pins.** moqserver's clients are pinned by commit (`apps/ios/project.yml`, `apps/android/gradle/libs.versions.toml`);
   move to version pins when moqserver tags a release.
8. **Later.** Firebase sign-in in the example, and React Native, Kotlin Multiplatform and Flutter apps under
   `examples/apps/` with the same cases and ids.

## Conventions

- Confirm a new convention (tag notation, first version, commit style, config file names) with the user before
  creating it. Bare SemVer, no `v` prefix, once versions exist.
- Never end a line of code with a comment; put it on its own line above.
- Casing: inside a flow, everything is snake_case, as amoo's own keys are (amoo `cf56c7e`; a camelCase flow
  key fails the flow). That covers the `moq.*` and `auth.*` step arguments, new ones included. The bridge maps
  each one word for word to moqserver's camelCase field (`fingerprint_of` → `fingerprintOf`). moqserver's
  admin API and clients stay camelCase.
- Commit straight to `main` unless the user asks otherwise.
