import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// What flow_end needs to put an account back the way the run found it.
public struct AccountSnapshot: Codable, Sendable, Equatable {
    /// The fields `accounts:batchCreate` takes back as they came from `accounts:lookup`.
    static let restorableFields = [
        "localId", "email", "emailVerified", "displayName", "photoUrl", "phoneNumber",
        "customAttributes", "disabled", "createdAt", "lastLoginAt", "providerUserInfo",
    ]

    public var localId: String
    public var disabled: Bool
    /// The restorable fields, unchanged.
    public var record: [String: JSONValue]
    /// The emulator stores a password as `fakeHash:salt=…:password=<plain>`; nil for an account
    /// without one.
    public var password: String?

    var email: String? {
        guard case .string(let email) = record["email"] else {
            return nil
        }
        return email
    }

    init(lookup user: [String: JSONValue]) throws {
        guard case .string(let localId) = user["localId"] else {
            throw AuthError.malformedResponse(action: "accounts:lookup")
        }
        self.localId = localId
        if case .bool(let disabled) = user["disabled"] {
            self.disabled = disabled
        } else {
            self.disabled = false
        }
        record = user.filter { Self.restorableFields.contains($0.key) }
        if case .string(let hash) = user["passwordHash"], let range = hash.range(of: ":password=") {
            password = String(hash[range.upperBound...])
        }
    }
}

/// The Firebase Auth emulator's admin REST routes, authorized with the emulator's `owner` token.
/// They exist on the emulator only; production rejects that token.
struct EmulatorClient {
    private static let logger = Logger.forType(subsystem: "UITestAgent", EmulatorClient.self)

    let host: String
    let projectId: String
    /// The tenant every call acts in; nil for the project's own accounts.
    let tenant: String?
    let transport: any HTTPTransport

    private var root: URL {
        get throws {
            guard let url = URL(string: "http://\(host)/") else {
                throw AuthError.notAnEmulator(host: host)
            }
            return url
        }
    }

    /// The project's or the tenant's `accounts:<action>` route, or `accounts` itself (an admin
    /// sign-up) for nil.
    private func accounts(_ action: String?) throws -> URL {
        var url = try root.appending(path: "identitytoolkit.googleapis.com/v1/projects").appending(path: projectId)
        if let tenant {
            url = url.appending(path: "tenants").appending(path: tenant)
        }
        return url.appending(path: action.map { "accounts:\($0)" } ?? "accounts")
    }

    func checkReachable() async throws {
        let url = try root
        do {
            let (_, response) = try await transport.send(URLRequest(url: url))
            guard (200..<300).contains(response.statusCode) else {
                throw AuthError.emulatorNotReachable(url: url.absoluteString, projectId: projectId)
            }
        } catch let error as AuthError {
            throw error
        } catch {
            throw AuthError.emulatorNotReachable(url: url.absoluteString, projectId: projectId)
        }
    }

    /// Makes the tenant. The emulator makes one that doesn't exist, with every sign-in method on, the
    /// first time anything names it; its create route would pick the id itself.
    func makeTenant() async throws {
        let id = try ownTenant()
        let url = try root.appending(path: "identitytoolkit.googleapis.com/v2/projects").appending(path: projectId)
            .appending(path: "tenants").appending(path: id)
        let body = try await send(URLRequest(url: url), action: "tenants")
        guard body["tenantId"] == .string(id), body["enableAnonymousUser"] == .bool(true) else {
            throw AuthError.malformedResponse(action: "tenants")
        }
    }

    private func ownTenant() throws -> String {
        guard let tenant, !tenant.isEmpty else {
            throw AuthError.noRunPool(.firebaseEmulator)
        }
        return tenant
    }

    /// The account an email or a uid names, or nil when there is none. With a tenant, an answer that
    /// holds an account of the project or another tenant throws, so no step changes it.
    func lookup(_ selector: AccountSelector) async throws -> AccountSnapshot? {
        let fields: [String: JSONValue]
        switch selector {
        case .email(let email): fields = ["email": .array([.string(email)])]
        case .uid(let uid): fields = ["localId": .array([.string(uid)])]
        case .kind: throw AuthError.unsupportedSelector(.kind, provider: .firebaseEmulator)
        }
        let body = try await post("lookup", fields)
        guard case .array(let users) = body["users"], case .object(let user) = users.first else {
            return nil
        }
        if let tenant, user["tenantId"] != .string(tenant) {
            throw AuthError.malformedResponse(action: "accounts:lookup")
        }
        return try AccountSnapshot(lookup: user)
    }

