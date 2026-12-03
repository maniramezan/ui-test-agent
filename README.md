# ui-test-agent

A UI test agent for iOS and Android apps, built on [amoo](https://github.com/maniramezan/mobile-testing) and [moqserver](https://github.com/maniramezan/moqserver). See [AGENTS.md](AGENTS.md) for the plan and how the repos split the work.

## What you need

| For | Tool | Get it |
| --- | --- | --- |
| Every flow | amoo | `brew install arjangconsulting/tap/amoo` |
| `moq.*` steps | moqserver, and `moq-author` to build a mock bundle | Release archives; see moqserver's README, "Install And Update" |
| `auth.*` steps with the `firebase-emulator` provider only | Firebase Auth emulator, part of the Firebase CLI (needs Node.js) | `brew install firebase-cli` or `npm install -g firebase-tools`, then `firebase emulators:start --only auth --project <projectId>` |

moqserver and the Firebase Auth emulator are separate programs with separate jobs. The emulator is the identity
provider: it holds the test accounts and issues their tokens, and `auth.*` steps change those accounts through
its admin routes. moqserver is the app's mocked API: it only reads the token the app sends, to pick a response
by claim and to record who made each call. Neither talks to the other, and an app that doesn't sign in through
Firebase needs no emulator.

## Install the agent and skills

In Claude Code:

```
/plugin install ui-test-agent --marketplace maniramezan/ui-test-agent
```

This adds the `ui-test-agent` subagent and three skills: `writing-ui-tests`, `mocking-with-moqserver` and
`onboarding-an-app`. They drive the command-line tools this repo builds (`swift build`) and amoo.

## Status

Working on a public example, not yet released. What exists:

- `amoo-ext-moq`: lets `amoo flow` open an isolated moqserver session per run and drive it with `moq.*` steps (variants, marks, checks on what the app sent: headers, query, token claims).
- `amoo-ext-auth`: `auth.*` steps that disable, delete or revoke accounts and put them back at flow end, on a Firebase Auth emulator or through the app backend's own test routes. With test routes it can also give each run its own data set on the backend, so real-backend runs go in parallel.
- Both write the matching test code when amoo generates an XCUITest or a Compose/Espresso test from a flow.
- `uita`: checks flows without a device (`uita lint`), runs one many times across devices, grouping the failures (`uita repeat`), runs flows against an app launched with each of its planted faults to show which ones no flow catches (`uita faults`), and lists the mock variants no flow selects or checks (`uita coverage`).
- The plugin: the `ui-test-agent` subagent and three skills.
- `examples/`: a fictional tasks app for iOS and Android with its own backend, API spec and mock bundle, seven cases as flows, and the tests generated from all but one (`pull-to-refresh`, until amoo can generate its gesture).

Build the tools with `swift build`. [AGENTS.md](AGENTS.md) has the commands, what each piece does, and what's next.

## Telemetry

Off unless you turn it on with `uita telemetry on`. When on, `uita`, `amoo-ext-moq` and `amoo-ext-auth`
keep an anonymous record of each command or flow-extension call in a local file: the tool and version,
the command, how long it took, its exit status, counts, amoo's step and failure names, our own error
names, and the OS. Never a path, an app id, an endpoint, a host, a flow's contents or an id that follows
you. Records leave your machine only if you set `OTEL_EXPORTER_OTLP_ENDPOINT` to a collector of your
own. `uita telemetry show` prints every record; `uita telemetry delete` removes them.
`DO_NOT_TRACK=1` turns it all off.

When a tool fails in a way that looks like its own bug, it prints a link to a prefilled issue form
with the same fields. Nothing is sent unless you open it and submit it.

## License

MIT. See [LICENSE](LICENSE).
