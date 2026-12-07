import ExtensionKit
import Foundation
import Testing

@testable import AuthBridge

@Suite("Run accounts")
struct RunAccountTests {
    static let base = "POST /identitytoolkit.googleapis.com/v1/projects/demo-example/accounts"
    static let user = #"{"users":[{"localId":"u-9","email":"deleted-run42@example.test"}]}"#

    private func config(_ runAccounts: String, provider: String = #""provider":"firebase-emulator","projectId":"demo-example""#) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data(#"{"auth":{\#(provider),"host":"127.0.0.1:9099","runAccounts":\#(runAccounts)}}"#.utf8).write(to: url)
        return url
    }

    private func handler(_ transport: StubTransport, holds: URL) -> AuthHandler {
        AuthHandler(environment: [:], transport: transport, holdsDirectory: holds)
    }

    private func request(_ json: String) throws -> AuthRequest {
        try JSONDecoder().decode(AuthRequest.self, from: Data(json.utf8))
    }

    @Test("flow_start creates each run account with a fresh email and claims, and hands the flow its variables")
    func created() async throws {
        let url = try config(#"[{"name":"deleted","password":"secret123","claims":{"plan":"pro"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        let transport = StubTransport([
            "GET /": [(200, "{}")], Self.base: [(200, #"{"localId":"u-9"}"#)], Self.base + ":update": [(200, "{}")],
        ])
        let reply = try await handler(transport, holds: holds).handle(
            request(#"{"protocol":1,"verb":"flow_start","run":{"id":"RUN-42-abcdef-0123456789"},"vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.ok == true)
        let email = "deleted-run42abcdef0123456789@example.test"
        #expect(reply.vars == ["deleted_email": email, "deleted_password": "secret123"])
        #expect(reply.state?.runAccounts == [email])
        #expect(reply.message?.hasSuffix("created 1 account(s) for this run") == true)
        let sent = await transport.sent
        #expect(sent.contains { $0.path.hasSuffix("/accounts") && $0.body == .object(["email": .string(email), "password": .string("secret123")]) })
        #expect(sent.contains { $0.path.hasSuffix(":update") && $0.body?.objectValue?["customAttributes"] == .string(#"{"plan":"pro"}"#) })
    }

    @Test("A step on the run's own account takes no hold and leaves nothing for flow_end to restore")
    func ownAccountStep() async throws {
        let holds = FileManager.default.temporaryDirectory.appending(path: "holds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: holds) }
        let transport = StubTransport([Self.base + ":lookup": [(200, Self.user)], Self.base + ":delete": [(200, "{}")]])
        let state = #"{"configPath":"/x","host":"127.0.0.1:9099","projectId":"demo-example","run":"run42","runAccounts":["deleted-run42@example.test"]}"#
        let reply = try await handler(transport, holds: holds).handle(
            request(#"{"protocol":1,"verb":"step","run":{"id":"run42"},"state":\#(state),"step":{"tool":"delete_user","arguments":{"email":"Deleted-Run42@example.test"}}}"#))
        #expect(reply.ok == true)
        #expect(reply.state?.holds == nil)
        #expect(reply.state?.originals == nil)
        #expect(!FileManager.default.fileExists(atPath: holds.path))
        let end = try await handler(transport, holds: holds).handle(
            request(#"{"protocol":1,"verb":"flow_end","run":{"id":"run42"},"state":\#(state),"passed":true}"#))
        #expect(end.message == "No accounts to restore")
    }

    @Test("A run account that can't be created fails flow_start with its email")
    func notCreated() async throws {
        let url = try config(#"[{"name":"deleted","password":"secret123"}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = StubTransport(["GET /": [(200, "{}")], Self.base: [(400, #"{"error":{"message":"WEAK_PASSWORD"}}"#)]])
        let reply = try await handler(transport, holds: FileManager.default.temporaryDirectory.appending(path: "h-\(UUID().uuidString)"))
            .handle(request(#"{"protocol":1,"verb":"flow_start","run":{"id":"r1"},"vars":{"auth_config":"\#(url.path)"}}"#))
        #expect(reply.ok == false)
        #expect(reply.message?.contains("deleted-r1@example.test") == true)
    }

    @Test("runAccounts are checked: emulator only, names that make variables, unique, a long enough password", arguments: [
        (#"[{"name":"Deleted","password":"secret123"}]"#, "auth.runAccounts[0].name must be lowercase"),
        (#"[{"name":"a","password":"secret123"},{"name":"a","password":"secret123"}]"#, "auth.runAccounts[1].name is declared twice"),
        (#"[{"name":"a","password":"12345"}]"#, "auth.runAccounts[0].password must have at least 6 characters"),
        (#"[{"name":"a234567890123456789012345678901","password":"secret123"}]"#, "auth.runAccounts[0].name must have at most 30 characters"),
        (#"[{"name":"a","password":"secret123","email":"x@example.com"}]"#, "unknown key auth.runAccounts[0].email"),
    ])
    func problems(runAccounts: String, expected: String) throws {
        let url = try config(runAccounts)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try AuthConfig.load(from: url)
            Issue.record("loaded")
        } catch let error as AuthError {
            #expect(error.localizedDescription.contains(expected), "\(error.localizedDescription)")
        }
    }

    @Test("runAccounts on test-routes are refused")
    func testRoutes() throws {
        let url = try config(
            #"[{"name":"a","password":"secret123"}]"#,
            provider: #""provider":"test-routes","baseURL":"http://127.0.0.1:8081","routes":{}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: AuthError.self) { try AuthConfig.load(from: url) }
    }
}

extension JSONValue {
    fileprivate var objectValue: [String: JSONValue]? {
        if case .object(let members) = self {
            return members
        }
        return nil
    }
}
