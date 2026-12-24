import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// `firebase-emulator`: accounts on the Firebase Auth emulator, in the project every run shares or,
/// with `tenantPerRun`, in a tenant of the run's own.
struct EmulatorProvider: AccountProvider {
    private static let logger = Logger.forType(subsystem: "UITestAgent", EmulatorProvider.self)

    let context: ProviderContext

    var name: AuthConfig.Provider { .firebaseEmulator }
    var selectors: Set<AccountSelector.Argument> { [.email, .uid, .kind] }

    func hasRunPool(_ state: AuthState) -> Bool {
        state.tenant?.isEmpty == false
    }

    func start(_ config: AuthConfig, configPath: String, run: AuthRequest.Run?) async throws -> AuthReply {
        let host = try config.resolvedHost(environment: context.environment)
        let projectId = config.projectId ?? ""
        var state = AuthState(configPath: configPath, host: host, projectId: projectId)
        var message = "Auth emulator at \(host), project \(projectId)"
        var launchEnvironment: [String: String] = [:]
        if config.tenantPerRun == true {
            let tenant = context.makeSessionID()
            state.tenant = tenant
            message += ", in this run's own tenant \(tenant)"
            launchEnvironment = (config.launchEnvironment ?? [:]).mapValues {
                AuthConfig.render($0, open: "{{", close: "}}", values: ["sessionId": tenant])
            }
        }
        let client = EmulatorClient(host: host, projectId: projectId, tenant: state.tenant, transport: context.transport)
        try await client.checkReachable()
        if state.tenant != nil {
            try await client.makeTenant()
            Self.logger.infoPublic("Made a tenant for this run")
        }
        let declared = config.accounts ?? []
        let created = try await ensureAccounts(declared, client: client)
        if !declared.isEmpty {
            message += "; created \(created) of \(declared.count) declared account(s)"
        }
        let (vars, emails) = try await createRunAccounts(
            config.runAccounts ?? [], client: client, run: run?.id ?? context.makeSessionID())
        if !emails.isEmpty {
            message += "; created \(emails.count) account(s) for this run"
        }
        state.runAccounts = emails.isEmpty ? nil : emails
        return AuthReply(
            ok: true, message: message, state: state,
            launchEnvironment: launchEnvironment.isEmpty ? nil : launchEnvironment, vars: vars.isEmpty ? nil : vars)
    }

    /// What a step does to each account it selects.
    private enum Change {
        case update([String: JSONValue])
        case delete
    }

    func perform(_ step: String, on selector: AccountSelector, state: AuthState) async throws -> AuthReply {
        guard let client = client(for: state) else {
            throw AuthError.noRunState
        }
        let change: Change
        let done: String
        var note = ""
        var result: [String: JSONValue] = [:]
        switch step {
        case "disable_user":
            change = .update(["disableUser": .bool(true)])
            done = "Disabled"
            result["disabled"] = .bool(true)
        case "enable_user":
            change = .update(["disableUser": .bool(false)])
            done = "Enabled"
            result["disabled"] = .bool(false)
        case "delete_user":
            change = .delete
            done = "Deleted"
            result["deleted"] = .bool(true)
        case "revoke_tokens":
            let seconds = Int(context.now().timeIntervalSince1970)
            change = .update(["validSince": .string(String(seconds))])
            done = "Revoked tokens of"
            note = " issued before \(seconds). The emulator rejects older ID tokens but still refreshes old refresh tokens"
            result["valid_since"] = .number(Double(seconds))
        default:
            throw ArgumentError(name: "tool", reason: "auth.\(step) is not a step of this build")
        }

        var state = state
        let accounts: [AccountSnapshot]
        let selected: String
        if case .kind(let kind) = selector {
            accounts = try await client.accounts(of: kind)
            guard !accounts.isEmpty else {
                throw AuthError.noAccount(selector, inTenant: hasRunPool(state))
            }
            selected = "\(accounts.count) \(kind.rawValue) account(s) in this run's tenant"
        } else {
            guard let account = try await client.lookup(selector) else {
                throw AuthError.noAccount(selector, inTenant: hasRunPool(state))
            }
            accounts = [account]
            if case .email(let email) = selector {
                selected = email
                result["email"] = .string(email)
            } else {
                selected = "account \(account.localId)"
                result["email"] = account.email.map(JSONValue.string)
            }
            result["local_id"] = .string(account.localId)
            if remember(account, as: selector, in: &state), case .delete = change {
                note = "; flow_end recreates it"
            }
        }
        for account in accounts {
            switch change {
            case .update(let fields): try await client.update(localId: account.localId, fields)
            case .delete: try await client.delete(localId: account.localId)
            }
        }
        Self.logger.infoPublic("Applied \(step) by \(selector.argument.rawValue) accounts=\(accounts.count)")
        return AuthReply(ok: true, message: "\(done) \(selected)\(note)", result: .object(result), state: state)
    }

