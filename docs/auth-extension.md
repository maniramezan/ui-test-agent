# amoo-ext-auth

The auth extension (`Sources/AmooExtAuth`, `Sources/AuthBridge`): account fixtures for `auth.*` steps. Two
providers sit behind the same steps: the Firebase Auth emulator (`firebase-emulator`), and the app backend's own
test routes (`test-routes`). Shared protocol types live in `Sources/ExtensionKit`, which `MoqBridge` re-exports.

Restated in: the `writing-ui-tests` skill ("Running a case for a caller", steps 2 and 4, `auth.*` steps), the `onboarding-an-app` skill ("The
per-app config", "A real backend that tests can share"), the `mocking-with-moqserver` skill ("What mocks are
not for") and README.md ("What you need"). Change them in the same commit.

## Steps

- Steps, each `{email}`: `auth.disable_user`, `auth.enable_user`, `auth.delete_user`, `auth.revoke_tokens`.
  An unknown email fails the step.
- A step that fails has a `failure_kind` in its `result`, from the list the moq extension uses
  ([a failed step](moq-extension.md)): `missing_capability` for a step with no route in `auth.routes`,
  `usage_error` for a wrong argument, config or email, `environment_error` for an emulator or backend that
  didn't answer or refused, `tool_error` for an answer that made no sense.
- The flow finds the config through the var `auth_config`, then `moq_config`, then `AMOO_EXT_AUTH_CONFIG`.
- A step changes only an account no other run uses: a per-run account on the emulator, or a backend session
  with `test-routes`. `uita lint` refuses any other (`shared-account-changed`); the tool keeps no lock or
  hold of its own, and a run doesn't refuse a step on a shared account: only lint protects it.

## The `firebase-emulator` provider

- Prerequisite: a running Firebase Auth emulator, which comes with the Firebase CLI
  (`brew install firebase-cli` or `npm install -g firebase-tools`; needs Node.js), started with
  `firebase emulators:start --only auth --project <projectId>`. `flow_start`'s failure message gives both
  commands. moqserver neither includes nor calls the emulator: its `jwt-claims` add-on only decodes the token
  the app sends. An app that doesn't sign in through Firebase uses `test-routes`.
- The per-app config gains `"auth": {"provider": "firebase-emulator", "host": "127.0.0.1:9099",
  "projectId": "demo-example"}`. `host` is how this Mac reaches the emulator and falls back to
  `FIREBASE_AUTH_EMULATOR_HOST`; a Google host is refused, so these steps never touch a real project.
  `flow_start` fails if the emulator doesn't answer.
- Declared accounts: `"accounts": [{"email", "password", "claims"?}]` in the auth section. `flow_start`
  creates each missing one (admin sign-up, then `accounts:update` with the claims as custom attributes; the
  emulator ignores claims at sign-up) and fails if one that exists differs in password, claims or disabled
  state, naming the fields, never the values. Runs that start together may race to create one:
  `EMAIL_EXISTS` counts as present, and the run waits up to 2 s for the winner's claims. A claims update
  that fails deletes the new account. Created accounts stay; they are the app's fixtures. Unknown keys in an
  account are refused, passwords need 6 characters (the emulator's minimum), and emails are unique ignoring
  case. Only a run that starts the auth extension creates them, so a flow that finds the config through
  `moq_config` alone declares `"extensions": ["auth"]`, and generated tests create none. The emulator
  lowercases an email at sign-up and looks one up ignoring case.
- Per-run accounts: `"runAccounts": [{"name", "password", "claims"?}]` in the auth section. Every run that
  starts the auth extension creates each entry, used or not, with a fresh email: `<name>-<run id>@example.test`,
  `_` in the name written as `-` and the run id's letters and digits only (`.test` is reserved, so none is
  real). It sets the claims and returns `<name>_email` and `<name>_password` as flow variables (amoo's reply
  `vars`). A flow that changes or deletes an account acts on `${<name>_email}`, so parallel runs, `uita
  repeat` on several runtimes included, never share one. Steps on a run's own account record nothing to
  restore, and nothing deletes the account afterwards: clearing the emulator (a restart) is up to whoever
  runs it, by the user's decision. A name is lowercase letters, digits and `_`, at most 30 characters. The
  variables replace flow variables of the same name, so pick names no flow uses for anything else; a flow that
  uses them declares them empty in `vars` (`"deleted_email": ""`), which keeps amoo's `flow check` quiet. A
  creation that fails fails `flow_start` with the email. A generated test doesn't get these variables; map
  `<name>_email` and `<name>_password` in amoo's test context (`varExpressions`) to the harness code that
  creates the test's own account. The `auth.*` steps then need an `auth.generatedTests` template, which takes
  the code as `{{email}}`; the moq steps write it in place ([variables as code](moq-extension.md)).
- Declared `accounts` are for signing in. A flow that changes one (and so could undo a parallel run's) is
  refused by `uita lint`. An app that still changes a declared account in parallel runs gets whatever the
  runs leave, until the next start recreates a deleted one or fails on a changed one.
- `flow_end` puts back every shared account a step changed, as the run first found it: re-enables or
  re-disables it, or recreates a deleted one with its id, fields and password (the emulator keeps the password
  readable in its fake hash). A revocation can't be undone; the next run signs in fresh.
- Emulator differences, checked against firebase-tools 15.18.0: after `revoke_tokens`, ID tokens issued earlier
  fail, but the emulator still exchanges an old refresh token, unlike production. After `disable_user`, both
  sign-in and refresh fail with `USER_DISABLED`.
- It calls the emulator's admin routes (`accounts:lookup`, `update`, `delete`, `batchCreate`) with the
  emulator's `owner` token.

## The `test-routes` provider

It calls routes the backend offers for tests, for an app run against its real backend (`examples/moq.json`
shows the section):
`"auth": {"provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "sessionHeader": "X-Test-Session",
"launchEnvironment": {"APP_TEST_SESSION": "{{sessionId}}"}, "routes": {"release": {"method": "DELETE",
"path": "/_test/sessions/{session}"}, "disable_user": {"method": "PUT", "path":
"/_test/accounts/{email}/disabled"}, …}}`.

- `routes` maps a step name to `{method, path}`; `{email}` and `{session}` are percent-encoded into the
  path. A step with no route fails by name, and so does a route that doesn't answer 2xx. `baseURL` must be
  loopback: these routes change data, so they are never called on another machine.
- `flow_start` first sends `GET /` to `baseURL`; any HTTP status counts as up.
- With `sessionHeader`, `flow_start` makes an id for the run, sends it in that header on every route call
  and returns `launchEnvironment` (`{{sessionId}}`, `{{baseURL}}`) for amoo to merge into app launches. A
  backend that keeps one data set per id then lets real-backend runs go in parallel, as moqserver sessions
  do for mocked ones. `flow_end` calls the `release` route; a 404 there means nothing reached the session.
  The route is optional: without it `flow_end` passes, generated tests call nothing in teardown, and the
  run's data set, its accounts as the steps left them, stays until the backend drops it.
  For Android, both flows and generated tests substitute `10.0.2.2` for the loopback host in
  `{{baseURL}}`, which assumes an emulator (a device behind `adb reverse` would need the loopback
  host). The bridge still calls the backend on the Mac at the configured address.
  A flow with no `auth.*` step declares `"extensions": ["auth"]` to get a session.
- Without `sessionHeader` the run shares the backend's data, and `flow_end` undoes the first change to each
  account with the opposite route (`disable_user` ↔ `enable_user`); other steps can't be undone.

## Generated tests

- `emit` is built for the `test-routes` provider, in Swift for XCUITest and Kotlin for Espresso and Compose:
  a per-test `authSession` id, the launch keys, a `release` call in teardown that never fails the test, and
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
