import ExtensionKit
import Foundation
import Testing

@testable import AuthBridge

/// Declared emulator accounts, created at flow_start when missing, and per-platform call
/// templates for the steps in generated tests.
@Suite("Declared accounts and step templates")
struct DeclaredAccountTests {
    static let base = "POST /identitytoolkit.googleapis.com/v1/projects/demo-example/accounts"
    static let lookup = base + ":lookup"
    static let update = base + ":update"
    static let delete = base + ":delete"
    static let none = #"{"kind":"identitytoolkit#GetAccountInfoResponse"}"#
    static let user =
        #"{"users":[{"localId":"u-1","email":"user@example.com","passwordHash":"fakeHash:salt=s1:password=secret123"}]}"#
    static let admin =
        #"{"users":[{"localId":"u-1","email":"user@example.com","passwordHash":"fakeHash:salt=s1:password=secret123","customAttributes":"{\"role\":\"admin\"}"}]}"#
    static let disabled = #"{"users":[{"localId":"u-1","email":"user@example.com","disabled":true}]}"#

    private func config(accounts: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        let json = """
            {"auth":{"provider":"firebase-emulator","host":"127.0.0.1:9099","projectId":"demo-example",
             "accounts":\(accounts)}}
            """
        try Data(json.utf8).write(to: url)
        return url
    }