    /// Keeps a shared account as the run first found it, for `end` to put back, however the step
    /// named it. An account of the run's own is nobody else's: all those in its tenant, and its
    /// `runAccounts`.
    /// - Returns: whether the account is shared.
    private func remember(_ account: AccountSnapshot, as selector: AccountSelector, in state: inout AuthState) -> Bool {
        guard !hasRunPool(state) else {
            return false
        }
        var key = account.localId
        if case .email(let email) = selector {
            key = email
        } else if let email = account.email {
            key = email
        }
        guard !(state.runAccounts ?? []).contains(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) else {
            return false
        }
        var originals = state.originals ?? [:]
        if originals[key] == nil, !originals.values.contains(where: { $0.localId == account.localId }) {
            originals[key] = account
        }
        state.originals = originals
        return true
    }

    private func client(for state: AuthState) -> EmulatorClient? {
        guard let host = state.host, let projectId = state.projectId else {
            return nil
        }
        return EmulatorClient(host: host, projectId: projectId, tenant: state.tenant, transport: context.transport)
    }

    /// Makes sure every declared account exists as declared, and returns how many it created.
    /// One that exists is left as it is, but must match: a different password, other claims or a
    /// disabled account would otherwise show up later as an unexplained sign-in failure. Runs
    /// that start together may race to create one; the loser waits for the winner's claims.
    private func ensureAccounts(
        _ accounts: [AuthConfig.DeclaredAccount], client: EmulatorClient
    ) async throws -> Int {
        var created = 0
        for account in accounts {
            if try await client.lookup(.email(account.email)) == nil {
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
            try await awaitMatch(account, client: client)
        }
        return created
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

    /// Waits up to `accountSettleTimeout` for an account to match its declaration, since a run that
    /// just created it sets its claims a moment later.
    private func awaitMatch(_ account: AuthConfig.DeclaredAccount, client: EmulatorClient) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + context.accountSettleTimeout
        while true {
            let fields = Self.mismatches(try await client.lookup(.email(account.email)), account)
            if fields.isEmpty {
                return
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

    /// Puts every changed account back: re-enables or re-disables it as it was, or recreates it
    /// when a step deleted it. A token revocation can't be undone and is left as is.
    /// A run in a tenant of its own changed nothing shared, and its tenant stays.
    func end(_ state: AuthState) async -> AuthReply {
        guard let originals = state.originals, !originals.isEmpty, let client = client(for: state) else {
            return AuthReply(ok: true, message: "No accounts to restore")
        }
        var failures: [String] = []
        var kind: ExtensionFailureKind?
        for (key, original) in originals.sorted(by: { $0.key < $1.key }) {
            do {
                if let current = try await client.lookup(original.email == nil ? .uid(original.localId) : .email(key)) {
                    if current.disabled != original.disabled {
                        try await client.update(localId: current.localId, ["disableUser": .bool(original.disabled)])
                    }
                } else {
                    try await client.recreate(original)
                }
                Self.logger.infoPublic("Restored account \(original.localId)")
            } catch {
                Self.logger.error("Could not restore account", error: error, context: "localId=\(original.localId)")
                failures.append("\(key): \(error.localizedDescription)")
                kind = kind ?? ExtensionFailureKind(thrown: error)
            }
        }
        guard failures.isEmpty else {
            return AuthReply(
                ok: false, message: "Could not restore " + failures.joined(separator: "; "), result: kind?.result, state: state)
        }
        return AuthReply(ok: true, message: "Restored \(originals.count) account(s)", state: state)
    }
}
