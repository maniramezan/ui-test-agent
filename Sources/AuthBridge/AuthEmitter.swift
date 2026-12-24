import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

public typealias AuthEmitRequest = EmitRequest

/// Answers amoo's `emit` verb: for the `test-routes` provider, the code a generated test needs to
/// run in a backend session of its own and to call the backend's test routes for `auth.*` steps;
/// for either provider, a step's call to the app's own helper when `auth.generatedTests` has a
/// template for it.
///
/// It writes Swift for XCUITest and Kotlin for Espresso and Compose. The `firebase-emulator`
/// provider writes setup only with `tenantPerRun`, a tenant id per test and the launch keys that
/// carry it, and answers `ok: false` for an untemplated step.
///
/// With `"session": "harness"` in the platform's `auth.generatedTests`, the app's harness owns the
/// tenant or session: setup only declares `authSession` from the harness's id (and, for
/// `test-routes`, the helpers that send it), and teardown writes nothing.
public struct AuthEmitter: Sendable {
    public static let supportedFrameworks: Set<String> = ["xcuitest", "espresso", "compose"]

    private static let logger = Logger.forType(subsystem: "UITestAgent", AuthEmitter.self)

    private let environment: [String: String]
    private let currentDirectory: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath)
    ) {
        self.environment = environment
        self.currentDirectory = currentDirectory
    }

    public func handle(_ request: EmitRequest) -> EmitReply {
        var reply = answer(request)
        reply.protocol = request.protocol == 1 ? request.replyProtocol : 1
        return reply
    }

    private func answer(_ request: EmitRequest) -> EmitReply {
        let context = "verb=emit framework=\(request.framework) phase=\(request.phase)"
        Self.logger.infoPublic("Handling \(context)")
        guard request.protocol == 1 else {
            return .unsupported("amoo sent protocol \(request.protocol); this extension speaks 1")
        }
        guard Self.supportedFrameworks.contains(request.framework) else {
            return .unsupported("amoo-ext-auth does not generate \(request.framework) code")
        }
        if let refusal = request.refusingMappedConfig(["auth_config", "moq_config"]) {
            return refusal
        }
        let kotlin = request.isKotlin
        var expressions = EmitExpressions.none
        do {
            let config = try config(vars: request.vars ?? [:])
            let platform = kotlin ? "android" : "ios"
            let harnessSession = config.harnessSessionId(platform: platform)
            // Checked in every phase: amoo's `--allow-incomplete` drops a refused setup without a trace.
            if let refusal = Self.launchRefusal(
                config, harnessLaunches: request.harnessLaunchesApp, kotlin: kotlin, harnessSession: harnessSession)
            {
                Self.logger.infoPublic("Refused \(context): launch owner, session=\(harnessSession == nil ? "test" : "harness")")
                return .unsupported(refusal)
            }
            var request = request
            if let sent = request.step {
                (request.step, expressions) = try EmitExpressions.preparing(sent)
            }
            var templateKey: String?
            if request.phase == "step", let step = request.step, AuthHandler.steps.contains(step.tool) {
                let selector = try AuthArgumentCheck.selector(of: step.tool, in: step.arguments ?? [:])
                // As in a run: the generated call would reach other runs' accounts too.
                if selector.argument == .kind, !config.hasRunPool {
                    throw AuthError.noRunPool(config.provider)
                }
                let key = selector.argument.configKey(for: step.tool)
                templateKey = key
                if let template = config.generatedTests?[platform]?[key] {
                    return expressions.placing(in: Self.templated(selector, template: template, kotlin: kotlin))
                }
            }
            guard config.provider == .testRoutes else {
                // The emulator makes a tenant when the app first names it, so a test of its own
                // tenant only needs an id. Without one the provider opens nothing per run.
                if request.phase == "setup", config.hasRunPool {
                    Self.logger.infoPublic("Handled \(context) with a tenant per test, session=\(harnessSession == nil ? "test" : "harness")")
                    if let harnessSession {
                        return harnessSetup(config, id: harnessSession, kotlin: kotlin)
                    }
                    return kotlin ? kotlinSetup(config, callback: !request.placesKotlinLaunchEnvironment) : setup(config)
                }
                if request.phase == "teardown", config.hasRunPool, kotlin, harnessSession == nil {
                    return kotlinTeardown(config, callback: !request.placesKotlinLaunchEnvironment)
                }
                if request.phase == "setup" || request.phase == "teardown" {
                    Self.logger.infoPublic("Handled \(context) with no code for \(config.provider.rawValue)")
                    return EmitReply()
                }
                return .unsupported(
                    "amoo-ext-auth generates test code for the test-routes provider only, not \(config.provider.rawValue)"
                        + (templateKey.map {
                            ". Add a call to your test harness's own helper as auth.generatedTests.\(platform).\($0) in the per-app config"
                        } ?? "")
                )
            }
            let reply: EmitReply
            switch request.phase {
            case "setup" where harnessSession != nil:
                reply = harnessSetup(config, id: harnessSession ?? "", kotlin: kotlin)
            case "teardown" where harnessSession != nil:
                reply = EmitReply()
            case "setup":
                reply = kotlin ? kotlinSetup(config, callback: !request.placesKotlinLaunchEnvironment) : setup(config)
            case "teardown":
                reply = kotlin ? kotlinTeardown(config, callback: !request.placesKotlinLaunchEnvironment) : teardown(config)
            case "step":
                guard let step = request.step else {
                    throw ArgumentError(name: "step", reason: "missing from the request")
                }
                reply = expressions.placing(in: try self.step(step, config: config, kotlin: kotlin))
            default:
                reply = .unsupported("Unknown emit phase \(request.phase)")
            }
            Self.logger.infoPublic(
                "Handled \(context) ok=\(reply.ok ?? true) session=\(harnessSession == nil ? "test" : "harness")")
            return reply
        } catch {
            Self.logger.error("Emit failed", error: error, context: context)
            return .unsupported(expressions.describing(error.localizedDescription))
        }
    }

    /// Why nobody would give the app its launch keys, or nil. A harness that owns the tenant or
    /// session must launch the app, since setup then sets no key; and an XCUITest harness that
    /// launches the app does so before setup could set one, so it must own it.
    private static func launchRefusal(
        _ config: AuthConfig, harnessLaunches: Bool, kotlin: Bool, harnessSession: String?
    ) -> String? {
        let owner = "auth.generatedTests.\(kotlin ? "android" : "ios").\(AuthConfig.sessionOwnerKey)"
        if harnessSession != nil {
            return harnessLaunches
                ? nil
                : "\(owner) \"\(AuthConfig.harnessOwner)\" leaves the auth.launchEnvironment keys to the app's harness, so it needs \(kotlin ? "a test context with a launchWrapper" : "a test context with harnessLaunchesApp: true")"
        }
        guard !kotlin, harnessLaunches, config.launchEnvironment?.isEmpty == false else {
            return nil
        }
        return "the test context has harnessLaunchesApp: true, so the harness launches the app before this setup can set the auth.launchEnvironment keys, and the app would never get them. "
            + (config.hasRunPool
                ? "Set \(owner) to \"\(AuthConfig.harnessOwner)\" and \(AuthConfig.sessionIdKey) beside it, so the harness passes those keys to its own launch"
                : "A harness can pass them itself only with \(config.runPoolKey), which gives \(owner) \"\(AuthConfig.harnessOwner)\" an id to own")
            + "; or generate this test with a context without harnessLaunchesApp, so the generated test launches the app itself"
    }

    /// Setup when the harness owns the tenant or session: no launch key and no id of its own, only
    /// what the steps call. `authSession` is read each time, since the harness may set its id after
    /// the test class is created.
    private func harnessSetup(_ config: AuthConfig, id: String, kotlin: Bool) -> EmitReply {
        guard kotlin else {
            return EmitReply(members: members(config, harnessSession: id))
        }
        return EmitReply(
            imports: config.provider == .testRoutes ? Self.kotlinRouteImports : nil,
            members: kotlinMembers(config, launchKeys: false, callback: false, harnessSession: id))
    }

    /// The per-app config, found as `flow_start` finds it: the flow variables, then the environment.
    private func config(vars: [String: String]) throws -> AuthConfig {
        guard
            let rawPath = PerAppConfig.Source.auth.selection(vars: vars, environment: environment)?.path,
            !rawPath.isEmpty
        else {
            throw ArgumentError(
                name: AuthHandler.configVariable,
                reason:
                    "set the flow variable, or \(AuthHandler.configEnvironmentVariable) when generating, so the test can reach the backend's test routes"
            )
        }
        let url =
            rawPath.hasPrefix("/")
            ? URL(filePath: rawPath)
            : currentDirectory.appending(path: rawPath).standardizedFileURL
        return try AuthConfig.load(from: url)
    }

    /// One fresh session id per test, and the launch keys that make the app join it.
    private func setup(_ config: AuthConfig) -> EmitReply {
        var values = ["baseURL": Self.escaped(config.launchBaseURL(platform: "ios"))]
        if config.hasRunPool {
            values["sessionId"] = "\\(authSession)"
        }
        let lines = (config.launchEnvironment ?? [:]).sorted(by: { $0.key < $1.key }).map { key, template in
            let value = AuthConfig.render(Self.escaped(template), open: "{{", close: "}}", values: values)
            return "app.launchEnvironment[\(Self.literal(key))] = \"\(value)\""
        }
        return EmitReply(members: members(config), lines: lines)
    }

    private func teardown(_ config: AuthConfig) -> EmitReply {
        guard config.sessionHeader != nil, let release = config.routes?[AuthConfig.releaseRoute] else {
            return EmitReply()
        }
        return EmitReply(lines: ["_ = try? authCall(\(Self.literal(release.method)), \(Self.path(of: release, selector: nil)))"])
    }

    /// The app's own helper call for a step, from the config's template: the placeholder becomes
    /// the step's argument as a string literal of the test's language.
    static func templated(_ selector: AccountSelector, template: String, kotlin: Bool) -> EmitReply {
        let line = AuthConfig.render(
            template, open: "{{", close: "}}",
            values: [selector.argument.rawValue: kotlin ? kotlinLiteral(selector.value) : literal(selector.value)])
        guard !kotlin else {
            return EmitReply(lines: [line])
        }
        // The template, not the rendered line: an argument's value never decides what the call needs.
        let words = Set(template.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init))
        var requires: [String] = []
        if words.contains("try") {
            requires.append("throws")
        }
        if words.contains("await") {
            requires.append("async")
        }
        return EmitReply(lines: [line], requires: requires.isEmpty ? nil : requires)
    }

    private func step(_ step: EmitRequest.Step, config: AuthConfig, kotlin: Bool) throws -> EmitReply {
        let selector = try AuthArgumentCheck.selector(of: step.tool, in: step.arguments ?? [:])
        guard AuthHandler.steps.contains(step.tool) else {
            throw ArgumentError(name: "tool", reason: "auth.\(step.tool) is not a step of this build")
        }
        guard let route = config.routes?[selector.argument.configKey(for: step.tool)] else {
            throw AuthError.noRoute(step: step.tool, by: selector.argument)
        }
        if kotlin {
            return EmitReply(lines: [
                "authExpect(\(Self.kotlinLiteral(route.method)), \(Self.kotlinPath(of: route, selector: selector)))"
            ])
        }
        return EmitReply(
            lines: ["try authExpect(\(Self.literal(route.method)), \(Self.path(of: route, selector: selector)))"],
            requires: ["throws"])
    }

    /// `route`'s path around each `{session}`, with the selector filled in. Split before its
    /// value goes in, so no value can be taken for the session.
    private static func pathParts(of route: AuthConfig.Route, selector: AccountSelector?) -> [String] {
        route.path.components(separatedBy: "{session}").map { part in
            TestRoutesClient.path(of: .init(method: route.method, path: part), selector: selector, session: nil)
        }
    }

    /// What `authSession` names, in the comment above it.
    private static func pool(_ config: AuthConfig) -> String {
        config.provider == .firebaseEmulator ? "tenant on the auth emulator" : "data set on the backend"
    }

    // MARK: Kotlin

    /// One fresh session id per test, and the launch keys that make the app join it. amoo's
    /// generated test builds the launch intent itself, so the keys are added by a lifecycle
    /// callback just before the activity's `onCreate` reads them.
    /// With `callback`, an `ActivityLifecycleCallback` adds the launch keys to the activity's
    /// intent; without, they go back as `launch_environment`, read from a member.
    private func kotlinSetup(_ config: AuthConfig, callback: Bool) -> EmitReply {
        let values = ["baseURL": Self.kotlinEscaped(config.launchBaseURL(platform: "android"))]
        let extras = (config.launchEnvironment ?? [:]).sorted(by: { $0.key < $1.key }).map { key, template in
            var value = AuthConfig.render(Self.kotlinEscaped(template), open: "{{", close: "}}", values: values)
            // Last, since the text after the session id decides how it is written.
            if config.hasRunPool {
                value = KotlinReference.joining(value.components(separatedBy: "{{sessionId}}"), with: "authSession")
            }
            return "authLaunchExtras[\(Self.kotlinLiteral(key))] = \"\(value)\""
        }
        var imports = config.provider == .testRoutes ? Self.kotlinRouteImports : []
        var lines: [String] = []
        if !extras.isEmpty, !callback {
            lines = extras
        } else if !extras.isEmpty {
            imports += [
                "androidx.test.runner.lifecycle.ActivityLifecycleCallback",
                "androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry",
                "androidx.test.runner.lifecycle.Stage",
            ]
            lines = extras + ["ActivityLifecycleMonitorRegistry.getInstance().addLifecycleCallback(authLaunchCallback)"]
        }
        if config.hasRunPool {
            imports.append("java.util.UUID")
        }
        var reply = EmitReply(
            imports: imports, members: kotlinMembers(config, launchKeys: !extras.isEmpty, callback: callback), lines: lines)
        if !extras.isEmpty, !callback {
            reply.launchEnvironment = Dictionary(
                uniqueKeysWithValues: (config.launchEnvironment ?? [:]).keys.map { key in
                    (key, "authLaunchExtras.getValue(\(Self.kotlinLiteral(key)))")
                })
        }
        return reply
    }

    private func kotlinTeardown(_ config: AuthConfig, callback: Bool) -> EmitReply {
        var lines: [String] = []
        if callback, !(config.launchEnvironment ?? [:]).isEmpty {
            lines.append("ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(authLaunchCallback)")
        }
        if config.sessionHeader != nil, let release = config.routes?[AuthConfig.releaseRoute] {
            lines.append(
                "runCatching { authCall(\(Self.kotlinLiteral(release.method)), \(Self.kotlinPath(of: release, selector: nil))) }")
        }
        return EmitReply(lines: lines)
    }

    /// What `authCall` needs.
    private static let kotlinRouteImports = ["java.net.HttpURLConnection", "java.net.URL"]

    /// `route`'s path as a Kotlin string literal, with `{session}` read from the test's member.
    static func kotlinPath(of route: AuthConfig.Route, selector: AccountSelector?) -> String {
        "\"\(KotlinReference.joining(pathParts(of: route, selector: selector).map(kotlinEscaped), with: "authSession"))\""
    }

    private func kotlinMembers(
        _ config: AuthConfig, launchKeys: Bool, callback: Bool, harnessSession: String? = nil
    ) -> [String] {
        let base = Self.kotlinEscaped(config.launchBaseURL(platform: "android"))
        var members: [String] = []
        var header = ""
        if let harnessSession {
            members.append(
                """
                /** This test's own \(Self.pool(config)), which the test harness makes and gives the app. */
                private val authSession: String
                    get() = \(harnessSession)
                """)
        } else if config.hasRunPool {
            members.append(
                """
                /** This test's own \(Self.pool(config)), so tests running at the same time don't see each other's changes. */
                private val authSession = UUID.randomUUID().toString()
                """)
        }
        if let sessionHeader = config.sessionHeader {
            header = "\n    connection.setRequestProperty(\(Self.kotlinLiteral(sessionHeader)), authSession)"
        }
        if launchKeys {
            members.append(
                """
                /** Launch keys of this test's backend session, for the activity's intent. */
                private val authLaunchExtras = mutableMapOf<String, String>()
                """)
        }
        if launchKeys, callback {
            members.append(
                """
                private val authLaunchCallback = ActivityLifecycleCallback { activity, stage ->
                    if (stage == Stage.PRE_ON_CREATE) {
                        authLaunchExtras.forEach { (key, value) -> activity.intent.putExtra(key, value) }
                    }
                }
                """)
        }
        guard config.provider == .testRoutes else {
            return members
        }
        members.append(
            """
            /** Calls one of the backend's test routes and returns the status. */
            private fun authCall(method: String, path: String): Int {
                val connection = URL("\(base)" + path).openConnection() as HttpURLConnection
                connection.requestMethod = method
                connection.connectTimeout = 10_000
                connection.readTimeout = 10_000\(header)
                return try {
                    connection.responseCode
                } finally {
                    connection.disconnect()
                }
            }
            """)
        members.append(
            """
            /** Calls one of the backend's test routes and fails the test unless it answers 2xx. */
            private fun authExpect(method: String, path: String) {
                val status = authCall(method, path)
                check(status in 200..299) { "$method $path answered $status" }
            }
            """)
        return members
    }

    // MARK: Swift

    /// `route`'s path as a Swift string literal, with `{session}` read from the test's member.
    static func path(of route: AuthConfig.Route, selector: AccountSelector?) -> String {
        "\"\(pathParts(of: route, selector: selector).map(escaped).joined(separator: "\\(authSession)"))\""
    }

    /// The test's session id and the two helpers that call the backend.
    private func members(_ config: AuthConfig, harnessSession: String? = nil) -> [String] {
        let baseURL = config.baseURL ?? ""
        let base = Self.escaped(baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL)
        var members: [String] = []
        var header = ""
        if let harnessSession {
            members.append(
                """
                /// This test's own \(Self.pool(config)), which the test harness makes and gives the app.
                private var authSession: String { \(harnessSession) }
                """)
        } else if config.hasRunPool {
            members.append(
                """
                /// This test's own \(Self.pool(config)), so tests running at the same time
                /// don't see each other's changes.
                private let authSession = UUID().uuidString.lowercased()
                """)
        }
        if let sessionHeader = config.sessionHeader {
            header = "\n    request.setValue(authSession, forHTTPHeaderField: \(Self.literal(sessionHeader)))"
        }
        guard config.provider == .testRoutes else {
            return members
        }
        members.append(
            """
            /// Calls one of the backend's test routes and returns the status, 0 when it did not answer.
            private func authCall(_ method: String, _ path: String) throws -> Int {
                var request = URLRequest(url: try XCTUnwrap(URL(string: "\(base)" + path)))
                request.httpMethod = method
                request.timeoutInterval = 10\(header)
                let done = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var status = 0
                URLSession.shared.dataTask(with: request) { _, response, _ in
                    status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    done.signal()
                }.resume()
                done.wait()
                return status
            }
            """)
        members.append(
            """
            /// Calls one of the backend's test routes and fails the test unless it answers 2xx.
            private func authExpect(
                _ method: String, _ path: String, file: StaticString = #filePath, line: UInt = #line
            ) throws {
                let status = try authCall(method, path)
                XCTAssertTrue(
                    (200..<300).contains(status), "\\(method) \\(path) answered \\(status)", file: file, line: line)
            }
            """)
        return members
    }

    /// `text` as a Swift string literal.
    static func literal(_ text: String) -> String {
        "\"\(escaped(text))\""
    }

    /// `text` as a Kotlin string literal.
    static func kotlinLiteral(_ text: String) -> String {
        "\"\(kotlinEscaped(text))\""
    }

    /// `text` made safe inside a Kotlin string literal; a `$` in it stays literal text.
    static func kotlinEscaped(_ text: String) -> String {
        escaped(text).replacingOccurrences(of: "$", with: "\\$")
    }

    /// `text` made safe inside a Swift string literal; an interpolation in it stays literal text.
    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
