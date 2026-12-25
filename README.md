# ui-test-agent

A UI test agent for iOS and Android apps, built on [amoo](https://github.com/ArjangConsulting/amoo-ai) and [moqserver](https://github.com/ArjangConsulting/moqserver). See [AGENTS.md](AGENTS.md) for what each piece does and how the repos split the work.

## What you need

| For | Tool | Get it |
| --- | --- | --- |
| Every flow | amoo | `brew install arjangconsulting/tap/amoo` gives 0.6.0. The example's flows, generated tests and the skills need amoo `752e412` or later, so until the next release, build amoo from source |
| `moq.*` steps | moqserver, and `moq-author` to build a mock bundle | moqserver has no release yet: `make build` in its repo leaves `moqserver` and `moq-author` in `server/.build/debug/` |
| `auth.*` steps with the `firebase-emulator` provider only | Firebase Auth emulator, part of the Firebase CLI (needs Node.js) | `brew install firebase-cli` or `npm install -g firebase-tools`, then `firebase emulators:start --only auth --project <projectId>` |

moqserver and the Firebase Auth emulator are separate programs with separate jobs. The emulator is the identity
provider: it holds the test accounts and issues their tokens, and `auth.*` steps change those accounts through
its admin routes. moqserver is the app's mocked API: it only reads the token the app sends, to pick a response
by claim and to record who made each call. Neither talks to the other, and an app that doesn't sign in through
Firebase needs no emulator.

## Check the tools without a device

Building this package alone needs macOS 15 or later and Swift 6.2 or later. The script below also
builds the pinned moqserver, whose server package needs Swift 6.4.4 or later and targets macOS 27; the
script checks the Swift version before it clones anything. The checks also use Python 3.

For a clean source setup, run the following from this checkout with a new destination directory.
The script clones amoo and moqserver at pinned commits, builds their CLIs and this checkout, and
lints the example. Run the two exports printed at the end in the shell that starts the agent.
Keep the source directories in place.

```bash
bash scripts/build-tools.sh <new-directory>
```

For existing builds, set
`AMOO_BIN` and `MOQ_BIN` to the absolute directories containing the source builds.
Start the agent from a shell with the same exports so it finds the same executables.

```bash
swift build
export AMOO_EXTENSION_PATH="$PWD/.build/debug"
export PATH="$AMOO_EXTENSION_PATH:${AMOO_BIN:?Set AMOO_BIN}:${MOQ_BIN:?Set MOQ_BIN}:$PATH"
amoo --version
uita --version
amoo-ext-moq config check --config examples/moq.json
(cd examples && uita lint flows/*/*.amoo.json --for-generation --bundle mocks/example.moqproj)
```

Expect amoo 0.6.1 or later, or a source build of main at least `0.6.0+103`, and no lint errors.
Before the first device run with a new amoo build, run `amoo companion build --platform ios` (or `android`);
`scripts/build-tools.sh` does not build it. This checks flow inputs and extension discovery. For the live servers and device runs,
follow [the example](docs/example.md).

## Install the tools and the skills

These are two separate steps: installing the plugin adds the skills, not the command-line tools they run.

### 1. The tools

Build them from source with `scripts/build-tools.sh`, or point at existing builds, as in
[the section above](#check-the-tools-without-a-device), and start the agent from a shell with those exports.

### 2. The skills

Three [Agent Skills](https://agentskills.io) hold the agent's behaviour: `writing-ui-tests`, `mocking-with-moqserver` and
`onboarding-an-app`, in `plugins/ui-test-agent/skills/`. Every harness reads the same folder.

Claude Code, which also gets the `ui-test-agent` subagent:

```
/plugin marketplace add maniramezan/ui-test-agent
/plugin install ui-test-agent@ui-test-agent
```

Codex:

```
codex plugin marketplace add maniramezan/ui-test-agent
codex plugin add ui-test-agent@ui-test-agent
```

Start a new session afterwards. In `codex exec`, ask for the skill by name in the prompt
(`ui-test-agent:writing-ui-tests`).

To upgrade in Claude Code, refresh the marketplace, then uninstall and install again: `claude plugin update` does
nothing until the plugin's version changes.

```
/plugin marketplace update ui-test-agent
/plugin uninstall ui-test-agent@ui-test-agent
/plugin install ui-test-agent@ui-test-agent
```

In Codex, `codex plugin marketplace upgrade ui-test-agent`, then the `codex plugin add` line again. Upgrade
the tools with the skills: `git pull` in this checkout, then build them again as you did.

To uninstall, `/plugin uninstall ui-test-agent@ui-test-agent` and `/plugin marketplace remove ui-test-agent`,
or `codex plugin remove ui-test-agent@ui-test-agent` and `codex plugin marketplace remove ui-test-agent`. The
tools are only the directories you built.

Any other harness that reads Agent Skills: copy or link each folder under `plugins/ui-test-agent/skills/` into
the harness's skills folder.

To run one case unattended and get a JSON report back, hand `writing-ui-tests` the case's fields, as its
"Running a case for a caller" section lists them. The Claude Code subagent follows the same steps.
Before accepting the result, check the named test's result on each device and run the skill's
report validator with Python 3, from the app's repo, where the flow paths in the report and in uita's
output resolve. Supply each summary option for which the command produced JSON.

```bash
python3 <ui-test-agent>/plugins/ui-test-agent/skills/writing-ui-tests/scripts/validate_report.py <report> --require-summaries --require-native \
  --lint <lint-json> --repeat <repeat-json> --device <a> --device <b> --ios-results <tests-json>
```

Use the JSON from `xcrun xcresulttool get test-results tests --path <bundle>`. On Android replace
`--ios-results <tests-json>` with `--android-result <a>=<log-a> --android-result <b>=<log-b>`
using separate `adb -s <serial> shell am instrument -w -r` logs. Supply all requested device IDs.
Omit device and result arguments when no native test ran. The caller must associate logs with
the right serial and build.

With `--require-summaries`, each reported lint or repeat count needs its full JSON output.
The validator reconciles individual repeat outcomes with exit statuses and totals.
It checks `--expect-system-dialog` when recorded in the summary. Check native device results
and command exit codes separately, especially with older summaries.
Exit 0 means the report is consistent. Read its `status` for the test verdict.

A run that is cut off (a timeout, a budget, a closed session) returns no JSON, or JSON that doesn't parse.
That is no verdict: don't count it as passed, failed or blocked. Its output directory keeps the lint,
repeat and test output it got to; review the app repo's diff, since the flow or test may be half done.
Then run `amoo env list`, stop each runtime the run left with `amoo env down --runtime-id <id>`, stop a
moqserver it started, and run the case again with a new output directory.

## Status

Working on a public example, not yet released: a release workflow exists, but nothing has been tagged. What exists:

- `amoo-ext-moq`: lets `amoo flow` open an isolated moqserver session per run and drive it with `moq.*` steps (variants, marks, checks on what the app sent: headers, query, token claims).
- `amoo-ext-auth`: `auth.*` steps that disable, delete or revoke accounts and put them back at flow end, on a Firebase Auth emulator or through the app backend's own test routes. It can also give each run a user pool of its own, a tenant on the emulator or a data set on the backend, so real-backend runs go in parallel.
- Both write the matching test code when amoo generates an XCUITest or a Compose/Espresso test from a flow.
- `uita`: checks flows without a device (`uita lint`, with `--for-generation` to check launch order before code generation), runs one many times across devices, grouping the failures (`uita repeat`), runs flows against an app launched with each of its planted faults to show which ones no flow catches (`uita faults`), lists the mock variants no flow selects or checks (`uita coverage`), and checks that the tools and servers a run needs are there and new enough (`uita doctor`).
- The plugin: three skills any Agent Skills harness can load, packaged for Claude Code (with a subagent) and Codex.
- `examples/`: a fictional tasks app for iOS and Android with its own backend, API spec and mock bundle, seven cases as flows, and the tests generated from them.

The Swift package's `MoqBridge` library product carries no compatibility guarantee; the supported interface is the
`amoo-ext-moq` command.

Build the tools with `swift build`. [AGENTS.md](AGENTS.md) has the commands, what each piece does, and what's next;
[docs/](docs) has each piece's spec.

## Telemetry

Off unless you turn it on with `uita telemetry on`. When on, `uita`, `amoo-ext-moq` and `amoo-ext-auth`
keep an anonymous record of each command or flow-extension call in a local file: the tool and version,
the command, how long it took, its exit status, counts, step tools, failure kinds and reasons, our own
error names, and the OS and CPU type. Never a path, an app id, an endpoint, a host, a flow's contents or an
id that follows you. Records leave your machine only if you set `OTEL_EXPORTER_OTLP_ENDPOINT` to a collector of your
own. `uita telemetry status` says whether it is on and why, `uita telemetry off` turns it off, `uita telemetry
show` prints every record and `uita telemetry delete` removes them.
`DO_NOT_TRACK=1` turns it all off.

When a tool fails in a way that looks like its own bug, it prints a link to a prefilled issue form
with the tool and version, the command, the error and step names, the extension protocol's version, and the OS
and CPU type. Nothing is sent unless you open it and submit it.

## License

MIT. See [LICENSE](LICENSE).
