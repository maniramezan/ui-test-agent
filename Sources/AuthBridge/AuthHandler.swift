import ExtensionKit
import Foundation
import OSLog
import SwiftCommons
import TelemetryKit

/// What the auth extension keeps between calls in one amoo run.
public struct AuthState: Codable, Sendable, Equatable {
    public var configPath: String
    /// `firebase-emulator`: the emulator's `host:port` and project.
    public var host: String?
    public var projectId: String?
    /// `firebase-emulator`: the tenant that is this run's own user pool; nil when the run acts on
    /// the project's accounts, which every run shares.
    public var tenant: String?
    /// `firebase-emulator`, without a tenant: each account a step changed, by email (by uid for one
    /// that has none), as the run first found it.
    public var originals: [String: AccountSnapshot]?
    /// `test-routes`: the backend and the run's session on it.
    public var backend: BackendState?
    /// `firebase-emulator`: the emails of the accounts this run created for itself. Steps on
    /// them record nothing to restore: no other run uses them.
    public var runAccounts: [String]?

    public init(
        configPath: String,
        host: String? = nil,
        projectId: String? = nil,
        originals: [String: AccountSnapshot]? = nil,
        backend: BackendState? = nil
    ) {
        self.configPath = configPath
        self.host = host
        self.projectId = projectId
        self.originals = originals
        self.backend = backend
    }
}

public typealias AuthRequest = FlowRequest<AuthState>
public typealias AuthReply = FlowReply<AuthState>

/// Answers amoo's flow-extension verbs for `auth.*` steps: account fixtures on an identity-provider
/// emulator or through the backend's own test routes, put back at flow end so runs stay independent.
public struct AuthHandler: Sendable {
    public static let configVariable = PerAppConfig.Source.auth.variable
    public static let moqConfigVariable = PerAppConfig.Source.moq.variable
    public static let configEnvironmentVariable = PerAppConfig.Source.auth.environmentVariable

    /// The steps this build implements, each taking one `AccountSelector`.
    public static let steps = ["disable_user", "enable_user", "delete_user", "revoke_tokens"]

    private static let logger = Logger.forType(subsystem: "UITestAgent", AuthHandler.self)

    private let currentDirectory: URL
    private let context: ProviderContext

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: any HTTPTransport = URLSessionTransport(),
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath),
        now: @escaping @Sendable () -> Date = { Date() },
        makeSessionID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        accountSettleTimeout: Duration = .seconds(2)
    ) {
        self.currentDirectory = currentDirectory
        context = ProviderContext(
            environment: environment, transport: transport, now: now, makeSessionID: makeSessionID,
            accountSettleTimeout: accountSettleTimeout)
    }

    public func handle(_ request: AuthRequest) async throws -> AuthReply {
        try await handleReporting(request).reply
    }

    /// `handle`, plus the error a failed call turned into its `ok: false` reply.
    public func handleReporting(_ request: AuthRequest) async throws -> (reply: AuthReply, error: (any Error)?) {
        guard request.protocol == AuthReply.protocolVersion else {
            throw ArgumentError(name: "protocol", reason: "amoo sent \(request.protocol); this extension speaks 1")
        }
        let context = "verb=\(request.verb) run=\(request.run?.id ?? "-")"
        Self.logger.infoPublic("Handling \(context)")
        do {
            let reply: AuthReply
            switch request.verb {
            case "describe":
                reply = AuthReply(steps: Self.steps)
            case "flow_start":
                reply = try await flowStart(request)
            case "step":
                reply = try await step(request)
            case "flow_end":
                reply =
                    if let state = request.state {
                        await provider(for: state).end(state)
                    } else {
                        AuthReply(ok: true, message: "No accounts to restore")
                    }
            default:
                reply = AuthReply(ok: false, message: "Unknown verb \(request.verb)", state: request.state)
            }
            Self.logger.infoPublic("Handled \(context) ok=\(reply.ok ?? true)")
            return (reply, nil)
        } catch {
            Self.logger.error("Extension call failed", error: error, context: context)
            let kind = (error as? AuthError)?.failureKind ?? ExtensionFailureKind(ErrorClassification.of(error).failureClass)
            return (
                AuthReply(
                    ok: false, message: error.localizedDescription, result: request.verb == "step" ? kind.result : nil,
                    state: request.state),
                error
            )
        }
    }

    private func flowStart(_ request: AuthRequest) async throws -> AuthReply {
        let vars = request.vars ?? [:]
        guard
            let rawPath = PerAppConfig.Source.auth.selection(vars: vars, environment: context.environment)?.path,
            !rawPath.isEmpty
        else {
            throw AuthError.configNotGiven
        }
        let configURL =
            rawPath.hasPrefix("/")
            ? URL(filePath: rawPath)
            : currentDirectory.appending(path: rawPath).standardizedFileURL
        let config = try AuthConfig.load(from: configURL)
        return try await provider(for: config.provider).start(config, configPath: configURL.path, run: request.run)
    }

    private func step(_ request: AuthRequest) async throws -> AuthReply {
        guard let state = request.state else {
            throw AuthError.noRunState
        }
        guard let step = request.step else {
            throw ArgumentError(name: "step", reason: "missing from the request")
        }
        let selector = try AuthArgumentCheck.selector(of: step.tool, in: step.arguments ?? [:])
        guard Self.steps.contains(step.tool) else {
            throw ArgumentError(name: "tool", reason: "auth.\(step.tool) is not a step of this build")
        }
        let provider = provider(for: state)
        // Before anything is asked of the provider: a kind outside the run's pool is other runs' accounts too.
        if selector.argument == .kind, !provider.hasRunPool(state) {
            throw AuthError.noRunPool(provider.name)
        }
        guard provider.selectors.contains(selector.argument) else {
            throw AuthError.unsupportedSelector(selector.argument, provider: provider.name)
        }
        return try await provider.perform(step.tool, on: selector, state: state)
    }

    private func provider(for name: AuthConfig.Provider) -> any AccountProvider {
        switch name {
        case .firebaseEmulator: EmulatorProvider(context: context)
        case .testRoutes: TestRoutesProvider(context: context)
        }
    }

    /// The provider that started the run.
    private func provider(for state: AuthState) -> any AccountProvider {
        provider(for: state.backend == nil ? .firebaseEmulator : .testRoutes)
    }
}
