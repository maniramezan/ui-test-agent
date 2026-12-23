import ExtensionKit
import Foundation

/// The app platforms a per-app config can describe.
public enum Platform: String, Codable, CaseIterable, Sendable {
    case ios
    case android
}

/// How the bridge authenticates to moqserver's admin API.
///
/// Credentials are named by environment variable, never stored in the config file.
public enum AdminAuth: Codable, Sendable, Equatable {
    case none
    case bearer(tokenEnv: String)
    case apiKey(header: String, valueEnv: String)

    enum CodingKeys: String, CodingKey, CaseIterable {
        case kind
        case tokenEnv
        case header
        case valueEnv
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "none":
            self = .none
        case "bearer":
            self = .bearer(tokenEnv: try container.decode(String.self, forKey: .tokenEnv))
        case "apiKey":
            self = .apiKey(
                header: try container.decode(String.self, forKey: .header),
                valueEnv: try container.decode(String.self, forKey: .valueEnv)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown adminAuth kind '\(kind)'; expected none, bearer or apiKey"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .kind)
        case .bearer(let tokenEnv):
            try container.encode("bearer", forKey: .kind)
            try container.encode(tokenEnv, forKey: .tokenEnv)
        case .apiKey(let header, let valueEnv):
            try container.encode("apiKey", forKey: .kind)
            try container.encode(header, forKey: .header)
            try container.encode(valueEnv, forKey: .valueEnv)
        }
    }
}

/// One app's mock setup: where moqserver listens, how to reach its admin API, and which launch
/// keys hand the base URL and session to the app on each platform.
public struct AppConfig: Codable, Sendable, Equatable {
    public struct Server: Codable, Sendable, Equatable {
        public var port: Int
        public var adminHost: String
        public var readinessPath: String
        public var readinessTimeoutSeconds: Double
        public var adminAuth: AdminAuth

        /// A day. A longer wait is a typo, and a far larger one doesn't fit a clock's deadline.
        static let maximumReadinessTimeoutSeconds: Double = 86_400

        /// What is wrong with the readiness timeout, as the end of a sentence that names it.
        var readinessTimeoutProblem: String? {
            readinessTimeoutSeconds > 0 && readinessTimeoutSeconds <= Self.maximumReadinessTimeoutSeconds
                ? nil
                : "\(readinessTimeoutSeconds) must be above 0 and at most \(Int(Self.maximumReadinessTimeoutSeconds)) seconds"
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case port
            case adminHost
            case readinessPath
            case readinessTimeoutSeconds
            case adminAuth
        }
    }

