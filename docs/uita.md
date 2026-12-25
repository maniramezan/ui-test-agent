# uita

`uita` (`Sources/Uita`, over the `Sources/UitaKit` library) is what the agent, or a person, runs around amoo
with no model cost. It works on any flow, mocked or not.

Restated in: the `writing-ui-tests` skill ("Running a case for a caller", steps 2, 3, 4 and 5), the
`mocking-with-moqserver` skill ("Serving it", "In a flow", `uita coverage`) and the `onboarding-an-app` skill ("The per-app config", "Done when"). Change them in
the same commit.

`uita config schema` prints the per-app config's JSON Schema ([per-app config](app-config.md)), and `uita
telemetry` shows, turns on or off, and deletes the usage records ([telemetry](telemetry.md)).

uita starts `amoo` and `moq-author` through `/usr/bin/env`. When one isn't found (exit 127, and uita
finds no such file either, as a path or on `PATH`) or can't run (exit 126, a file that isn't
executable), `lint`, `coverage`, `repeat` and `faults` stop with an error that says so and names the
option that takes its path (`--amoo <path>`, `--moq-author <path>`). `repeat` and `faults` stop so
only when every run, or every baseline run, exited that way, instead of counting failed runs; a
wrapper script that exits 127 itself gets the plain exit status.

## lint

`uita lint <flow>… [--bundle <bundle.moqproj>] [--moq-author <command>] [--amoo <command>] [--for-generation]
[--warnings-as-errors] [--json] [-- <amoo flow check arguments>]` checks flows without a device. Errors
exit 1; warnings don't. Run it from the directory amoo runs in. Both `device_launch_app` and
`start_session` count as launches.

`--warnings-as-errors` reports every warning, uita's and amoo's, as an error, so it fails lint. A
config file the flow uses (its `moq_config` or `auth_config` lookup) can ask for the same with
`"lint": {"warningsAsErrors": true}` ([per-app config](app-config.md)); the flag applies to every
flow, the key to the flows that use that file, and `false` in the file doesn't undo the flag.

Before generating a native test, add `--for-generation`: it adds the errors `missing-launch`,
`mark-local` and `pre-launch-step` and the warning `since-across-relaunch`, and makes
`call-not-expanded` an error. Without it, lint still accepts a flow with no launch, such as one of
`moq.*` steps alone. These rules cover the launch order, mark properties and Android relaunches;
whether amoo can compile each step, `amoo generate test` decides.

- `terminate-app-at-end`: an app is launched and not ended (error with a mock session, else warning).
- `session-reached`: a mocked flow that launches an app has no required
  `moq.assert_session_reached` after launch (error), or runs a request check before the first required one (warning).
  An optional failure still lets amoo pass a run with an empty session.
- `pre-launch-step` (error, `--for-generation` only): a `moq.*` or `auth.*` step before the first launch
  when `amoo capabilities` lacks `codegen.pre_launch_steps`, which amoo `76d8d15` added: that amoo's
  generated test would run the step after the launch, so a startup request would miss its effect
  ([moq extension](moq-extension.md), "Generated tests"). Upgrade amoo, or move the step after the
  launch when startup doesn't depend on it. With the capability, amoo refuses by name what it can't
  place before the launch.
- `missing-launch` (error, `--for-generation` only): the flow never launches the app, and the generated
  test would.
- `extension-not-started`: `moq_config`, `moq_port` or `auth_config` is set, but no step or `extensions`
  entry starts that extension. A flow that starts the auth extension may set `moq_config` or `moq_port`
  without the moq one, since the auth extension reads `moq_config` too.
- `config-missing` reports an empty or missing config path. Lint, including account and launch checks,
  uses the same [config precedence](app-config.md) as the active extensions.
- `shared-account-changed`: an `auth.*` step changes an account other runs can use: on the emulator without
  `tenantPerRun`, any `uid` or `kind`, and any `email` but a `runAccounts` entry's `${<name>_email}`; on a
  backend, any step when the auth section has no `sessionHeader`. Parallel runs of such a flow collide.
- `config-invalid`: the config has an unknown key, or a problem either extension would refuse at start.
  Both sections are checked, whichever extensions the flow uses; a file both variables name is checked
  once.
- `launch-key-conflict`: a `device_launch_app` or `start_session` environment, with its `${name}`s
  filled, sets a key that an extension the flow starts also sets (the moq config's
  `platforms.<platform>.launchEnvironment`, the auth section's `launchEnvironment`). The
  flow's value wins, at run time and in a generated test: an error when the extension's value is made
  per run (`{{sessionId}}`, `{{baseURL}}`), since the app would launch without the run's session or
  port, else a warning. Also an error when a flow starts both extensions and both set a key: one value
  silently wins in Swift, and amoo refuses to generate the Kotlin test.
- `undefined-mark`: `since` names no earlier `moq.mark`.
- `mark-local` (error, `--for-generation` only): two `moq.mark` names that become the same property in
  a generated test (`sign-in` and `sign_in` are both `moqMarkSignIn`), so one would overwrite the other;
  one name set twice (a flow called twice included) when `amoo capabilities` lacks
  `codegen.member_dedupe`, which amoo `752e412` added: an older amoo may declare its property twice
  (one that has it declares it once, and the property holds the latest mark, as a run does); or a
  name a property can't spell or that reads as a number ([moq extension](moq-extension.md),
  "Generated tests"). For a flow called twice without the capability, pass the mark's name through a
  variable of the call. The extension sees one step at a time, so only lint sees the clash.
- `since-across-relaunch` (warning, `--for-generation` only, flows whose `platform` is `android`): a
  `moq.assert_request` that expects requests (no `times`, a `times` of 1 or more, or one known only
  at run time) counts from a mark set before a relaunch. A relaunch is a `device_terminate_app`
  after the first launch, then a `device_launch_app` or `start_session`, both of the first launch's
  app (an `app_id` known only at run time counts as it), with any steps between; a mark between them
  is before it. A generated Android test runs inside the app's process, so its relaunch keeps the
  process, while `amoo flow` starts a new one: a request the app sends once per process isn't sent
  again, and the check can find fewer requests in the test than in the run. Lint doesn't read the
  app's code, so it can't tell which requests those are, hence a warning. The message gives the fix
  for each case: a request sent before the relaunch is checked before it; one a later action sends
  is counted from a mark after the relaunch; one every Activity start sends still passes, and the
  warning stays with that reason (unless warnings count as errors); one only a cold start sends
  can't be checked in a generated Android test. Checks expecting no request,
  `assert_no_rejected_requests`, `assert_all_requests_carry_session`, a `since` in seconds and
  checks without `since` aren't flagged; `amoo generate test` warns about Android relaunches from
  amoo `9cd33b7`, and names the extension steps after them. The rule reads no argument of a
  relaunch's steps but `app_id`, so a relaunch that switches configuration counts, and nothing that
  quiets amoo's warning quiets this one.
- `unknown-endpoint` (with `--bundle`): an `endpoint` isn't in the bundle, read with
  `moq-author endpoint list`; the message gives the closest key.
- `tap-outcome` (warning): a `tap_element` has no `expect_*`, and the next step is neither `wait_for` nor an
  assertion (`assert_*`, `moq.assert_request`). The `moq.*` checks that pass even when the tap was dropped
  don't count: `assert_session_reached`, and those `StepCatalog` marks as checks of absence
  (`assert_no_rejected_requests`, `assert_no_unmatched_requests`, `assert_all_requests_carry_session`).
- `amoo-check`: whatever `amoo flow check --json` finds: unknown top-level and step keys, unknown
  tools, arguments a tool doesn't take and values it would refuse, undefined `${name}`s, and steps
  an extension's `describe` doesn't list. amoo's own severity is kept (an undefined variable in a
  flow with an extension is a warning), and each message ends with amoo's code in parentheses. Give
  lint the amoo that runs the flows, with `AMOO_EXTENSION_PATH` set as for a run; an amoo without
  `flow check` fails lint. When amoo can't start `amoo-ext-moq` or `amoo-ext-auth`
  (`extension_unavailable`, an error in each flow that uses it) and uita finds no such executable in
  `AMOO_EXTENSION_PATH` or on `PATH` either, lint also prints one hint on stderr for the whole run,
  naming `AMOO_EXTENSION_PATH`, and the directory uita runs from when the missing extensions are
  there, as in a build or an install of this repo. An extension uita finds, whose `describe` failed,
  is left to amoo's message. Arguments after `--` go to every `flow check` call: a
  `${name}` given only with `--var` at run time takes the same `-- --var name=value`, or a default
  in `vars`. An argument `flow check` doesn't take fails lint.
- `unknown-argument`: a `moq.*` or `auth.*` step passes an argument it doesn't take, which the
  extension finds only when the step runs and amoo can't see. Checked against `StepCatalog` in
  `ExtensionKit`; a step that passes its catalog entry to `StepArguments` trips an assertion in
  tests when it reads an argument the catalog doesn't list.
- `invalid-argument`: a `moq.*` or `auth.*` argument has a value its extension would refuse (a
  `headers` object where an array goes, `times: 0` on `select_variant`, an empty `email`, two account
  selectors in one `auth.*` step). Each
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

## repeat

`uita repeat <flow> [--runs <n> | --failure-rate <p>] --output-dir <dir> [--runtime-id <id>]… [--run-timeout <seconds>]
[--amoo <command>] [--json] [--expect-system-dialog] [-- <amoo flow arguments>]` runs the flow n times with `amoo flow`, one
worker per runtime id in parallel, each run in `<dir>/run-NNN` with amoo's output in `amoo.log`.
With neither count option, repeat defaults to 10 runs. Supplying both is a usage error.
Explicit and calculated counts above 10,000 are refused before allocating jobs.
Both `repeat` and `faults` reject duplicate runtime IDs before scheduling any run. `amoo flow`
takes `--runtime-id` only as proof of ownership, so uita looks each id up in `amoo env list --json` and passes
its `--device` and `--port` too; an id that isn't listed as running fails before any run. `--failure-rate`
works the count out: n ≥ ln(0.05) / ln(1 − p), at least 10 (0.2 → 14, 0.1 → 29). A run passes only when amoo exits 0 and the
run's `report.json` is readable, lists a step and says the run passed: its `verdict` is `pass`, or, from an
amoo that writes no `verdict` (before `690cb20`), every step passed or was an optional failure and the run
wasn't stopped. A run that exits 0 without that isn't a pass: `exitStatus` stays 0, and `failure` says why
("Failure reasons" below). The summary gives the pass
rate, flow times, the failure rate the passes rule out, and failures grouped by step, name, tool, `kind` and
`reason`, never by message text. It also lists runs whose `moq-session.json` shows unmatched or refused
requests, and, from each run's `report.json`, the runs where amoo answered a system dialog (a step's result has
`dismissed_dialog`) and the runs where a step failed with one in front (`blocking_dialog`, on a step that
didn't pass). An optional step that fails doesn't look for a dialog, so only a required step carries
it. Either counts unless its `system` is false, which marks the app's own alert. A run can be in
both; a run with no readable report is in neither. uita reads only that the field is there and its `system`
value: a dialog's title and buttons stay in `report.json`, and neither count goes into telemetry. Exits 1
unless every run passed. With `--expect-system-dialog` it also exits 1 unless amoo answered a system dialog in
at least one run, since passes that never met the dialog say nothing about it, and says so on stderr. With the
flag, JSON includes `expectSystemDialog: true` even when all runs passed but none answered a dialog.
With the flag, a flow that never sets `dismiss_system_dialogs` is refused before any run. An invalid option exits 64.

### Run timeout

`repeat` and `faults` give each `amoo flow` call `--run-timeout <seconds>`, 600 by default; 0 sets no limit and
a negative value is a usage error (exit 64). Time the Mac spends asleep doesn't count. At the deadline uita sends
SIGTERM to amoo alone and gives it 10 s to clean up and exit. Once amoo has exited, or after those 10 s, uita sends
SIGTERM to every process amoo started that still runs, and SIGKILL 5 s later to whatever is left, amoo included. The
worker's next run starts once they are gone. A process that had left both amoo's process tree and its process group
before the deadline (a daemon, such as the adb server) is left alone. A wrapper script given as `--amoo` has to
`exec` amoo: uita signals the wrapper, and amoo is then one of the processes it started. The run has `passed: false`, `exitStatus` 124 and `failure: {"reason": "timeout"}`;
`amoo.log` stays, and a report or session record in the directory isn't read, the report amoo writes while it is
being stopped included. uita itself doesn't end the app, the moqserver session or the amoo runtime. The limit doesn't cover uita's other calls (`amoo env list`, `amoo flow
check`).

What a run stopped this way, or by an interrupt (below), leaves behind depends on amoo. From amoo `c87f739` on,
SIGTERM makes amoo call each started extension's `flow_end`, write `report.json` (`verdict` `unknown`,
`verdict_reason` `interrupted`, unless a step had failed) and exit 143, all within the 10 s. An older amoo dies at
once and skips `flow_end`, as does any amoo that has to be killed: an account an `auth.*` step disabled or deleted
then stays that way, and a session on the app backend's test routes stays open
([auth extension](auth-extension.md)). A `flow_end` that fails or runs out of time leaves the same.

### Interrupting uita

SIGINT (Ctrl-C), SIGTERM or SIGHUP to `lint`, `repeat`, `faults`, `coverage` or `doctor` stops the commands
under way as a deadline does, with the same 10 s and 5 s, and starts no further run. uita then ends by that
signal, with no summary and no telemetry record; the finished runs' directories stay. A signal uita was started
with ignored, as `nohup` does with SIGHUP, stays ignored. SIGKILL gives uita no chance to stop anything, so a
harness that ends uita allows it 20 s first. The commands uita starts read an empty stdin.

### Failure reasons

A failed run's `failure`, in the JSON of `repeat` and `faults`, names the failed step (`step`, `name`,
`tool`) with amoo's `failure_kind` as `kind`. With no failed step, `kind` is amoo's `verdict_reason` for a
run it ended before step 1 (`flow_refused`, `flow_error` or `extension_not_started`, from amoo `6e8e244`, with why
in its `message` from `54ee0ef`; an older amoo leaves no report) or `interrupted`
for one a signal ended with no step in flight or after the last one, the `failure_kind` of an extension's failed `flow_end` for `cleanup`, or what is wrong with the report: `report_missing`, `report_unreadable`
(truncated or not JSON), `report_empty` (no steps) or, after exit 0 only, `report_not_passed`. `failure` is
left out only when steps ran, none failed and amoo still exited with a status other than 0, 4, 130 or 143, as
when `--record-video` couldn't save.

`reason` is one of a closed list (`FailureReason` in `ExtensionKit`), the first of these that fits:

| `reason` | The run |
| --- | --- |
| `timeout` | uita stopped it at `--run-timeout` ("Run timeout" above); there is no `kind`. |
| `setup` | amoo didn't start (`kind` is `report_missing`). |
| `missing_evidence` | It left no readable report; exited 0 without passing; exited 4 (amoo couldn't decide); stopped at an `unknown` step; or a signal uita didn't send ended it (exit 143 or 130, from amoo `c87f739`) and no step had failed, unless `cleanup` fits. |
| `setup` | amoo ended it before step 1, for one of the three `verdict_reason`s above. |
| `setup` | The step failed as a precondition (`failure_class` `precondition`), with a system dialog in front (`blocking_dialog`) or with a `failure_scope`. |
| by kind | A `moq.*` or `auth.*` step has a `failure_kind` of its extension's (`ExtensionFailureKind`): `missing_capability` is `unsupported_capability`; `capture_off` and `request_check_undecided` are `missing_evidence`; `usage_error`, `environment_error` and `tool_error` are `setup`; `request_check_failed` is `assertion`. |
| `assertion` | The step's `failure_kind` is `assertion_mismatch`, `selector_miss`, `expectation_not_met`, `start_covered` or `checked_reports_selection`; with no kind, its `code` is `element_not_found`, `element_not_actionable`, `ambiguous_selector`, `index_out_of_range`, `parent_not_found`, `not_reached` or `target_covered`; moqserver answered a `moq.assert_*` check with no and the extension gave no kind; or an audit ran and its `verdict` is `fail`. |
| `cleanup` | Every step passed, a signal then ended amoo (exit 143 or 130, `verdict` not `fail`), and `teardown` in its report has an `ok: false` entry with a `failure_kind` (amoo `0866f86`). |

Any other failure has no `reason`: a kind or code uita doesn't know, a failed launch, a `moq.*` or `auth.*`
step whose extension never replied. A failed cleanup never overrides a failed step, with or without a
`reason`, and never fails a run that passed: amoo decided the run before `flow_end`, so read `teardown` in
that run's `report.json`. A `flow_end` warning without a `failure_kind` isn't `cleanup`: from the moq extension
it says that no request reached the session, which was released, and an extension that never answered gives
none either. The text summaries print the reason in brackets after the step.

## faults

`uita faults <flow>… --fault <name>… --output-dir <dir> [--fault-var <var>] [--runtime-id <id>]…
[--run-timeout <seconds>] [--amoo <command>] [--json] [-- <amoo flow arguments>]` measures the kill rate: which faults an app can be
launched with that no flow notices. Every flow runs once with the fault variable empty
(`<dir>/baseline/<folder>-<flow>`); one that fails there is left out. Each remaining flow then runs once
per fault with `--var <var>=<fault>` (`<dir>/faults/<fault>/<folder>-<flow>`), spread over the runtimes
like `repeat`. A fault survives when every flow passed with it. The variable defaults to `app_fault`;
each flow sets it to `""` in `vars` and puts it in every launch environment (including
`start_session`) under the app's own key. Before any run uita refuses a flow
that omits the variable from any launch
(every fault would survive it), flows of more than one platform, and fault names other than letters,
digits, `.`, `_` and `-`, and a runtime of another platform. A run passes by the
same rule as in `repeat`. A run catches a fault only when its failure's `reason` is `assertion` ("Failure
reasons" above); any other reason, `timeout` included, or none, is no catch. amoo gives no
kind or code when `tap_element` refuses a disabled or covered target, so that isn't a catch either; check
the state with an assertion first. A fault that no run caught is `inconclusive` when some run didn't pass,
since that run proves nothing, and the text summary gives each such run's failure and exit status. A misspelt fault name survives, because the app ignores names it doesn't know. One
run per pair, so a flaky flow can catch a fault by chance: the summary
names the failed step of every catch, and `repeat` on that flow tells a flake from a catch. Exits 1
unless every flow passed its baseline and every fault was caught; a usage mistake exits 64.

## coverage

`uita coverage <flow>… --bundle <bundle.moqproj> [--moq-author <command>] [--amoo <command>] [--json]`
lists the bundle's endpoint and variant pairs no flow selects or checks, with no device. A pair is covered when a flow
selects it with `moq.select_variant` (by name or reference name, one-shot or not), or when it is the
endpoint's default and a `moq.assert_request` expects at least one request while no untimed
selection is in force for that endpoint; steps are walked in order, `reset_variant` clears a
selection. After `activate_scenario`, every endpoint may be overridden until individually reset.
An unresolved untimed selection also suppresses default credit for each possible target. The default is the declared one, else the first
variant without a condition, as the server picks it. Variants the server serves on its own, by
`request_match` or `call_count`, are listed apart and left out of the count unless selected,
since coverage can't tell whether a run got them. Also lists endpoints no `moq.assert_request`
names, selections the bundle doesn't have, steps with an endpoint or variant only known at run
time, and `activate_scenario` steps, whose pairs aren't counted (uita doesn't read them yet, though
`moq-author scenario list` gives each scenario's variants). GraphQL operations of one endpoint count as
one endpoint. The bundle is
read with `moq-author endpoint list` and sequential `endpoint get` calls because concurrent readers can return `E_PROJECT_BUSY`; `${name}`s are filled from `vars`. Exits 0
whatever the coverage.

## doctor

`uita doctor [--config <path>] [--port <n>] [--amoo <command>] [--moq-author <command>] [--json]` checks that
the tools and servers a run needs are there and new enough. It needs no device; devices are `amoo doctor`'s
job. It changes nothing: it starts tools only to ask what they are, sends servers only GETs and opens no
moqserver session. It never prints a credential, a header or the text of a server's refusal.

`--config` names the file for both extensions, as a flow's `moq_config` does. Without it each extension's own
environment variable does (`AMOO_EXT_MOQ_CONFIG`, `AMOO_EXT_AUTH_CONFIG`), and with none of them no server is
checked. moqserver's port is `--port`, then `MOQ_PORT`, then the config's.

A check is `pass`, `warn` or `fail`, and a `warn` or `fail` has a `reason` from "Failure reasons" above. What
doctor couldn't find out, because something before it failed or the server can't say, is a `warn` with
`missing_evidence`.

| `id` | Passes when | Otherwise |
| --- | --- | --- |
| `amoo` | amoo answers `amoo capabilities`. | fail, `setup` |
| `amoo-codegen` | amoo has `codegen.pre_launch_steps` and `codegen.member_dedupe`, so it is at least `752e412` (`0.6.0+103`), the oldest the skills work with. | fail, `unsupported_capability`; the message names that minimum |
| `moq-author` | An executable file of that name is found; it isn't started. | warn, `setup` |
| `extension-moq`, `extension-auth` | The extension is where amoo looks (`AMOO_EXTENSION_PATH`, then `PATH`), has uita's version, and answers `describe` with protocol 1 and exactly the steps `StepCatalog` lists, with the same `check`s and a description for the extension and each step (any wording). | `setup`, or `unsupported_capability` for the protocol, the steps or what they declare; fail when the config has that extension's section, else warn |
| `config` | The file can be read, has no problem `uita lint` would report as `config-invalid`, and has a section for an extension; a file an environment variable names must have that extension's section. | fail, `setup` |
| `moqserver` | The port and admin credentials can be used, one GET of `server.readinessPath` answers 2xx (no waiting for `readinessTimeoutSeconds`), and `GET /_admin/version` answers. | fail, `setup` |
| `moqserver-capabilities` | moqserver has every capability a `moq.*` step can need ([moq extension](moq-extension.md), "The server"). | `unsupported_capability`: fail without `request-query`, else warn |
| `moqserver-settings` | `GET /_admin/settings` says the three capture flags are on, and `requireSession` is what some platform in the config asks for. | warn, `missing_evidence` for a capture flag that is off (also when `requireSession` differs too), `setup` for `requireSession` alone |
| `auth-backend` | The auth emulator answers 2xx at its root, or the backend at `auth.baseURL` gives any HTTP answer. | fail, `setup` |

The `moqserver*` checks run when the config has the moq sections, `auth-backend` when it has `auth`. A
moqserver without the capability `server-settings` (before `b924944`) isn't asked for its settings:
`moqserver-settings` is then a `warn` with `missing_evidence`. When platforms ask for different
`requireSession` values, either one passes, since doctor doesn't know which platform the server is for.

`--json` prints `schema` (1), `ok` (no check failed) and `checks` (`id`, `status`, `reason`, `message`), and
the facts it read: `amoo` (`path`, `version`), `extensions` (`name`, `path`, `version`, `protocol`) and
`moqserver` (`version`, `commit`, `capabilities`, and `settings` under moqserver's own keys). A fact it doesn't
have is left out, as a source build's `version` and `commit` are. Exits 1 when a check failed, 0 otherwise,
and 64 for a usage mistake. A config can name more than one case needs: a mocked case without `auth.*` steps
doesn't need `auth-backend`, so read the checks, not only the exit status.

Not checked: which commit of moqserver's test client the app's test target pins, and amoo's test context.

## Not built: triage

Approved as `uita triage <run-dir>… [--json]`, stdout only, no files. A first design was checked against
failed runs from `repeat`, `faults` and the eval, and sent every planted-fault catch the wrong way: "the mock
refused a request" read as a mock-data gap (every one was an `omit-cookie` catch) and "the same step passed in
another run" read as flow timing (every fault catch has a passing baseline). What the next design needs:

- Siblings only among `run-NNN` dirs of one `uita repeat` with identical steps. Under `faults/`, apply
  only the environment rules and leave the verdict to `uita faults`.
- `mock-data` only for `unmatched > 0`.
- Classify on amoo's closed `result.code` before anything else (`invalid_argument`,
  `no_credentials`, … go to lint or setup), and a blocking dialog before "inconclusive".
- Rename `flow-timing` to something like `intermittent` ("failed k of n at this step"), since the real
  cases were amoo's swipe pacing. The class names need the user's yes.
- Requests for a tool's owner: closed `Token` lists for every field (a regex checks shape, not
  membership), plus `code`, `failure_scope` and `amoo_commit`. A failed extension
  step's `failure_kind` is closed too (`ExtensionFailureKind`).
- Exit 0 when triage ran, like `coverage`.

The request renderer isn't built either.
