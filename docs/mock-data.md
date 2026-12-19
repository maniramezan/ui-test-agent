# Mock data

Where a moqserver bundle comes from. The tools are moqserver's `moq-author` and the on-device network recorder;
this repo adds no code for it.

Restated in: the `mocking-with-moqserver` skill ("Getting a bundle") and the `onboarding-an-app` skill ("What
the app must do", 4). Change them in the same commit.

## Two paths

- Synthesize from the app's code or an OpenAPI spec with `moq-author`.
- Record real traffic on the device with [mobile-network-recorder](https://github.com/ArjangConsulting/mobile-network-recorder)
  (its `ios` and `android` submodules are the platform libraries), export a HAR, and import it with
  `moq-author import har`.

moqserver has no record or pass-through (proxy) mode, by the user's decision, and this repo doesn't propose
one. Recording belongs in the app, where it sees exactly what the app sends; moqserver stays "not a recorder".

From the repository root, run `python3 scripts/check-mock-data.py` with both tools on PATH.
It creates disposable bundles from a synthetic HAR and endpoint and variant upserts, validates
each strictly, then checks the JSON served on loopback. Device capture is a separate check.

## Recording

The loop runs without app-specific export code:

1. Launch with `APITRACE_HAR_FILE=1` (in `device_launch_app`'s `environment`). On Android the app
   also calls `APITraceHarFile.enableFromLaunchIntent(application)` once at startup. The recorder rewrites
   `apitrace.har` after each exchange. The app must turn on body capture (`captureRequestBodies` and
   `captureResponseBodies` in the recorder's `install`): it is off by default, and an entry without its
   body is refused by the import as "incomplete or failed capture". Both example apps capture, bodies
   included, only when launched with the key (`1`, `true` or `yes`, as the recorder reads it), so every
   other run sends what it would without the recorder. The iOS example links the debug recorder in
   every configuration; the Android one takes the no-op artifact for release builds.
2. Run the scenario, then pull the file with amoo's `device_pull_app_file`:
   iOS `{"app_id": "com.example.app", "path": "tmp/apitrace.har", "timeout_ms": "5000"}`;
   Android `{"app_id": "com.example.app", "container": "external", "path": "cache/apitrace.har",
   "timeout_ms": "5000"}`. It lands in the flow's `--output-dir`.
3. `moq-author import har --project <bundle> --har-path <output-dir>/apitrace.har --infer-header-rules`,
   then review the bundle diff before committing it in the app's repo. Import into a new bundle
   (`moq-author project create`) to see what a recording holds: into an existing one it adds only
   endpoints the bundle lacks.

What the review changes: the recording has no `Cookie` header, because the HTTP stack adds it below the
recorder, so no cookie rule is inferred; `X-Test-Session` is inferred as required when the run used a backend
test session (drop it); and variants are named `success`, `success 2`, for renaming. The import redacts
credentials (moqserver's `docs/AUTHORING_CLI.md`); review the diff anyway. Works on both example apps with
recorder 1.6.0.
