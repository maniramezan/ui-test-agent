---
name: mocking-with-moqserver
description: "Get and shape mock data for UI tests with moqserver: build a bundle from an OpenAPI spec, a recorded HAR or the app's code, add failure and filter variants, and check what the app sent (headers, query, body, claims) and how repeated requests differ from amoo flows. Use when a UI test case runs against a mock server instead of the real backend, or when a mocked flow needs a new response or request check."
compatibility: "moqserver and moq-author; amoo at commit b440aab or later (a source build until the release after 0.6.0) with amoo-ext-moq for flows, and uita for lint and coverage. moqserver serves on loopback on this machine."
---

# Mock data and request checks with moqserver

moqserver serves a **bundle** (`*.moqproj`): endpoints, each with named **variants** (responses) and
rules for what a request must carry. Each test run gets its own **session**, so runs in parallel
don't see each other. Edit bundles with `moq-author`, never by hand; read `moq-author --help` and
moqserver's `docs/NON_GOALS.md` before asking for something it lacks.

## Getting a bundle

Pick the first source the app has:

1. **An OpenAPI spec.** `moq-author project create --path <bundle> --name <name>`, then
   `moq-author import openapi --project <bundle> --source <spec>`. The import maps security schemes
   to auth and cookie rules, names variants after their status (`ok`, `unauthorized`, `notFound`),
   turns `enum`, `minimum`, `maximum` and `pattern` into value rules, and copies a response header
   that has an `example`. Read its `warnings`.
2. **A recording of the real app.** Launch the app with `APITRACE_HAR_FILE=1` (it needs the
   on-device network recorder, with body capture on), run the scenario, and pull `apitrace.har`
   with amoo's `device_pull_app_file`: iOS `{"path": "tmp/apitrace.har"}`, Android
   `{"container": "external", "path": "cache/apitrace.har"}`, each with `app_id`. Import it into a
   new bundle (`moq-author project create`), since an import into an existing one adds only the
   endpoints it lacks:
   `moq-author import har --project <bundle> --har-path <file> --infer-header-rules`. Drop an
   inferred `X-Test-Session` rule, rename the `success`, `success 2` variants, and add the cookie
   rule yourself: the recording has no `Cookie` header.
3. **The app's code.** Read the networking layer and write each endpoint with
   `moq-author endpoint upsert` and `moq-author variant upsert`.

For either a recording or a code-derived bundle, validate it strictly and check a representative
served response against the expected body before driving the app. Use fresh local test data only.

Never route the app's traffic through moqserver to record it: it has no proxy mode by design.

Then add what a spec can't describe, and validate:

```bash
# One per state a spec can't describe: empty, slow, malformed, serverError, …
moq-author variant upsert --project <bundle> --json -
moq-author addon enable --project <bundle> --id jwt-claims --config -
moq-author project validate --project <bundle> --strict
```

A variant with `request_match` (for example on a query value) answers only matching requests, which
is how one endpoint returns different lists for different filters. Review the bundle's diff before
committing it in the app's repo.

## Serving it

```bash
moqserver serve --project <bundle> --port <port> --capture-request-headers --capture-request-query \
  --capture-request-bodies 65536
```

The per-app config's `requireSession` is advisory: `amoo-ext-moq` attaches to a running server and
can't set its flags. To have the server reject requests without a session (428), add
`--require-session` to this command.

In a run for a caller, use the moqserver already answering on the per-app config's port, and serve
your own only for a bundle the run changed (`writing-ui-tests`, "Running a case for a caller").

Without a capture flag, the checks that need it answer 409: headers, query, body (and `body:` keys).
A body larger than the byte limit can't be checked; the failure names the size to raise it to.

`uita doctor --config <per-app config> --port <port>` checks a running server without opening a
session: that it answers, has the capabilities the `moq.*` steps use, and, when it can say
(capability `server-settings`), that the capture flags are on and `requireSession` fits the config.
From an older server `moqserver-settings` is a `warn` with reason `missing_evidence`: check the serve
command instead.

## In a flow

The `moq.*` steps come from `amoo-ext-moq`; the flow finds the per-app config through `moq_config`.
A failed step's `result` in `report.json` has a `failure_kind`. Only `request_check_failed` means the app's
requests didn't match: `capture_off` and `request_check_undecided` mean the server couldn't tell,
`missing_capability` that it is too old, and `usage_error`, `environment_error` or `tool_error` that the
step couldn't run.

| Step | Use |
| --- | --- |
| `moq.select_variant {endpoint, variant, times?}` | Answer with another variant; `times: 1` fails just the next call, for retry cases. |
| `moq.reset_variant {endpoint}` | Back to the server's own choice for that endpoint. |
| `moq.activate_scenario {name}` | Select every variant a bundle scenario names, replacing all selections. |
| `moq.mark {name}` | Remember "now", for `since` in later checks. |
| `moq.assert_session_reached {timeout_ms?}` | The app is talking to this run's session. Require it after launch and before other request checks. An optional failure lets the run pass on empty history. |
| `moq.assert_request {endpoint?, times?, headers?, query?, body?, distinct?, increasing?, claims?, since?, timeout_ms?}` | What the app sent; without `endpoint`, any request of the session. `headers`: `{name}` plus one of `present`, `scheme`, `fingerprint_of`, `equals`. `query`: `{name}` plus one of `present`, `equals`, `fingerprint_of`. `body`, `distinct`, `increasing`: below. |
| `moq.assert_no_rejected_requests` | No request broke an auth, cookie or value rule. |
| `moq.assert_no_unmatched_requests` | No request missed the bundle. |
| `moq.assert_all_requests_carry_session` | No request left the session. |

