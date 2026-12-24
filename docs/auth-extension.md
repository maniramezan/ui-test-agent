# amoo-ext-auth

The auth extension (`Sources/AmooExtAuth`, `Sources/AuthBridge`): account fixtures for `auth.*` steps. Two
providers sit behind the same steps: the Firebase Auth emulator (`firebase-emulator`), and the app backend's own
test routes (`test-routes`). Shared protocol types live in `Sources/ExtensionKit`, which `MoqBridge` re-exports.

Restated in: the `writing-ui-tests` skill ("Running a case for a caller", steps 2 and 4, `auth.*` steps), the `onboarding-an-app` skill ("The
per-app config", "A real backend that tests can share"), the `mocking-with-moqserver` skill ("What mocks are
not for") and README.md ("What you need"). Change them in the same commit.

## Steps

- Steps: `auth.disable_user`, `auth.enable_user`, `auth.delete_user`, `auth.revoke_tokens`. Each takes
  exactly one selector:
  - `email`: the account with this email.
  - `uid`: the account with this id, the provider's own.
  - `kind`: every account of the kind in the run's own user pool. The only value is `"anonymous"`. A run
    without a pool of its own (no `tenantPerRun` on the emulator, no `sessionHeader` with `test-routes`)
    refuses it before calling anything, since it would change other runs' accounts too.
- A selector that matches no account fails the step, `kind` included: an app that never joined the run's
  pool would otherwise pass. On the emulator, the message of a `kind` step gives the number of accounts it
  changed; with `test-routes` the backend decides, so its route has to answer 404 when nothing matched.
- `describe` declares each step's name and description from `StepCatalog`, as the moq extension's does
  ([moq extension](moq-extension.md), "What it does"). No step has a `check`: they change accounts and assert nothing.
- Both providers take all three selectors; `test-routes` needs a route for each one a flow uses (below).
- A step that fails has a `failure_kind` in its `result`, from the list the moq extension uses
  ([a failed step](moq-extension.md)): `missing_capability` for a step whose selector has no route
  in `auth.routes`, `usage_error` for a wrong argument or config, an account that isn't
  there, or a `kind` without a pool of the run's own, `environment_error` for an emulator or backend that
  didn't answer or refused, `tool_error` for an answer that made no sense. A `flow_end` that couldn't put
  back an account or release the session sends the kind of its first failure, which amoo keeps in the report's
  `teardown` (from `0866f86`).
- The flow finds the config through the var `auth_config`, then `moq_config`, then `AMOO_EXT_AUTH_CONFIG`.
- A step changes only an account no other run uses: a per-run account or any account in the run's own tenant
  on the emulator, or a backend session with `test-routes`. `uita lint` refuses any other
  (`shared-account-changed`); the tool keeps no lock or hold of its own, and a run doesn't refuse an `email`
  or `uid` step on a shared account: only lint protects it. A `uid` without a tenant is always refused by
  lint: it can be a declared account's, and no variable holds the uid of the run's own.
- Providers sit behind `AccountProvider` (`Sources/AuthBridge/AccountProvider.swift`), which says what adding
  one takes. Step parsing, the pool check and the selector check are shared, in `AuthHandler`.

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
- A tenant per run: with `"tenantPerRun": true`, `flow_start` makes a tenant with a fresh id, creates
  `accounts` and `runAccounts` inside it, and returns `launchEnvironment` with `{{sessionId}}` filled with
  the tenant id. The app must use it: `"launchEnvironment": {"APP_AUTH_TENANT": "{{sessionId}}"}` in the
  config, and in the app, for test launches, `Auth.auth().tenantID` (iOS) or
  `FirebaseAuth.getInstance().tenantId` (Android) set before the first sign-in. A `launchEnvironment` with no
  `{{sessionId}}`, with `{{baseURL}}`, or without `tenantPerRun` is refused on this provider. A backend that
  looks accounts up through an admin SDK has to look in the token's tenant (`firebase.tenant`); one that only
  verifies tokens needs nothing. Every step then acts in the tenant alone, so a shared project's email or uid
  isn't found, nothing is recorded to restore, and `flow_end` leaves the tenant in place; restart the
  emulator to clear them.
- How a tenant and an anonymous account look, checked against firebase-tools 16.0.1: the emulator makes a
  tenant the first time a request names it, with every sign-in method on, and its create route picks the id
  itself, so `flow_start` reads the tenant to make it and fails unless anonymous sign-in is on. A listing
  (`accounts:batchGet`, in pages of 1000) has no anonymous flag. The step takes an account that has signed in
  (`lastRefreshAt`) and has no email, phone, password, linked provider or `customAuth`; an account the admin
  route made without a credential never signed in. One an anonymous user linked to a credential no longer
  counts. Any account of another tenant, listed or looked up by `email` or `uid`, fails the step before it
  changes one.
- Declared `accounts` are for signing in. A flow that changes one (and so could undo a parallel run's) is
  refused by `uita lint`. An app that still changes a declared account in parallel runs gets whatever the
  runs leave, until the next start recreates a deleted one or fails on a changed one.
- Without a tenant, `flow_end` puts back every shared account a step changed, by `email` or `uid`, as the
  run first found it: re-enables or
  re-disables it, or recreates a deleted one with its id, fields and password (the emulator keeps the password
  readable in its fake hash). A revocation can't be undone; the next run signs in fresh.
- Emulator differences, checked against firebase-tools 15.18.0: after `revoke_tokens`, ID tokens issued earlier
  fail, but the emulator still exchanges an old refresh token, unlike production. After `disable_user`, both
  sign-in and refresh fail with `USER_DISABLED`.
- It calls the emulator's admin routes (`accounts:lookup`, `update`, `delete`, `batchCreate`, `batchGet`, and
  the tenant) with the
  emulator's `owner` token.

## The `test-routes` provider

It calls routes the backend offers for tests, for an app run against its real backend (`examples/moq.json`
shows the section):
`"auth": {"provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "sessionHeader": "X-Test-Session",
"launchEnvironment": {"APP_TEST_SESSION": "{{sessionId}}"}, "routes": {"release": {"method": "DELETE",
"path": "/_test/sessions/{session}"}, "disable_user": {"method": "PUT", "path":
"/_test/accounts/{email}/disabled"}, …}}`.

- `routes` maps a step name to `{method, path}`, for a step by `email`. A step by `uid` or `kind` has a route
  of its own, `<step>_by_uid` or `<step>_by_kind`: `"delete_user_by_kind": {"method": "DELETE", "path":
  "/_test/sessions/{session}/accounts/{kind}"}`. The path takes `{session}` and its own selector's
  placeholder, `{email}`, `{uid}` or `{kind}`, each percent-encoded into it; under a `_by_uid` or `_by_kind`
  key that placeholder is required. A `_by_kind` route without `sessionHeader` is refused when the config
  loads. A step with no route for its selector fails, naming the key, and so does a route that doesn't answer
  2xx. `baseURL` must be loopback: these routes change data, so they are never called on another machine.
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
  account with the opposite route of the same selector (`disable_user` ↔ `enable_user`,
  `disable_user_by_uid` ↔ `enable_user_by_uid`), the last change first; other steps can't be undone.

## Generated tests

- `emit` is built for the `test-routes` provider, in Swift for XCUITest and Kotlin for Espresso and Compose:
  a per-test `authSession` id, the launch keys, a `release` call in teardown that never fails the test, and
  `authExpect("<METHOD>", "<path>")` per step. The helpers call the backend with blocking calls, since
  neither a JUnit test nor amoo's Kotlin setup can suspend. The config is found through the flow variables
  `auth_config` and `moq_config`, then `AMOO_EXT_AUTH_CONFIG`. In Kotlin the launch keys reach the app the
  way the moq extension's do, and `baseURL`'s loopback host becomes `10.0.2.2`, the development machine
  as an Android emulator reaches it. The `firebase-emulator` provider writes nothing for setup and
  teardown without `tenantPerRun`, and answers `ok: false` for a step without a template.
- With `tenantPerRun`, setup writes a per-test `authSession` tenant id and the launch keys that carry it. The
  emulator makes the tenant at the app's first sign-in, so `accounts` don't exist in it: harness code that
  creates an account, and a step template's helper, act in the tenant `authSession` names.
- An XCUITest whose test context has `harnessLaunchesApp: true` is refused, in every phase, when the config
  has a `launchEnvironment` and no `"session": "harness"` for iOS (below): the harness launches the app before
  setup can set the keys, so the app would never join the test's tenant or session. Unlike the moq extension's
  `"session": "test"`, no value keeps the setup anyway. A config without launch keys isn't affected; one whose
  keys carry no session id (`test-routes` without `sessionHeader`) stays refused.
- A step by `uid` or `kind` is written like one by `email`, from the template or route under its own key. With
  neither, `emit` answers `ok: false` naming the missing key; no generated test calls the emulator's admin
  routes itself. A `kind` without a pool of the run's own is refused here too, before any template is read.
- A step can call the app's own test helper instead, with either provider: `"generatedTests": {"ios":
  {"delete_user": "try deleteTestAccount(email: {{email}})"}, "android": {"delete_user":
  "deleteTestAccount(email = {{email}})"}}` in the auth section. The keys are those of `routes`: a step by
  `uid` or `kind` uses `<step>_by_uid` with `{{uid}}` or `<step>_by_kind` with `{{kind}}`, such as `"delete_user_by_kind": "try
  deleteTestAccounts(kind: {{kind}}, tenant: authSession)"` (`authSession` is the test's own tenant or session
  id, above). A `_by_kind` key needs `tenantPerRun`, or `sessionHeader` with `test-routes`, and its template must
  use `authSession`, or the config is refused: without it the helper can't know which accounts are the test's.
  The rest is the helper's to keep, since no check here sees it: it changes accounts only in the tenant or
  session `authSession` names, and it fails the test when it changes none, as the step fails a run. The template must
  use its key's placeholder, unquoted: it is written as a string literal of the language (Kotlin
  escapes `$`). Swift steps require `throws` when the line has `try`, and `async` when it has `await`.
  Only templated steps change; setup, teardown and other steps stay as the provider writes them. Platforms
  other than `ios` and `android`, unknown steps and placeholders, and multi-line templates are refused when
  the config loads, so a bad template fails `flow_start` too. A binding of extension steps in amoo itself
  is requested, not built.

