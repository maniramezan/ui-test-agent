import ExtensionKit
import Foundation
import OSLog
import SwiftCommons
import TelemetryKit

/// Answers amoo's flow-extension verbs: opens a moqserver session at flow start, runs `moq.*`
/// steps inside it, and releases it at flow end.
public struct ExtensionHandler: Sendable {
    public static let configVariable = PerAppConfig.Source.moq.variable
    public static let portVariable = "moq_port"
    public static let sessionVariable = "moq_session"
    public static let configEnvironmentVariable = PerAppConfig.Source.moq.environmentVariable
    public static let portEnvironmentVariable = "MOQ_PORT"
    /// The first moqserver commit that reports its capabilities.
    public static let minimumServerCommit = "748fae4"
    /// The first moqserver commit with each capability a step can need.
    public static let capabilityCommits = [
        "request-query": "748fae4",
        "limited-overrides": "748fae4",
        "request-query-parameters": "d9ba477",
        "request-body-predicates": "bcdfe6a",
        "request-query-distinct": "9e93779",
        "request-query-increasing": "9e93779",
    ]

    public static func firstServerCommit(with capability: String) -> String {
        capabilityCommits[capability] ?? minimumServerCommit
    }

    /// The steps this build implements. A flow using any other `moq.*` step fails before it runs.
    public static let steps = [
        "activate_scenario",
        "select_variant",
        "reset_variant",
        "mark",
        "assert_request",
        "assert_no_rejected_requests",
        "assert_no_unmatched_requests",
        "assert_all_requests_carry_session",
        "assert_session_reached",
    ]

    private static let logger = Logger.forType(subsystem: "UITestAgent", ExtensionHandler.self)

