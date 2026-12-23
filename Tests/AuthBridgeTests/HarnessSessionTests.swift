import ExtensionKit
import Foundation
import Testing

@testable import AuthBridge

@Suite("auth.generatedTests with a harness that owns the tenant or session")
struct HarnessSessionTests {
    static let owner = #""session":"harness","sessionId":"harness.authTenant""#
    static let emulator = #""provider":"firebase-emulator","projectId":"p","tenantPerRun":true,"launchEnvironment":{"A":"{{sessionId}}"}"#
    static let routes = #"""
        "provider":"test-routes","baseURL":"http://127.0.0.1:8081","sessionHeader":"X-S","launchEnvironment":{"A":"{{sessionId}}"},
        "routes":{"release":{"method":"DELETE","path":"/s/{session}"},"disable_user":{"method":"PUT","path":"/a/{email}"},
          "delete_user_by_kind":{"method":"DELETE","path":"/s/{session}/{kind}"}}
        """#
    static let iosLaunch = JSONValue.object(["harnessLaunchesApp": .bool(true)])
    static let wrapper = JSONValue.object(["launchWrapper": .string("launchApp({{extras}})")])

    private func emit(
        _ provider: String, entry: String = owner, framework: String, phase: String, context: JSONValue?,
        step: EmitRequest.Step? = nil, protocols: [Int]? = nil
    ) throws -> EmitReply {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data("{\"auth\":{\(provider),\"generatedTests\":{\"ios\":{\(entry)},\"android\":{\(entry)}}}}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path]).handle(
            EmitRequest(framework: framework, phase: phase, testContext: context, step: step, protocols: protocols))
    }

    private static func context(_ framework: String) -> JSONValue {
        framework == "xcuitest" ? iosLaunch : wrapper
    }

    private static func step(_ tool: String, _ name: String, _ value: String) -> EmitRequest.Step {
        .init(tool: tool, arguments: [name: .string(value)])
    }

    @Test("On the emulator, setup only declares authSession from the harness, and teardown writes nothing")
    func emulatorTenant() throws {
        let swift = try emit(Self.emulator, framework: "xcuitest", phase: "setup", context: Self.iosLaunch)
        #expect(swift == EmitReply(members: [
            """
            /// This test's own tenant on the auth emulator, which the test harness makes and gives the app.
            private var authSession: String { harness.authTenant }
            """
        ]))
        for framework in ["compose", "espresso"] {
            for protocols in [[1], [1, 2]] {
                var kotlin = try emit(
                    Self.emulator, framework: framework, phase: "setup", context: Self.wrapper, protocols: protocols)
                kotlin.protocol = 1
                #expect(kotlin == EmitReply(members: [
                    """
                    /** This test's own tenant on the auth emulator, which the test harness makes and gives the app. */
                    private val authSession: String
                        get() = harness.authTenant
                    """
                ]))
            }
        }
        for framework in ["xcuitest", "compose", "espresso"] {
            #expect(try emit(Self.emulator, framework: framework, phase: "teardown", context: Self.context(framework)) == EmitReply())
        }
    }

    @Test("On test routes, route steps keep their helpers, which send the harness's id; nothing launches or releases")
    func routeSteps() throws {
        let swift = try emit(Self.routes, framework: "xcuitest", phase: "setup", context: Self.iosLaunch)
        #expect(swift.lines == nil && swift.requires == nil)
        #expect(swift.members?.count == 3)
        #expect(swift.members?[0].contains("private var authSession: String { harness.authTenant }") == true)
        #expect(swift.members?[1].contains(#"request.setValue(authSession, forHTTPHeaderField: "X-S")"#) == true)
        #expect(swift.members?[2].contains("func authExpect(") == true)

        let kotlin = try emit(Self.routes, framework: "compose", phase: "setup", context: Self.wrapper, protocols: [1, 2])
        #expect(kotlin.lines == nil && kotlin.launchEnvironment == nil)
        #expect(kotlin.imports == ["java.net.HttpURLConnection", "java.net.URL"])
        #expect(kotlin.members?.count == 3)
        #expect(kotlin.members?[1].contains(#"setRequestProperty("X-S", authSession)"#) == true)
        #expect(kotlin.members?.contains { $0.contains("UUID") || $0.contains("authLaunch") } == false)

        let kind = Self.step("delete_user", "kind", "anonymous")
        let email = Self.step("disable_user", "email", "a@example.com")
        for (framework, call, session) in [("xcuitest", "try authExpect", #"\(authSession)"#), ("espresso", "authExpect", "${authSession}")] {
            let context = Self.context(framework)
            #expect(try emit(Self.routes, framework: framework, phase: "step", context: context, step: kind).lines
                == [#"\#(call)("DELETE", "/s/\#(session)/anonymous")"#])
            #expect(try emit(Self.routes, framework: framework, phase: "step", context: context, step: email).lines
                == [#"\#(call)("PUT", "/a/a@example.com")"#])
            #expect(try emit(Self.routes, framework: framework, phase: "teardown", context: context) == EmitReply())
        }
    }

    @Test("Templates keep reading authSession, also in a context with a pre-launch hook")
    func templates() throws {
        let entry = Self.owner + #","delete_user_by_kind":"try removeAll({{kind}}, tenant: authSession)""#
        let hook = JSONValue.object(["harnessLaunchesApp": .bool(true), "preLaunchHook": .string("prepareLaunch() throws")])
        for context in [Self.iosLaunch, hook] {
            let reply = try emit(
                Self.emulator, entry: entry, framework: "xcuitest", phase: "step", context: context,
                step: Self.step("delete_user", "kind", "anonymous"))
            #expect(reply == EmitReply(lines: [#"try removeAll("anonymous", tenant: authSession)"#], requires: ["throws"]))
        }
        #expect(try emit(Self.emulator, entry: entry, framework: "xcuitest", phase: "setup", context: hook).lines == nil)
    }

    @Test("Without a harness that launches the app, every phase is refused, templated steps included", arguments: [emulator, routes])
    func needsHarnessLaunch(provider: String) throws {
        let entry = Self.owner + #","disable_user":"f({{email}})""#
        for (framework, context, needs) in [
            ("xcuitest", nil, "harnessLaunchesApp: true"), ("xcuitest", Self.wrapper, "harnessLaunchesApp: true"),
            ("compose", nil, "a launchWrapper"), ("espresso", Self.iosLaunch, "a launchWrapper"),
        ] as [(String, JSONValue?, String)] {
            for phase in ["setup", "teardown", "step"] {
                let reply = try emit(
                    provider, entry: entry, framework: framework, phase: phase, context: context,
                    step: phase == "step" ? Self.step("disable_user", "email", "a@example.com") : nil)
                #expect(reply.ok == false, "\(framework) \(phase)")
                #expect(reply.lines == nil && reply.members == nil)
                #expect(reply.message?.contains(needs) == true, "\(reply.message ?? "")")
                #expect(reply.message?.contains(".session \"harness\"") == true)
            }
        }
    }

    @Test("Each platform states its own owner")
    func perPlatform() throws {
        let config = AuthConfig(
            provider: .firebaseEmulator, projectId: "p", launchEnvironment: ["A": "{{sessionId}}"],
            generatedTests: ["android": ["session": "harness", "sessionId": " harness.id() "]], tenantPerRun: true)
        #expect(config.problem == nil)
        #expect(config.harnessSessionId(platform: "android") == "harness.id()")
        #expect(config.harnessSessionId(platform: "ios") == nil)
    }

    @Test("An expression that isn't a plain chain goes in parentheses", arguments: [
        ("harness.authTenant", "harness.authTenant"), ("Harness.shared().tenant", "Harness.shared().tenant"),
        ("harness.tenant!", "(harness.tenant!)"), ("a ?? b", "(a ?? b)"), ("ids[0]", "(ids[0])"), ("tryout.id", "tryout.id"),
        // Another object's member, a label or a text of that name isn't the generated member.
        ("harness.authSession", "harness.authSession"), ("id(authSession: 1)", "(id(authSession: 1))"),
        (#"id("authSession")"#, #"(id("authSession"))"#),
    ])
    func grouping(expression: String, written: String) {
        let config = Self.config(["session": "harness", "sessionId": expression])
        #expect(config.problem == nil, "\(config.problem ?? "")")
        #expect(config.harnessSessionId(platform: "ios") == written)
    }

    private static func config(_ entry: [String: String], pool: Bool = true) -> AuthConfig {
        AuthConfig(
            provider: .firebaseEmulator, projectId: "p", launchEnvironment: pool ? ["A": "{{sessionId}}"] : nil,
            generatedTests: ["ios": entry], tenantPerRun: pool)
    }

    @Test("session and sessionId go together, name one owner, and hold one plain line", arguments: [
        (["session": "harness"], "sessionId is required with session \"harness\""),
        (["session": "harness", "sessionId": "  "], "sessionId is required"),
        (["sessionId": "harness.id"], "sessionId needs auth.generatedTests.ios.session \"harness\""),
        (["session": "test"], "session must be \"harness\"; leave it out"),
        (["session": "harness", "sessionId": "a\nb"], "must be one line"),
        (["session": "harness", "sessionId": "harness.id\n"], "must be one line"),
        (["session": "harness", "sessionId": "try id()"], "must not start with try"),
        (["session": "harness", "sessionId": "try? id()"], "must not start with try"),
        (["session": "harness", "sessionId": "await(id())"], "must not start with await"),
        (["session": "harness", "sessionId": "harness.id?"], "must not end with ?"),
        (["session": "harness", "sessionId": "authSession"], "reads authSession"),
        (["session": "harness", "sessionId": "self.authSession"], "reads authSession"),
        (["session": "harness", "sessionId": "a ?? authSession"], "reads authSession"),
        (["session": "harness", "sessionId": "harness.id", "wipe_user": "f()"], "wipe_user is not a step"),
        (["session": "harness", "sessionId": "harness.id", "delete_user_by_kind": "f({{kind}}, harness.id)"], "must pass authSession"),
    ])
    func problems(entry: [String: String], problem: String) {
        let found = Self.config(entry).problem
        #expect(found?.contains(problem) == true, "\(found ?? "nil")")
    }

    @Test("Without a pool per run there is nothing for the harness to own")
    func needsPool() {
        let entry = ["session": "harness", "sessionId": "harness.id"]
        #expect(Self.config(entry, pool: false).problem?.contains("session needs auth.tenantPerRun") == true)
        let shared = AuthConfig(
            provider: .testRoutes, baseURL: "http://127.0.0.1:8081", routes: ["disable_user": .init(method: "PUT", path: "/a/{email}")],
            generatedTests: ["android": entry])
        #expect(shared.problem?.contains("session needs auth.sessionHeader") == true)
    }

    @Test("A misspelt key in a platform's entry is refused when the file loads, naming the keys it takes")
    func unknownKey() throws {
        let reply = try emit(
            Self.emulator, entry: #""session":"harness","sessionID":"harness.id""#, framework: "xcuitest", phase: "setup",
            context: Self.iosLaunch)
        #expect(reply.ok == false)
        #expect(reply.message?.contains("unknown key auth.generatedTests.ios.sessionID; expected one of") == true)
    }
}
