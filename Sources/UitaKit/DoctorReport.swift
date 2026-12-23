import ExtensionKit
import Foundation
import MoqBridge

/// What `uita doctor` found: one entry per check, and the facts it read on the way.
public struct DoctorReport: Encodable, Sendable, Equatable {
    public enum Status: String, Encodable, Sendable {
        case pass
        case warn
        case fail
    }

    public enum CheckID: String, Encodable, Sendable, CaseIterable {
        case amoo
        case amooCodegen = "amoo-codegen"
        case moqAuthor = "moq-author"
        case extensionMoq = "extension-moq"
        case extensionAuth = "extension-auth"
        case config
        case moqserver
        case moqserverCapabilities = "moqserver-capabilities"
        case moqserverSettings = "moqserver-settings"
        case authBackend = "auth-backend"
    }

    public struct Check: Encodable, Sendable, Equatable {
        public var id: CheckID
        public var status: Status
        /// Set on `warn` and `fail` only.
        public var reason: FailureReason?
        public var message: String

        static func pass(_ id: CheckID, _ message: String) -> Check {
            Check(id: id, status: .pass, reason: nil, message: message)
        }

        static func warn(_ id: CheckID, _ reason: FailureReason, _ message: String) -> Check {
            Check(id: id, status: .warn, reason: reason, message: message)
        }

        static func fail(_ id: CheckID, _ reason: FailureReason, _ message: String) -> Check {
            Check(id: id, status: .fail, reason: reason, message: message)
        }
    }

    public struct Amoo: Encodable, Sendable, Equatable {
        public var path: String?
        public var version: String?
    }

    public struct Extension: Encodable, Sendable, Equatable {
        public var name: String
        public var path: String
        public var version: String?
        /// The flow-extension protocol its `describe` answered with.
        public var `protocol`: Int?
    }

    public struct Moqserver: Encodable, Sendable, Equatable {
        public var version: String?
        public var commit: String?
        public var capabilities: [String]
        /// `GET /_admin/settings` as moqserver answered it.
        public var settings: [String: JSONValue]?
    }

    public let schema = 1
    public internal(set) var checks: [Check] = []
    /// Nil when amoo didn't answer.
    public internal(set) var amoo: Amoo?
    /// The extensions found, whether or not they passed.
    public internal(set) var extensions: [Extension] = []
    /// Nil when no moqserver was asked, or none answered.
    public internal(set) var moqserver: Moqserver?

    /// Whether no check failed; warnings don't count.
    public var ok: Bool {
        !checks.contains { $0.status == .fail }
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case ok
        case checks
        case amoo
        case extensions
        case moqserver
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(ok, forKey: .ok)
        try container.encode(checks, forKey: .checks)
        try container.encodeIfPresent(amoo, forKey: .amoo)
        try container.encode(extensions, forKey: .extensions)
        try container.encodeIfPresent(moqserver, forKey: .moqserver)
    }

    public var text: String {
        var lines = checks.map { check in
            let reason = check.reason.map { " [\($0.rawValue)]" } ?? ""
            return "\(check.status.rawValue) \(check.id.rawValue)\(reason): \(check.message)"
        }
        if !checks.contains(where: { $0.id == .config }) {
            lines.append("No per-app config given, so no server was checked: pass --config <path>.")
        }
        let failed = checks.count { $0.status == .fail }
        let warned = checks.count { $0.status == .warn }
        lines.append("\(ok ? "ok" : "not ok"): \(failed) failed, \(warned) warned, \(checks.count) checked")
        return lines.joined(separator: "\n")
    }
}
