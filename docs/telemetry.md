# Telemetry and feedback

`TelemetryKit` (`Sources/TelemetryKit`), used by all three tools. Anonymous, opt-in, about our tools only; it
exists so we can see which commands, steps and failures matter and fix our own defects.

Restated in: README.md ("Telemetry"). Change it in the same commit.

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
  amoo's tools, the failure kinds of amoo, the extensions and uita itself (a run no step explains), and the
  extensions' steps are `Token`s from closed lists, anything else `_OTHER`. Resource: `service.name`, `service.version` (`ToolInfo.version`, `0.1.0`),
  `os.type`, `os.version`, `host.arch`. No install or user id. Leak tests plant a marker in every
  other input (paths, ids, vars, step names and arguments, configs, server bodies, the verb) and
  check the record and the feedback link.
- Every error case of ours is `TelemetryClassified`: an exhaustive switch gives its name and its
  class: `tool` (our defect), `environment`, `usage`, or `verdict` for a failed check or run. File
  and system errors are `environment`; empty stdin is `usage`. Only `tool` (an unreadable request
  or tool output, a malformed server answer, an error that isn't ours) prints a feedback link, and
  its sentence allows that a malformed answer may come from the wrong server on the port: `uita` to stderr,
  the extensions in the reply's `message` and on stderr.
  The link opens `.github/ISSUE_TEMPLATE/tool-failure.yml` (labels `bug`, `tool-failure`) with a
  `diagnostics` field holding the tool, version, command, error name, OS and CPU type, plus the step tool
  and the extension protocol's version when there are any, and a
  required `what-happened` the person writes. Nothing is sent until they submit it.
- `uita repeat` and `uita faults` add one `uita.run.failure` event per distinct tool, failure kind and reason
  among the failed runs: `uita.flow.step.tool`, `uita.flow.failure_kind`, `uita.flow.failure_reason` (a
  `FailureReason`; left out when the failure has none) and `uita.count`.
- When amoo or an extension adds a tool or failure kind, or uita a kind of its own for a run, add it to `Token`'s lists; until then it is `_OTHER`.
  `amoo capabilities` lists amoo's own kinds under `failure_kinds` (from `54ee0ef`).
- A run through amoo leaves one span per extension call (`step` carries `uita.step.tool`) and one for the
  uita command. `describe` spans come from `amoo flow check`, one per extension the flow uses (`uita lint`
  for every flow; `coverage`, `faults` and `repeat --expect-system-dialog` for a flow with a `call` step),
  and from `uita doctor`, one per extension it finds.
- A uita command ended by a signal leaves no span of its own.
