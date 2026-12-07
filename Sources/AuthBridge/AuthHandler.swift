import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// What the auth extension keeps between calls in one amoo run.
public struct AuthState: Codable, Sendable, Equatable {
    public var configPath: String
    /// `firebase-emulator`: the emulator's `host:port` and project.
    public var host: String?
    public var projectId: String?
    /// `firebase-emulator`: each account a step changed, by email, as the run first found it.
    public var originals: [String: AccountSnapshot]?
    /// `test-routes`: the backend and the run's session on it.
    public var backend: BackendState?
    /// `firebase-emulator`: this run's id for its account holds, and the emails it holds.
    public var run: String?
    public var holds: [String]?
    /// `firebase-emulator`: the emails of the accounts this run created for itself. Steps on
    /// them take no hold and record nothing to restore: no other run uses them.
    public var runAccounts: [String]?

    public init(
        configPath: String,
        host: String? = nil,
        projectId: String? = nil,
        originals: [String: AccountSnapshot]? = nil,
        backend: BackendState? = nil,
        run: String? = nil,
        holds: [String]? = nil
    ) {
        self.configPath = configPath
        self.host = host
        self.projectId = projectId
        self.originals = originals
        self.backend = backend
        self.run = run
        self.holds = holds
    }
}

public typealias AuthRequest = FlowRequest<AuthState>
public typealias AuthReply = FlowReply<AuthState>

/// Answers amoo's flow-extension verbs for `auth.*` steps: account fixtures on an identity-provider
/// emulator or through the backend's own test routes, put back at flow end so runs stay independent.
public struct AuthHandler: Sendable {
    public static let configVariable = "auth_config"
    public static let moqConfigVariable = "moq_config"
    public static let configEnvironmentVariable = "AMOO_EXT_AUTH_CONFIG"

    /// The steps this build implements, each taking `{email}`.
    public static let steps = ["disable_user", "enable_user", "delete_user", "revoke_tokens"]

    private static let logger = Logger.forType(subsystem: "UITestAgent", AuthHandler.self)