A `select_variant` or `activate_scenario` before the first launch (`device_launch_app` or
`start_session`) selects what the app's first requests get. A test generated from the flow keeps it
before the launch when `amoo capabilities` reports `"codegen": {"pre_launch_steps": true}`; an amoo
without it would run the step after the launch, and `uita lint --for-generation` refuses the flow
then (`pre-launch-step`). With such an amoo, select a variant after the launch and before the action
that sends the request, or, when a startup request needs it, ask for amoo to be upgraded. A context
with `harnessLaunchesApp` takes no step before the launch, and amoo refuses it, naming the step,
unless on iOS the context names the harness's `preLaunchHook` (`codegen.pre_launch_hook` in `amoo
capabilities`). The step then runs in the hook, so when the harness owns the session it must open it
before calling the hook.

For a request gated by a confirmation, check `times: 0` before confirming. Mark just before the tap,
then check `times: 1` with `since` and again without it to catch extra requests. A generated test
holds each mark in a property named from its words (`before-confirm` and `before_confirm` are both
`moqMarkBeforeConfirm`), so give each mark different words, in ASCII letters and digits with `-` or
`_` between them, at least one letter, and about 30 characters at most (SwiftLint warns past 40 in
the property). `uita lint --for-generation` refuses a clash, and a name set twice (a called flow
that marks, called twice) unless `amoo capabilities` reports `codegen.member_dedupe` (`mark-local`).
On Android, a test generated from the flow relaunches inside the app's process, so a request the
app sends once per process isn't sent again after a relaunch. `uita lint --for-generation` warns
when a request check counts from a mark set before a relaunch (`since-across-relaunch`): check a
request sent before the relaunch before it, and mark after the relaunch for one a later action sends.
For one the relaunch itself sends, the app's code decides (`writing-ui-tests`, step 5).

`endpoint` is `METHOD /path` as `moq-author endpoint list` shows it; `uita lint --bundle` checks
every key. A check never compares a credential's value: use `fingerprint_of`.

**Body.** Each `body` item is a JSONPath and one or more operators: `{"path": "$.type", "equals":
"purchase"}`, `{"path": "$.items[*].qty", "gt": 0, "quantifier": "all"}`, `{"path": "$.coupon",
"present": false}`, `{"path": "$.password", "fingerprint_of": "${password}"}`. Operators are
`present`, `equals`, `in`, `contains`, `starts_with`, `ends_with`, `matches_regex`, `gt`, `gte`,
`lt`, `lte`, `type`, `length`, `fingerprint_of`, plus `ignore_case` and `quantifier`. Values keep
their JSON type: `"5"` is not `5`, and a `${…}` variable is always a string.

**Across requests.** `distinct` and `increasing` take keys: `header:<name>`, `query:<name>`,
`claim:<name>` or `body:<path>`. For a retry after a token refresh, assert both calls and that the
token changed: `{"endpoint": "GET /v1/me", "times": 2, "distinct": ["header:Authorization"]}`. The
token is compared by fingerprint. Use `distinct` with fixture tokens issued apart. A live issuer can return the same token twice: the Firebase Auth emulator does for the same claims in the same second. There, check `times` alone, which proves the retry but not a new token. Don't add `claim:sub`: it repeats for the same user and fails the
check. `increasing` on `claim:iat` needs tokens issued at least a second apart: fixture tokens often
share an `iat` and tie, and real ones can, so prefer `distinct` unless the fixtures were made apart.
A claim key needs the claim under the `jwt-claims` add-on's `trace_claims`.

Prefer checking the request over checking the screen when the bug would be invisible: a dropped
header that a retry papers over, or a filter the app shows but doesn't send.

`uita coverage <flows> --bundle <bundle> --amoo <amoo>` lists the variants no flow selects and the endpoints no
`moq.assert_request` checks. Read it before adding a variant, and before claiming a state is covered.
It doesn't judge variants the server picks by request match or call count, nor what a scenario
selects. A scenario suppresses default coverage until the endpoint is reset, as does an unresolved
untimed selection that could affect it. Check requests with `moq.assert_request` on the request that should get them.

## What mocks are not for

A case about real server behaviour (an account disabled mid-session, data that must persist) belongs
on the real backend, with `auth.*` steps and a user pool or backend session of the run's own. A mock only proves what the app does
with the answer you scripted.

The other way round: when a case is only what the app does once the server says its credential is
dead (a 401, or the app's own error code), a scripted rejection (`moq.select_variant` with `times`)
proves it without changing any account. Prefer that to deleting or revoking the account; keep
`auth.*` steps for cases where the identity provider's own state matters, such as signing in to a
disabled account.
