# The plugin and its skills

The agent and lean skills, packaged as a plugin in `plugins/ui-test-agent/`. Discovery once; anything
repeatable becomes an amoo flow that runs on the CLI at no model cost.

Restated in: README.md ("Install the tools and the skills") and the plugin's own README. Change them in the same
commit.

## Packaging

- The plugin is `plugins/ui-test-agent/` (version `0.1.0`): one `skills/` folder, with a manifest per harness.
  Claude Code reads `.claude-plugin/plugin.json`, listed by `.claude-plugin/marketplace.json` at the repo root.
  Codex reads `plugin.json` at the plugin's root (a portable Agent Plugins 1.0.0 manifest, as amoo ships),
  listed by `.agents/plugins/marketplace.json`. Checked with Codex CLI 0.177.1 in an isolated `CODEX_HOME`: it
  reads the Codex marketplace and the portable manifest first (with neither, the Claude files), installs the
  plugin and lists the skills as `ui-test-agent:<skill>`. There is no Codex agent file: a `codex exec` prompt
  asks for the skill by name. Of the first eval's 16 pairs, 15 have passed through `codex exec`; Android
  `filter` on the real backend is pending. Other harnesses copy or link the skill folders.
- `claude plugin update` compares the manifest's version only, so until the version changes, an upgrade is a
  marketplace refresh, an uninstall and an install. Codex takes a marketplace upgrade and another `plugin add`.
- `plugins/ui-test-agent/README.md` is for someone who installs the plugin without this repo: what it adds, and
  that the tools it runs are installed separately. It links here by absolute URL only.
- `PluginManifestTests` keeps the manifests' name, description and version (`ToolInfo.version`) equal and both
  marketplaces pointing at the plugin, and each skill's frontmatter in the spec's form (one key per line,
  `description` and `compatibility` in double quotes with no escapes, so a strict YAML parser loads them)
  with every file it names present. Check the Claude files with
  `claude plugin validate --strict plugins/ui-test-agent` and `claude plugin validate --strict .`, and the
  skills with the spec's reference validator, `agentskills validate <skill folder>` (skills-ref, pinned by
  hash in `.github/skills-ref-requirements.txt`).

## The skills

The skills hold all of the agent's behaviour, so any harness that reads Agent Skills runs a case the same
way. A skill is installed without this repo, so it restates what a run needs and never links into `docs/`.