    private func flowStart(
        _ url: URL, _ transport: StubTransport, settle: Duration = .seconds(2), run: String = "r1"
    ) async throws -> AuthReply {
        let request = try JSONDecoder().decode(
            AuthRequest.self,
            from: Data(
                #"{"protocol":1,"verb":"flow_start","run":{"id":"\#(run)"},"vars":{"auth_config":"\#(url.path)"}}"#.utf8))
        return try await handler(transport, settle: settle).handle(request)
    }

    private func handler(_ transport: StubTransport, settle: Duration = .seconds(2)) -> AuthHandler {
        AuthHandler(environment: [:], transport: transport, accountSettleTimeout: settle)
    }

    @Test("flow_start creates a missing account with its claims and leaves a matching one alone")
    func createsMissing() async throws {
        let url = try config(
            accounts: #"""
                [{"email":"new@example.com","password":"secret123","claims":{"role":"admin"}},
                 {"email":"user@example.com","password":"secret123"}]
                """#)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport([
            "GET /": [(200, "{}")],
            Self.lookup: [(200, Self.none), (200, Self.user)],
            Self.base: [(200, #"{"localId":"n-1","email":"new@example.com"}"#)],
            Self.update: [(200, #"{"localId":"n-1"}"#)],
        ])
        let reply = try await flowStart(url, transport)
        #expect(reply.ok == true)
        #expect(reply.message?.hasSuffix("created 1 of 2 declared account(s)") == true)
        let sent = await transport.sent
        #expect(
            sent.first { $0.path.hasSuffix("/accounts") }?.body
                == .object(["email": .string("new@example.com"), "password": .string("secret123")]))
        #expect(
            sent.first { $0.path.hasSuffix(":update") }?.body
                == .object(["localId": .string("n-1"), "customAttributes": .string(#"{"role":"admin"}"#)]))
        #expect(!sent.contains { $0.path.hasSuffix(":delete") })
    }

    @Test("Another run creating the account first counts as present, once its claims arrive")
    func raceWithAnotherRun() async throws {
        let url = try config(
            accounts: #"[{"email":"user@example.com","password":"secret123","claims":{"role":"admin"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport([
            "GET /": [(200, "{}")],
            Self.lookup: [(200, Self.none), (200, Self.user), (200, Self.admin)],
            Self.base: [(400, #"{"error":{"code":400,"message":"EMAIL_EXISTS"}}"#)],
        ])
        let reply = try await flowStart(url, transport)
        #expect(reply.ok == true)
        #expect(reply.message?.hasSuffix("created 0 of 1 declared account(s)") == true)
    }

    @Test("An existing account that differs fails flow_start, naming fields but never values")
    func mismatch() async throws {
        let url = try config(
            accounts: #"[{"email":"user@example.com","password":"zzsecretzz","claims":{"role":"admin"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport(["GET /": [(200, "{}")], Self.lookup: [(200, Self.disabled)]])
        let reply = try await flowStart(url, transport, settle: .zero)
        #expect(reply.ok == false)
        #expect(reply.message?.contains("in password, claims, disabled") == true)
        #expect(reply.message?.contains("zzsecretzz") == false)
    }

    @Test("A claims update that fails deletes the half-created account")
    func halfCreated() async throws {
        let url = try config(
            accounts: #"[{"email":"new@example.com","password":"secret123","claims":{"role":"admin"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport([
            "GET /": [(200, "{}")],
            Self.lookup: [(200, Self.none)],
            Self.base: [(200, #"{"localId":"n-1"}"#)],
            Self.update: [(400, #"{"error":{"message":"INVALID_CLAIMS"}}"#)],
            Self.delete: [(200, "{}")],
        ])
        let reply = try await flowStart(url, transport)
        #expect(reply.ok == false)
        #expect(reply.message?.contains("Could not create the account new@example.com") == true)
        #expect(await transport.sent.contains { $0.path.hasSuffix(":delete") && $0.body == .object(["localId": .string("n-1")]) })
    }

    @Test("The config refuses bad accounts and templates")
    func configProblems() {
        func problem(_ config: AuthConfig) -> String? { config.problem }
        let emulator = AuthConfig(provider: .firebaseEmulator, projectId: "demo-example")
        var config = emulator
        config.accounts = [.init(email: "a@example.com", password: "12345")]
        #expect(problem(config) == "auth.accounts[0].password must have at least 6 characters")
        config.accounts = [.init(email: "a@example.com", password: "123456"), .init(email: "A@example.com", password: "123456")]
        #expect(problem(config) == "auth.accounts[1].email is declared twice")
        config.accounts = [.init(email: "nobody", password: "123456")]
        #expect(problem(config) == "auth.accounts[0].email must be an email address")
        let routes = AuthConfig(
            provider: .testRoutes, baseURL: "http://127.0.0.1:8081",
            routes: ["disable_user": .init(method: "PUT", path: "/x/{email}")],
            accounts: [.init(email: "a@example.com", password: "123456")])
        #expect(problem(routes) == "auth.accounts are only created on the firebase-emulator provider")

        let cases: [([String: [String: String]], String)] = [
            (["web": ["delete_user": "f({{email}})"]], "auth.generatedTests.web is not one of android, ios"),
            (["ios": ["wipe_user": "f({{email}})"]], "auth.generatedTests.ios.wipe_user is not a step"),
            (["ios": ["delete_user": "f()"]], "must use {{email}}"),
            (["ios": ["delete_user": "f({{email}}, {{id}})"]], "unknown placeholder {{id}}"),
            (["ios": ["delete_user": #"f("{{email}}")"#]], "quotes {{email}}"),
            (["ios": ["delete_user": "f({{email}})\ng()"]], "must be one non-empty line"),
        ]
        for (templates, expected) in cases {
            var config = emulator
            config.generatedTests = templates
            #expect(problem(config)?.contains(expected) == true, "\(templates)")
        }
        var valid = emulator
        valid.generatedTests = ["ios": ["delete_user": "try deleteTestAccount(email: {{email}})"]]
        #expect(problem(valid) == nil)

        let typo = Data(#"{"email":"a@example.com","password":"123456","claim":{"role":"x"}}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AuthConfig.DeclaredAccount.self, from: typo) }
    }

    private func emitter(_ section: String) throws -> (AuthEmitter, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data(#"{"auth":\#(section)}"#.utf8).write(to: url)
        return (AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path]), url)
    }

    private func step(_ tool: String, framework: String = "xcuitest") -> EmitRequest {
        EmitRequest(
            framework: framework, phase: "step", step: .init(tool: tool, arguments: ["email": .string("a$b@example.com")]))
    }

    @Test("A templated step takes code for its email, and a test-routes path, which encodes it, refuses code")
    func templateExpressions() throws {
        let (emitter, url) = try emitter(
            #"""
            {"provider":"firebase-emulator","projectId":"demo-example","generatedTests":{
              "ios":{"delete_user":"try deleteTestAccount(email: {{email}})"},
              "android":{"delete_user":"deleteTestAccount(email = {{email}})"}}}
            """#)
        defer { try? FileManager.default.removeItem(at: url) }
        func request(_ framework: String, _ code: String) -> EmitRequest {
            EmitRequest(
                framework: framework, phase: "step",
                step: .init(
                    tool: "delete_user", arguments: ["email": .string("${own_email}")], expressions: ["/email": code]),
                protocols: [1, 2], varExpressions: ["own_email": code])
        }
        let swift = emitter.handle(request("xcuitest", #"try runAccount("own").email"#))
        #expect(swift.lines == [#"try deleteTestAccount(email: try runAccount("own").email)"#])
        #expect(swift.protocol == 2)
        let kotlin = emitter.handle(request("compose", #"runAccount("own").email"#))
        #expect(kotlin.lines == [#"deleteTestAccount(email = runAccount("own").email)"#])

        let routes = AuthEmitterTests.routesEmitter()
        var disable = request("xcuitest", "account.email")
        disable.step?.tool = "disable_user"
        let refused = routes.handle(disable)
        #expect(refused.ok == false)
        #expect(refused.message?.contains("/email") == true, "\(refused.message ?? "")")
        let mapped = emitter.handle(
            EmitRequest(framework: "xcuitest", phase: "setup", protocols: [1, 2], varExpressions: ["auth_config": "x"]))
        #expect(mapped.ok == false)
    }

    @Test("A templated step becomes the app's helper call, with the email as a literal of the language")
    func templates() throws {
        let (emitter, url) = try emitter(
            #"""
            {"provider":"firebase-emulator","projectId":"demo-example","generatedTests":{
              "ios":{"delete_user":"try deleteTestAccount(email: {{email}})","disable_user":"await disable({{email}})",
                     "enable_user":"enable({{email}})"},
              "android":{"delete_user":"deleteTestAccount(email = {{email}})"}}}
            """#)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(emitter.handle(step("delete_user")) == EmitReply(
            lines: [#"try deleteTestAccount(email: "a$b@example.com")"#], requires: ["throws"]))
        #expect(emitter.handle(step("disable_user")).requires == ["async"])
        #expect(emitter.handle(step("enable_user")) == EmitReply(lines: [#"enable("a$b@example.com")"#]))
        let tryEmail = EmitRequest(
            framework: "xcuitest", phase: "step",
            step: .init(tool: "enable_user", arguments: ["email": .string("try-await@example.com")]))
        #expect(emitter.handle(tryEmail).requires == nil)
        #expect(emitter.handle(step("delete_user", framework: "compose")) == EmitReply(
            lines: [#"deleteTestAccount(email = "a\$b@example.com")"#]))
        let untemplated = emitter.handle(step("delete_user", framework: "espresso").withTool("revoke_tokens"))
        #expect(untemplated.ok == false)
        #expect(untemplated.message?.contains("auth.generatedTests.android.revoke_tokens") == true)
        #expect(emitter.handle(EmitRequest(framework: "xcuitest", phase: "setup")) == EmitReply())
    }

    @Test("With test-routes, a template replaces only its step; setup and other steps keep the routes")
    func templatesWithRoutes() throws {
        let (emitter, url) = try emitter(
            #"""
            {"provider":"test-routes","baseURL":"http://127.0.0.1:8081",
             "routes":{"disable_user":{"method":"PUT","path":"/_test/accounts/{email}/disabled"}},
             "generatedTests":{"ios":{"delete_user":"try deleteTestAccount(email: {{email}})"}}}
            """#)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(emitter.handle(step("delete_user")).lines == [#"try deleteTestAccount(email: "a$b@example.com")"#])
        #expect(emitter.handle(step("disable_user")).lines?.first?.hasPrefix("try authExpect(\"PUT\"") == true)
        #expect(emitter.handle(EmitRequest(framework: "xcuitest", phase: "setup")).members?.isEmpty == false)
    }
}

extension EmitRequest {
    fileprivate func withTool(_ tool: String) -> EmitRequest {
        var copy = self
        copy.step = .init(tool: tool, arguments: step?.arguments)
        return copy
    }
}
