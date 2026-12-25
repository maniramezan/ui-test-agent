# The per-app config

A JSON file kept in the app's repo (`examples/moq.json` shows the format), read by both extensions, `uita lint`
and `uita doctor`. Code: `Sources/MoqBridge/AppConfig.swift`, `Sources/AuthBridge/AuthConfig.swift`, their
`+Schema.swift` files, `Sources/UitaKit/LintConfig.swift`, and `ConfigSchema` in `Sources/ExtensionKit`.

Restated in: the `onboarding-an-app` skill ("The per-app config"). Change it in the same commit.

## Sections

- `app`: a name for messages.
- `server`: port (1-65535), admin host, readiness path and timeout (above 0, at most 86400 seconds), admin auth
  by env var name.
- `platforms.<platform>`: `appHost`, `requireSession` and `launchEnvironment`, whose values may use
  `{{baseURL}}` (built from `appHost`, e.g. `10.0.2.2` on an Android emulator) and `{{sessionId}}`.
- `generatedTests`: who owns the session in generated tests ([amoo-ext-moq](moq-extension.md)).
- `auth`: the provider, its accounts or routes, and its own `generatedTests`: step templates, and who owns the
  tenant or session in generated tests ([amoo-ext-auth](auth-extension.md)).
- `lint`: `warningsAsErrors`, which makes `uita lint` report every warning about the flows that use
  this file as an error ([uita](uita.md), "lint").

`schemas/app-config.schema.json` describes every key. Add fields with the steps that use them.

## Rules

- Lint, flow execution and test generation use the same config lookup. For moq the order is
  `moq_config`, then `AMOO_EXT_MOQ_CONFIG`. For auth it is `auth_config`, then `moq_config`, then
  `AMOO_EXT_AUTH_CONFIG`. An environment fallback applies only to an active extension. Relative
  paths start at the working directory.
- A host (`server.adminHost`, `appHost`) is a hostname, an IPv4 address or an IPv6 address in brackets
  (`[::1]`), with no scheme, port or path. `auth.host` takes the same with an optional `:port`, and
  `auth.baseURL`'s port has the same range. These, and a port given by `--port`, `moq_port` or `MOQ_PORT`,
  are checked before any request, so a bad one never leaves a session behind.
- Unknown keys are refused when a config loads, at any depth: `amoo-ext-moq` checks the top level and its
  sections, `amoo-ext-auth` the top level and `auth`, and `uita lint` the whole file, `lint` included,
  so a misspelt key can't leave a default in force. Each
  type describes its keys in `ConfigSchema` (`ExtensionKit`) through an exhaustive switch over its
  `CodingKeys`, so a key without a description doesn't compile. `$schema` is allowed at the top.
- A file that can't be decoded is refused with the key's path and what is wrong with it. `amoo-ext-moq config
  check` reads the moq sections only, so it refuses a file without them and points to `uita doctor --config
  <file>`, which checks an auth-only config.
- `uita config schema` prints the JSON Schema those descriptions make; it is checked in as
  `schemas/app-config.schema.json`, and a test fails until the file is regenerated after a change. An app
  points `$schema` at it by commit
  (`https://raw.githubusercontent.com/maniramezan/ui-test-agent/<commit>/schemas/app-config.schema.json`)
  until releases are tagged. It covers keys and types; the extensions' own checks stay in Swift.
- Facts only the agent reads (lifecycle reasons, the product's account states, run commands, boundaries) stay
  as prose in the app's own AGENTS.md, and tool pins in the app's pin file: an app-profile file was proposed
  and declined, since most of it repeated amoo's context or this config and no tool would read the rest.