- `skills/writing-ui-tests`: case → flow → `uita lint` → `uita repeat` → `amoo generate` → run in parallel → list
  the hand edits a reviewer would ask for, by category. Its "Running a case for a caller" section applies when a
  caller hands over one case (the fields of `examples/cases/<case>.md`), an app repo, a platform, a backend, a
  device hint and an output directory: preflight (an amoo older than the minimum blocks the run with a request to
  upgrade it, and so does a real backend that doesn't answer at `auth.baseURL`), ask nothing (an app without its per-app config is `blocked`, onboarding first), use the moqserver
  on the config's port (serving its own only for a bundle it changed), write only flows, generated tests, the mock
  bundle, a git-ignored Xcode project regenerated from its spec and the output directory (never app source, amoo's
  test context or the per-app config), and end with only the JSON report. If a case requires an extension step
  before launch and `amoo generate test` refuses it there, keep the flow and report generation blocked.
  Use `uita lint --for-generation` before generation. Check accessibility expectations against
  the platform's supported assertions and inspect the emitted checks. Count a device only when
  its result names the generated test. Rebuild and install both Android APKs after generation.
  Select the emitted class by its declared package, if any. Keep per-device evidence in the output directory.
  Generate into a fresh directory and replace only the matching generated test on success.
  A caller run never commits or pushes. Interactive sessions commit only on explicit request.
  - `references/report.md` is that report (schema 3): `versions` (amoo's commit from `amoo doctor --json`), the
    flow, bundle changes, lint and repeat counts, the reasons of failed
    repeat runs, one `generated_test` with its device result and `hand_edits`
    (counts by category and one item per edit: flow step, the code as amoo wrote it, what a reviewer would
    write, and whether it is fixed in amoo, the test context or the per-app config), findings, and the passed,
    failed and blocked rules. `assets/report.schema.json` is the same contract as a JSON Schema in the subset
    strict structured outputs take (every key required, `null` where it doesn't apply), so `codex exec
    --output-schema` can enforce it. The skill's `scripts/validate_report.py` also checks the
    verdict, counts, hand edits and evidence levels with Python 3's standard library. Give it
    `--require-summaries` and supply `--lint` and `--repeat` with the respective JSON outputs when available.
    It compares the summaries for the reported flow and checks each numbered repeat outcome against its
    exit status and the total, and the failure reasons against the outcomes. A pass
    requires an answered dialog when the summary requests one.
    Without `--require-summaries`, missing summaries are allowed for standalone
    consistency checks. Use `--require-native` for caller runs. The validator's
    `scripts/native_results.py` checks one generated class against the requested devices using
    xcresulttool test nodes or raw Android instrumentation logs. An Android test whose process crashes
    before it finishes counts as failed. Duplicate devices, reused log files and incomplete passing
    evidence are refused. The caller supplies the serial for each Android log
    and checks that artifacts came from the current build.
    A caller reloads or restarts its moqserver when `bundle_changes` isn't empty, since the generated test
    falls back to the config's port.
    A run that is cut off returns no report, which is no verdict: the caller reviews the diff, releases what the
    run left (runtimes, a moqserver) and runs the case again with a new output directory.
    An `amoo` item plus `versions` is a complete codegen report. Whoever forwards it makes
    the generic copy. `references/reporting-a-tool-gap.md` is the item format for a gap
    sent on to a tool's owner, with evidence levels and retractions.
- `skills/mocking-with-moqserver`: a bundle from a spec, a recording or code, variants, and the `moq.*`
  checks.
- `skills/onboarding-an-app`: what an app and its repo need before the first flow, the questions only a
  person can settle (asked after reading the code, each answer kept in the one file its reader uses), and the
  platform facts a harness must state (XCUITest out of process, Android instrumentation inside it).
- `agents/ui-test-agent.md` is the Claude Code subagent: a thin wrapper that loads `writing-ui-tests`,
  follows its caller section and outputs only the report. The one Claude-only rule, delegating a screen
  the code doesn't explain to amoo's own agent, when available, on a cheap model, lives there, not in the skills.
- Keep the skills to what a run needs and what was verified on the example.

## The eval

List supported combinations with `python3 scripts/prepare-eval.py`. The list comes from the case
files and includes additions beyond the original comparison set. Select one combination per
invocation and use a fresh directory for each harness. Preparation starts no agent or device.

```bash
python3 scripts/prepare-eval.py --case filter --platform ios --backend moq \
  --device <first> --device <second> --output <new-directory>
```

The script stages the input files in a fresh Git index so `git diff` shows changes to the bundle.
Use only the prepared `app` as the working directory. Start the local servers separately.
For Codex, install the plugin first and use an absolute path for the writing skill.

```bash
codex exec --ephemeral --json --output-schema "$skill/assets/report.schema.json" \
  --output-last-message ../report.json "$(cat ../prompt.txt)" > ../events.jsonl
```

Use a harness environment with the device, build and loopback permissions the skill needs.
Validate the report and evidence independently before scoring. Record unavailable cost as
unknown. Each case, platform and backend runs as a headless session in a scratch copy of `examples/` with every flow
and generated test removed, with the tools on `PATH`:
`claude -p "<case fields>" --plugin-dir plugins/ui-test-agent --agent ui-test-agent:ui-test-agent
--model <model> --permission-mode auto --max-budget-usd 10 --output-format stream-json --verbose`, with
`CLAUDE_CODE_SUBAGENT_MODEL` set to the same model. Measure pass rate, cost, turns and wall time per run, and
run `uita faults` on the flows the agent wrote. A comparison with doing the cases by hand hasn't run.