### A harness that owns the tenant or session

An app whose own test harness launches the app states, beside a platform's templates, that the harness owns
the test's tenant (`tenantPerRun`) or `test-routes` session, and the expression that reads its id:
`"generatedTests": {"ios": {"session": "harness", "sessionId": "harness.authTenant"}, "android": {…}}`.

- The harness makes one id per test, of letters, digits and `-` (it goes into route paths as it is), passes
  every `launchEnvironment` key to its own launch with `{{sessionId}}` and `{{baseURL}}` filled in, and ends
  the session: with `test-routes` it calls the `release` route after stopping the app. Nothing here checks
  that the keys were passed.
- Setup then adds no launch key and teardown writes nothing. Setup declares only `authSession`, a computed
  property that returns the expression, so templates and routes use it as before. It is read at each use, so
  the harness can set the id in its own setup, but must keep it for the whole test. With `test-routes`, setup
  also keeps `authCall` and `authExpect`: a route step calls the config's `baseURL` itself and sends the
  harness's id in `sessionHeader` and as `{session}`.
- It needs the harness to launch the app: a test context with `harnessLaunchesApp` (XCUITest) or a
  `launchWrapper` (Espresso or Compose). Every phase refuses it otherwise, as for the
  [moq session](moq-extension.md). A `launchWrapper` without this setting keeps the test's own setup.
- `session` takes only `"harness"`; without it the generated test owns its tenant or session. `session` and
  `sessionId` go together, and need `tenantPerRun` or `sessionHeader`. The expression is a non-optional
  `String` on one line. One that starts with `try` or `await`, or ends with `?`, is refused, and one that isn't
  a plain name, member or call chain is put in parentheses. It can't read `authSession`, which it defines, and
  a harness base class can't declare a visible member of that name.
- A step before the launch follows the rules in [Generated tests](moq-extension.md) of the moq extension: on iOS
  the context must name the harness's `preLaunchHook`, and the harness must have made the id before it calls
  the hook; on Android the id must exist before the `launchWrapper` call, in the harness's `@Before`, say. On
  the emulator the tenant has no account until something signs in, so such a step needs one that harness code
  created there.
- This entry covers `auth.*` only. A config that also mocks states the moq session's owner in its own
  top-level `generatedTests`.
- Tests amoo generated in this mode, with and without a hook, type-check in Swift 6 against a stub harness,
  and the Kotlin code compiles against one. No test has run with a real harness.