    /// Every account of a kind in the tenant. Without a tenant this throws: the project's accounts
    /// are every run's. So does an answer that holds an account of another tenant.
    func accounts(of kind: AccountSelector.Kind) async throws -> [AccountSnapshot] {
        let tenant = try ownTenant()
        let action = "accounts:batchGet"
        var found: [AccountSnapshot] = []
        var cursors: Set<String> = []
        var cursor: String?
        repeat {
            var query = [URLQueryItem(name: "maxResults", value: "1000")]
            if let cursor {
                query.append(URLQueryItem(name: "nextPageToken", value: cursor))
            }
            let body = try await send(URLRequest(url: try accounts("batchGet").appending(queryItems: query)), action: action)
            guard case .array(let users) = body["users"] ?? .array([]) else {
                throw AuthError.malformedResponse(action: action)
            }
            for user in users {
                guard case .object(let user) = user, user["tenantId"] == .string(tenant) else {
                    throw AuthError.malformedResponse(action: action)
                }
                if Self.isOf(kind, user) {
                    found.append(try AccountSnapshot(lookup: user))
                }
            }
            cursor = nil
            if case .string(let next) = body["nextPageToken"], !next.isEmpty {
                guard cursors.insert(next).inserted else {
                    throw AuthError.malformedResponse(action: action)
                }
                cursor = next
            }
        } while cursor != nil
        return found
    }

    /// The emulator marks no record as anonymous. One is an account that has signed in
    /// (`lastRefreshAt`) with nothing to sign in with: no email, phone, password or linked provider,
    /// and no custom token (`customAuth`). An admin-made account without a credential never signed in.
    static func isOf(_ kind: AccountSelector.Kind, _ user: [String: JSONValue]) -> Bool {
        switch kind {
        case .anonymous:
            guard user["lastRefreshAt"] != nil, user["customAuth"] != .bool(true) else {
                return false
            }
            if case .array(let linked) = user["providerUserInfo"], !linked.isEmpty {
                return false
            }
            return ["email", "phoneNumber", "passwordHash"].allSatisfy { user[$0] == nil }
        }
    }

    func update(localId: String, _ fields: [String: JSONValue]) async throws {
        try await post("update", fields.merging(["localId": .string(localId)]) { _, new in new })
    }

    func delete(localId: String) async throws {
        try await post("delete", ["localId": .string(localId)])
    }

    /// Creates an account with an email and password and returns its id. The emulator ignores
    /// custom attributes here; set them with `update` afterwards.
    func signUp(email: String, password: String) async throws -> String {
        let body = try await post(nil, ["email": .string(email), "password": .string(password)])
        guard case .string(let localId) = body["localId"] else {
            throw AuthError.malformedResponse(action: "accounts")
        }
        return localId
    }

    /// Recreates a deleted account with its original id and fields, then its password.
    func recreate(_ snapshot: AccountSnapshot) async throws {
        let body = try await post("batchCreate", ["users": .array([.object(snapshot.record)])])
        if case .array(let errors) = body["error"], !errors.isEmpty {
            throw AuthError.emulatorRefused(
                action: "accounts:batchCreate", status: 200, reason: "\(errors.count) account(s) not created")
        }
        if let password = snapshot.password {
            try await update(localId: snapshot.localId, ["password": .string(password)])
        }
    }

    @discardableResult
    private func post(_ action: String?, _ fields: [String: JSONValue]) async throws -> [String: JSONValue] {
        let url = try accounts(action)
        let action = action.map { "accounts:\($0)" } ?? "accounts"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(fields))
        return try await send(request, action: action)
    }

    /// Sends an admin request and returns the JSON object it answers with.
    private func send(_ request: URLRequest, action: String) async throws -> [String: JSONValue] {
        var request = request
        request.timeoutInterval = 10
        request.setValue("Bearer owner", forHTTPHeaderField: "Authorization")
        Self.logger.debugPublic("Calling \(action) project=\(projectId) tenant=\(tenant ?? "-")")
        let (data, response) = try await transport.send(request)
        let body = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard (200..<300).contains(response.statusCode) else {
            var reason: String?
            if case .object(let object) = body, case .object(let error) = object["error"],
                case .string(let message) = error["message"]
            {
                reason = message
            }
            throw AuthError.emulatorRefused(action: action, status: response.statusCode, reason: reason)
        }
        guard case .object(let object) = body else {
            throw AuthError.malformedResponse(action: action)
        }
        Self.logger.debugPublic("\(action) answered \(response.statusCode)")
        return object
    }
}
