import Foundation
import Testing

@testable import MoqBridge

@Suite("TestEmitter")
struct TestEmitterTests {
    private func configFile(adminAuth: String = #"{"kind":"none"}"#, generatedTests: String? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "moq-\(UUID().uuidString).json")
        let json = """
            {"app":"sample","server":{"port":8080,"adminHost":"127.0.0.1","readinessPath":"/_admin/endpoints",
            "readinessTimeoutSeconds":30,"adminAuth":\(adminAuth)},
            "platforms":{"ios":{"appHost":"127.0.0.1","requireSession":true,"launchEnvironment":
            {"APP_MOCK_BASE_URL":"{{baseURL}}/api","APP_MOCK_SESSION":"{{sessionId}}","APP_FIXED":"say \\"hi\\""}},
            "android":{"appHost":"10.0.2.2","requireSession":true,"launchEnvironment":
            {"APP_MOCK_BASE_URL":"{{baseURL}}/api","APP_MOCK_SESSION":"{{sessionId}}"}}}\(generatedTests.map { ",\"generatedTests\":\($0)" } ?? "")}
            """
        try Data(json.utf8).write(to: url)
        return url
    }

    private func step(_ tool: String, _ arguments: String = "{}") throws -> EmitReply {
        let arguments = try JSONDecoder().decode([String: JSONValue].self, from: Data(arguments.utf8))
        return try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "xcuitest", phase: "step", step: .init(tool: tool, arguments: arguments)))
    }

    @Test("setup opens a session and sets the config's launch keys on the app")
    func setup() throws {
        let url = try configFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let reply = try TestEmitter(environment: ["AMOO_EXT_MOQ_CONFIG": url.path]).handle(
            EmitRequest(framework: "xcuitest", platform: "ios", phase: "setup"))
        #expect(reply.ok == nil)
        #expect(reply.imports == ["MoqTestSupport"])
        #expect(reply.requires == ["throws"])
        #expect(reply.members == TestEmitter.members)
        #expect(
            reply.lines == [
                #"let moqPort = ProcessInfo.processInfo.environment["MOQ_PORT"] ?? "8080""#,
                #"let moqAdminURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(moqPort)"))"#,
                "let moqClient = try MoqClient(baseURL: moqAdminURL).createSession()",
                "moqSession = moqClient",
                "let moqSessionID = try XCTUnwrap(moqClient.sessionID)",
                #"let moqBaseURL = "http://127.0.0.1:\(moqPort)""#,
                #"app.launchEnvironment["APP_FIXED"] = "say \"hi\"""#,
                #"app.launchEnvironment["APP_MOCK_BASE_URL"] = "\(moqBaseURL)/api""#,
                #"app.launchEnvironment["APP_MOCK_SESSION"] = "\(moqSessionID)""#,
            ])
    }

    @Test("setup reads the admin credential from the environment variable the config names")
    func setupWithAuth() throws {
        let url = try configFile(adminAuth: #"{"kind":"bearer","tokenEnv":"MOQ_ADMIN_TOKEN"}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let reply = try TestEmitter(environment: ["AMOO_EXT_MOQ_CONFIG": url.path]).handle(
            EmitRequest(framework: "xcuitest", phase: "setup"))
        #expect(
            reply.lines?.contains(
                #"let moqClient = try MoqClient(baseURL: moqAdminURL, auth: .bearer(ProcessInfo.processInfo.environment["MOQ_ADMIN_TOKEN"] ?? "")).createSession()"#
            ) == true)
    }

    @Test("setup without a config fails with what to set")
    func setupWithoutConfig() throws {
        let reply = try TestEmitter(environment: [:]).handle(EmitRequest(framework: "xcuitest", phase: "setup"))
        #expect(reply.ok == false)
        #expect(reply.message?.contains("AMOO_EXT_MOQ_CONFIG") == true)
    }

    @Test("teardown releases the session")
    func teardown() throws {
        let reply = try TestEmitter(environment: [:]).handle(EmitRequest(framework: "xcuitest", phase: "teardown"))
        #expect(reply.lines == ["try moqSession?.closeSession()"])
        #expect(reply.requires == ["throws"])
    }

    @Test("Each step becomes the MoqClient call of the same name")
    func steps() throws {
        #expect(try step("activate_scenario", #"{"name":"checkout-down"}"#).lines == [
            #"try moq().activateScenario("checkout-down")"#
        ])
        #expect(try step("select_variant", #"{"endpoint":"get /v1/tasks","variant":"server-error","times":"1"}"#).lines == [
            #"try moq().selectVariant("server-error", for: "GET", path: "/v1/tasks", times: 1)"#
        ])
        #expect(try step("select_variant", #"{"endpoint":"POST /graphql","variant":"error","operation":"GetUser"}"#).lines == [
            #"try moq().selectVariant("error", for: "POST", path: "/graphql", operation: "GetUser")"#
        ])
        #expect(try step("reset_variant", #"{"endpoint":"GET /v1/tasks"}"#).lines == [
            #"try moq().resetVariant(for: "GET", path: "/v1/tasks")"#
        ])
        let mark = try step("mark", #"{"name":"before-delete"}"#)
        #expect(mark.members == ["private var moqMarkBeforeDelete: Double?"])
        #expect(mark.lines == ["moqMarkBeforeDelete = try moq().mark()"])
        #expect(mark.requires == ["throws"])
        #expect(try step("assert_no_rejected_requests").lines == ["try moq().assertNoRejectedRequests()"])
        #expect(try step("assert_no_rejected_requests", #"{"since":"before-delete"}"#).lines == [
            "try moq().assertNoRejectedRequests(since: XCTUnwrap(moqMarkBeforeDelete))"
        ])
        #expect(try step("assert_no_unmatched_requests").lines == ["try moq().assertNoUnmatchedRequests()"])
        #expect(try step("assert_all_requests_carry_session").lines == ["_ = try moq().assertAllRequestsCarrySession()"])
        #expect(
            try step("assert_all_requests_carry_session", #"{"claims":{"sub":"user-1"},"include_unattributed":true,"since":1700000000}"#)
                .lines == [
                    #"_ = try moq().assertAllRequestsCarrySession(claims: ["sub": "user-1"], includeUnattributed: true, since: 1700000000.0)"#
                ])
        #expect(try step("assert_session_reached", #"{"timeout_ms":5000}"#).lines == ["_ = try moq().assertRequest(timeout: 5)"])
        #expect(try step("assert_session_reached").lines == ["_ = try moq().assertRequest()"])
        #expect(
            try step(
                "assert_request",
                #"{"endpoint":"GET /v1/tasks","times":1,"query":[{"name":"status","equals":"done"},{"name":"page","present":true},{"name":"cursor","present":false},{"name":"api_key","fingerprint_of":"k-1"}],"claims":{"sub":"user-1"}}"#
            ).lines == [
                #"_ = try moq().assertRequest(endpoint: "GET /v1/tasks", times: 1, query: [.equals("status", "done"), .present("page"), .absent("cursor"), .fingerprint("api_key", of: "k-1")], claims: ["sub": "user-1"])"#
            ])
    }

    @Test("A mark's property is its ASCII words in camelCase, the same in Swift and Kotlin and in since references")
    func markNames() throws {
        let locals = [
            "before-delete": "moqMarkBeforeDelete", "before_delete": "moqMarkBeforeDelete",
            "beforeDelete": "moqMarkBeforeDelete", "Before-Delete": "moqMarkBeforeDelete",
            "before delete": "moqMarkBeforeDelete", "before--delete": "moqMarkBeforeDelete",
            "sign_in": "moqMarkSignIn", "sign-in": "moqMarkSignIn", "before-2": "moqMarkBefore2",
            "2nd-try": "moqMark2ndTry", "x": "moqMarkX", "API_call": "moqMarkAPICall",
        ]
        for (name, local) in locals {
            #expect(try TestEmitter.markVariable(name) == local)
            #expect(local.wholeMatch(of: /moqMark[A-Z0-9][A-Za-z0-9]*/) != nil, "lowerCamel ASCII, as linters want")
            let mark = #"{"name":"\#(name)"}"#
            let since = #"{"since":"\#(name)"}"#
            #expect(try step("mark", mark).lines == ["\(local) = try moq().mark()"])
            #expect(try step("mark", mark).members == ["private var \(local): Double?"])
            #expect(try kotlinStep("mark", mark).lines == ["\(local) = moq().mark()"])
            #expect(try kotlinStep("mark", mark).members == ["private var \(local): Double? = null"])
            #expect(try step("assert_no_rejected_requests", since).lines == ["try moq().assertNoRejectedRequests(since: XCTUnwrap(\(local)))"])
            #expect(
                try kotlinStep("assert_no_rejected_requests", since).lines == ["moq().assertNoRejectedRequests(since = checkNotNull(\(local)))"])
        }
    }

    @Test("Every step that takes since unwraps a mark's property, so an unset mark can't check the whole history")
    func sinceUnwrapsMarks() throws {
        let since = #""since":"before-delete""#
        let swift = [
            "assert_request": "_ = try moq().assertRequest(since: XCTUnwrap(moqMarkBeforeDelete))",
            "assert_no_rejected_requests": "try moq().assertNoRejectedRequests(since: XCTUnwrap(moqMarkBeforeDelete))",
            "assert_all_requests_carry_session": "_ = try moq().assertAllRequestsCarrySession(since: XCTUnwrap(moqMarkBeforeDelete))",
        ]
        let kotlin = [
            "assert_request": "moq().assertRequest(since = checkNotNull(moqMarkBeforeDelete))",
            "assert_no_rejected_requests": "moq().assertNoRejectedRequests(since = checkNotNull(moqMarkBeforeDelete))",
            "assert_all_requests_carry_session": "moq().assertAllRequestsCarrySession(since = checkNotNull(moqMarkBeforeDelete))",
        ]
        for (tool, line) in swift {
            #expect(try step(tool, "{\(since)}").lines == [line])
        }
        for (tool, line) in kotlin {
            #expect(try kotlinStep(tool, "{\(since)}").lines == [line])
        }
    }

    @Test("A mark name a property can't spell is refused, naming the argument")
    func unspellableMarkNames() throws {
        for name in ["✓", "!", "é", "caf\u{e9}", "--"] {
            #expect(throws: BridgeError.self) { try TestEmitter.markVariable(name) }
            let mark = try step("mark", #"{"name":"\#(name)"}"#)
            #expect(mark.ok == false)
            #expect(mark.message?.contains("can't name a property in a generated test") == true)
            #expect(try kotlinStep("assert_no_rejected_requests", #"{"since":"\#(name)"}"#).ok == false)
        }
        for name in ["1", "12", "1e3", "inf"] {
            let mark = try kotlinStep("mark", #"{"name":"\#(name)"}"#)
            #expect(mark.ok == false)
            #expect(mark.message?.contains("reads as a number") == true)
        }
        for (since, written) in ["12": "12.0", "1e3": "1000.0", "12.5": "12.5", "5.": "5.0", ".5": "0.5"] {
            #expect(
                try step("assert_no_rejected_requests", #"{"since":"\#(since)"}"#).lines == [
                    "try moq().assertNoRejectedRequests(since: \(written))"
                ], "a number as text is written in a form both languages read as a Double")
            #expect(
                try kotlinStep("assert_no_rejected_requests", #"{"since":"\#(since)"}"#).lines == [
                    "moq().assertNoRejectedRequests(since = \(written))"
                ])
        }
    }

    @Test("assert_request carries every predicate, one MoqHeaderExpectation per header item")
    func assertRequest() throws {
        let reply = try step(
            "assert_request",
            #"""
            {"endpoint":"GET /v1/tasks","times":1,"claims":{"sub":"user-1"},"since":"before-delete","timeout_ms":1500,
             "headers":[{"name":"Authorization","scheme":"Bearer"},{"name":"Cookie","present":true},
                        {"name":"X-Debug","present":false},{"name":"Authorization","fingerprint_of":"abc"},
                        {"name":"Accept","equals":"application/json"}]}
            """#)
        #expect(
            reply.lines == [
                #"_ = try moq().assertRequest(endpoint: "GET /v1/tasks", times: 1, headers: [.scheme("Authorization", "Bearer"), .present("Cookie"), .absent("X-Debug"), .fingerprint("Authorization", of: "abc"), .equals("Accept", "application/json")], claims: ["sub": "user-1"], since: XCTUnwrap(moqMarkBeforeDelete), timeout: 1.5)"#
            ])
        #expect(reply.requires == ["throws"])
        #expect(try step("assert_request", #"{"endpoint":"DELETE /v1/tasks/{id}","times":0}"#).lines == [
            #"_ = try moq().assertRequest(endpoint: "DELETE /v1/tasks/{id}", times: 0)"#
        ])
    }

    @Test("assert_request without an endpoint leaves the endpoint out of the client's call")
    func assertRequestAnyEndpoint() throws {
        let arguments = #"{"times":0,"since":"signed-out","headers":[{"name":"Authorization","fingerprint_of":"tok"}]}"#
        #expect(try step("assert_request", arguments).lines == [
            #"_ = try moq().assertRequest(times: 0, headers: [.fingerprint("Authorization", of: "tok")], since: XCTUnwrap(moqMarkSignedOut))"#
        ])
        #expect(try kotlinStep("assert_request", arguments).lines == [
            #"moq().assertRequest(times = 0, headers = listOf(MoqHeaderExpectation.Fingerprint("Authorization", "tok")), since = checkNotNull(moqMarkSignedOut))"#
        ])
    }

    @Test("A bad argument, an unknown step or another framework is refused with the reason")
    func refusals() throws {
        let typo = try step("mark", #"{"nmae":"x"}"#)
        #expect(typo.ok == false)
        let unknown = try step("record_traffic")
        #expect(unknown.ok == false)
        #expect(unknown.message?.contains("moq.record_traffic") == true)
        let other = try TestEmitter(environment: [:]).handle(EmitRequest(framework: "flutter", phase: "teardown"))
        #expect(other.ok == false)
        #expect(other.message?.contains("flutter") == true)
    }

    private func kotlinStep(_ tool: String, _ arguments: String = "{}") throws -> EmitReply {
        let arguments = try JSONDecoder().decode([String: JSONValue].self, from: Data(arguments.utf8))
        return try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "compose", platform: "android", phase: "step", step: .init(tool: tool, arguments: arguments)))
    }

    @Test("Kotlin setup opens a session on the host the app uses and adds the launch keys to the activity's intent")
    func kotlinSetup() throws {
        let url = try configFile()
        defer { try? FileManager.default.removeItem(at: url) }
        // The config is found through the flow's variables, as flow_start finds it.
        let reply = try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "compose", platform: "android", phase: "setup", vars: ["moq_config": url.path]))
        #expect(reply.ok == nil)
        #expect(reply.imports == TestEmitter.kotlinImports)
        #expect(reply.members == TestEmitter.kotlinMembers)
        #expect(reply.requires == nil)
        let lines = try #require(reply.lines)
        #expect(lines.first == #"val moqPort = InstrumentationRegistry.getArguments().getString("MOQ_PORT") ?: "8080""#)
        #expect(lines.contains(#"val moqBaseUrl = "http://10.0.2.2:$moqPort""#))
        #expect(lines.contains("val moqClient = MoqClient(moqBaseUrl).createSession()"))
        #expect(lines.contains(#"moqLaunchExtras["APP_MOCK_BASE_URL"] = "$moqBaseUrl/api""#))
        #expect(lines.contains(#"moqLaunchExtras["APP_MOCK_SESSION"] = "$moqSessionId""#))
        #expect(lines.last == "ActivityLifecycleMonitorRegistry.getInstance().addLifecycleCallback(moqLaunchCallback)")

        let teardown = try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "espresso", platform: "android", phase: "teardown"))
        #expect(teardown.lines == [
            "ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(moqLaunchCallback)",
            "moqSession?.closeSession()",
        ])
    }

    @Test(
        "A Kotlin launch key braces a name only when the text after it would continue the name, and leaves user text escaped",
        arguments: [
            ("{{sessionId}}_x", "${moqSessionId}_x"),
            ("{{baseURL}}{{sessionId}}{{baseURL}}v1", "$moqBaseUrl$moqSessionId${moqBaseUrl}v1"),
            (#"\{{sessionId}}\"#, #"\\$moqSessionId\\"#),
            ("${moqSessionId} ${{sessionId}}", #"\${moqSessionId} \$$moqSessionId"#),
        ])
    func kotlinLaunchKeyNames(template: String, expected: String) throws {
        let url = try configFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let quoted = String(decoding: try JSONEncoder().encode(template), as: UTF8.self)
        let config = try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: #""APP_MOCK_SESSION":"{{sessionId}}""#, with: #""APP_MOCK_SESSION":"{{sessionId}}","APP_X":\#(quoted)"#)
        try Data(config.utf8).write(to: url)
        let reply = try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "compose", platform: "android", phase: "setup", vars: ["moq_config": url.path]))
        #expect(reply.lines?.contains(#"moqLaunchExtras["APP_X"] = "\#(expected)""#) == true, "\(reply.lines ?? [])")
    }

    @Test("With protocol 2, Kotlin launch keys go back as launch_environment, read from a member, and no callback is set")
    func kotlinLaunchEnvironment() throws {
        let url = try configFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let emitter = TestEmitter(environment: [:])
        let reply = try emitter.handle(
            EmitRequest(
                framework: "compose", platform: "android", phase: "setup", vars: ["moq_config": url.path], protocols: [1, 2]))
        #expect(reply.protocol == 2)
        #expect(reply.launchEnvironment == [
            "APP_MOCK_BASE_URL": #"moqLaunchExtras.getValue("APP_MOCK_BASE_URL")"#,
            "APP_MOCK_SESSION": #"moqLaunchExtras.getValue("APP_MOCK_SESSION")"#,
        ])
        #expect(reply.lines?.contains(#"moqLaunchExtras["APP_MOCK_SESSION"] = "$moqSessionId""#) == true)
        #expect(reply.lines?.contains { $0.contains("Lifecycle") } == false)
        #expect(reply.members?.contains { $0.contains("ActivityLifecycleCallback") } == false)
        #expect(reply.imports?.contains { $0.contains(".lifecycle.") } == false)
        let teardown = try emitter.handle(
            EmitRequest(framework: "espresso", platform: "android", phase: "teardown", protocols: [1, 2]))
        #expect(teardown.lines == ["moqSession?.closeSession()"])

        // A wrapper with no place for extras (amoo would stop), on either toolkit, and an app's own
        // relaunch helper keep the callback, which reaches every launch; a wrapper with one doesn't.
        let fallbacks: [(String, [String: JSONValue])] = [
            ("compose", ["launchWrapper": .string("launchApp")]), ("espresso", ["launchWrapper": .string("launchApp")]),
            ("espresso", ["launchWrapper": .string("")]), ("compose", ["relaunchHelper": .string("relaunch()")]),
        ]
        for (framework, context) in fallbacks {
            for phase in ["setup", "teardown"] {
                let fallback = try emitter.handle(
                    EmitRequest(
                        framework: framework, platform: "android", phase: phase, testContext: .object(context),
                        vars: ["moq_config": url.path], protocols: [1, 2]))
                #expect(fallback.launchEnvironment == nil, "\(framework) \(phase) \(context)")
                #expect(fallback.lines?.contains { $0.contains("LifecycleCallback(moqLaunchCallback)") } == true)
            }
        }
        let withExtras = try emitter.handle(
            EmitRequest(
                framework: "espresso", platform: "android", phase: "setup",
                testContext: .object(["launchWrapper": .string("launchApp(extras = {{extras}})")]),
                vars: ["moq_config": url.path], protocols: [1, 2]))
        #expect(withExtras.launchEnvironment?.count == 2)
        let encoded = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
        #expect(encoded.contains(#""launch_environment""#))
    }

    @Test("Each step becomes the Kotlin client's call, with the imports its expectations need")
    func kotlinSteps() throws {
        #expect(try kotlinStep("activate_scenario", #"{"name":"checkout-down"}"#).lines == [
            #"moq().activateScenario("checkout-down")"#
        ])
        #expect(try kotlinStep("select_variant", #"{"endpoint":"get /v1/tasks","variant":"serverError","times":"1"}"#).lines == [
            #"moq().selectVariant("serverError", "GET", "/v1/tasks", times = 1)"#
        ])
        #expect(try kotlinStep("select_variant", #"{"endpoint":"POST /graphql","variant":"error","operation":"GetUser"}"#).lines == [
            #"moq().selectVariant("error", "POST", "/graphql", operation = "GetUser")"#
        ])
        #expect(try kotlinStep("reset_variant", #"{"endpoint":"GET /v1/tasks"}"#).lines == [
            #"moq().resetVariant("GET", "/v1/tasks")"#
        ])
        let mark = try kotlinStep("mark", #"{"name":"before-delete"}"#)
        #expect(mark.members == ["private var moqMarkBeforeDelete: Double? = null"])
        #expect(mark.lines == ["moqMarkBeforeDelete = moq().mark()"])
        let request = try kotlinStep(
            "assert_request",
            #"{"endpoint":"GET /v1/tasks","times":1,"headers":[{"name":"Authorization","scheme":"Bearer"},{"name":"Cookie","present":true}],"query":[{"name":"status","equals":"done"}],"claims":{"sub":"user-1"},"since":"before-delete","timeout_ms":3000}"#)
        #expect(request.lines == [
            #"moq().assertRequest("GET /v1/tasks", times = 1, headers = listOf(MoqHeaderExpectation.Scheme("Authorization", "Bearer"), MoqHeaderExpectation.Present("Cookie")), claims = mapOf("sub" to "user-1"), since = checkNotNull(moqMarkBeforeDelete), timeoutMillis = 3000, query = listOf(MoqQueryExpectation.Equals("status", "done")))"#
        ])
        #expect(request.imports == [TestEmitter.headerExpectationImport, TestEmitter.queryExpectationImport])
        #expect(request.requires == nil)
        #expect(try kotlinStep("assert_no_rejected_requests", #"{"since":"1700000000"}"#).lines == [
            "moq().assertNoRejectedRequests(since = 1700000000.0)"
        ])
        #expect(try kotlinStep("assert_session_reached", #"{"timeout_ms":5000}"#).lines == ["moq().assertRequest(timeoutMillis = 5000)"])
        #expect(try kotlinStep("assert_no_unmatched_requests").lines == ["moq().assertNoUnmatchedRequests()"])
        #expect(
            try kotlinStep("assert_all_requests_carry_session", #"{"claims":{"sub":"user-1"},"include_unattributed":true}"#).lines == [
                #"moq().assertAllRequestsCarrySession(claims = mapOf("sub" to "user-1"), includeUnattributed = true)"#
            ])
        // A dollar sign from a flow stays text in a Kotlin string.
        #expect(try kotlinStep("activate_scenario", #"{"name":"price $5 \"now\""}"#).lines == [
            #"moq().activateScenario("price \$5 \"now\"")"#
        ])
    }

    @Test("Text from a flow can't break out of a Swift string literal")
    func escaping() throws {
        #expect(try step("activate_scenario", #"{"name":"a\"b\\(c)"}"#).lines == [
            #"try moq().activateScenario("a\"b\\(c)")"#
        ])
    }

    // MARK: Harness-owned session

    private static let harness = #"{"ios":{"session":"harness","client":"mockServer"},"android":{"session":"harness","client":"mockServer"}}"#
    private static let iosContext: JSONValue = .object(["harnessLaunchesApp": .bool(true)])
    private static let composeContext: JSONValue = .object(["launchWrapper": .string("launchApp")])

    private func emit(
        _ url: URL, framework: String, phase: String, context: JSONValue?, tool: String? = nil, arguments: String = "{}"
    ) throws -> EmitReply {
        let step = try tool.map {
            EmitRequest.Step(
                tool: $0, arguments: try JSONDecoder().decode([String: JSONValue].self, from: Data(arguments.utf8)))
        }
        return try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: framework, phase: phase, testContext: context, vars: ["moq_config": url.path], step: step))
    }

    @Test("With a harness-owned session, setup and teardown write nothing and steps call the harness's client")
    func harnessSession() throws {
        let url = try configFile(generatedTests: Self.harness)
        defer { try? FileManager.default.removeItem(at: url) }

        let setup = try emit(url, framework: "xcuitest", phase: "setup", context: Self.iosContext)
        #expect(setup == EmitReply(imports: ["MoqTestSupport"]))
        #expect(try emit(url, framework: "xcuitest", phase: "teardown", context: Self.iosContext) == EmitReply())
        #expect(
            try emit(url, framework: "xcuitest", phase: "step", context: Self.iosContext, tool: "mark", arguments: #"{"name":"relaunch"}"#)
                == EmitReply(
                    members: ["private var moqMarkRelaunch: Double?"], lines: ["moqMarkRelaunch = try mockServer.mark()"],
                    requires: ["throws"]))
        #expect(
            try emit(url, framework: "xcuitest", phase: "step", context: Self.iosContext, tool: "assert_request",
                     arguments: #"{"endpoint":"GET /v1/tasks","times":1,"since":"relaunch"}"#)
                .lines == [#"_ = try mockServer.assertRequest(endpoint: "GET /v1/tasks", times: 1, since: XCTUnwrap(moqMarkRelaunch))"#])

        #expect(try emit(url, framework: "compose", phase: "setup", context: Self.composeContext) == EmitReply())
        #expect(try emit(url, framework: "compose", phase: "teardown", context: Self.composeContext) == EmitReply())
        #expect(
            try emit(url, framework: "compose", phase: "step", context: Self.composeContext, tool: "select_variant",
                     arguments: #"{"endpoint":"GET /v1/tasks","variant":"unauthorized","times":1}"#)
                .lines == [#"mockServer.selectVariant("unauthorized", "GET", "/v1/tasks", times = 1)"#])
    }

    @Test("A recorded timeout the config maps is written as its code, in each client's unit; others stay literals")
    func mappedTimeouts() throws {
        let url = try configFile(
            generatedTests: #"""
                {"ios":{"session":"test","timeouts":{"30000":"TestTimeouts.long"}},
                 "android":{"session":"test","timeouts":{"30000":"TestTimeouts.LONG_MS"}}}
                """#)
        defer { try? FileManager.default.removeItem(at: url) }
        let reached = try emit(url, framework: "xcuitest", phase: "step", context: nil, tool: "assert_session_reached",
                               arguments: #"{"timeout_ms":30000}"#)
        #expect(reached.lines == ["_ = try moq().assertRequest(timeout: TestTimeouts.long)"])
        let request = try emit(url, framework: "xcuitest", phase: "step", context: nil, tool: "assert_request",
                               arguments: #"{"endpoint":"GET /v1/tasks","timeout_ms":"30000"}"#)
        #expect(request.lines?.first?.contains("timeout: TestTimeouts.long") == true)
        let other = try emit(url, framework: "xcuitest", phase: "step", context: nil, tool: "assert_request",
                             arguments: #"{"endpoint":"GET /v1/tasks","timeout_ms":5000}"#)
        #expect(other.lines?.first?.contains("timeout: 5") == true)
        let kotlin = try emit(url, framework: "compose", phase: "step", context: nil, tool: "assert_request",
                              arguments: #"{"endpoint":"GET /v1/tasks","timeout_ms":30000}"#)
        #expect(kotlin.lines?.joined().contains("timeoutMillis = TestTimeouts.LONG_MS") == true)
        let kotlinReached = try emit(url, framework: "compose", phase: "step", context: nil, tool: "assert_session_reached",
                                     arguments: #"{"timeout_ms":30000}"#)
        #expect(kotlinReached.lines == ["moq().assertRequest(timeoutMillis = TestTimeouts.LONG_MS)"])
    }

    @Test("A timeouts key that isn't a recorded timeout, or code on several lines, is a config problem")
    func timeoutProblems() {
        let entry = AppConfig.GeneratedTests(
            session: .test,
            timeouts: ["30s": "x", "0": "y", "030": "z", "100": "a\nb", "200": " ", "300": "ok", "400": "await t()"])
        let problems = entry.problems(platform: "ios")
        #expect(problems.count == 6)
        #expect(problems.allSatisfy { $0.hasPrefix("generatedTests.ios.timeouts") })
    }

    @Test("A client expression that isn't a plain chain is put in parentheses")
    func harnessClientReceiver() {
        #expect(AppConfig.GeneratedTests(session: .harness, client: "self.mockServer").clientReceiver == "self.mockServer")
        #expect(AppConfig.GeneratedTests(session: .harness, client: "MoqHarness.shared().client").clientReceiver == "MoqHarness.shared().client")
        #expect(AppConfig.GeneratedTests(session: .harness, client: "mockServer!").clientReceiver == "(mockServer!)")
        #expect(AppConfig.GeneratedTests(session: .harness, client: "a ?? b").clientReceiver == "(a ?? b)")
    }

    @Test("Harness mode needs a harness that launches the app, in every phase")
    func harnessWithoutHarnessLaunch() throws {
        let url = try configFile(generatedTests: Self.harness)
        defer { try? FileManager.default.removeItem(at: url) }
        for (framework, context) in [("xcuitest", nil), ("xcuitest", JSONValue.object([:])), ("compose", nil), ("espresso", nil)] {
            for phase in ["setup", "teardown", "step"] {
                let reply = try emit(
                    url, framework: framework, phase: phase, context: context,
                    tool: phase == "step" ? "assert_no_unmatched_requests" : nil)
                #expect(reply.ok == false, "\(framework) \(phase)")
                #expect(reply.message?.contains("generatedTests.") == true)
            }
        }
        // amoo's Espresso test launches through a launchWrapper too (amoo 1da5c33).
        #expect(try emit(url, framework: "espresso", phase: "setup", context: Self.composeContext).ok != false)
    }

    @Test("A test context whose harness launches the app needs the iOS session owner stated")
    func harnessLaunchWithoutMode() throws {
        let url = try configFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let refused = try emit(url, framework: "xcuitest", phase: "setup", context: Self.iosContext)
        #expect(refused.ok == false)
        #expect(refused.message?.contains("generatedTests.ios.session") == true)

        for phase in ["teardown", "step"] {
            let reply = try emit(
                url, framework: "xcuitest", phase: phase, context: Self.iosContext,
                tool: phase == "step" ? "assert_no_unmatched_requests" : nil)
            #expect(reply.ok == false, "\(phase)")
        }

        let stated = try configFile(generatedTests: #"{"ios":{"session":"test"}}"#)
        defer { try? FileManager.default.removeItem(at: stated) }
        let kept = try emit(stated, framework: "xcuitest", phase: "setup", context: Self.iosContext)
        let plain = try emit(stated, framework: "xcuitest", phase: "setup", context: nil)
        #expect(kept.ok == nil)
        #expect(kept == plain)
        #expect(kept.lines?.contains("let moqClient = try MoqClient(baseURL: moqAdminURL).createSession()") == true)

        // A lifecycle callback reaches whatever launches the activity, so Compose keeps working.
        let compose = try emit(url, framework: "compose", phase: "setup", context: Self.composeContext)
        #expect(compose.ok == nil)
    }

    @Test("A step's config path that doesn't load fails the step")
    func stepWithBrokenConfig() throws {
        let reply = try TestEmitter(environment: [:]).handle(
            EmitRequest(
                framework: "xcuitest", phase: "step", vars: ["moq_config": "/nonexistent/moq.json"],
                step: .init(tool: "assert_no_unmatched_requests")))
        #expect(reply.ok == false)
    }
}
