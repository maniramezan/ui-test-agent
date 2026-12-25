import ArgumentParser
import Foundation
import TelemetryKit
import UitaKit

@main
struct Uita: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uita",
        abstract: "Checks, repeats and fault-tests amoo flows, with or without a mock server, and measures their mock coverage.",
        version: ToolInfo.version,
        subcommands: [Lint.self, Repeat.self, Faults.self, Coverage.self, Doctor.self, ConfigCommand.self, TelemetryCommand.self]
    )

    /// Runs one command and keeps its telemetry record, when the user turned telemetry on. A
    /// failure that looks like uita's own defect also prints a feedback link to stderr. A signal
    /// cancels `body`, which must then print no result, and ends uita with no record.
    static func recorded(
        _ command: Name, _ body: @escaping @Sendable (inout Span) async throws -> Void
    ) async throws {
        let (span, failure) = await Interruption.run { await attempt(command, body) }
        if let feedback = FeedbackLink.message(for: span) {
            FileHandle.standardError.write(Data((feedback + "\n").utf8))
        }
        let telemetry = Telemetry()
        telemetry.record(span)
        await telemetry.export()
        if let failure {
            throw failure
        }
    }

    private static func attempt(
        _ command: Name, _ body: @Sendable (inout Span) async throws -> Void
    ) async -> (span: Span, failure: (any Error)?) {
        var span = Span(service: .uita, command: command, start: Date())
        var failure: (any Error)?
        do {
            try await body(&span)
            span.exitCode = 0
        } catch let exit as ExitCode {
            span.exitCode = Int(exit.rawValue)
            if exit != .success {
                span.failureClass = .verdict
            }
            failure = exit
        } catch let validation as ValidationError {
            span.exitCode = Int(ExitCode.validationFailure.rawValue)
            span.failureClass = .usage
            span.errorType = Name("ValidationError")
            failure = validation
        } catch {
            span.fail(with: error)
            span.exitCode = 1
            failure = error
        }
        span.end = Date()
        return (span, failure)
    }

    /// The flows, and the arguments after `--`. ArgumentParser takes no second positional array, so
    /// everything after `--` arrives at the end of `positionals`; the command line says how many of
    /// them those are.
    static func split(_ positionals: [String], commandLine: [String]) -> (flows: [String], amoo: [String]) {
        guard let terminator = commandLine.firstIndex(of: "--") else {
            return (positionals, [])
        }
        let passthrough = Array(commandLine[commandLine.index(after: terminator)...])
        guard passthrough.count <= positionals.count, Array(positionals.suffix(passthrough.count)) == passthrough else {
            return (positionals, [])
        }
        return (Array(positionals.dropLast(passthrough.count)), passthrough)
    }

    struct Lint: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "lint",
            abstract: "Check flows, without a device, for mistakes that make runs pass wrongly or flake.",
            discussion: """
                Run it from the directory amoo runs in, so relative config paths resolve the same way. \
                Each flow is also checked with `amoo flow check`; arguments after -- go to every such \
                call, e.g. -- --var name=value for a variable given only at run time. Exits 1 when \
                any flow has an error; warnings alone exit 0, unless --warnings-as-errors is given or \
                a config file the flow uses sets "lint": {"warningsAsErrors": true}.
                """
        )

        @Argument(help: "Flow files (*.amoo.json), then -- and arguments for every amoo flow check call.")
        var flows: [String]

        @Option(name: .long, help: "A .moqproj bundle: check every endpoint key the flows name against it.")
        var bundle: String?

        @Option(name: .long, help: "The moq-author command that reads the bundle.")
        var moqAuthor = "moq-author"

        @Option(name: .long, help: "The amoo command that checks each flow against amoo's own rules (amoo flow check).")
        var amoo = "amoo"

        @Flag(name: .long, help: "Check a flow before generating a test from it: also refuse a flow with no launch, an extension step before the launch that this amoo's generated test would move after it, moq.mark names that clash in the generated test, and a call this amoo can't expand; and warn about request checks that count from before an Android relaunch.")
        var forGeneration = false

        @Flag(name: .long, help: "Report every warning as an error, so it fails lint.")
        var warningsAsErrors = false

        @Flag(name: .long, help: "Print the findings as JSON.")
        var json = false

        func run() async throws {
            try await Uita.recorded(Name("lint")) { span in try await lint(into: &span) }
        }

        /// `path` without its `.` segments and `name/..` pairs, read as text, so a link in it stays a
        /// link: an install's directory keeps the name an upgrade doesn't change.
        static func withoutDotSegments(_ path: String) -> String {
            var parts: [Substring] = []
            for part in path.split(separator: "/") {
                switch part {
                case ".":
                    continue
                case "..":
                    _ = parts.popLast()
                default:
                    parts.append(part)
                }
            }
            return "/" + parts.joined(separator: "/")
        }

        private func lint(into span: inout Span) async throws {
            var endpoints: Set<String>?
            if let bundle {
                endpoints = try await BundleEndpoints(moqAuthor: moqAuthor).keys(ofBundleAt: bundle)
            }
            let (flows, amooArguments) = Uita.split(flows, commandLine: CommandLine.arguments)
            let codegen = forGeneration ? await AmooCapabilities(amoo: amoo).codegen() : AmooCapabilities.Codegen()
            let linter = FlowLinter(
                endpoints: endpoints, forGeneration: forGeneration, preLaunchStepsSupported: codegen.preLaunchSteps,
                memberDedupe: codegen.memberDedupe, warningsAsErrors: warningsAsErrors,
                environment: ProcessInfo.processInfo.environment)
            var loaded: [String: Flow] = [:]
            for path in flows {
                loaded[path] = try Flow.load(from: URL(filePath: path)).overriding(with: amooArguments)
            }
            let check = AmooFlowCheck(amoo: amoo)
            let checked = try await withThrowingTaskGroup(of: (String, AmooFlowCheck.Result).self) { group in
                for path in Set(flows) {
                    group.addTask { (path, try await check.check(flowAt: path, extraArguments: amooArguments)) }
                }
                var checked: [String: AmooFlowCheck.Result] = [:]
                for try await (path, result) in group {
                    checked[path] = result
                }
                return checked
            }
            var byFlow: [String: [Finding]] = [:]
            for (path, flow) in loaded {
                if var result = checked[path] {
                    // amoo masks --var values wherever their text appears in the steps it prints, so
                    // a flow with calls is expanded again without them.
                    if !flow.callSteps.isEmpty, !amooArguments.isEmpty {
                        result = result.withExpansion(of: try await check.check(flowAt: path))
                    }
                    byFlow[path] = await linter.findings(for: flow, at: path, amoo: result)
                }
            }
            try Task.checkCancellation()
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(byFlow), as: UTF8.self))
            } else {
                for path in flows {
                    let findings = byFlow[path] ?? []
                    print(findings.isEmpty ? "\(path): ok" : "\(path):")
                    for finding in findings {
                        let place = finding.step.map { "step \($0)" } ?? "flow"
                        print("  \(finding.severity.rawValue) [\(finding.rule)] \(place): \(finding.message)")
                    }
                }
            }
            let executable = Bundle.main.executableURL.map { URL(filePath: Self.withoutDotSegments($0.path)) }
            let uitaDirectories = [executable, executable?.resolvingSymlinksInPath()].compactMap { $0?.deletingLastPathComponent() }
            if let hint = AmooFlowCheck.extensionHint(
                missing: checked.values.map(\.unavailableExtensions), uitaDirectories: uitaDirectories,
                environment: ProcessInfo.processInfo.environment)
            {
                FileHandle.standardError.write(Data((hint + "\n").utf8))
            }
            UitaSpans.lint(flows: flows.count, findings: byFlow.values.flatMap { $0 }, into: &span)
            if byFlow.values.contains(where: { $0.contains { $0.severity == .error } }) {
                throw ExitCode.failure
            }
        }
    }

    struct Repeat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "repeat",
            abstract: "Run a flow many times and group the failures by step, tool and failure kind.",
            discussion: """
                Give --runs, or --failure-rate to have the count worked out: the runs needed to see, \
                with 95% confidence, a flow that fails that often (0.2 → 14, 0.1 → 29), never fewer \
                than 10. With several --runtime-id values the runs are spread over those amoo \
                runtimes in parallel. Arguments after -- go to every `amoo flow` call. A run passes \
                when amoo exits 0 and its report.json says so. Exits 1 unless every run passed. With --expect-system-dialog it also exits 1 unless amoo \
                answered a system dialog in at least one run. An invalid option exits 64.
                """
        )

        @Argument(help: "The flow file (*.amoo.json).")
        var flow: String

        @Option(name: .long, help: "How many times to run the flow (1 to 10000, default 10).")
        var runs: Int?

        @Option(name: .long, help: "The failure rate to be able to see, between 0 and 1.")
        var failureRate: Double?

        @Option(name: .long, help: "An amoo runtime to run on (amoo env up). Repeat it to run in parallel.")
        var runtimeId: [String] = []

        @Option(name: .long, help: "Where each run's report goes, as run-001, run-002, …")
        var outputDir: String

        @Option(name: .long, help: "How many seconds one amoo flow call may take before uita stops it; 0 for no limit.")
        var runTimeout = Int(RunTimeout.standard.components.seconds)

        @Option(name: .long, help: "The amoo command.")
        var amoo = "amoo"

        @Flag(name: .long, help: "Print the summary as JSON.")
        var json = false

        @Flag(name: .long, help: "Fail unless amoo answered a system dialog in at least one run.")
        var expectSystemDialog = false

        @Argument(parsing: .postTerminator, help: "Arguments for every amoo flow call, after --.")
        var amooArguments: [String] = []

        func run() async throws {
            try await Uita.recorded(Name("repeat")) { span in try await repeatFlow(into: &span) }
        }

        private func repeatFlow(into span: inout Span) async throws {
            if runs != nil && failureRate != nil {
                throw ValidationError("Choose either --runs or --failure-rate")
            }
            if let failureRate, !(failureRate > 0 && failureRate < 1) {
                throw ValidationError("--failure-rate must be between 0 and 1")
            }
            let count = runs ?? failureRate.map(RunCount.needed(failureRate:)) ?? RunCount.minimum
            if failureRate != nil && count > RunCount.maximum {
                throw ValidationError("--failure-rate would require more than \(RunCount.maximum) runs")
            }
            let summary: RepeatSummary
            do {
                summary = try await RepeatRunner(amoo: amoo).run(
                    flow: flow, runs: count, runtimes: runtimeId, outputDirectory: URL(filePath: outputDir),
                    extraArguments: amooArguments, expectSystemDialog: expectSystemDialog,
                    runTimeout: .seconds(runTimeout))
            } catch UitaError.invalidOption(let name, let reason) {
                throw ValidationError("--\(name): \(reason)")
            }
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(summary), as: UTF8.self))
            } else {
                print(summary.text)
            }
            UitaSpans.repeated(summary, runtimes: runtimeId.count, into: &span)
            let unmet = summary.expectSystemDialog == true ? summary.noSystemDialogMessage : nil
            if let unmet {
                FileHandle.standardError.write(Data((unmet + "\n").utf8))
            }
            if summary.passed != summary.runs || unmet != nil {
                throw ExitCode.failure
            }
        }
    }

    struct Faults: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "faults",
            abstract: "Run flows against an app launched with each fault, and list the faults no flow caught.",
            discussion: """
                Every flow runs once with no fault first; a flow that fails there is left out. Then \
                every remaining flow runs once per --fault, with the fault's name in the flow \
                variable --fault-var, which each flow must put in its app's launch environment. \
                Give flows of one platform. With several --runtime-id values the runs are spread \
                over those amoo runtimes in parallel. Arguments after -- go to every `amoo flow` \
                call. A fault survives when every flow passed with it; a fault name the app doesn't \
                know survives too, so check the spelling of a survivor. A fault is inconclusive \
                when a run didn't pass but nothing in the app was seen to fail: a failed \
                precondition or setup step, a device or server problem, a system dialog. Exits 1 unless every flow \
                passed with no fault and every fault was caught; a usage mistake exits 64.
                """
        )

        @Argument(help: "Flow files (*.amoo.json), all for one platform, then -- and arguments for every amoo flow call.")
        var flows: [String]

        @Option(name: .long, help: "A fault the app can be launched with. Repeat it for each fault.")
        var fault: [String] = []

        @Option(name: .long, help: "The flow variable that carries the fault's name.")
        var faultVar = FaultRunner.defaultVariable

        @Option(name: .long, help: "An amoo runtime to run on (amoo env up). Repeat it to run in parallel.")
        var runtimeId: [String] = []

        @Option(name: .long, help: "Where the runs go: baseline/<flow> and faults/<fault>/<flow>.")
        var outputDir: String

        @Option(name: .long, help: "How many seconds one amoo flow call may take before uita stops it; 0 for no limit.")
        var runTimeout = Int(RunTimeout.standard.components.seconds)

        @Option(name: .long, help: "The amoo command.")
        var amoo = "amoo"

        @Flag(name: .long, help: "Print the summary as JSON.")
        var json = false

        func run() async throws {
            try await Uita.recorded(Name("faults")) { span in try await measure(into: &span) }
        }

        private func measure(into span: inout Span) async throws {
            let (flows, amooArguments) = Uita.split(flows, commandLine: CommandLine.arguments)
            let summary: FaultSummary
            do {
                summary = try await FaultRunner(amoo: amoo).run(
                    flows: flows, faults: fault, variable: faultVar, runtimes: runtimeId,
                    outputDirectory: URL(filePath: outputDir), extraArguments: amooArguments,
                    runTimeout: .seconds(runTimeout))
            } catch UitaError.invalidOption(let name, let reason) {
                throw ValidationError("--\(name): \(reason)")
            }
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(summary), as: UTF8.self))
            } else {
                print(summary.text)
            }
            UitaSpans.faults(summary, runtimes: runtimeId.count, into: &span)
            if !summary.allCaught {
                throw ExitCode.failure
            }
        }
    }

    struct TelemetryCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "telemetry",
            abstract: "See, turn on or off, and delete uita's anonymous usage records.",
            discussion: """
                Off until you turn it on. When on, uita, amoo-ext-moq and amoo-ext-auth keep one \
                record per command or flow-extension call in a local file: the tool, its version, \
                the command, how long it took, its exit status, counts, amoo's step tool and \
                failure kind names, a missing moqserver capability, our own error case names, and \
                the OS and CPU type. Never a path, an app or bundle id, an endpoint, a host, a \
                flow variable, a step's or fault's name, a message, or an id that follows you. \
                Records leave the machine only when OTEL_EXPORTER_OTLP_ENDPOINT (or \
                OTEL_EXPORTER_OTLP_TRACES_ENDPOINT) names a collector, as OTLP/HTTP JSON. \
                OTEL_SDK_DISABLED=true or DO_NOT_TRACK=1 turn everything off. UITA_TELEMETRY, \
                when set, wins over the consent file: 1 (or true, on, yes) turns it on, for CI; \
                any other value turns it off.
                """,
            subcommands: [Status.self, On.self, Off.self, Show.self, Delete.self, Export.self]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Whether telemetry is on, why, and what is stored.")

            @Flag(name: .long, help: "Print the status as JSON.")
            var json = false

            func run() async throws {
                let telemetry = Telemetry()
                let consent = telemetry.consent
                let lines = (try? telemetry.store.lines().count) ?? 0
                let export: String
                switch telemetry.exportSettings {
                case .off:
                    export = "local only (no OTEL_EXPORTER_OTLP_ENDPOINT)"
                case .unsupportedProtocol(let wanted):
                    export = "off: OTEL_EXPORTER_OTLP_PROTOCOL is \(wanted); only http/json is supported"
                case .invalidEndpoint:
                    export = "off: the OTLP endpoint is not an http(s) URL"
                case .ready(let url, _, _):
                    export = "to \(url.absoluteString)"
                }
                if json {
                    let status: [String: String] = [
                        "enabled": String(consent.enabled), "source": consent.source.rawValue,
                        "consent_file": telemetry.paths.consentFile.path, "data_file": telemetry.paths.spans.path,
                        "records": String(lines), "export": export,
                    ]
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    print(String(decoding: try encoder.encode(status), as: UTF8.self))
                } else {
                    print("Telemetry is \(consent.enabled ? "on" : "off") (\(consent.source.rawValue))")
                    print("Consent: \(telemetry.paths.consentFile.path)")
                    print("Records: \(lines) in \(telemetry.paths.spans.path)")
                    print("Export: \(export)")
                }
            }
        }

        struct On: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Turn telemetry on for this user.")

            func run() throws {
                let telemetry = Telemetry()
                try Consent.save(enabled: true, paths: telemetry.paths)
                print("Telemetry is on. Records stay in \(telemetry.paths.spans.path) unless OTEL_EXPORTER_OTLP_ENDPOINT is set.")
                print("See them with `uita telemetry show`; turn it off with `uita telemetry off`.")
                let now = telemetry.consent
                if !now.enabled {
                    print("\(now.source.rawValue) is set in this environment and keeps it off here.")
                }
            }
        }

        struct Off: ParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Turn telemetry off for this user. Stored records stay until `delete`.")

            func run() throws {
                let telemetry = Telemetry()
                try Consent.save(enabled: false, paths: telemetry.paths)
                print("Telemetry is off.")
                if telemetry.consent.enabled {
                    print("\(telemetry.consent.source.rawValue) is set in this environment and keeps it on here.")
                }
            }
        }

        struct Show: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Print every stored record, one OTLP/JSON request per line.")

            func run() throws {
                for line in try Telemetry().store.lines() {
                    print(String(decoding: line, as: UTF8.self))
                }
            }
        }

        struct Delete: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete every stored record. The on/off choice stays.")

            func run() throws {
                try Telemetry().store.deleteAll()
                print("Deleted the stored records.")
            }
        }

        struct Export: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Send the records not yet sent to the OTLP endpoint now.")

            func run() async throws {
                switch await Telemetry().export() {
                case .disabled:
                    print("Telemetry is off; nothing was sent.")
                case .noEndpoint:
                    print("No OTEL_EXPORTER_OTLP_ENDPOINT is set; records stay local.")
                case .unsupportedProtocol(let wanted):
                    print("OTEL_EXPORTER_OTLP_PROTOCOL is \(wanted); only http/json is supported.")
                case .invalidEndpoint:
                    print("The OTLP endpoint is not an http(s) URL.")
                case .sent(let lines):
                    print("Sent \(lines) record(s).")
                case .failed:
                    print("The collector didn't accept the records; they stay for the next export.")
                    throw ExitCode.failure
                }
            }
        }
    }
}
