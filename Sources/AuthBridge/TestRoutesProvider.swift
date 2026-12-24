import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// `test-routes`: accounts changed through the routes the app's backend offers for tests.
struct TestRoutesProvider: AccountProvider {
    private static let logger = Logger.forType(subsystem: "UITestAgent", TestRoutesProvider.self)

    let context: ProviderContext

    var name: AuthConfig.Provider { .testRoutes }
    /// Each selector has routes of its own; one the config lacks fails its step.
    var selectors: Set<AccountSelector.Argument> { Set(AccountSelector.Argument.allCases) }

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
        // Checked here too: without a session the route would reach every run's accounts.
        guard selector.argument != .kind || hasRunPool(state) else {
            throw AuthError.noRunPool(name)
        }
        let status = try await TestRoutesClient(state: backend, transport: context.transport).perform(tool, on: selector)
        if backend.session == nil, let change = BackendState.Change(tool: tool, selector: selector) {
            var changed = backend.changed ?? []
            if !changed.contains(where: { $0.selector == selector }) {
                changed.append(change)
            }
            backend.changed = changed
        }
        var result: [String: JSONValue] = ["status": .number(Double(status))]
        switch selector {
        case .email(let email): result["email"] = .string(email)
        case .uid(let uid): result["local_id"] = .string(uid)
        case .kind: break
        }
        var state = state
        state.backend = backend
        return AuthReply(
            ok: true,
            message: "\(tool) done for \(selector.argument == .email ? selector.value : selector.description)",
            result: .object(result),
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
            guard let release = backend.routes[AuthConfig.releaseRoute] else {
                return AuthReply(
                    ok: true, message: "No release route: the run's session stays on the backend until it restarts",
                    state: state)
            }
            do {
                let status = try await client.call(release, name: AuthConfig.releaseRoute)
                // 404: nothing reached the backend in this session, so there was nothing to drop.
                guard (200..<300).contains(status) || status == 404 else {
                    return AuthReply(
                        ok: false, message: "The release route answered \(status); the session stays",
                        result: ExtensionFailureKind.environmentError.result, state: state)
                }
                Self.logger.infoPublic("Released the backend session status=\(status)")
                return AuthReply(ok: true, message: "Released the run's backend session", state: state)
            } catch {
                Self.logger.error("Could not release the backend session", error: error, context: "verb=flow_end")
                return AuthReply(
                    ok: false, message: error.localizedDescription, result: ExtensionFailureKind(thrown: error).result,
                    state: state)
            }
        }
        guard let changed = backend.changed, !changed.isEmpty else {
            return AuthReply(ok: true, message: "No accounts to restore")
        }
        var failures: [String] = []
        var kind: ExtensionFailureKind?
        // Last change first: an email and a uid can name one account, and the earlier change of
        // the two is the one that found it as it was.
        for change in changed.reversed() {
            guard let selector = change.selector else { continue }
            guard let undo = Self.opposite(of: change.tool) else {
                failures.append("\(selector.value): \(change.tool) can't be undone")
                kind = kind ?? .toolError
                continue
            }
            do {
                try await client.perform(undo, on: selector)
                Self.logger.infoPublic("Restored an account with \(undo)")
            } catch {
                Self.logger.error("Could not restore account", error: error, context: "undo=\(undo)")
                failures.append("\(selector.value): \(error.localizedDescription)")
                kind = kind ?? ExtensionFailureKind(thrown: error)
            }
        }
        guard failures.isEmpty else {
            return AuthReply(
                ok: false, message: "Could not restore " + failures.joined(separator: "; "), result: kind?.result, state: state)
        }
        return AuthReply(ok: true, message: "Restored \(changed.count) account(s)", state: state)
    }
}
