import ExtensionKit
import Foundation
import Testing

@testable import AuthBridge

@Suite("AuthHandler with the test-routes provider")
struct TestRoutesTests {
    static let disable = "PUT /_test/accounts/user@example.com/disabled"
    static let enable = "DELETE /_test/accounts/user@example.com/disabled"
    static let release = "DELETE /_test/sessions/run-session"

    static let section = """
        "auth": {
          "provider": "test-routes",
          "baseURL": "http://127.0.0.1:8081",
          "sessionHeader": "X-Test-Session",
          "launchEnvironment": { "APP_TEST_SESSION": "{{sessionId}}", "APP_BASE_URL": "{{baseURL}}" },
          "routes": {
            "release": { "method": "DELETE", "path": "/_test/sessions/{session}" },
            "disable_user": { "method": "PUT", "path": "/_test/accounts/{email}/disabled" },
            "enable_user": { "method": "DELETE", "path": "/_test/accounts/{email}/disabled" }
          }
        }
        """

    static let routes: [String: AuthConfig.Route] = [
        "release": .init(method: "DELETE", path: "/_test/sessions/{session}"),
        "disable_user": .init(method: "PUT", path: "/_test/accounts/{email}/disabled"),
        "enable_user": .init(method: "DELETE", path: "/_test/accounts/{email}/disabled"),
    ]

    static let inSession = AuthState(
        configPath: "/unused",
        backend: BackendState(
            baseURL: "http://127.0.0.1:8081", sessionHeader: "X-Test-Session", session: "run-session",
            routes: routes))

    static let shared = AuthState(
        configPath: "/unused", backend: BackendState(baseURL: "http://127.0.0.1:8081", routes: routes))

    private func handler(_ transport: StubTransport) -> AuthHandler {
        AuthHandler(environment: [:], transport: transport, makeSessionID: { "run-session" })
    }

    private func request(_ json: String) throws -> AuthRequest {
        try JSONDecoder().decode(AuthRequest.self, from: Data(json.utf8))
    }