    private let environment: [String: String]
    private let transport: any HTTPTransport
    private let currentDirectory: URL
    private let pollInterval: Duration

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: any HTTPTransport = URLSessionTransport(),
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath),
        pollInterval: Duration = .milliseconds(500)
    ) {
        self.environment = environment
        self.transport = transport
        self.currentDirectory = currentDirectory
        self.pollInterval = pollInterval
    }

    /// Turns one request into one reply. Problems a flow author can fix become `ok: false` with
    /// a message; only an unreadable request or a protocol mismatch throws.
    public func handle(_ request: ExtensionRequest) async throws -> ExtensionReply {
        try await handleReporting(request).reply
    }

    /// `handle`, plus the error a failed call turned into its `ok: false` reply.
    public func handleReporting(_ request: ExtensionRequest) async throws -> (reply: ExtensionReply, error: (any Error)?) {
        guard request.protocol == ExtensionReply.protocolVersion else {
            throw BridgeError.unsupportedProtocol(request.protocol)
        }
        let context = "verb=\(request.verb) run=\(request.run?.id ?? "-")"
        Self.logger.infoPublic("Handling \(context)")
        switch request.verb {
        case "describe":
            return (ExtensionReply(steps: Self.steps), nil)
        case "flow_start":
            return await failing(context, state: request.state) {
                try await flowStart(request)
            }
        case "step":
            return await failing(context, state: request.state, sendsKind: true) {
                try await step(request)
            }
        case "flow_end":
            return await failing(context, state: request.state, sendsKind: true) {
                try await flowEnd(request)
            }
        default:
            return (ExtensionReply(ok: false, message: "Unknown verb \(request.verb)", state: request.state), nil)
        }
    }

    private func failing(
        _ context: String,
        state: BridgeState?,
        sendsKind: Bool = false,
        _ body: () async throws -> ExtensionReply
    ) async -> (reply: ExtensionReply, error: (any Error)?) {
        do {
            let reply = try await body()
            Self.logger.infoPublic("Handled \(context) ok=\(reply.ok ?? true)")
            return (reply, nil)
        } catch {
            Self.logger.error("Extension call failed", error: error, context: context)
            let kind = (error as? BridgeError)?.failureKind ?? ExtensionFailureKind(ErrorClassification.of(error).failureClass)
            return (
                ExtensionReply(
                    ok: false, message: error.localizedDescription, result: sendsKind ? kind.result : nil, state: state),
                error
            )
        }
    }

    private func flowStart(_ request: ExtensionRequest) async throws -> ExtensionReply {
        let vars = request.vars ?? [:]
        guard
            let rawPath = PerAppConfig.Source.moq.selection(vars: vars, environment: environment)?.path,
            !rawPath.isEmpty
        else {
            throw BridgeError.configNotGiven
        }
        let configURL =
            rawPath.hasPrefix("/")
            ? URL(filePath: rawPath)
            : currentDirectory.appending(path: rawPath).standardizedFileURL
        let config = try AppConfig.load(from: configURL)
        let port = try port(vars: vars) ?? config.server.port
        guard let platform = request.run?.platform.flatMap({ Platform(rawValue: $0.lowercased()) })
        else {
            throw BridgeError.unknownPlatform(request.run?.platform)
        }
        let lifecycle = lifecycle(config, port: port)
        let started = try await lifecycle.start(platform: platform)
        let capabilities: [String]
        do {
            capabilities = try await AdminClient(
                baseURL: try lifecycle.adminBaseURL,
                auth: try ResolvedAdminAuth(config.server.adminAuth, environment: environment),
                transport: transport
            ).capabilities()
        } catch {
            try? await lifecycle.end(sessionId: started.sessionId)
            throw error
        }
        let state = BridgeState(
            configPath: configURL.path,
            port: port,
            platform: platform,
            sessionId: started.sessionId,
            capabilities: capabilities
        )
        return ExtensionReply(
            ok: true,
            message: "moqserver session \(started.sessionId) on port \(port)",
            state: state,
            launchEnvironment: started.launchEnvironment,
            vars: [Self.sessionVariable: started.sessionId]
        )
    }

    private func flowEnd(_ request: ExtensionRequest) async throws -> ExtensionReply {
        guard let state = request.state else {
            return ExtensionReply(ok: true, message: "No session to release")
        }
        let config = try AppConfig.load(from: URL(filePath: state.configPath))
        let lifecycle = lifecycle(config, port: state.port)
        let client = AdminClient(
            baseURL: try lifecycle.adminBaseURL,
            auth: try ResolvedAdminAuth(config.server.adminAuth, environment: environment),
            transport: transport
        )
        let summary = await SessionSummary.read(
            client: client, session: state.sessionId, appTerminated: request.appTerminated,
            appsLaunched: request.appsLaunched)
        if let outputDir = request.run?.outputDir, !outputDir.isEmpty {
            summary.write(
                to: outputDir.hasPrefix("/")
                    ? URL(filePath: outputDir)
                    : currentDirectory.appending(path: outputDir).standardizedFileURL)
        }
        try await lifecycle.end(sessionId: state.sessionId)
        var message = "Released moqserver session \(state.sessionId)"
        if let launched = request.appsLaunched, launched > 0, summary.requests == 0 {
            // amoo shows ok: false as a teardown warning; it never changes the run's result. No
            // failure_kind: the session is released, so no cleanup failed.
            message +=
                ". The run launched \(launched) app(s) but no request reached this session: the app may have launched without the session key and called its real backend. Add moq.assert_session_reached after the launch to fail the run on this."
            return ExtensionReply(ok: false, message: message, state: state)
        }
        if request.appTerminated == false, request.appsLaunched.map({ $0 > 0 }) ?? true {
            message +=
                ". The app may still be running and sending this session id, which other runs' session checks would see; set \"terminate_app_at_end\": true in the flow."
        }
        return ExtensionReply(ok: true, message: message, state: state)
    }

    private func step(_ request: ExtensionRequest) async throws -> ExtensionReply {
        guard let state = request.state else {
            throw BridgeError.noSession
        }
        guard let step = request.step else {
            throw BridgeError.invalidArgument(name: "step", reason: "missing from the request")
        }
        let config = try AppConfig.load(from: URL(filePath: state.configPath))
        let client = AdminClient(
            baseURL: try lifecycle(config, port: state.port).adminBaseURL,
            auth: try ResolvedAdminAuth(config.server.adminAuth, environment: environment),
            transport: transport
        )
        var runner = StepRunner(
            client: client, session: state.sessionId, marks: state.marks ?? [:],
            capabilities: state.capabilities.map(Set.init))
        var reply = try await runner.run(
            tool: step.tool, arguments: StepArguments(step.arguments ?? [:], accepted: StepCatalog.moq[step.tool]))
        var updated = state
        updated.marks = runner.marks.isEmpty ? nil : runner.marks
        reply.state = updated
        return reply
    }

    private func port(vars: [String: String]) throws -> Int? {
        guard let raw = vars[Self.portVariable] ?? environment[Self.portEnvironmentVariable],
            !raw.isEmpty
        else {
            return nil
        }
        guard let port = Int(raw), ServerAddress.ports.contains(port) else {
            throw BridgeError.invalidArgument(name: Self.portVariable, reason: "'\(raw)' is not a port from 1 to 65535")
        }
        return port
    }

    private func lifecycle(_ config: AppConfig, port: Int) -> SessionLifecycle {
        SessionLifecycle(
            config: config,
            portOverride: port,
            environment: environment,
            transport: transport,
            pollInterval: pollInterval
        )
    }
}
