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
        _ url: URL, _ transport: StubTransport, settle: Duration = .seconds(2), run: String = "r1",
        holds: URL = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
    ) async throws -> AuthReply {
        let request = try JSONDecoder().decode(
            AuthRequest.self,
            from: Data(
                #"{"protocol":1,"verb":"flow_start","run":{"id":"\#(run)"},"vars":{"auth_config":"\#(url.path)"}}"#.utf8))
        return try await handler(transport, settle: settle, holds: holds).handle(request)
    }

    private func handler(_ transport: StubTransport, settle: Duration = .seconds(2), holds: URL) -> AuthHandler {
        AuthHandler(environment: [:], transport: transport, accountSettleTimeout: settle, holdsDirectory: holds)
    }

    private func call(_ verb: String, state: AuthState, tool: String = "delete_user", run: String) throws -> AuthRequest {
        let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        return try JSONDecoder().decode(
            AuthRequest.self,
            from: Data(
                #"{"protocol":1,"verb":"\#(verb)","run":{"id":"\#(run)"},"state":\#(encoded),"passed":true,"step":{"tool":"\#(tool)","arguments":{"email":"user@example.com"}}}"#
                    .utf8))
    }

    @Test("A run that deletes a declared account holds it: a parallel start neither recreates nor checks it until flow_end")
    func heldAccount() async throws {
        let url = try config(accounts: #"[{"email":"user@example.com","password":"secret123"}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: holds) }
        let transport = StubTransport([
            "GET /": [(200, "{}")],
            Self.lookup: [(200, Self.user)],
            Self.delete: [(200, "{}")],
        ])
        let start = try await flowStart(url, transport, run: "a", holds: holds)
        let state = try #require(start.state)
        let deleted = try await handler(transport, holds: holds).handle(call("step", state: state, run: "a"))
        #expect(deleted.ok == true)
        #expect(deleted.state?.holds == ["user@example.com"])

        // Run b starts while the account is gone: it creates nothing and passes.
        let missing = StubTransport(["GET /": [(200, "{}")], Self.lookup: [(200, Self.none)]])
        let other = try await flowStart(url, missing, run: "b", holds: holds)
        #expect(other.ok == true)
        #expect(other.message?.hasSuffix("created 0 of 1 declared account(s), left 1 another run is changing") == true)
        #expect(!(await missing.sent).contains { $0.path.hasSuffix("/accounts") })

        // Run b can't change the account run a holds.
        let otherState = try #require(other.state)
        let refused = try await handler(StubTransport([Self.lookup: [(200, Self.user)]]), holds: holds)
            .handle(call("step", state: otherState, tool: "disable_user", run: "b"))
        #expect(refused.ok == false)
        #expect(refused.message?.contains("Another run on this Mac changed user@example.com") == true)
        #expect(refused.message?.contains(holds.path) == true)

        // flow_end restores and releases: the next start sees the account again.
        let restore = StubTransport([
            Self.lookup: [(200, Self.none)],
            Self.base + ":batchCreate": [(200, "{}")],
            Self.update: [(200, "{}")],
        ])
        let ended = try await handler(restore, holds: holds).handle(call("flow_end", state: try #require(deleted.state), run: "a"))
        #expect(ended.ok == true)
        let after = StubTransport(["GET /": [(200, "{}")], Self.lookup: [(200, Self.user)]])
        let next = try await flowStart(url, after, run: "c", holds: holds)
        #expect(next.message?.hasSuffix("created 0 of 1 declared account(s)") == true)
    }

    @Test("A hold whose amoo process is gone is stale and cleared")
    func staleHold() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = AccountHolds.Owner(pid: 4242, started: 1_800_000_000)
        let dead = AccountHolds(directory: directory, owner: owner, isAlive: { _ in false })
        try dead.take(host: "127.0.0.1:9099", projectId: "p", email: "User@Example.com", run: "a")
        #expect(try !dead.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "b"))
        let live = AccountHolds(directory: directory, owner: owner, isAlive: { _ in true })
        try live.take(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", run: "a")
        #expect(try live.isHeld(host: "localhost:9099", projectId: "p", email: "USER@example.com", otherThan: "b"))
        #expect(try live.isHeld(host: "[::1]:9099", projectId: "p", email: "user@example.com", otherThan: "b"))
        #expect(try !live.isHeld(host: "127.0.0.1:9199", projectId: "p", email: "user@example.com", otherThan: "b"))
        #expect(try !live.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "a"))
        #expect(throws: AuthError.accountHeld(email: "user@example.com", holds: directory.path)) {
            try live.take(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", run: "b")
        }
        live.release(host: "127.0.0.1:9099", projectId: "p", emails: ["user@example.com"], run: "b")
        #expect(try live.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "b"))
        live.release(host: "127.0.0.1:9099", projectId: "p", emails: ["user@example.com"], run: "a")
        #expect(try !live.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "b"))
    }

    @Test("A hold names its owner by pid and start time; a reused pid, pid 1 or an unreadable file holds nothing")
    func ownerIdentity() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let me = try #require(AccountHolds.process(getpid()))
        #expect(AccountHolds.isRunning(me))
        #expect(!AccountHolds.isRunning(AccountHolds.Owner(pid: me.pid, started: me.started - 60)))
        #expect(AccountHolds.process(1) == nil)
        #expect(throws: AuthError.self) {
            try AccountHolds(directory: directory, owner: nil)
                .take(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", run: "a")
        }
        let holds = AccountHolds(directory: directory, owner: me)
        try holds.take(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", run: "a")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }
        #expect(files.count == 1)
        try Data().write(to: directory.appending(path: try #require(files.first)))
        #expect(try !holds.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "b"))
        try holds.take(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", run: "b")
        #expect(try holds.isHeld(host: "127.0.0.1:9099", projectId: "p", email: "user@example.com", otherThan: "a"))
    }

    @Test("A step that finds the account gone while another run holds it says so, not that it doesn't exist")
    func heldWhileMissing() async throws {
        let url = try config(accounts: #"[{"email":"user@example.com","password":"secret123"}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: holds) }
        let start = try await flowStart(
            url, StubTransport(["GET /": [(200, "{}")], Self.lookup: [(200, Self.user)]]), run: "b", holds: holds)
        let other = AccountHolds(directory: holds, owner: try #require(AccountHolds.process(getpid())))
        let gone = StubTransport([Self.lookup: [(200, Self.none)]])
        // Run a takes the hold and deletes the account after b's first check; b's lookup then finds nothing.
        try other.take(host: "127.0.0.1:9099", projectId: "demo-example", email: "user@example.com", run: "a")
        let refused = try await handler(gone, holds: holds).handle(call("step", state: try #require(start.state), run: "b"))
        #expect(refused.message?.contains("Another run on this Mac changed user@example.com") == true)
    }

    @Test("A failed step on an account the run already holds, spelt in another case, keeps the hold")
    func failedStepKeepsEarlierHold() async throws {
        let url = try config(accounts: #"[{"email":"user@example.com","password":"secret123"}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: holds) }
        let transport = StubTransport([
            "GET /": [(200, "{}")], Self.lookup: [(200, Self.user)], Self.update: [(200, "{}"), (500, "{}")],
        ])
        let start = try await flowStart(url, transport, run: "a", holds: holds)
        let disabled = try await handler(transport, holds: holds)
            .handle(call("step", state: try #require(start.state), tool: "disable_user", run: "a"))
        #expect(disabled.ok == true)
        var state = try #require(disabled.state)
        state.holds = ["USER@example.com"]
        let failed = try await handler(transport, holds: holds).handle(call("step", state: state, tool: "revoke_tokens", run: "a"))
        #expect(failed.ok == false)
        let probe = AccountHolds(directory: holds, owner: nil)
        #expect(try probe.isHeld(host: "127.0.0.1:9099", projectId: "demo-example", email: "user@example.com", otherThan: "b"))
    }

    @Test("A step whose change fails releases the hold it took")
    func failedChangeReleases() async throws {
        let url = try config(accounts: #"[{"email":"user@example.com","password":"secret123"}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: holds) }
        let transport = StubTransport(["GET /": [(200, "{}")], Self.lookup: [(200, Self.user)], Self.delete: [(500, "{}")]])
        let start = try await flowStart(url, transport, run: "a", holds: holds)
        let failed = try await handler(transport, holds: holds).handle(call("step", state: try #require(start.state), run: "a"))
        #expect(failed.ok == false)
        let other = try await flowStart(url, transport, run: "b", holds: holds)
        #expect(other.message?.hasSuffix("created 0 of 1 declared account(s)") == true)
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
        #expect(reply.message?.contains("Could not create the declared account new@example.com") == true)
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
