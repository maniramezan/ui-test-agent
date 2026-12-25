# ui-test-agent plugin

Skills that turn a UI test case for an iOS or Android app into an [amoo](https://github.com/ArjangConsulting/amoo-ai)
flow that passes repeatedly and the XCUITest or Compose/Espresso test generated from it. The app runs against its
real backend or a [moqserver](https://github.com/ArjangConsulting/moqserver) mock server, on simulators or
emulators on your Mac.

Source, issues and full instructions: <https://github.com/maniramezan/ui-test-agent>

## Install the plugin

Claude Code:

```
/plugin marketplace add maniramezan/ui-test-agent
/plugin install ui-test-agent@ui-test-agent
```

Codex:

```
codex plugin marketplace add maniramezan/ui-test-agent
codex plugin add ui-test-agent@ui-test-agent
```

Start a new session afterwards.

Upgrade: in Claude Code, `/plugin marketplace update ui-test-agent`, then uninstall and install again
(`claude plugin update` does nothing until the plugin's version changes). In Codex, `codex plugin marketplace
upgrade ui-test-agent`, then the `codex plugin add` line again.

Uninstall: `/plugin uninstall ui-test-agent@ui-test-agent`, or
`codex plugin remove ui-test-agent@ui-test-agent`.

## What it contains

| Skill | Use it to |
| --- | --- |
| `onboarding-an-app` | Prepare an app's repo once, before its first flow: the per-app config, launch keys, ids and the UI test target |
| `writing-ui-tests` | Turn one case into a flow, check and repeat it, generate the test, and report the result as JSON when a caller asks |
| `mocking-with-moqserver` | Build and shape a mock bundle, and check what the app sent |

In Claude Code the plugin also adds the `ui-test-agent` subagent, which runs one case with `writing-ui-tests` and
returns only the JSON report. Codex gets the skills alone.

## What it doesn't install

Installing the plugin adds no command-line tools. The skills run these, which you install separately:

| Tool | Needed for | How to get it today |
| --- | --- | --- |
| `uita`, `amoo-ext-moq`, `amoo-ext-auth` | Checking and repeating flows; `moq.*` steps; `auth.*` steps | Build from the source repo. There is no release or Homebrew formula yet |
| `amoo` | Every flow | Build from source: the skills need amoo `752e412` or later, and the Homebrew release, 0.6.0, is older |
| `moqserver`, `moq-author` | Mocked cases only | Build from source; moqserver has no release yet |

One script builds all of them from pinned commits. It needs Swift 6.4.4 or later and macOS 27, both for moqserver:

```bash
git clone https://github.com/maniramezan/ui-test-agent.git
cd ui-test-agent
bash scripts/build-tools.sh <new-directory>
```

Run the two `export` lines it prints in the shell that starts your agent, and keep both directories in place.
To use existing builds, see the
[repo's README](https://github.com/maniramezan/ui-test-agent#check-the-tools-without-a-device).

You also need Xcode for iOS or the Android SDK for Android, and Python 3 to validate reports.

## License

MIT