    private func encoded(_ state: AuthState) throws -> String {
        String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    private func step(_ tool: String, email: String = "user@example.com", state: AuthState) throws -> AuthRequest {
        try request(
            #"{"protocol":1,"verb":"step","state":\#(try encoded(state)),"step":{"tool":"\#(tool)","arguments":{"email":"\#(email)"}}}"#
        )
    }

    private func flowEnd(_ state: AuthState) throws -> AuthRequest {
        try request(#"{"protocol":1,"verb":"flow_end","state":\#(try encoded(state)),"passed":true}"#)
    }

    private func config(_ section: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data("{\(section)}".utf8).write(to: url)
        return url
    }

    @Test("flow_start gives the run a session and the app the launch keys to join it")
    func flowStart() async throws {
        let url = try config(Self.section)
        let transport = StubTransport(["GET /": [(404, "")]])
        let reply = try await handler(transport).handle(
            request(#"{"protocol":1,"verb":"flow_start","vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.ok == true)
        #expect(
            reply.launchEnvironment == [
                "APP_TEST_SESSION": "run-session", "APP_BASE_URL": "http://127.0.0.1:8081",
            ])
        #expect(reply.state?.backend?.session == "run-session")
        #expect(reply.state?.backend?.routes == Self.routes)
        #expect(await transport.sentHeaders.first?["X-Test-Session"] == "run-session")
    }

    @Test("Android flow and generated launch keys reach the Mac while the bridge keeps loopback",
          arguments: ["127.0.0.1", "localhost", "LOCALHOST"])
    func androidBaseURL(host: String) async throws {
        let section = Self.section.replacingOccurrences(of: "127.0.0.1:8081", with: "\(host):8081/api/")
        let url = try config(section)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport(["GET /api/": [(200, "")], "GET /api": [(200, "")]])
        let reply = try await handler(transport).handle(
            request(#"{"protocol":1,"verb":"flow_start","run":{"platform":"android"},"vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.state?.backend?.baseURL == "http://\(host):8081/api/")
        let address = try #require(reply.launchEnvironment?["APP_BASE_URL"])
        #expect(address == "http://10.0.2.2:8081/api")
        let emitter = AuthEmitter(environment: ["AMOO_EXT_AUTH_CONFIG": url.path])
        for framework in ["compose", "espresso"] {
            let generated = emitter.handle(EmitRequest(framework: framework, phase: "setup", protocols: [1, 2]))
            #expect(generated.lines?.contains(#"authLaunchExtras["APP_BASE_URL"] = "\#(address)""#) == true)
        }
    }

    @Test("flow_start fails when the backend doesn't answer")
    func flowStartBackendDown() async throws {
        let url = try config(Self.section)
        let reply = try await handler(StubTransport([:])).handle(
            request(#"{"protocol":1,"verb":"flow_start","vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.ok == false)
        #expect(reply.message?.contains("did not answer http://127.0.0.1:8081") == true)
    }

    @Test(
        "A config that could reach beyond this Mac, or can't work, is refused",
        arguments: [
            (#""baseURL": "https://api.example.test""#, "only called on this Mac"),
            (#""baseURL": "http://127.0.0.1:0""#, "outside 1-65535"),
            (#""baseURL": "http://127.0.0.1:65536""#, "outside 1-65535"),
            (#""baseURL": "http://bad host:8081""#, "must be an http(s) URL"),
            (#""routes": {}"#, "auth.routes is empty"),
            (#""routes": {"reset_everything": {"method": "POST", "path": "/x"}}"#, "is not a step"),
            (#""routes": {"disable_user": {"method": "TRACE", "path": "/x"}}"#, "method must be one of"),
            (#""routes": {"disable_user": {"method": "PUT", "path": "/x/{id}"}}"#, "unknown placeholder {id}"),
            (#""launchEnvironment": {"APP_TEST_SESSION": "fixed"}"#, "has no {{sessionId}}"),
            (#""launchEnvironment": {"APP_TEST_SESSION": "{{sessionId}}{{port}}"}"#, "unknown placeholder {{port}}"),
        ])
    func invalidConfig(override: String, problem: String) async throws {
        let key = String(override.dropFirst().prefix { $0 != "\"" })
        var fields = [
            "provider": #""provider": "test-routes""#,
            "baseURL": #""baseURL": "http://127.0.0.1:8081""#,
            "sessionHeader": #""sessionHeader": "X-Test-Session""#,
            "launchEnvironment": #""launchEnvironment": {"APP_TEST_SESSION": "{{sessionId}}"}"#,
            "routes": #""routes": {"disable_user": {"method": "PUT", "path": "/a/{email}"}}"#,
        ]
        fields[key] = override
        let url = try config(#""auth": {\#(fields.values.sorted().joined(separator: ","))}"#)
        let reply = try await handler(StubTransport(["GET /": [(200, "")]])).handle(
            request(#"{"protocol":1,"verb":"flow_start","vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.ok == false)
        #expect(reply.message?.contains(problem) == true, "\(reply.message ?? "")")
    }

    @Test("A session needs its header: {{sessionId}} or a release route without one is refused")
    func sessionNeedsHeader() throws {
        let launch = AuthConfig(
            provider: .testRoutes, baseURL: "http://localhost:8081",
            launchEnvironment: ["APP_TEST_SESSION": "{{sessionId}}"],
            routes: ["disable_user": .init(method: "PUT", path: "/a/{email}")])
        #expect(launch.problem?.contains("auth.sessionHeader is not set") == true)
        let release = AuthConfig(
            provider: .testRoutes, baseURL: "http://localhost:8081",
            routes: ["release": .init(method: "DELETE", path: "/s/{session}")])
        #expect(release.problem?.contains("needs auth.sessionHeader") == true)
    }

    @Test("A step calls its route inside the run's session and keeps nothing to undo")
    func stepInSession() async throws {
        let transport = StubTransport([Self.disable: [(204, "")]])
        let reply = try await handler(transport).handle(step("disable_user", state: Self.inSession))
        #expect(reply.ok == true)
        #expect(reply.state == Self.inSession)
        #expect(await transport.sent.map(\.path) == ["/_test/accounts/user@example.com/disabled"])
        #expect(await transport.sentHeaders.first?["X-Test-Session"] == "run-session")
    }

    @Test("An email is percent-encoded into one path segment")
    func emailEncoding() {
        let route = AuthConfig.Route(method: "PUT", path: "/_test/accounts/{email}/disabled")
        #expect(
            TestRoutesClient.path(of: route, selector: .email("a/b c@example.com"), session: nil)
                == "/_test/accounts/a%2Fb%20c@example.com/disabled")
    }

    @Test("A step with no route, a refused call or an unknown step fails by name")
    func stepFailures() async throws {
        let transport = StubTransport([Self.disable: [(404, "")]])
        let noRoute = try await handler(transport).handle(step("delete_user", state: Self.inSession))
        #expect(noRoute.ok == false)
        #expect(noRoute.message?.contains("no delete_user route") == true)
        #expect(noRoute.result == ExtensionFailureKind.missingCapability.result)
        let refused = try await handler(transport).handle(step("disable_user", state: Self.inSession))
        #expect(refused.ok == false)
        #expect(refused.message?.contains("answered 404") == true)
        #expect(refused.result == ExtensionFailureKind.environmentError.result)
        let unknown = try await handler(transport).handle(step("release", state: Self.inSession))
        #expect(unknown.ok == false)
        #expect(unknown.message?.contains("auth.release is not a step") == true)
    }

    @Test("flow_end releases the run's session; a session nothing reached counts as released")
    func flowEndReleases() async throws {
        let transport = StubTransport([Self.release: [(204, ""), (404, ""), (500, "")]])
        let first = try await handler(transport).handle(flowEnd(Self.inSession))
        #expect(first.ok == true)
        let unused = try await handler(transport).handle(flowEnd(Self.inSession))
        #expect(unused.ok == true)
        let failed = try await handler(transport).handle(flowEnd(Self.inSession))
        #expect(failed.ok == false)
        #expect(failed.message?.contains("answered 500") == true)
        #expect(failed.result == ExtensionFailureKind.environmentError.result)
        #expect(first.result == nil)
    }

    @Test("Without a session, flow_end undoes the first change to each account")
    func sharedDataIsRestored() async throws {
        let transport = StubTransport([Self.disable: [(204, "")], Self.enable: [(204, "")]])
        let disabled = try await handler(transport).handle(step("disable_user", state: Self.shared))
        let afterFirst = try #require(disabled.state)
        #expect(afterFirst.backend?.changed?.map { [$0.tool, $0.email] } == [["disable_user", "user@example.com"]])
        #expect(await transport.sentHeaders.first?["X-Test-Session"] == nil)
        let enabled = try await handler(transport).handle(step("enable_user", state: afterFirst))
        let afterSecond = try #require(enabled.state)
        #expect(afterSecond.backend?.changed?.map { [$0.tool, $0.email] } == [["disable_user", "user@example.com"]])

        let end = try await handler(transport).handle(flowEnd(afterSecond))
        #expect(end.ok == true)
        #expect(end.message == "Restored 1 account(s)")
        #expect(await transport.sent.last == .init(method: "DELETE", path: "/_test/accounts/user@example.com/disabled", body: nil))
    }
}

@Suite("AuthEmitter")
struct AuthEmitterTests {
    static func routesEmitter() -> AuthEmitter {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try? Data("{\(TestRoutesTests.section)}".utf8).write(to: url)
        return AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path])
    }

    private func emitter(_ section: String = TestRoutesTests.section) throws -> AuthEmitter {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data("{\(section)}".utf8).write(to: url)
        return AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path])
    }

    @Test("Setup gives the test a session id, the helpers that call the backend, and the launch keys")
    func setup() throws {
        let reply = try emitter().handle(EmitRequest(framework: "xcuitest", phase: "setup"))
        #expect(reply.ok != false)
        #expect(
            reply.lines == [
                #"app.launchEnvironment["APP_BASE_URL"] = "http://127.0.0.1:8081""#,
                #"app.launchEnvironment["APP_TEST_SESSION"] = "\(authSession)""#,
            ])
        let members = try #require(reply.members)
        #expect(members.count == 3)
        #expect(members[0].contains("private let authSession = UUID().uuidString.lowercased()"))
        #expect(members[1].contains(#"URL(string: "http://127.0.0.1:8081" + path)"#))
        #expect(members[1].contains(#"request.setValue(authSession, forHTTPHeaderField: "X-Test-Session")"#))
        #expect(members[2].contains("private func authExpect("))
        #expect(reply.requires == nil)
    }

    @Test("Teardown releases the session without failing the test, and a step calls its route")
    func teardownAndStep() throws {
        let emitter = try emitter()
        let teardown = emitter.handle(EmitRequest(framework: "xcuitest", phase: "teardown"))
        #expect(teardown.lines == [#"_ = try? authCall("DELETE", "/_test/sessions/\(authSession)")"#])
        let step = emitter.handle(
            EmitRequest(
                framework: "xcuitest", phase: "step",
                step: .init(tool: "disable_user", arguments: ["email": .string("user@example.com")])))
        #expect(step.lines == [#"try authExpect("PUT", "/_test/accounts/user@example.com/disabled")"#])
        #expect(step.requires == ["throws"])
    }

    @Test(
        "An email never takes the session's place in a route, in either protocol",
        arguments: ["xcuitest", "compose", "espresso"], [[1], [1, 2]])
    func emailBesideSession(framework: String, protocols: [Int]) throws {
        let section = TestRoutesTests.section.replacingOccurrences(
            of: #""PUT", "path": "/_test/accounts/{email}/disabled""#,
            with: #""PUT", "path": "/_test/sessions/{session}/accounts/{email}/disabled""#)
        let session = framework == "xcuitest" ? #"\(authSession)"# : "${authSession}"
        let call = framework == "xcuitest" ? "try authExpect" : "authExpect"
        for email in ["auth-session-placeholder@example.com", "user@example.com"] {
            for (section, prefix) in [(TestRoutesTests.section, ""), (section, "/sessions/\(session)")] {
                let reply = try emitter(section).handle(
                    EmitRequest(
                        framework: framework, phase: "step",
                        step: .init(tool: "disable_user", arguments: ["email": .string(email)]), protocols: protocols))
                #expect(reply.lines == [#"\#(call)("PUT", "/_test\#(prefix)/accounts/\#(email)/disabled")"#])
            }
        }
    }

    @Test("With protocol 2, Kotlin launch keys go back as launch_environment and no callback is set")
    func kotlinLaunchEnvironment() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data("{\(TestRoutesTests.section)}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let emitter = AuthEmitter(environment: [:])
        let reply = emitter.handle(
            EmitRequest(
                framework: "compose", platform: "android", phase: "setup", vars: ["auth_config": url.path], protocols: [1, 2]))
        #expect(reply.protocol == 2)
        #expect(reply.lines == [
            #"authLaunchExtras["APP_BASE_URL"] = "http://10.0.2.2:8081""#,
            #"authLaunchExtras["APP_TEST_SESSION"] = "${authSession}""#,
        ])
        #expect(reply.launchEnvironment == [
            "APP_BASE_URL": #"authLaunchExtras.getValue("APP_BASE_URL")"#,
            "APP_TEST_SESSION": #"authLaunchExtras.getValue("APP_TEST_SESSION")"#,
        ])
        #expect(reply.members?.contains { $0.contains("ActivityLifecycleCallback") } == false)
        #expect(reply.members?.contains { $0.contains("authLaunchExtras = mutableMapOf") } == true)
        #expect(reply.imports?.contains { $0.contains(".lifecycle.") } == false)
        let teardown = emitter.handle(
            EmitRequest(framework: "espresso", platform: "android", phase: "teardown", vars: ["auth_config": url.path], protocols: [1, 2]))
        #expect(teardown.lines?.contains { $0.contains("Lifecycle") } == false)

        for phase in ["setup", "teardown"] {
            let fallback = emitter.handle(
                EmitRequest(
                    framework: "espresso", platform: "android", phase: phase,
                    testContext: .object(["launchWrapper": .string("launchApp")]), vars: ["auth_config": url.path],
                    protocols: [1, 2]))
            #expect(fallback.launchEnvironment == nil)
            #expect(fallback.lines?.contains { $0.contains("LifecycleCallback(authLaunchCallback)") } == true, "\(phase)")
        }
    }

    @Test("An XCUITest whose harness launches the app is refused in every phase, naming the context key", arguments: [
        TestRoutesTests.section,
        #""auth":{"provider":"firebase-emulator","projectId":"p","tenantPerRun":true,"launchEnvironment":{"A":"{{sessionId}}"},"generatedTests":{"ios":{"disable_user":"f({{email}})"}}}"#,
    ])
    func harnessLaunch(section: String) throws {
        let emitter = try emitter(section)
        let step = EmitRequest.Step(tool: "disable_user", arguments: ["email": .string("user@example.com")])
        for phase in ["setup", "teardown", "step"] {
            for (launches, refused) in [(true, true), (false, false)] {
                let reply = emitter.handle(
                    EmitRequest(
                        framework: "xcuitest", phase: phase, testContext: .object(["harnessLaunchesApp": .bool(launches)]),
                        step: phase == "step" ? step : nil))
                #expect((reply.ok == false) == refused, "\(phase): \(reply.message ?? "")")
                if refused {
                    #expect(reply.lines == nil && reply.members == nil)
                    #expect(reply.message?.contains("harnessLaunchesApp: true") == true)
                    #expect(reply.message?.contains("Set auth.generatedTests.ios.session to \"harness\" and sessionId") == true)
                }
            }
        }
        // Compose and Espresso don't read this key; amoo passes a wrapper its launch keys.
        #expect(emitter.handle(EmitRequest(
            framework: "compose", phase: "setup", testContext: .object(["harnessLaunchesApp": .bool(true)]))).ok != false)
    }

    @Test("Launch keys without a session of the run's own can't move to the harness, and the refusal says what is missing")
    func harnessLaunchWithoutPool() throws {
        let emitter = try emitter(
            #""auth":{"provider":"test-routes","baseURL":"http://127.0.0.1:8081","launchEnvironment":{"A":"{{baseURL}}"},"routes":{"disable_user":{"method":"PUT","path":"/a/{email}"}}}"#)
        let reply = emitter.handle(EmitRequest(
            framework: "xcuitest", phase: "setup", testContext: .object(["harnessLaunchesApp": .bool(true)])))
        #expect(reply.ok == false)
        #expect(reply.message?.contains("only with auth.sessionHeader") == true, "\(reply.message ?? "")")
    }

    @Test("A harness that launches the app is fine when there is no launch key to give it")
    func harnessLaunchWithoutKeys() throws {
        let emitter = try emitter(
            #""auth":{"provider":"firebase-emulator","projectId":"p","generatedTests":{"ios":{"disable_user":"f({{email}})"}}}"#)
        let context = JSONValue.object(["harnessLaunchesApp": .bool(true)])
        #expect(emitter.handle(EmitRequest(framework: "xcuitest", phase: "setup", testContext: context)) == EmitReply())
        #expect(emitter.handle(EmitRequest(
            framework: "xcuitest", phase: "step", testContext: context,
            step: .init(tool: "disable_user", arguments: ["email": .string("user@example.com")]))).lines
            == [#"f("user@example.com")"#])
    }

    @Test("Text after the session id never joins the Kotlin name", arguments: [[1], [1, 2]])
    func kotlinSessionInBraces(protocols: [Int]) throws {
        let section = #"""
            "auth":{"provider":"test-routes","baseURL":"http://127.0.0.1:8081","sessionHeader":"X-S",
             "launchEnvironment":{"A":"{{sessionId}}_x"},
             "routes":{"disable_user":{"method":"PUT","path":"/s/{session}_x/{email}"},"release":{"method":"DELETE","path":"/s/{session}_x"}}}
            """#
        let emitter = try emitter(section)
        let setup = emitter.handle(EmitRequest(framework: "compose", phase: "setup", protocols: protocols))
        #expect(setup.lines?.first == #"authLaunchExtras["A"] = "${authSession}_x""#)
        let step = emitter.handle(EmitRequest(
            framework: "compose", phase: "step", step: .init(tool: "disable_user", arguments: ["email": .string("a@example.com")]),
            protocols: protocols))
        #expect(step.lines == [#"authExpect("PUT", "/s/${authSession}_x/a@example.com")"#])
        let teardown = emitter.handle(EmitRequest(framework: "espresso", phase: "teardown", protocols: protocols))
        #expect(teardown.lines?.last == #"runCatching { authCall("DELETE", "/s/${authSession}_x") }"#)
    }

    @Test("Kotlin setup gives the test a session, launch keys on the activity's intent and blocking helpers")
    func kotlinSetup() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data("{\(TestRoutesTests.section)}".utf8).write(to: url)
        // The config is found through the flow's variables, as flow_start finds it.
        let emitter = AuthEmitter(environment: [:])
        let reply = emitter.handle(
            EmitRequest(framework: "compose", platform: "android", phase: "setup", vars: ["auth_config": url.path]))
        #expect(reply.ok != false)
        #expect(
            reply.lines == [
                #"authLaunchExtras["APP_BASE_URL"] = "http://10.0.2.2:8081""#,
                #"authLaunchExtras["APP_TEST_SESSION"] = "${authSession}""#,
                "ActivityLifecycleMonitorRegistry.getInstance().addLifecycleCallback(authLaunchCallback)",
            ])
        let members = try #require(reply.members)
        #expect(members.count == 5)
        #expect(members[0].contains("private val authSession = UUID.randomUUID().toString()"))
        #expect(members[3].contains(#"URL("http://10.0.2.2:8081" + path)"#))
        #expect(members[3].contains(#"connection.setRequestProperty("X-Test-Session", authSession)"#))
        #expect(members[4].contains("private fun authExpect("))
        #expect(reply.imports?.contains("java.util.UUID") == true)
        #expect(reply.requires == nil)

        let teardown = emitter.handle(
            EmitRequest(framework: "espresso", platform: "android", phase: "teardown", vars: ["moq_config": url.path]))
        #expect(
            teardown.lines == [
                "ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(authLaunchCallback)",
                #"runCatching { authCall("DELETE", "/_test/sessions/${authSession}") }"#,
            ])
        let step = emitter.handle(
            EmitRequest(
                framework: "compose", platform: "android", phase: "step", vars: ["auth_config": url.path],
                step: .init(tool: "disable_user", arguments: ["email": .string("user@example.com")])))
        #expect(step.lines == [#"authExpect("PUT", "/_test/accounts/user@example.com/disabled")"#])
        #expect(step.requires == nil)
    }

    @Test("A step without a route, another framework, the emulator provider and a missing config answer ok: false")
    func unsupported() throws {
        let emitter = try emitter()
        let noRoute = emitter.handle(
            EmitRequest(
                framework: "xcuitest", phase: "step",
                step: .init(tool: "revoke_tokens", arguments: ["email": .string("user@example.com")])))
        #expect(noRoute.ok == false)
        #expect(noRoute.message?.contains("no revoke_tokens route") == true)
        let other = emitter.handle(EmitRequest(framework: "flutter", phase: "setup"))
        #expect(other.ok == false)
        let firebaseEmitter = try self.emitter(#""auth": {"provider": "firebase-emulator", "projectId": "demo-example"}"#)
        let firebase = firebaseEmitter.handle(
            EmitRequest(
                framework: "xcuitest", phase: "step",
                step: .init(tool: "disable_user", arguments: ["email": .string("user@example.com")])))
        #expect(firebase.ok == false)
        #expect(firebase.message?.contains("test-routes provider only") == true)
        // The emulator provider opens nothing per run, so setup and teardown write nothing.
        for phase in ["setup", "teardown"] {
            for framework in ["xcuitest", "compose"] {
                let reply = firebaseEmitter.handle(EmitRequest(framework: framework, phase: phase))
                #expect(reply.ok == nil)
                #expect(reply.lines == nil && reply.members == nil && reply.imports == nil)
            }
        }
        let noConfig = AuthEmitter(environment: [:]).handle(EmitRequest(framework: "xcuitest", phase: "setup"))
        #expect(noConfig.ok == false)
        #expect(noConfig.message?.contains(AuthHandler.configEnvironmentVariable) == true)
    }
}