    private let environment: [String: String]
    private let transport: any HTTPTransport
    private let currentDirectory: URL
    private let now: @Sendable () -> Date
    private let makeSessionID: @Sendable () -> String
    private let accountSettleTimeout: Duration
    private let holds: AccountHolds

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: any HTTPTransport = URLSessionTransport(),
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath),
        now: @escaping @Sendable () -> Date = { Date() },
        makeSessionID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        accountSettleTimeout: Duration = .seconds(2),
        holdsDirectory: URL? = nil
    ) {
        self.environment = environment
        self.transport = transport
        self.currentDirectory = currentDirectory
        self.now = now
        self.makeSessionID = makeSessionID
        self.accountSettleTimeout = accountSettleTimeout
        self.holds = AccountHolds(directory: holdsDirectory ?? AccountHolds.defaultDirectory(environment: environment))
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
                reply = await flowEnd(request)
            default:
                reply = AuthReply(ok: false, message: "Unknown verb \(request.verb)", state: request.state)
            }
            Self.logger.infoPublic("Handled \(context) ok=\(reply.ok ?? true)")
            return (reply, nil)
        } catch {
            Self.logger.error("Extension call failed", error: error, context: context)
            return (AuthReply(ok: false, message: error.localizedDescription, state: request.state), error)
        }
    }

    private func flowStart(_ request: AuthRequest) async throws -> AuthReply {
        let vars = request.vars ?? [:]
        guard
            let rawPath = vars[Self.configVariable] ?? vars[Self.moqConfigVariable]
                ?? environment[Self.configEnvironmentVariable],
            !rawPath.isEmpty
        else {
            throw AuthError.configNotGiven
        }
        let configURL =
            rawPath.hasPrefix("/")
            ? URL(filePath: rawPath)
            : currentDirectory.appending(path: rawPath).standardizedFileURL
        let config = try AuthConfig.load(from: configURL)
        switch config.provider {
        case .firebaseEmulator:
            let host = try config.resolvedHost(environment: environment)
            let projectId = config.projectId ?? ""
            let client = client(host: host, projectId: projectId)
            try await client.checkReachable()
            let declared = config.accounts ?? []
            let run = request.run?.id ?? makeSessionID()
            let (created, held) = try await ensureAccounts(
                declared, client: client, scope: HoldScope(host: host, projectId: projectId, run: run))
            var message = "Auth emulator at \(host), project \(projectId)"
            if !declared.isEmpty {
                message += "; created \(created) of \(declared.count) declared account(s)"
                message += held == 0 ? "" : ", left \(held) another run is changing"
            }
            let (vars, emails) = try await createRunAccounts(config.runAccounts ?? [], client: client, run: run)
            if !emails.isEmpty {
                message += "; created \(emails.count) account(s) for this run"
            }
            var state = AuthState(configPath: configURL.path, host: host, projectId: projectId, run: run)
            state.runAccounts = emails.isEmpty ? nil : emails
            return AuthReply(ok: true, message: message, state: state, vars: vars.isEmpty ? nil : vars)
        case .testRoutes:
            return try await backendFlowStart(config, configPath: configURL.path)
        }
    }

    /// Makes sure every declared account exists as declared, and returns how many it created.
    /// One that exists is left as it is, but must match: a different password, other claims or a
    /// disabled account would otherwise show up later as an unexplained sign-in failure. Runs
    /// that start together may race to create one; the loser waits for the winner's claims.
    private func ensureAccounts(
        _ accounts: [AuthConfig.DeclaredAccount], client: EmulatorClient, scope: HoldScope
    ) async throws -> (created: Int, held: Int) {
        var created = 0
        var held = 0
        for account in accounts {
            // An account another run changed and hasn't put back is that run's to restore.
            if try isHeld(account.email, scope) {
                held += 1
                continue
            }
            if try await client.lookup(email: account.email) == nil {
                if try isHeld(account.email, scope) {
                    held += 1
                    continue
                }
                do {
                    let localId = try await client.signUp(email: account.email, password: account.password)
                    if let claims = account.claims, !claims.isEmpty {
                        do {
                            try await client.update(localId: localId, ["customAttributes": .string(try Self.json(claims))])
                        } catch {
                            Self.logger.error("Could not set declared claims", error: error, context: "action=update")
                            try? await client.delete(localId: localId)
                            throw AuthError.accountNotCreated(email: account.email, reason: error.localizedDescription)
                        }
                    }
                    created += 1
                    Self.logger.infoPublic("Created a declared account")
                    continue
                } catch AuthError.emulatorRefused(_, _, let reason?) where reason.hasPrefix("EMAIL_EXISTS") {
                    Self.logger.infoPublic("A declared account was created by another run")
                } catch let error as AuthError {
                    switch error {
                    case .accountNotCreated, .malformedResponse:
                        throw error
                    default:
                        throw AuthError.accountNotCreated(email: account.email, reason: error.localizedDescription)
                    }
                }
            }
            if try await awaitMatch(account, client: client, scope: scope) == false {
                held += 1
            }
        }
        return (created, held)
    }

    /// Creates each of this run's own accounts with a fresh email and returns the variables that
    /// name them. Left in place afterwards: clearing the emulator is up to whoever runs it.
    private func createRunAccounts(
        _ accounts: [AuthConfig.RunAccount], client: EmulatorClient, run: String
    ) async throws -> (vars: [String: String], emails: [String]) {
        var vars: [String: String] = [:]
        var emails: [String] = []
        for account in accounts {
            let email = account.email(run: run)
            do {
                let localId = try await client.signUp(email: email, password: account.password)
                if let claims = account.claims, !claims.isEmpty {
                    try await client.update(localId: localId, ["customAttributes": .string(try Self.json(claims))])
                }
            } catch let error as AuthError {
                if case .malformedResponse = error {
                    throw error
                }
                Self.logger.error("Could not create a run account", error: error, context: "action=signUp")
                throw AuthError.accountNotCreated(email: email, reason: error.localizedDescription)
            }
            vars[account.emailVariable] = email
            vars[account.passwordVariable] = account.password
            emails.append(email)
        }
        if !emails.isEmpty {
            Self.logger.infoPublic("Created \(emails.count) run account(s)")
        }
        return (vars, emails)
    }

    /// Where a run's holds apply: one emulator project, one run.
    struct HoldScope {
        let host: String
        let projectId: String
        let run: String
    }

    private func isHeld(_ email: String, _ scope: HoldScope) throws -> Bool {
        try holds.isHeld(host: scope.host, projectId: scope.projectId, email: email, otherThan: scope.run)
    }

    /// Waits up to `accountSettleTimeout` for an account to match its declaration, since a run that
    /// just created it sets its claims a moment later.
    /// Returns false when, meanwhile, another run took a hold on the account and changed it.
    private func awaitMatch(
        _ account: AuthConfig.DeclaredAccount, client: EmulatorClient, scope: HoldScope
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + accountSettleTimeout
        while true {
            let fields = Self.mismatches(try await client.lookup(email: account.email), account)
            if fields.isEmpty {
                return true
            }
            if try isHeld(account.email, scope) {
                return false
            }
            let remaining = deadline - clock.now
            guard remaining > .zero else {
                throw AuthError.accountMismatch(email: account.email, fields: fields)
            }
            try await Task.sleep(for: min(.milliseconds(100), remaining))
        }
    }

    /// The fields in which an emulator account differs from its declaration; values are never
    /// named, only fields.
    static func mismatches(_ snapshot: AccountSnapshot?, _ account: AuthConfig.DeclaredAccount) -> [String] {
        guard let snapshot else {
            return ["existence"]
        }
        var fields: [String] = []
        if snapshot.password != account.password {
            fields.append("password")
        }
        var current: [String: JSONValue] = [:]
        if case .string(let text) = snapshot.record["customAttributes"], !text.isEmpty,
            case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        {
            current = object
        }
        if current != (account.claims ?? [:]) {
            fields.append("claims")
        }
        if snapshot.disabled {
            fields.append("disabled")
        }
        return fields
    }

    static func json(_ object: [String: JSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(JSONValue.object(object)), as: UTF8.self)
    }

    /// `test-routes`: checks the backend answers and, when the config names a session header,
    /// gives the run its own session and the app the launch keys to join it.
    private func backendFlowStart(_ config: AuthConfig, configPath: String) async throws -> AuthReply {
        let baseURL = config.baseURL ?? ""
        let session = config.sessionHeader == nil ? nil : makeSessionID()
        let backend = BackendState(
            baseURL: baseURL, sessionHeader: config.sessionHeader, session: session, routes: config.routes ?? [:])
        try await TestRoutesClient(state: backend, transport: transport).checkReachable()
        var values = ["baseURL": baseURL]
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

    private func step(_ request: AuthRequest) async throws -> AuthReply {
        guard var state = request.state else {
            throw AuthError.noRunState
        }
        guard let step = request.step else {
            throw ArgumentError(name: "step", reason: "missing from the request")
        }
        let email = try AuthArgumentCheck.email(of: step.tool, in: step.arguments ?? [:])
        guard Self.steps.contains(step.tool) else {
            throw ArgumentError(name: "tool", reason: "auth.\(step.tool) is not a step of this build")
        }
        if let backend = state.backend {
            return try await backendStep(step.tool, email: email, backend: backend, state: state)
        }
        guard let host = state.host, let projectId = state.projectId else {
            throw AuthError.noRunState
        }
        let run = state.run ?? request.run?.id ?? makeSessionID()
        let ownAccount = (state.runAccounts ?? []).contains { $0.caseInsensitiveCompare(email) == .orderedSame }
        // Before the lookup: an account another run deleted is that run's, not missing.
        if !ownAccount, try holds.isHeld(host: host, projectId: projectId, email: email, otherThan: run) {
            throw AuthError.accountHeld(email: email, holds: holds.directory.path)
        }
        let client = client(host: host, projectId: projectId)
        guard let account = try await client.lookup(email: email) else {
            // Another run may have taken the account and deleted it since the check above.
            if !ownAccount, try holds.isHeld(host: host, projectId: projectId, email: email, otherThan: run) {
                throw AuthError.accountHeld(email: email, holds: holds.directory.path)
            }
            throw AuthError.noAccount(email: email)
        }
        let heldBefore = (state.holds ?? []).contains { $0.caseInsensitiveCompare(email) == .orderedSame }
        let tookHold = !ownAccount && !heldBefore
        if !ownAccount {
            try holds.take(host: host, projectId: projectId, email: email, run: run)
            state.run = run
            if !heldBefore {
                state.holds = (state.holds ?? []) + [email]
            }
            var originals = state.originals ?? [:]
            if originals[email] == nil {
                originals[email] = account
            }
            state.originals = originals
        }

        let message: String
        var result: [String: JSONValue] = ["email": .string(email), "local_id": .string(account.localId)]
        do {
            switch step.tool {
            case "disable_user":
                try await client.update(localId: account.localId, ["disableUser": .bool(true)])
                message = "Disabled \(email)"
                result["disabled"] = .bool(true)
            case "enable_user":
                try await client.update(localId: account.localId, ["disableUser": .bool(false)])
                message = "Enabled \(email)"
                result["disabled"] = .bool(false)
            case "delete_user":
                try await client.delete(localId: account.localId)
                message = ownAccount ? "Deleted \(email)" : "Deleted \(email); flow_end recreates it"
                result["deleted"] = .bool(true)
            case "revoke_tokens":
                let seconds = Int(now().timeIntervalSince1970)
                try await client.update(localId: account.localId, ["validSince": .string(String(seconds))])
                message =
                    "Revoked tokens of \(email) issued before \(seconds). The emulator rejects older ID tokens but still refreshes old refresh tokens"
                result["valid_since"] = .number(Double(seconds))
            default:
                throw ArgumentError(name: "tool", reason: "auth.\(step.tool) is not a step of this build")
            }
        } catch {
            // A failed change leaves nothing for flow_end, whose state this reply doesn't carry,
            // so a hold this step took is released now.
            if tookHold {
                holds.release(host: host, projectId: projectId, emails: [email], run: run)
            }
            throw error
        }
        return AuthReply(ok: true, message: message, result: .object(result), state: state)
    }

    /// `test-routes`: calls the step's route. Inside a session nothing needs undoing; outside one,
    /// the first change to each account is kept for flow_end.
    private func backendStep(
        _ tool: String, email: String, backend: BackendState, state: AuthState
    ) async throws -> AuthReply {
        var backend = backend
        let status = try await TestRoutesClient(state: backend, transport: transport).call(tool, email: email)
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

    /// `test-routes`: drops the run's session, or, without one, undoes the first change to each
    /// account by calling the opposite route.
    private func backendFlowEnd(_ backend: BackendState, state: AuthState) async -> AuthReply {
        let client = TestRoutesClient(state: backend, transport: transport)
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

    /// Puts every changed account back: re-enables or re-disables it as it was, or recreates it
    /// when a step deleted it. A token revocation can't be undone and is left as is.
    private func flowEnd(_ request: AuthRequest) async -> AuthReply {
        if let state = request.state, let backend = state.backend {
            return await backendFlowEnd(backend, state: state)
        }
        guard let state = request.state, let originals = state.originals, !originals.isEmpty,
            let host = state.host, let projectId = state.projectId
        else {
            return AuthReply(ok: true, message: "No accounts to restore")
        }
        // Released after the restore, whatever its outcome: an account left wrong then fails
        // other runs' declared-account check loudly instead of staying hidden behind a hold.
        defer {
            if let run = state.run, let held = state.holds {
                holds.release(host: host, projectId: projectId, emails: held, run: run)
            }
        }
        let client = client(host: host, projectId: projectId)
        var failures: [String] = []
        for (email, original) in originals.sorted(by: { $0.key < $1.key }) {
            do {
                if let current = try await client.lookup(email: email) {
                    if current.disabled != original.disabled {
                        try await client.update(localId: current.localId, ["disableUser": .bool(original.disabled)])
                    }
                } else {
                    try await client.recreate(original)
                }
                Self.logger.infoPublic("Restored account \(original.localId)")
            } catch {
                Self.logger.error("Could not restore account", error: error, context: "localId=\(original.localId)")
                failures.append("\(email): \(error.localizedDescription)")
            }
        }
        guard failures.isEmpty else {
            return AuthReply(
                ok: false, message: "Could not restore " + failures.joined(separator: "; "), state: state)
        }
        return AuthReply(ok: true, message: "Restored \(originals.count) account(s)", state: state)
    }

    private func client(host: String, projectId: String) -> EmulatorClient {
        EmulatorClient(host: host, projectId: projectId, transport: transport)
    }
}
