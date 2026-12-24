import Foundation
import OSLog
import SwiftCommons

/// Answers amoo's `emit` verb: the `MoqClient` code a generated test needs for the session a flow
/// run gets from `flow_start`, and for each `moq.*` step. Arguments are read by the same strict
/// readers the steps use, and every request check becomes the `MoqClient` call of the same name,
/// so a flow step and its generated line ask the server the same question.
///
/// It writes Swift for XCUITest and Kotlin for Espresso and Compose.
public struct TestEmitter: Sendable {
    public static let supportedFrameworks: Set<String> = ["xcuitest", "espresso", "compose"]

    private static let logger = Logger.forType(subsystem: "UITestAgent", TestEmitter.self)

    private let environment: [String: String]
    private let currentDirectory: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath)
    ) {
        self.environment = environment
        self.currentDirectory = currentDirectory
    }

    public func handle(_ request: EmitRequest) throws -> EmitReply {
        guard request.protocol == ExtensionReply.protocolVersion else {
            throw BridgeError.unsupportedProtocol(request.protocol)
        }
        var reply = try answer(request)
        reply.protocol = request.replyProtocol
        return reply
    }

    private func answer(_ request: EmitRequest) throws -> EmitReply {
        if let refusal = request.refusingMappedConfig(["moq_config"]) {
            return refusal
        }
        let context = "verb=emit framework=\(request.framework) phase=\(request.phase)"
        Self.logger.infoPublic("Handling \(context)")
        guard Self.supportedFrameworks.contains(request.framework) else {
            return .unsupported("amoo-ext-moq does not generate \(request.framework) code")
        }
        let kotlin = request.isKotlin
        let platform: Platform = kotlin ? .android : .ios
        var session = AppConfig.GeneratedTests.SessionOwner.test
        var expressions = EmitExpressions.none
        do {
            let reply: EmitReply
            switch request.phase {
            case "setup":
                let config = try config(vars: request.vars ?? [:])
                let generated = config.generatedTests?[platform.rawValue]
                if generated?.session == .harness {
                    session = .harness
                    try Self.requireHarnessLaunch(request, platform: platform)
                    // The steps name the client's expectation and key types by leading dot.
                    reply = kotlin ? EmitReply() : EmitReply(imports: ["MoqTestSupport"])
                } else if generated == nil, !kotlin, request.harnessLaunchesApp {
                    reply = .unsupported(Self.unstatedOwnerMessage)
                } else {
                    reply = try kotlin
                        ? kotlinSetup(config, callback: !request.placesKotlinLaunchEnvironment) : swiftSetup(config)
                }
            case "teardown":
                let generated = try Self.generatedTests(optionalConfig(vars: request.vars ?? [:]), request, platform)
                if generated?.session == .harness {
                    session = .harness
                    try Self.requireHarnessLaunch(request, platform: platform)
                    reply = EmitReply()
                } else {
                    reply =
                        kotlin
                        ? EmitReply(
                            lines: (request.placesKotlinLaunchEnvironment
                                ? []
                                : ["ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(moqLaunchCallback)"])
                                + ["moqSession?.closeSession()"])
                        : EmitReply(lines: ["try moqSession?.closeSession()"], requires: ["throws"])
                }
            case "step":
                guard let sent = request.step else {
                    throw BridgeError.invalidArgument(name: "step", reason: "missing from the request")
                }
                let step: EmitRequest.Step
                (step, expressions) = try EmitExpressions.preparing(sent)
                var client = Self.defaultClient
                let generated = try Self.generatedTests(optionalConfig(vars: request.vars ?? [:]), request, platform)
                let timeouts = generated?.timeouts ?? [:]
                if let generated, generated.session == .harness, let receiver = generated.clientReceiver {
                    // Checked again here: amoo's --allow-incomplete drops a refused setup without a trace.
                    session = .harness
                    try Self.requireHarnessLaunch(request, platform: platform)
                    client = receiver
                }
                let arguments = StepArguments(step.arguments ?? [:], accepted: StepCatalog.moq[step.tool])
                reply = expressions.placing(
                    in: kotlin
                        ? try Self.kotlinStep(tool: step.tool, arguments: arguments, client: client, timeouts: timeouts)
                        : try Self.swiftStep(tool: step.tool, arguments: arguments, client: client, timeouts: timeouts))
            default:
                reply = .unsupported("Unknown emit phase \(request.phase)")
            }
            Self.logger.infoPublic(
                "Handled \(context) ok=\(reply.ok ?? true) session=\(session.rawValue) expressions=\(!expressions.isEmpty)")
            return reply
        } catch {
            Self.logger.error("Emit failed", error: error, context: "\(context) session=\(session.rawValue)")
            return .unsupported(expressions.describing(error.localizedDescription))
        }
    }

    /// The accessor the generated test's own setup declares.
    static let defaultClient = "moq()"

    static let unstatedOwnerMessage =
        "the test context says the harness launches the app, so the launch keys this setup sets can't be placed reliably before that launch. Set generatedTests.ios.session in the per-app config to \"harness\" (the harness opens the moqserver session and gives the app its keys) or to \"test\" (to keep this setup anyway)"

    /// The config's entry for `platform`, after the same check setup makes: an XCUITest whose
    /// harness launches the app must say who owns the session. Checked in every phase, since
    /// amoo's `--allow-incomplete` drops a refused setup without a trace.
    private static func generatedTests(
        _ config: AppConfig?, _ request: EmitRequest, _ platform: Platform
    ) throws -> AppConfig.GeneratedTests? {
        let generated = config?.generatedTests?[platform.rawValue]
        if config != nil, generated == nil, !request.isKotlin, request.harnessLaunchesApp {
            throw BridgeError.invalidArgument(name: "generatedTests.ios.session", reason: unstatedOwnerMessage)
        }
        return generated
    }

    /// Harness mode leaves the launch keys to the harness, so the harness must be what launches
    /// the app; otherwise the app would start without its session.
    private static func requireHarnessLaunch(_ request: EmitRequest, platform: Platform) throws {
        guard !request.harnessLaunchesApp else {
            return
        }
        let needs =
            switch request.framework {
            case "xcuitest": "a test context with harnessLaunchesApp: true"
            default: "a test context with a launchWrapper"
            }
        throw BridgeError.invalidArgument(
            name: "generatedTests.\(platform.rawValue).session",
            reason: "\"harness\" leaves the launch keys to the app's harness, so it needs \(needs)"
        )
    }

    // MARK: Config

    /// The per-app config, found as `flow_start` finds it: the flow variable, then the environment.
    private func config(vars: [String: String]) throws -> AppConfig {
        guard let config = try optionalConfig(vars: vars) else {
            throw BridgeError.invalidArgument(
                name: ExtensionHandler.configVariable,
                reason:
                    "set the flow variable, or \(ExtensionHandler.configEnvironmentVariable) when generating, so the test can give the app its launch keys"
            )
        }
        return config
    }

    /// The per-app config when a path is given; nil when none is. A path that doesn't load fails.
    private func optionalConfig(vars: [String: String]) throws -> AppConfig? {
        guard
            let rawPath = PerAppConfig.Source.moq.selection(vars: vars, environment: environment)?.path,
            !rawPath.isEmpty
        else {
            return nil
        }
        let configURL =
            rawPath.hasPrefix("/")
            ? URL(filePath: rawPath)
            : currentDirectory.appending(path: rawPath).standardizedFileURL
        return try AppConfig.load(from: configURL)
    }

    // MARK: Swift setup

    /// Opens one session per test and hands the app the config's launch keys, as `flow_start`
    /// does for a flow run.
    private func swiftSetup(_ config: AppConfig) throws -> EmitReply {
        let platform = try config.platformConfig(for: .ios)

        let auth: String
        switch config.server.adminAuth {
        case .none:
            auth = ""
        case .bearer(let tokenEnv):
            auth = ", auth: .bearer(ProcessInfo.processInfo.environment[\(Self.literal(tokenEnv))] ?? \"\")"
        case .apiKey(let header, let valueEnv):
            auth =
                ", auth: .apiKey(header: \(Self.literal(header)), value: ProcessInfo.processInfo.environment[\(Self.literal(valueEnv))] ?? \"\")"
        }
        var lines = [
            "let moqPort = ProcessInfo.processInfo.environment[\(Self.literal(ExtensionHandler.portEnvironmentVariable))] ?? \"\(config.server.port)\"",
            "let moqAdminURL = try XCTUnwrap(URL(string: \"http://\(Self.escaped(config.server.adminHost)):\\(moqPort)\"))",
            "let moqClient = try MoqClient(baseURL: moqAdminURL\(auth)).createSession()",
            "moqSession = moqClient",
            "let moqSessionID = try XCTUnwrap(moqClient.sessionID)",
            "let moqBaseURL = \"http://\(Self.escaped(platform.appHost)):\\(moqPort)\"",
        ]
        for (key, template) in platform.launchEnvironment.sorted(by: { $0.key < $1.key }) {
            let value = try LaunchTemplate.render(
                Self.escaped(template),
                values: [
                    LaunchTemplate.baseURL: "\\(moqBaseURL)",
                    LaunchTemplate.sessionId: "\\(moqSessionID)",
                ])
            lines.append("app.launchEnvironment[\(Self.literal(key))] = \"\(value)\"")
        }
        return EmitReply(
            imports: ["MoqTestSupport"], members: Self.members, lines: lines, requires: ["throws"])
    }

    static let members = [
        "private var moqSession: MoqClient?",
        """
        /// The moqserver session setUp opened for this test.
        private func moq() throws -> MoqClient {
            try XCTUnwrap(moqSession, "No moqserver session: setUp did not finish")
        }
        """,
    ]

    // MARK: Kotlin setup

    /// Opens one session per test and hands the app the config's launch keys as intent extras.
    /// The test reaches the admin API on the host the app uses.
    ///
    /// amoo's generated test builds the launch intent itself. Without `callback`, the keys go back
    /// as `launch_environment`, read from a member, since amoo puts them in the test body, where
    /// setup's locals are out of scope. With it, an `ActivityLifecycleCallback` adds them just
    /// before the activity's `onCreate` reads its intent, which works because instrumented tests
    /// run in the app's process.
    private func kotlinSetup(_ config: AppConfig, callback: Bool) throws -> EmitReply {
        let platform = try config.platformConfig(for: .android)
        let host = Self.kotlinEscaped(platform.appHost)

        let auth: String
        switch config.server.adminAuth {
        case .none:
            auth = ""
        case .bearer(let tokenEnv):
            auth =
                ", auth = MoqClient.Auth.Bearer(InstrumentationRegistry.getArguments().getString(\(Self.kotlinLiteral(tokenEnv))) ?: \"\")"
        case .apiKey(let header, let valueEnv):
            auth =
                ", auth = MoqClient.Auth.ApiKey(\(Self.kotlinLiteral(header)), InstrumentationRegistry.getArguments().getString(\(Self.kotlinLiteral(valueEnv))) ?: \"\")"
        }
        let portArgument = Self.kotlinLiteral(ExtensionHandler.portEnvironmentVariable)
        var lines = [
            "val moqPort = InstrumentationRegistry.getArguments().getString(\(portArgument)) ?: \"\(config.server.port)\"",
            "val moqBaseUrl = \"http://\(host):$moqPort\"",
            "val moqClient = MoqClient(moqBaseUrl\(auth)).createSession()",
            "moqSession = moqClient",
            "val moqSessionId = checkNotNull(moqClient.sessionId) { \"moqserver returned no session id\" }",
        ]
        for (key, template) in platform.launchEnvironment.sorted(by: { $0.key < $1.key }) {
            let value = [LaunchTemplate.baseURL: "moqBaseUrl", LaunchTemplate.sessionId: "moqSessionId"]
                .reduce(Self.kotlinEscaped(template)) { text, entry in
                    KotlinReference.joining(text.components(separatedBy: "{{\(entry.key)}}"), with: entry.value)
                }
            lines.append("moqLaunchExtras[\(Self.kotlinLiteral(key))] = \"\(value)\"")
        }
        guard callback else {
            var reply = EmitReply(
                imports: Self.kotlinImports.filter { !$0.contains(".lifecycle.") },
                members: Self.kotlinMembers.filter { !$0.contains("ActivityLifecycleCallback") }, lines: lines)
            reply.launchEnvironment = Dictionary(
                uniqueKeysWithValues: platform.launchEnvironment.keys.map { key in
                    (key, "moqLaunchExtras.getValue(\(Self.kotlinLiteral(key)))")
                })
            return reply
        }
        lines.append("ActivityLifecycleMonitorRegistry.getInstance().addLifecycleCallback(moqLaunchCallback)")
        return EmitReply(imports: Self.kotlinImports, members: Self.kotlinMembers, lines: lines)
    }

    static let kotlinImports = [
        "androidx.test.platform.app.InstrumentationRegistry",
        "androidx.test.runner.lifecycle.ActivityLifecycleCallback",
        "androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry",
        "androidx.test.runner.lifecycle.Stage",
        "com.moqserver.testsupport.MoqClient",
    ]

    static let kotlinMembers = [
        "private var moqSession: MoqClient? = null",
        """
        /** Launch keys of this test's moqserver session, for the activity's intent. */
        private val moqLaunchExtras = mutableMapOf<String, String>()
        """,
        """
        private val moqLaunchCallback = ActivityLifecycleCallback { activity, stage ->
            if (stage == Stage.PRE_ON_CREATE) {
                moqLaunchExtras.forEach { (key, value) -> activity.intent.putExtra(key, value) }
            }
        }
        """,
        """
        /** The moqserver session the setup opened for this test. */
        private fun moq(): MoqClient = checkNotNull(moqSession) { "No moqserver session: setup did not finish" }
        """,
    ]

    // MARK: Swift steps

    /// A step's reply. A mark goes in a property, so a later step reaches it from any function
    /// amoo splits the test into, and from `setUp` or a harness's pre-launch hook.
    static func swiftStep(
        tool: String, arguments: StepArguments, client: String = defaultClient, timeouts: [String: String] = [:]
    ) throws -> EmitReply {
        guard tool == "mark" else {
            return EmitReply(
                lines: try lines(tool: tool, arguments: arguments, client: client, timeouts: timeouts), requires: ["throws"])
        }
        var arguments = arguments
        let member = try markVariable(arguments.string("name"), argument: "name")
        try arguments.finish()
        return EmitReply(
            members: ["private var \(member): Double?"], lines: ["\(member) = try \(client).mark()"], requires: ["throws"])
    }

    static func lines(
        tool: String, arguments: StepArguments, client: String = defaultClient, timeouts: [String: String] = [:]
    ) throws -> [String] {
        var arguments = arguments
        switch tool {
        case "activate_scenario":
            let name = try arguments.string("name")
            try arguments.finish()
            return ["try \(client).activateScenario(\(literal(name)))"]

        case "select_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            let variant = try arguments.string("variant")
            let times = try arguments.optionalInt("times", minimum: 1)
            try arguments.finish()
            var call = "try \(client).selectVariant(\(literal(variant)), \(route(endpoint))"
            if let times {
                call += ", times: \(times)"
            }
            return [call + ")"]

        case "reset_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            try arguments.finish()
            return ["try \(client).resetVariant(\(route(endpoint)))"]

        case "assert_request":
            let endpoint = try arguments.optionalString("endpoint")
            let times = try arguments.optionalInt("times", minimum: 0)
            let headers = try StepRunner.headerPredicates(arguments.array("headers")).map {
                try expectation($0, kotlin: false, of: "headers")
            }
            let parameters = try StepRunner.queryPredicates(arguments.array("query")).map {
                try expectation($0, kotlin: false, of: "query")
            }
            let body = try BodyCondition.parse(arguments.array("body")).map { try swiftCondition($0) }
            let distinct = try RequestKey.parse(arguments.array("distinct"), argument: "distinct").map(swiftKey)
            let increasing = try RequestKey.parse(arguments.array("increasing"), argument: "increasing").map(swiftKey)
            let claims = try arguments.stringMap("claims")
            let since = try swiftSince(&arguments)
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0)
            try arguments.finish()
            // The labels follow the order MoqClient.assertRequest declares them.
            var parts = endpoint.map { ["endpoint: \(literal($0))"] } ?? []
            if let times {
                parts.append("times: \(times)")
            }
            if !headers.isEmpty {
                parts.append("headers: [\(headers.joined(separator: ", "))]")
            }
            if !parameters.isEmpty {
                parts.append("query: [\(parameters.joined(separator: ", "))]")
            }
            if !body.isEmpty {
                parts.append("body: [\(body.joined(separator: ", "))]")
            }
            if !distinct.isEmpty {
                parts.append("distinct: [\(distinct.joined(separator: ", "))]")
            }
            if !increasing.isEmpty {
                parts.append("increasing: [\(increasing.joined(separator: ", "))]")
            }
            if !claims.isEmpty {
                parts.append("claims: \(dictionary(claims))")
            }
            if let since {
                parts.append("since: \(since)")
            }
            if let timeout, timeout > 0 {
                parts.append("timeout: \(timeouts[String(timeout)] ?? seconds(timeout))")
            }
            return ["_ = try \(client).assertRequest(\(parts.joined(separator: ", ")))"]

        case "assert_no_rejected_requests":
            let since = try swiftSince(&arguments)
            try arguments.finish()
            return ["try \(client).assertNoRejectedRequests(\(since.map { "since: \($0)" } ?? ""))"]

        case "assert_all_requests_carry_session":
            let claims = try arguments.stringMap("claims")
            let includeUnattributed = try arguments.optionalBool("include_unattributed") ?? false
            let since = try swiftSince(&arguments)
            try arguments.finish()
            var parts: [String] = []
            if !claims.isEmpty {
                parts.append("claims: \(dictionary(claims))")
            }
            if includeUnattributed {
                parts.append("includeUnattributed: true")
            }
            if let since {
                parts.append("since: \(since)")
            }
            return ["_ = try \(client).assertAllRequestsCarrySession(\(parts.joined(separator: ", ")))"]

        case "assert_session_reached":
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0) ?? 0
            try arguments.finish()
            // With no endpoint and no count, the client's check passes once any request has
            // reached the session.
            return ["_ = try \(client).assertRequest(\(timeout > 0 ? "timeout: \(timeouts[String(timeout)] ?? seconds(timeout))" : ""))"]

        case "assert_no_unmatched_requests":
            try arguments.finish()
            return ["try \(client).assertNoUnmatchedRequests()"]

        default:
            throw BridgeError.invalidArgument(name: "tool", reason: "moq.\(tool) is not a step of this build")
        }
    }

    // MARK: Kotlin steps

    static let headerExpectationImport = "com.moqserver.testsupport.MoqHeaderExpectation"
    static let queryExpectationImport = "com.moqserver.testsupport.MoqQueryExpectation"
    static let bodyExpectationImport = "com.moqserver.testsupport.MoqBodyExpectation"
    static let requestKeyImport = "com.moqserver.testsupport.MoqRequestKey"

    /// The Kotlin client's call for one step, with the imports its expectations need.
    static func kotlinStep(
        tool: String, arguments: StepArguments, client: String = defaultClient, timeouts: [String: String] = [:]
    ) throws -> EmitReply {
        var arguments = arguments
        switch tool {
        case "activate_scenario":
            let name = try arguments.string("name")
            try arguments.finish()
            return EmitReply(lines: ["\(client).activateScenario(\(kotlinLiteral(name)))"])

        case "select_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            let variant = try arguments.string("variant")
            let times = try arguments.optionalInt("times", minimum: 1)
            try arguments.finish()
            var call = "\(client).selectVariant(\(kotlinLiteral(variant)), \(kotlinRoute(endpoint))"
            if let times {
                call += ", times = \(times)"
            }
            return EmitReply(lines: [call + ")"])

        case "reset_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            try arguments.finish()
            return EmitReply(lines: ["\(client).resetVariant(\(kotlinRoute(endpoint)))"])

        case "mark":
            let member = try markVariable(arguments.string("name"), argument: "name")
            try arguments.finish()
            return EmitReply(members: ["private var \(member): Double? = null"], lines: ["\(member) = \(client).mark()"])

        case "assert_request":
            let endpoint = try arguments.optionalString("endpoint")
            let times = try arguments.optionalInt("times", minimum: 0)
            let headers = try StepRunner.headerPredicates(arguments.array("headers")).map {
                try expectation($0, kotlin: true, of: "headers")
            }
            let parameters = try StepRunner.queryPredicates(arguments.array("query")).map {
                try expectation($0, kotlin: true, of: "query")
            }
            let conditions = try BodyCondition.parse(arguments.array("body"))
            let distinct = try RequestKey.parse(arguments.array("distinct"), argument: "distinct")
            let increasing = try RequestKey.parse(arguments.array("increasing"), argument: "increasing")
            let claims = try arguments.stringMap("claims")
            let since = try kotlinSince(&arguments)
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0)
            try arguments.finish()
            // The endpoint is the client's first parameter; every other argument is named.
            var parts = endpoint.map { [kotlinLiteral($0)] } ?? []
            var imports: [String] = []
            if let times {
                parts.append("times = \(times)")
            }
            if !headers.isEmpty {
                parts.append("headers = listOf(\(headers.joined(separator: ", ")))")
                imports.append(headerExpectationImport)
            }
            if !claims.isEmpty {
                parts.append("claims = \(kotlinMap(claims))")
            }
            if let since {
                parts.append("since = \(since)")
            }
            if let timeout, timeout > 0 {
                parts.append("timeoutMillis = \(timeouts[String(timeout)] ?? String(timeout))")
            }
            if !parameters.isEmpty {
                parts.append("query = listOf(\(parameters.joined(separator: ", ")))")
                imports.append(queryExpectationImport)
            }
            if !conditions.isEmpty {
                var json = Set<String>()
                let body = try conditions.map { try kotlinCondition($0, json: &json) }
                parts.append("body = listOf(\(body.joined(separator: ", ")))")
                imports.append(bodyExpectationImport)
                imports += json.sorted().map { "kotlinx.serialization.json.\($0)" }
            }
            if !distinct.isEmpty {
                parts.append("distinct = listOf(\(distinct.map(kotlinKey).joined(separator: ", ")))")
            }
            if !increasing.isEmpty {
                parts.append("increasing = listOf(\(increasing.map(kotlinKey).joined(separator: ", ")))")
            }
            if !distinct.isEmpty || !increasing.isEmpty {
                imports.append(requestKeyImport)
            }
            return EmitReply(
                imports: imports.isEmpty ? nil : imports,
                lines: ["\(client).assertRequest(\(parts.joined(separator: ", ")))"])

        case "assert_no_rejected_requests":
            let since = try kotlinSince(&arguments)
            try arguments.finish()
            return EmitReply(lines: ["\(client).assertNoRejectedRequests(\(since.map { "since = \($0)" } ?? ""))"])

        case "assert_all_requests_carry_session":
            let claims = try arguments.stringMap("claims")
            let includeUnattributed = try arguments.optionalBool("include_unattributed") ?? false
            let since = try kotlinSince(&arguments)
            try arguments.finish()
            var parts: [String] = []
            if !claims.isEmpty {
                parts.append("claims = \(kotlinMap(claims))")
            }
            if includeUnattributed {
                parts.append("includeUnattributed = true")
            }
            if let since {
                parts.append("since = \(since)")
            }
            return EmitReply(lines: ["\(client).assertAllRequestsCarrySession(\(parts.joined(separator: ", ")))"])

        case "assert_session_reached":
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0) ?? 0
            try arguments.finish()
            return EmitReply(lines: ["\(client).assertRequest(\(timeout > 0 ? "timeoutMillis = \(timeouts[String(timeout)] ?? String(timeout))" : ""))"])

        case "assert_no_unmatched_requests":
            try arguments.finish()
            return EmitReply(lines: ["\(client).assertNoUnmatchedRequests()"])

        default:
            throw BridgeError.invalidArgument(name: "tool", reason: "moq.\(tool) is not a step of this build")
        }
    }

    /// `since` for Kotlin, where a `Double` parameter refuses an integer literal. The client's
    /// `since` is optional, so a mark's property is unwrapped: unset, it would check every request.
    private static func kotlinSince(_ arguments: inout StepArguments) throws -> String? {
        switch try since(&arguments) {
        case nil:
            return nil
        case .seconds(let value):
            return String(value)
        case .mark(let member):
            return "checkNotNull(\(member))"
        }
    }

    // MARK: Shared pieces

    /// What a `since` argument names.
    private enum Since {
        /// Unix seconds, written in Swift's canonical form, which Kotlin also reads as a `Double`.
        case seconds(Double)
        /// The property a `moq.mark` of that name set.
        case mark(String)
    }

    /// `since` for Swift. The step's leading `try` covers the unwrap, which keeps an unset mark
    /// from passing as a check of every request.
    private static func swiftSince(_ arguments: inout StepArguments) throws -> String? {
        switch try since(&arguments) {
        case nil:
            nil
        case .seconds(let value):
            String(value)
        case .mark(let member):
            "XCTUnwrap(\(member))"
        }
    }

    private static func since(_ arguments: inout StepArguments) throws -> Since? {
        switch arguments.value("since") {
        case nil, .null:
            return nil
        case .number(let value) where value.isFinite:
            return .seconds(value)
        case .string(let text):
            if let seconds = Double(text) {
                guard seconds.isFinite else {
                    throw BridgeError.invalidArgument(name: "since", reason: "must be a mark name or a number")
                }
                return .seconds(seconds)
            }
            return .mark(try markVariable(text, argument: "since"))
        default:
            throw BridgeError.invalidArgument(name: "since", reason: "must be a mark name or a number")
        }
    }

    /// One wire predicate (`{name, present | scheme | fingerprintOf | equals}`) as the client's
    /// expectation: `MoqHeaderExpectation` for `headers`, `MoqQueryExpectation` for `query`.
    private static func expectation(_ predicate: JSONValue, kotlin: Bool, of argument: String) throws -> String {
        guard case .object(let fields) = predicate, case .string(let name) = fields["name"] else {
            throw BridgeError.invalidArgument(name: argument, reason: "needs a non-empty name")
        }
        let type = argument == "query" ? "MoqQueryExpectation" : "MoqHeaderExpectation"
        func make(_ swiftCase: String, _ kotlinCase: String, _ value: String?, label: String = "") -> String {
            if kotlin {
                let arguments = ([name] + (value.map { [$0] } ?? [])).map(kotlinLiteral)
                return "\(type).\(kotlinCase)(\(arguments.joined(separator: ", ")))"
            }
            return ".\(swiftCase)(\(literal(name))\(value.map { ", \(label)\(literal($0))" } ?? ""))"
        }
        if case .bool(let present) = fields["present"] {
            return present ? make("present", "Present", nil) : make("absent", "Absent", nil)
        }
        if case .string(let scheme) = fields["scheme"] {
            return make("scheme", "Scheme", scheme)
        }
        if case .string(let credential) = fields["fingerprintOf"] {
            return make("fingerprint", "Fingerprint", credential, label: "of: ")
        }
        if case .string(let value) = fields["equals"] {
            return make("equals", "Equals", value)
        }
        throw BridgeError.invalidArgument(name: argument, reason: "has a predicate this build can't write")
    }

    // MARK: Body conditions and request keys

    /// A body condition as a chain of `MoqBodyExpectation`s: its operators joined with `and`, in
    /// `BodyCondition.Operator` order, then the quantifier, then `ignoringCase()`.
    static func swiftCondition(_ condition: BodyCondition) throws -> String {
        let path = literal(condition.path)
        let parts = try condition.operators.map { op, value throws -> String in
            switch op {
            case .present:
                return value == .bool(false) ? ".absent(\(path))" : ".present(\(path))"
            case .equals: return ".equals(\(path), \(swiftJSON(value)))"
            case .in: return ".oneOf(\(path), \(swiftJSON(value)))"
            case .contains: return ".contains(\(path), \(swiftText(value)))"
            case .startsWith: return ".startsWith(\(path), \(swiftText(value)))"
            case .endsWith: return ".endsWith(\(path), \(swiftText(value)))"
            case .matchesRegex: return ".matchesRegex(\(path), \(swiftText(value)))"
            case .gt: return ".greaterThan(\(path), \(swiftJSON(value)))"
            case .gte: return ".atLeast(\(path), \(swiftJSON(value)))"
            case .lt: return ".lessThan(\(path), \(swiftJSON(value)))"
            case .lte: return ".atMost(\(path), \(swiftJSON(value)))"
            case .type: return ".type(\(path), .\(try stringValue(value)))"
            case .length: return ".length(\(path), \(swiftJSON(value)))"
            case .fingerprintOf: return ".fingerprint(\(path), of: \(swiftText(value)))"
            }
        }
        guard let first = parts.first else {
            throw BridgeError.invalidArgument(name: "body", reason: "a condition needs an operator")
        }
        var chain = first + parts.dropFirst().map { ".and(\($0))" }.joined()
        if let quantifier = condition.quantifier {
            chain += ".\(quantifier)()"
        }
        if condition.ignoreCase {
            chain += ".ignoringCase()"
        }
        return chain
    }

    /// A value for a client parameter typed `String`: a plain string literal, so code amoo sends
    /// in its place stays a `String` (`swiftJSON` would wrap it for a `MoqJSONValue`).
    static func swiftText(_ value: JSONValue) -> String {
        if case .string(let text) = value {
            return literal(text)
        }
        return swiftJSON(value)
    }

    /// A JSON value as a `MoqJSONValue` literal.
    static func swiftJSON(_ value: JSONValue) -> String {
        switch value {
        // Code amoo sends is a `String`, which a `MoqJSONValue` takes only as `.string(…)`.
        case .string(let text) where EmitExpressions.isPlaceholder(text): ".string(\(literal(text)))"
        case .string(let text): literal(text)
        case .number(let number): numberLiteral(number)
        case .bool(let flag): flag ? "true" : "false"
        case .null: "nil"
        case .array(let items): "[" + items.map(swiftJSON).joined(separator: ", ") + "]"
        case .object(let members) where members.isEmpty: "[:]"
        case .object(let members):
            "[" + members.sorted(by: { $0.key < $1.key }).map { "\(literal($0.key)): \(swiftJSON($0.value))" }
                .joined(separator: ", ") + "]"
        }
    }

    static func swiftKey(_ key: RequestKey) -> String {
        ".\(key.source)(\(literal(key.name)))"
    }

    /// A body condition as `MoqBodyExpectation` calls; `json` collects the kotlinx JSON types used.
    static func kotlinCondition(_ condition: BodyCondition, json: inout Set<String>) throws -> String {
        let path = kotlinLiteral(condition.path)
        let type = "MoqBodyExpectation"
        var parts: [String] = []
        for (op, value) in condition.operators {
            let part: String
            switch op {
            case .present:
                part = value == .bool(false) ? "\(type).absent(\(path))" : "\(type).present(\(path))"
            case .equals:
                switch value {
                case .string, .number, .bool:
                    part = "\(type).equalTo(\(path), \(try kotlinScalar(value)))"
                default:
                    part = "\(type).equalTo(\(path), \(try kotlinJSON(value, json: &json)))"
                }
            case .in:
                guard case .array(let items) = value else {
                    throw BridgeError.invalidArgument(name: "body", reason: "in must be an array")
                }
                part = "\(type).oneOf(\(path), listOf(\(try items.map { try kotlinJSON($0, json: &json) }.joined(separator: ", "))))"
            case .contains: part = "\(type).contains(\(path), \(try kotlinScalar(value)))"
            case .startsWith: part = "\(type).startsWith(\(path), \(try kotlinScalar(value)))"
            case .endsWith: part = "\(type).endsWith(\(path), \(try kotlinScalar(value)))"
            case .matchesRegex: part = "\(type).matchesRegex(\(path), \(try kotlinScalar(value)))"
            case .gt: part = "\(type).greaterThan(\(path), \(try kotlinScalar(value)))"
            case .gte: part = "\(type).atLeast(\(path), \(try kotlinScalar(value)))"
            case .lt: part = "\(type).lessThan(\(path), \(try kotlinScalar(value)))"
            case .lte: part = "\(type).atMost(\(path), \(try kotlinScalar(value)))"
            case .type: part = "\(type).type(\(path), \(type).JsonType.\(try stringValue(value).uppercased()))"
            case .length: part = "\(type).length(\(path), \(try kotlinScalar(value)))"
            case .fingerprintOf: part = "\(type).fingerprint(\(path), \(try kotlinScalar(value)))"
            }
            parts.append(part)
        }
        guard let first = parts.first else {
            throw BridgeError.invalidArgument(name: "body", reason: "a condition needs an operator")
        }
        var chain = first + parts.dropFirst().map { ".and(\($0))" }.joined()
        if let quantifier = condition.quantifier {
            chain += ".\(quantifier)()"
        }
        if condition.ignoreCase {
            chain += ".ignoringCase()"
        }
        return chain
    }

    /// A string, number or boolean as a plain Kotlin literal, for the clients' typed overloads.
    private static func kotlinScalar(_ value: JSONValue) throws -> String {
        switch value {
        case .string(let text): kotlinLiteral(text)
        case .number(let number): numberLiteral(number)
        case .bool(let flag): flag ? "true" : "false"
        default: throw BridgeError.invalidArgument(name: "body", reason: "expected a string, number or boolean")
        }
    }

    /// A JSON value as a kotlinx `JsonElement`.
    static func kotlinJSON(_ value: JSONValue, json: inout Set<String>) throws -> String {
        switch value {
        case .string, .number, .bool:
            json.insert("JsonPrimitive")
            return "JsonPrimitive(\(try kotlinScalar(value)))"
        case .null:
            json.insert("JsonNull")
            return "JsonNull"
        case .array(let items):
            json.insert("JsonArray")
            if items.isEmpty {
                return "JsonArray(emptyList())"
            }
            return "JsonArray(listOf(\(try items.map { try kotlinJSON($0, json: &json) }.joined(separator: ", "))))"
        case .object(let members):
            json.insert("JsonObject")
            if members.isEmpty {
                return "JsonObject(emptyMap())"
            }
            let pairs = try members.sorted(by: { $0.key < $1.key }).map {
                "\(kotlinLiteral($0.key)) to \(try kotlinJSON($0.value, json: &json))"
            }
            return "JsonObject(mapOf(\(pairs.joined(separator: ", "))))"
        }
    }

    static func kotlinKey(_ key: RequestKey) -> String {
        "MoqRequestKey.\(key.source.prefix(1).uppercased() + key.source.dropFirst())(\(kotlinLiteral(key.name)))"
    }

    /// A number as both languages write it: a whole number without a fraction, any other in its
    /// shortest exact form (`1.5`, `1e-07`). `BodyCondition` refuses whole numbers of 2^53 or more.
    static func numberLiteral(_ number: Double) -> String {
        if number.rounded() == number, abs(number) < BodyCondition.exactLimit {
            return String(Int64(number))
        }
        return String(number)
    }

    private static func stringValue(_ value: JSONValue) throws -> String {
        guard case .string(let text) = value else {
            throw BridgeError.invalidArgument(name: "body", reason: "expected a string")
        }
        return text
    }

    private static func route(_ endpoint: EndpointRef) -> String {
        var route = "for: \(literal(endpoint.method)), path: \(literal(endpoint.path))"
        if let operation = endpoint.operation {
            route += ", operation: \(literal(operation))"
        }
        return route
    }

    private static func kotlinRoute(_ endpoint: EndpointRef) -> String {
        var route = "\(kotlinLiteral(endpoint.method)), \(kotlinLiteral(endpoint.path))"
        if let operation = endpoint.operation {
            route += ", operation = \(kotlinLiteral(operation))"
        }
        return route
    }

    /// The property that holds a mark: `moqMark` and the name's ASCII words in camelCase, so it
    /// matches `[a-z][A-Za-z0-9]*` as naming lint rules want. Any other ASCII character separates
    /// words: `before-delete`, `before_delete` and `beforeDelete` all become `moqMarkBeforeDelete`.
    /// A name with a character outside ASCII, no letter or digit, or that reads as a number is
    /// refused. `emit` sees one step at a time, so names that share a property, and a name set
    /// twice when amoo lacks `codegen.member_dedupe`, are caught by `uita lint --for-generation`.
    public static func markVariable(_ name: String, argument: String = "name") throws -> String {
        let alphanumeric: (Character) -> Bool = { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let words = name.split { !alphanumeric($0) }
        guard name.allSatisfy(\.isASCII), !words.isEmpty else {
            throw BridgeError.invalidArgument(
                name: argument,
                reason: "\"\(name)\" can't name a property in a generated test: use ASCII letters and digits, with - or _ between words")
        }
        // A run finds such a mark by name, but a generated `since` reads it as Unix seconds.
        guard Double(name) == nil else {
            throw BridgeError.invalidArgument(
                name: argument,
                reason: "\"\(name)\" reads as a number, which a generated test's since takes as Unix seconds: give the mark a name with a letter")
        }
        return "moqMark" + words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    private static func seconds(_ milliseconds: Int) -> String {
        let value = Double(milliseconds) / 1000
        return value.rounded() == value ? String(Int(value)) : String(value)
    }

    private static func dictionary(_ values: [String: String]) -> String {
        "[" + values.sorted(by: { $0.key < $1.key }).map { "\(literal($0.key)): \(literal($0.value))" }
            .joined(separator: ", ") + "]"
    }

    private static func kotlinMap(_ values: [String: String]) -> String {
        let pairs = values.sorted(by: { $0.key < $1.key }).map { "\(kotlinLiteral($0.key)) to \(kotlinLiteral($0.value))" }
        return "mapOf(\(pairs.joined(separator: ", ")))"
    }

    /// `text` as a Swift string literal.
    static func literal(_ text: String) -> String {
        "\"\(escaped(text))\""
    }

    /// `text` made safe inside a Swift string literal; an interpolation in it stays literal text.
    static func escaped(_ text: String) -> String {
        escaped(text) { "\\u{\(String($0.value, radix: 16, uppercase: true))}" }
    }

    /// Escapes a backslash, a quote and every control character, which neither language allows
    /// raw in a literal; `control` writes the ones without a short escape.
    private static func escaped(_ text: String, control: (Unicode.Scalar) -> String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: result += control(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// `text` as a Kotlin string literal.
    static func kotlinLiteral(_ text: String) -> String {
        "\"\(kotlinEscaped(text))\""
    }

    /// `text` made safe inside a Kotlin string literal; a `$` in it stays literal text.
    static func kotlinEscaped(_ text: String) -> String {
        let hex = { (scalar: Unicode.Scalar) in String(scalar.value, radix: 16, uppercase: true) }
        return escaped(text) { "\\u" + String(repeating: "0", count: 4 - hex($0).count) + hex($0) }
            .replacingOccurrences(of: "$", with: "\\$")
    }
}
