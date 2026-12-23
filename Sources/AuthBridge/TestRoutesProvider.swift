import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// `test-routes`: accounts changed through the routes the app's backend offers for tests.
struct TestRoutesProvider: AccountProvider {
    private static let logger = Logger.forType(subsystem: "UITestAgent", TestRoutesProvider.self)

    let context: ProviderContext

    var name: AuthConfig.Provider { .testRoutes }
    /// A route's path only has a placeholder for an email.
    var selectors: Set<AccountSelector.Argument> { [.email] }

    func hasRunPool(_ state: AuthState) -> Bool {
        state.backend?.session != nil
    }

    /// Checks the backend answers and, when the config names a session header,
    /// gives the run its own session and the app the launch keys to join it.
    func start(_ config: AuthConfig, configPath: String, run: AuthRequest.Run?) async throws -> AuthReply {
        let baseURL = config.baseURL ?? ""
        let session = config.sessionHeader == nil ? nil : context.makeSessionID()
        let backend = BackendState(
            baseURL: baseURL, sessionHeader: config.sessionHeader, session: session, routes: config.routes ?? [:])
        try await TestRoutesClient(state: backend, transport: context.transport).checkReachable()
        var values = ["baseURL": config.launchBaseURL(platform: run?.platform)]
        values["sessionId"] = session
        let launchEnvironment = (config.launchEnvironment ?? [:]).mapValues {
            AuthConfig.render($0, open: "{{", close: "}}", values: values)
        }
        return AuthReply(
            ok: true,
            message: session == nil
                ? "Backend test routes at \(baseURL), shared data"
                : "Backend test routes at \(baseURL), in a session of this run's own",
            state: AuthState(configPath: configPath, backend: backend),
            launchEnvironment: launchEnvironment.isEmpty ? nil : launchEnvironment
        )
    }

    /// Calls the step's route. Inside a session nothing needs undoing; outside one,
    /// the first change to each account is kept for flow_end.
    func perform(_ tool: String, on selector: AccountSelector, state: AuthState) async throws -> AuthReply {
        guard var backend = state.backend else {
            throw AuthError.noRunState
        }
        guard case .email(let email) = selector else {
            throw AuthError.unsupportedSelector(selector.argument, provider: name)
        }
        let status = try await TestRoutesClient(state: backend, transport: context.transport).call(tool, email: email)
        guard (200..<300).contains(status) else {
            throw AuthError.backendRefused(step: tool, status: status)
        }
        if backend.session == nil {
            var changed = backend.changed ?? [:]
            if changed[email] == nil {
                changed[email] = tool
            }
            backend.changed = changed
        }
        var state = state
        state.backend = backend
        return AuthReply(
            ok: true,
            message: "\(tool) done for \(email)",
            result: .object(["email": .string(email), "status": .number(Double(status))]),
            state: state)
    }

    /// The step that undoes `tool`, when there is one.
    static func opposite(of tool: String) -> String? {
        switch tool {
        case "disable_user": "enable_user"
        case "enable_user": "disable_user"
        default: nil
        }
    }

    /// Drops the run's session, or, without one, undoes the first change to each
    /// account by calling the opposite route.
    func end(_ state: AuthState) async -> AuthReply {
        guard let backend = state.backend else {
            return AuthReply(ok: true, message: "No accounts to restore")
        }
        let client = TestRoutesClient(state: backend, transport: context.transport)
        if backend.session != nil {
            guard backend.routes[AuthConfig.releaseRoute] != nil else {
                return AuthReply(
                    ok: true, message: "No release route: the run's session stays on the backend until it restarts",
                    state: state)
            }
            do {
                let status = try await client.call(AuthConfig.releaseRoute)
                // 404: nothing reached the backend in this session, so there was nothing to drop.
                guard (200..<300).contains(status) || status == 404 else {
                    return AuthReply(
                        ok: false, message: "The release route answered \(status); the session stays", state: state)
                }
                Self.logger.infoPublic("Released the backend session status=\(status)")
                return AuthReply(ok: true, message: "Released the run's backend session", state: state)
            } catch {
                Self.logger.error("Could not release the backend session", error: error, context: "verb=flow_end")
                return AuthReply(ok: false, message: error.localizedDescription, state: state)
            }
        }
        guard let changed = backend.changed, !changed.isEmpty else {
            return AuthReply(ok: true, message: "No accounts to restore")
        }
        var failures: [String] = []
        for (email, tool) in changed.sorted(by: { $0.key < $1.key }) {
            guard let undo = Self.opposite(of: tool) else {
                failures.append("\(email): \(tool) can't be undone")
                continue
            }
            do {
                let status = try await client.call(undo, email: email)
                guard (200..<300).contains(status) else {
                    throw AuthError.backendRefused(step: undo, status: status)
                }
                Self.logger.infoPublic("Restored an account with \(undo)")
            } catch {
                Self.logger.error("Could not restore account", error: error, context: "undo=\(undo)")
                failures.append("\(email): \(error.localizedDescription)")
            }
        }
        guard failures.isEmpty else {
            return AuthReply(
                ok: false, message: "Could not restore " + failures.joined(separator: "; "), state: state)
        }
        return AuthReply(ok: true, message: "Restored \(changed.count) account(s)", state: state)
    }
}