    public struct PlatformConfig: Codable, Sendable, Equatable {
        /// The host the app uses to reach moqserver (`10.0.2.2` from an Android emulator).
        public var appHost: String
        /// Whether this platform's runs serve with `--require-session`. Later session checks
        /// need it: without it, session-less calls land in global history.
        public var requireSession: Bool
        /// Launch keys and values. Values may use `{{baseURL}}` and `{{sessionId}}`.
        public var launchEnvironment: [String: String]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case appHost
            case requireSession
            case launchEnvironment
        }
    }

    /// How tests that amoo generates for one platform reach their moqserver session.
    public struct GeneratedTests: Codable, Sendable, Equatable {
        /// Who opens and closes the session in a generated test.
        public enum SessionOwner: String, Codable, Sendable, CaseIterable {
            /// The generated test opens one session per test, gives the app its launch keys and
            /// closes the session in teardown.
            case test
            /// The app's own test harness does all of that, and the generated steps call the
            /// client `client` names.
            case harness
        }

        public var session: SessionOwner
        /// A Swift or Kotlin expression for the harness's blocking `MoqClient`, scoped to the
        /// test's session. Required with `harness`, refused with `test`.
        public var client: String?
        /// A step's recorded `timeout_ms`, as a whole number, to the code the generated test
        /// writes in its place, in the client's unit: a `TimeInterval` in seconds for Swift, a
        /// `Long` in milliseconds for Kotlin. A timeout the map lacks stays a literal.
        public var timeouts: [String: String]?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case session
            case client
            case timeouts
        }

        public init(session: SessionOwner, client: String? = nil, timeouts: [String: String]? = nil) {
            self.session = session
            self.client = client
            self.timeouts = timeouts
        }

        /// Refuses keys it doesn't know, so a misspelt key can't fall back to the test mode.
        public init(from decoder: Decoder) throws {
            let known = Set(CodingKeys.allCases.map(\.stringValue))
            let all = try decoder.container(keyedBy: AnyKey.self)
            if let unknown = all.allKeys.map(\.stringValue).sorted().first(where: { !known.contains($0) }) {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [AnyKey(stringValue: unknown)],
                        debugDescription: "Unknown key '\(unknown)'; expected session, client or timeouts"))
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            session = try container.decode(SessionOwner.self, forKey: .session)
            client = try container.decodeIfPresent(String.self, forKey: .client)
            timeouts = try container.decodeIfPresent([String: String].self, forKey: .timeouts)
        }

        /// The client expression as it can precede `.method(…)`: kept as written when it is a
        /// plain name, member or call chain, else in parentheses so the call binds to all of it.
        public var clientReceiver: String? {
            guard let client = client?.trimmingCharacters(in: .whitespaces) else {
                return nil
            }
            let chain = /[A-Za-z_][A-Za-z0-9_]*(\(\))?(\.[A-Za-z_][A-Za-z0-9_]*(\(\))?)*/
            return client.wholeMatch(of: chain) != nil ? client : "(\(client))"
        }

        func problems(platform: String) -> [String] {
            let prefix = "generatedTests.\(platform)"
            return timeoutProblems(prefix) + sessionProblems(prefix)
        }

        private func timeoutProblems(_ prefix: String) -> [String] {
            (timeouts ?? [:]).sorted(by: { $0.key < $1.key }).compactMap { key, code in
                if Int(key).map({ $0 > 0 }) != true || key.hasPrefix("+") || key.hasPrefix("0") {
                    return "\(prefix).timeouts key \"\(key)\" must be a recorded timeout_ms, a whole number of milliseconds above 0"
                }
                let trimmed = code.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || code.contains(where: \.isNewline) {
                    return "\(prefix).timeouts[\"\(key)\"] must be one line of code"
                }
                if trimmed.split(whereSeparator: \.isWhitespace).first == "await" {
                    return "\(prefix).timeouts[\"\(key)\"] must not await: the steps that take it are synchronous"
                }
                return nil
            }
        }

        private func sessionProblems(_ prefix: String) -> [String] {
            switch session {
            case .test:
                return client == nil ? [] : ["\(prefix).client is only for session \"harness\""]
            case .harness:
                guard let client = client?.trimmingCharacters(in: .whitespaces), !client.isEmpty else {
                    return ["\(prefix).client is required with session \"harness\""]
                }
                if client.contains(where: \.isNewline) {
                    return ["\(prefix).client must be one line"]
                }
                let first = client.split(whereSeparator: { $0.isWhitespace || $0 == "!" || $0 == "?" }).first ?? ""
                if first == "try" || first == "await" {
                    return [
                        "\(prefix).client must not start with \(first): it names the harness's blocking MoqClient, and the generated steps add any try they need"
                    ]
                }
                if client.hasSuffix("?") {
                    return ["\(prefix).client must not end with ?: it must name a MoqClient, not an optional one"]
                }
                return []
            }
        }
    }

    public var app: String
    public var server: Server
    public var platforms: [String: PlatformConfig]
    /// Per platform (`ios`, `android`), who owns the session in tests amoo generates. Absent:
    /// the generated test owns it.
    public var generatedTests: [String: GeneratedTests]?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case app
        case server
        case platforms
        case generatedTests
    }

    public static func load(from url: URL) throws -> AppConfig {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw BridgeError.configUnreadable(path: url.path, reason: error.localizedDescription)
        }
        // A misspelt key would otherwise be ignored and leave its default in force.
        let unknown = unknownKeys(in: data)
        guard unknown.isEmpty else {
            throw BridgeError.configInvalid(path: url.path, problems: unknown)
        }
        let config: AppConfig
        do {
            config = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw BridgeError.configInvalid(path: url.path, problems: [String(describing: error)])
        }
        let problems = config.problems()
        guard problems.isEmpty else {
            throw BridgeError.configInvalid(path: url.path, problems: problems)
        }
        return config
    }

    /// Everything wrong with the config, empty when it is usable.
    public func problems() -> [String] {
        var problems: [String] = []
        if app.isEmpty {
            problems.append("app is empty")
        }
        if let problem = ServerAddress.portProblem(server.port) {
            problems.append("server.port \(problem)")
        }
        if let problem = ServerAddress.hostProblem(server.adminHost) {
            problems.append("server.adminHost \(problem)")
        }
        if !server.readinessPath.hasPrefix("/") {
            problems.append("server.readinessPath must start with /")
        }
        if let problem = server.readinessTimeoutProblem {
            problems.append("server.readinessTimeoutSeconds \(problem)")
        }
        if platforms.isEmpty {
            problems.append("platforms is empty")
        }
        for (key, platform) in platforms.sorted(by: { $0.key < $1.key }) {
            guard Platform(rawValue: key) != nil else {
                problems.append("platforms.\(key) is not one of \(Platform.allCases.map(\.rawValue))")
                continue
            }
            if let problem = ServerAddress.hostProblem(platform.appHost) {
                problems.append("platforms.\(key).appHost \(problem)")
            }
            var usesSession = false
            for (name, value) in platform.launchEnvironment.sorted(by: { $0.key < $1.key }) {
                let used = LaunchTemplate.placeholders(in: value)
                usesSession = usesSession || used.contains(LaunchTemplate.sessionId)
                for unknown in used where !LaunchTemplate.known.contains(unknown) {
                    problems.append(
                        "platforms.\(key).launchEnvironment.\(name) uses unknown placeholder {{\(unknown)}}"
                    )
                }
            }
            if !usesSession {
                problems.append(
                    "platforms.\(key).launchEnvironment has no {{\(LaunchTemplate.sessionId)}}, so the app would never join its session"
                )
            }
        }
        for (key, generated) in (generatedTests ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard Platform(rawValue: key) != nil else {
                problems.append("generatedTests.\(key) is not one of \(Platform.allCases.map(\.rawValue))")
                continue
            }
            if platforms[key] == nil {
                problems.append("generatedTests.\(key) has no platforms.\(key) entry")
            }
            problems += generated.problems(platform: key)
        }
        return problems
    }

    /// Who owns the session in tests generated for `platform`, and how they describe it.
    public func generatedTestsMode(for platform: Platform) -> String {
        guard let generated = generatedTests?[platform.rawValue] else {
            return "session owned by the generated test (default)"
        }
        switch generated.session {
        case .test:
            return "session owned by the generated test"
        case .harness:
            return "session owned by the harness, client \(generated.client?.trimmingCharacters(in: .whitespaces) ?? "")"
        }
    }

    public func platformConfig(for platform: Platform) throws -> PlatformConfig {
        guard let config = platforms[platform.rawValue] else {
            throw BridgeError.platformNotConfigured(platform: platform.rawValue, app: app)
        }
        return config
    }
}

/// A coding key for any name, to list the keys a JSON object holds.
struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}
