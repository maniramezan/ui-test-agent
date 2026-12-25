import ExtensionKit
import Foundation

/// The `auth` section of the per-app config: where the flow's account steps act.
public struct AuthConfig: Codable, Sendable, Equatable {
    public enum Provider: String, Codable, Sendable, CaseIterable {
        /// The Firebase Auth emulator's admin routes.
        case firebaseEmulator = "firebase-emulator"
        /// Test-support routes of the app's own backend.
        case testRoutes = "test-routes"
    }

    /// One backend route. `path` may hold `{session}` and its key's selector: `{email}`, `{uid}` or `{kind}`.
    public struct Route: Codable, Sendable, Equatable {
        public var method: String
        public var path: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case method
            case path
        }

        public init(method: String, path: String) {
            self.method = method
            self.path = path
        }
    }

    /// A test account the run makes sure exists before its first step (`firebase-emulator` only).
    public struct DeclaredAccount: Codable, Sendable, Equatable {
        public var email: String
        public var password: String
        /// Custom claims, set as the account's custom attributes.
        public var claims: [String: JSONValue]?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case email
            case password
            case claims
        }

        public init(email: String, password: String, claims: [String: JSONValue]? = nil) {
            self.email = email
            self.password = password
            self.claims = claims
        }

        /// Refuses keys it doesn't know, so a misspelt `claims` can't leave an account without them.
        public init(from decoder: Decoder) throws {
            let known = Set(CodingKeys.allCases.map(\.stringValue))
            let all = try decoder.container(keyedBy: AnyKey.self)
            if let unknown = all.allKeys.map(\.stringValue).sorted().first(where: { !known.contains($0) }) {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath + [AnyKey(stringValue: unknown)],
                        debugDescription: "Unknown key '\(unknown)'; expected email, password or claims"))
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            email = try container.decode(String.self, forKey: .email)
            password = try container.decode(String.self, forKey: .password)
            claims = try container.decodeIfPresent([String: JSONValue].self, forKey: .claims)
        }
    }

    /// An account each run creates for itself at flow start (`firebase-emulator` only), so a flow
    /// that changes or deletes an account never shares one with a parallel run. The flow gets its
    /// email and password as the variables `<name>_email` and `<name>_password`. Nothing deletes
    /// it afterwards; clearing the emulator is up to whoever runs it.
    public struct RunAccount: Codable, Sendable, Equatable {
        public var name: String
        public var password: String
        /// Custom claims, set as the account's custom attributes.
        public var claims: [String: JSONValue]?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name
            case password
            case claims
        }

        public init(name: String, password: String, claims: [String: JSONValue]? = nil) {
            self.name = name
            self.password = password
            self.claims = claims
        }

        public var emailVariable: String { "\(name)_email" }
        public var passwordVariable: String { "\(name)_password" }

        /// A fresh address per run, on a domain reserved for tests. The emulator lowercases it.
        func email(run: String) -> String {
            let suffix = run.lowercased().filter { ($0.isLetter || $0.isNumber) && $0.isASCII }
            return "\(name.replacingOccurrences(of: "_", with: "-"))-\(suffix)@\(AuthConfig.runAccountDomain)"
        }
    }

    public var provider: Provider
    /// `firebase-emulator`: `host:port` of the emulator as this Mac reaches it. Falls back to
    /// `FIREBASE_AUTH_EMULATOR_HOST`.
    public var host: String?
    /// `firebase-emulator`: the emulator project.
    public var projectId: String?
    /// `test-routes`: the backend as this Mac reaches it. Loopback only.
    public var baseURL: String?
    /// `test-routes`: the header that names a run's own data set on the backend. With it, each
    /// run gets a fresh id, sent on every route call and given to the app through
    /// `launchEnvironment`.
    public var sessionHeader: String?
    /// Launch keys for the app. With `test-routes`, values may use `{{sessionId}}` and
    /// `{{baseURL}}`; with `firebase-emulator` and `tenantPerRun`, `{{sessionId}}`, the run's tenant.
    public var launchEnvironment: [String: String]?
    /// `test-routes`: a route per step name (`disable_user`, …) for a step by `email`, with `_by_uid`
    /// or `_by_kind` after it for the other selectors, plus `release`, called at flow
    /// end to drop the run's data set.
    public var routes: [String: Route]?
    /// Per platform (`ios`, `android`), a call template per step for tests amoo generates, under the
    /// same keys as `routes`: the app's own helper, with the step's argument as `{{email}}`,
    /// `{{uid}}` or `{{kind}}`. A step with a
    /// template becomes that call; setup and teardown are unchanged. A `_by_kind` template must also
    /// use `authSession`, the test's own tenant or session id. A platform whose test harness makes
    /// that id and launches the app with it adds `"session": "harness"` and `sessionId`, the Swift or
    /// Kotlin expression that reads it; `authSession` then returns it.
    public var generatedTests: [String: [String: String]]?
    /// `firebase-emulator`: accounts flow_start creates when they are missing.
    public var accounts: [DeclaredAccount]?
    /// `firebase-emulator`: accounts each run creates for itself.
    public var runAccounts: [RunAccount]?
    /// `firebase-emulator`: gives each run a tenant of its own, so no run sees another's accounts.
    /// `accounts` and `runAccounts` are created in it, and the app joins it through
    /// `launchEnvironment`.
    public var tenantPerRun: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case provider
        case host
        case projectId
        case baseURL
        case sessionHeader
        case launchEnvironment
        case routes
        case generatedTests
        case accounts
        case runAccounts
        case tenantPerRun
    }

    /// Whether each run gets a user pool of its own, so its steps can't reach another run's accounts.
    public var hasRunPool: Bool {
        switch provider {
        case .firebaseEmulator: tenantPerRun == true
        case .testRoutes: sessionHeader != nil
        }
    }

    /// Where per-run accounts get their addresses: `.test` is reserved, so none can be real.
    public static let runAccountDomain = "example.test"
    public static let hostEnvironmentVariable = "FIREBASE_AUTH_EMULATOR_HOST"
    public static let releaseRoute = "release"
    static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE"]
    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    public init(
        provider: Provider,
        host: String? = nil,
        projectId: String? = nil,
        baseURL: String? = nil,
        sessionHeader: String? = nil,
        launchEnvironment: [String: String]? = nil,
        routes: [String: Route]? = nil,
        generatedTests: [String: [String: String]]? = nil,
        accounts: [DeclaredAccount]? = nil,
        runAccounts: [RunAccount]? = nil,
        tenantPerRun: Bool? = nil
    ) {
        self.provider = provider
        self.host = host
        self.projectId = projectId
        self.baseURL = baseURL
        self.sessionHeader = sessionHeader
        self.launchEnvironment = launchEnvironment
        self.routes = routes
        self.generatedTests = generatedTests
        self.accounts = accounts
        self.runAccounts = runAccounts
        self.tenantPerRun = tenantPerRun
    }

    private struct File: Decodable {
        let auth: AuthConfig?
    }

    /// Reads and checks the `auth` section of the per-app config file at `url`.
    public static func load(from url: URL) throws -> AuthConfig {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AuthError.configUnreadable(path: url.path, reason: error.localizedDescription)
        }
        // A misspelt key would otherwise be ignored and leave its default in force.
        let unknown = unknownKeys(in: data)
        guard unknown.isEmpty else {
            throw AuthError.configInvalid(path: url.path, problem: unknown.joined(separator: "; "))
        }
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch let error as DecodingError {
            throw AuthError.configInvalid(path: url.path, problem: error.problem)
        } catch {
            throw AuthError.configInvalid(path: url.path, problem: String(describing: error))
        }
        guard let auth = file.auth else {
            throw AuthError.configInvalid(path: url.path, problem: "no auth section")
        }
        if let problem = auth.problem {
            throw AuthError.configInvalid(path: url.path, problem: problem)
        }
        return auth
    }

    /// What is wrong with this section, or nil.
    var problem: String? {
        let providerProblem: String?
        switch provider {
        case .firebaseEmulator:
            providerProblem = emulatorProblem
        case .testRoutes:
            providerProblem = testRoutesProblem
        }
        return providerProblem ?? generatedTestsProblem ?? accountsProblem ?? runAccountsProblem
    }

    private var emulatorProblem: String? {
        guard !(projectId ?? "").isEmpty else {
            return "auth.projectId is empty"
        }
        if let host, !host.isEmpty, let problem = ServerAddress.hostAndPortProblem(host) {
            return "auth.host \(problem)"
        }
        guard tenantPerRun == true else {
            return launchEnvironment?.isEmpty == false
                ? "auth.launchEnvironment on the firebase-emulator provider needs auth.tenantPerRun" : nil
        }
        return launchEnvironmentProblem(placeholders: ["sessionId"])
            ?? (launchesWithSession
                ? nil : "auth.launchEnvironment has no {{sessionId}}, so the app would never join the run's tenant")
    }

    /// Whether a launch key carries the run's id to the app.
    private var launchesWithSession: Bool {
        (launchEnvironment ?? [:]).values.contains {
            Self.placeholders(in: $0, open: "{{", close: "}}").contains("sessionId")
        }
    }

    private func launchEnvironmentProblem(placeholders: Set<String>) -> String? {
        for (key, value) in (launchEnvironment ?? [:]).sorted(by: { $0.key < $1.key }) {
            for placeholder in Self.placeholders(in: value, open: "{{", close: "}}") where !placeholders.contains(placeholder) {
                return "auth.launchEnvironment.\(key) uses unknown placeholder {{\(placeholder)}}"
            }
        }
        return nil
    }

    static let platforms: Set<String> = ["ios", "android"]
    /// The keys of a platform's `generatedTests` that aren't steps: who owns the test's tenant or
    /// session, and the expression that reads its id from that owner.
    static let sessionOwnerKey = "session"
    static let sessionIdKey = "sessionId"
    /// The one owner to state; without the key the generated test owns its tenant or session.
    static let harnessOwner = "harness"

    /// The code that reads the test's tenant or session id from the harness that owns it on
    /// `platform`; nil when the generated test makes its own.
    func harnessSessionId(platform: String) -> String? {
        guard let entry = generatedTests?[platform], entry[Self.sessionOwnerKey] == Self.harnessOwner else {
            return nil
        }
        return entry[Self.sessionIdKey].map(HarnessExpression.grouped)
    }

    private func sessionOwnerProblem(_ entry: [String: String], prefix: String) -> String? {
        let owner = entry[Self.sessionOwnerKey]
        guard owner != nil || entry[Self.sessionIdKey] != nil else {
            return nil
        }
        let ownerKey = "\(prefix).\(Self.sessionOwnerKey)"
        let idKey = "\(prefix).\(Self.sessionIdKey)"
        guard let owner else {
            return "\(idKey) needs \(ownerKey) \"\(Self.harnessOwner)\""
        }
        guard owner == Self.harnessOwner else {
            return "\(ownerKey) must be \"\(Self.harnessOwner)\"; leave it out when the generated test makes its own tenant or session"
        }
        guard hasRunPool else {
            return "\(ownerKey) needs \(runPoolKey): without it a test has no \(poolName) for the harness to own"
        }
        guard let id = entry[Self.sessionIdKey]?.trimmingCharacters(in: .whitespaces), !id.isEmpty else {
            return "\(idKey) is required with \(Self.sessionOwnerKey) \"\(Self.harnessOwner)\": the expression that reads the harness's \(poolName) id"
        }
        guard !id.contains(where: \.isNewline) else {
            return "\(idKey) must be one line"
        }
        if let effect = HarnessExpression.leadingEffect(of: id) {
            return "\(idKey) must not start with \(effect): authSession reads it as a plain String, from code that can't throw or wait"
        }
        guard !id.hasSuffix("?") else {
            return "\(idKey) must not end with ?: it must be a String, not an optional one"
        }
        // The generated test declares `authSession` from this expression, so it would call itself.
        let own = /(?:(?:^|[^\w.])(?:self|this|super)\.|^|[^\w."'])authSession(?!\w|:|\s*=(?!=))/
        guard !id.contains(own) else {
            return "\(idKey) reads authSession, which the generated test declares from this expression; give the harness's own member another name"
        }
        return nil
    }

    /// What `hasRunPool` needs, and what it gives a run.
    var runPoolKey: String { provider == .firebaseEmulator ? "auth.tenantPerRun" : "auth.sessionHeader" }
    private var poolName: String { provider == .firebaseEmulator ? "tenant" : "session" }

    private var generatedTestsProblem: String? {
        for (platform, templates) in (generatedTests ?? [:]).sorted(by: { $0.key < $1.key }) {
            let prefix = "auth.generatedTests.\(platform)"
            guard Self.platforms.contains(platform) else {
                return "\(prefix) is not one of \(Self.platforms.sorted().joined(separator: ", "))"
            }
            if let problem = sessionOwnerProblem(templates, prefix: prefix) {
                return problem
            }
            for (step, template) in templates.sorted(by: { $0.key < $1.key })
            where step != Self.sessionOwnerKey && step != Self.sessionIdKey {
                guard let selector = AccountSelector.Argument.configKeys[step] else {
                    return "\(prefix).\(step) is not a step; use \(AuthHandler.steps.joined(separator: ", ")), or one of them with _by_uid or _by_kind (or \(Self.sessionOwnerKey) and \(Self.sessionIdKey))"
                }
                if let problem = kindProblem(selector, key: "\(prefix).\(step)") {
                    return problem
                }
                let trimmed = template.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !template.contains(where: \.isNewline) else {
                    return "\(prefix).\(step) must be one non-empty line"
                }
                let used = Set(Self.placeholders(in: template, open: "{{", close: "}}"))
                // The step's one argument, always: without it the call could act on another account.
                let argument = selector.rawValue
                if let unknown = used.subtracting([argument]).sorted().first {
                    return "\(prefix).\(step) uses unknown placeholder {{\(unknown)}}; use {{\(argument)}}"
                }
                guard used.contains(argument) else {
                    return "\(prefix).\(step) must use {{\(argument)}}, or the call could act on another account than the step names"
                }
                // Without it the helper can't know which tenant or data set is this test's.
                guard selector != .kind || Self.usesSession(template) else {
                    return "\(prefix).\(step) must pass authSession, the test's own \(poolName) id, to the helper: a kind selects every such account, so the helper may act only there"
                }
                for name in used {
                    for quote in ["\"", "'"] where template.contains("\(quote){{\(name)}}") || template.contains("{{\(name)}}\(quote)") {
                        return "\(prefix).\(step) quotes {{\(name)}}; leave the quotes out, the value is written as a string literal"
                    }
                }
            }
        }
        return nil
    }

    /// Whether a template reads the test's `authSession`; an argument label or a quoted word of that
    /// name doesn't.
    private static func usesSession(_ template: String) -> Bool {
        template.contains(/(?:^|[^\w"'])authSession(?!\w|:|\s*=(?!=))/)
    }

    /// Why a key for a step by `kind` can't be used: only a run with a pool of its own may take one.
    private func kindProblem(_ selector: AccountSelector.Argument, key: String) -> String? {
        guard selector == .kind, !hasRunPool else {
            return nil
        }
        return "\(key) needs \(runPoolKey): a kind selects every such account, other runs' too without a user pool per run"
    }

    private var accountsProblem: String? {
        guard let accounts, !accounts.isEmpty else {
            return nil
        }
        guard provider == .firebaseEmulator else {
            return "auth.accounts are only created on the firebase-emulator provider"
        }
        var seen: Set<String> = []
        for (index, account) in accounts.enumerated() {
            let prefix = "auth.accounts[\(index)]"
            guard !account.email.trimmingCharacters(in: .whitespaces).isEmpty, account.email.contains("@") else {
                return "\(prefix).email must be an email address"
            }
            guard seen.insert(account.email.lowercased()).inserted else {
                return "\(prefix).email is declared twice"
            }
            // The emulator's own minimum; it answers WEAK_PASSWORD below it.
            guard account.password.count >= 6 else {
                return "\(prefix).password must have at least 6 characters"
            }
        }
        return nil
    }

    private var runAccountsProblem: String? {
        guard let runAccounts, !runAccounts.isEmpty else {
            return nil
        }
        guard provider == .firebaseEmulator else {
            return "auth.runAccounts are only created on the firebase-emulator provider"
        }
        var seen: Set<String> = []
        for (index, account) in runAccounts.enumerated() {
            let prefix = "auth.runAccounts[\(index)]"
            guard account.name.wholeMatch(of: /[a-z][a-z0-9_]*/) != nil else {
                return "\(prefix).name must be lowercase letters, digits and _, starting with a letter: it names the variables \(account.emailVariable) and \(account.passwordVariable)"
            }
            // The run id adds 33 characters, and an email's local part holds 64.
            guard account.name.count <= 30 else {
                return "\(prefix).name must have at most 30 characters"
            }
            guard seen.insert(account.name).inserted else {
                return "\(prefix).name is declared twice"
            }
            guard account.password.count >= 6 else {
                return "\(prefix).password must have at least 6 characters"
            }
        }
        return nil
    }

    func launchBaseURL(platform: String?) -> String {
        let base = baseURL ?? ""
        guard platform?.lowercased() == "android", var components = URLComponents(string: base) else {
            return base
        }
        components.host = "10.0.2.2"
        let address = components.string ?? base
        return address.hasSuffix("/") ? String(address.dropLast()) : address
    }

    private var testRoutesProblem: String? {
        guard let baseURL, let url = URL(string: baseURL), let scheme = url.scheme, let host = url.host(),
            ["http", "https"].contains(scheme)
        else {
            return "auth.baseURL must be an http(s) URL"
        }
        guard Self.loopbackHosts.contains(host.lowercased()) else {
            return "auth.baseURL is \(host); test routes are only called on this Mac (127.0.0.1 or localhost)"
        }
        // `URL.port` is nil for a port too large for an Int, so the text is checked.
        let authority = baseURL.dropFirst(scheme.count + "://".count).prefix { !"/?#".contains($0) }
        if let problem = ServerAddress.hostAndPortProblem(String(authority)) {
            return "auth.baseURL's address \(problem)"
        }
        let routes = routes ?? [:]
        guard !routes.isEmpty else {
            return "auth.routes is empty"
        }
        for (name, route) in routes.sorted(by: { $0.key < $1.key }) {
            let selector = AccountSelector.Argument.configKeys[name]
            guard selector != nil || name == Self.releaseRoute else {
                return "auth.routes.\(name) is not a step; use \((AuthHandler.steps + [Self.releaseRoute]).sorted().joined(separator: ", ")), or a step with _by_uid or _by_kind"
            }
            guard Self.methods.contains(route.method) else {
                return "auth.routes.\(name).method must be one of \(Self.methods.sorted().joined(separator: ", "))"
            }
            guard route.path.hasPrefix("/") else {
                return "auth.routes.\(name).path must start with /"
            }
            let used = Self.placeholders(in: route.path, open: "{", close: "}")
            for placeholder in used where placeholder != "session" && placeholder != selector?.rawValue {
                return "auth.routes.\(name).path uses unknown placeholder {\(placeholder)}"
            }
            if let selector {
                guard selector == .email || used.contains(selector.rawValue) else {
                    return "auth.routes.\(name).path must hold {\(selector.rawValue)}, or the call could act on another account than the step names"
                }
                if let problem = kindProblem(selector, key: "auth.routes.\(name)") {
                    return problem
                }
            }
        }
        if let problem = launchEnvironmentProblem(placeholders: ["sessionId", "baseURL"]) {
            return problem
        }
        guard tenantPerRun != true else {
            return "auth.tenantPerRun is only for the firebase-emulator provider; here auth.sessionHeader keeps runs apart"
        }
        if let sessionHeader {
            guard !sessionHeader.isEmpty else {
                return "auth.sessionHeader is empty"
            }
            guard launchesWithSession else {
                return "auth.launchEnvironment has no {{sessionId}}, so the app would never join the run's session"
            }
        } else {
            if launchesWithSession {
                return "auth.launchEnvironment uses {{sessionId}} but auth.sessionHeader is not set"
            }
            if routes[Self.releaseRoute] != nil {
                return "auth.routes.release needs auth.sessionHeader"
            }
        }
        return nil
    }

    /// The names between `open` and `close` markers in `text`, in order.
    static func placeholders(in text: String, open: String, close: String) -> [String] {
        var names: [String] = []
        var rest = Substring(text)
        while let start = rest.range(of: open), let end = rest[start.upperBound...].range(of: close) {
            names.append(String(rest[start.upperBound..<end.lowerBound]))
            rest = rest[end.upperBound...]
        }
        return names
    }

    /// `text` with each `open name close` replaced by its value; an unknown name is left as is.
    static func render(_ text: String, open: String, close: String, values: [String: String]) -> String {
        var result = text
        for (name, value) in values {
            result = result.replacingOccurrences(of: open + name + close, with: value)
        }
        return result
    }

    /// The emulator's `host:port`. A Google host is refused: these steps only ever act on an
    /// emulator.
    public func resolvedHost(environment: [String: String]) throws -> String {
        guard let host = host ?? environment[Self.hostEnvironmentVariable], !host.isEmpty else {
            throw AuthError.hostNotGiven
        }
        if let problem = ServerAddress.hostAndPortProblem(host) {
            throw ArgumentError(name: self.host == nil ? Self.hostEnvironmentVariable : "auth.host", reason: problem)
        }
        // The URL's own host, so another spelling of a Google name can't pass.
        var name = URL(string: "http://\(host)")?.host()?.lowercased() ?? ""
        if name.hasSuffix(".") {
            name.removeLast()
        }
        guard !name.hasSuffix("googleapis.com"), !name.hasSuffix("google.com") else {
            throw AuthError.notAnEmulator(host: host)
        }
        return host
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
