import ExtensionKit
import Foundation
import Testing

@testable import AuthBridge

/// Steps that select by `uid` or `kind`, and the run's own tenant on the emulator.
@Suite("Account selectors and tenants")
struct AccountSelectorTests {
    static let project = "/identitytoolkit.googleapis.com/v1/projects/demo-example"
    static let tenant = "\(project)/tenants/run-tenant"
    static let makeTenant = "GET /identitytoolkit.googleapis.com/v2/projects/demo-example/tenants/run-tenant"
    static let list = "GET \(tenant)/accounts:batchGet"
    static let ok = #"{"kind":"ok"}"#
    static let none = #"{"kind":"identitytoolkit#GetAccountInfoResponse"}"#

    static let shared = AuthState(configPath: "/unused", host: "127.0.0.1:9099", projectId: "demo-example")
    static let own: AuthState = {
        var state = shared
        state.tenant = "run-tenant"
        return state
    }()

    /// Records as the emulator lists them (firebase-tools 16.0.1).
    static func anonymous(_ id: String, tenant: String? = "run-tenant", extra: String = "") -> String {
        let member = tenant.map { #","tenantId":"\#($0)""# } ?? ""
        return #"{"localId":"\#(id)","lastLoginAt":"1800000000000","createdAt":"1800000000000","lastRefreshAt":"2027-01-15T08:00:00.000Z"\#(member)\#(extra)}"#
    }

    static func listing(_ users: [String], next: String? = nil) -> String {
        #"{"kind":"identitytoolkit#DownloadAccountResponse","users":[\#(users.joined(separator: ","))]"#
            + (next.map { #","nextPageToken":"\#($0)""# } ?? "") + "}"
    }

    private func handler(_ transport: StubTransport) -> AuthHandler {
        AuthHandler(
            environment: [:], transport: transport, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            makeSessionID: { "run-tenant" })
    }

    private func request(_ json: String) throws -> AuthRequest {
        try JSONDecoder().decode(AuthRequest.self, from: Data(json.utf8))
    }

    private func step(_ tool: String, _ arguments: String, state: AuthState) throws -> AuthRequest {
        let state = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        return try request(
            #"{"protocol":1,"verb":"step","run":{"id":"r1"},"state":\#(state),"step":{"tool":"\#(tool)","arguments":\#(arguments)}}"#)
    }

    private func flowEnd(_ state: AuthState?) throws -> AuthRequest {
        let state = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        return try request(#"{"protocol":1,"verb":"flow_end","state":\#(state),"passed":true}"#)
    }

    private func write(_ auth: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "auth-\(UUID().uuidString).json")
        try Data(#"{"auth":\#(auth)}"#.utf8).write(to: url)
        return url
    }

    // MARK: kind

    @Test("delete_user by kind deletes only the anonymous accounts, on every page of the run's tenant")
    func deleteByKind() async throws {
        let others = [
            #"{"localId":"admin-1","lastLoginAt":"1","emailVerified":false,"tenantId":"run-tenant","createdAt":"1"}"#,
            Self.anonymous("custom-1", extra: #","customAuth":true"#),
            Self.anonymous("linked-1", extra: #","providerUserInfo":[{"providerId":"google.com","rawId":"g"}]"#),
            Self.anonymous("mail-1", extra: #","email":"a@example.test","emailVerified":false"#),
            Self.anonymous("phone-1", extra: #","phoneNumber":"+15555550100""#),
            Self.anonymous("password-1", extra: #","passwordHash":"fakeHash:salt=s:password=secret123""#),
        ]
        let transport = StubTransport([
            Self.list: [
                (200, Self.listing([Self.anonymous("a-1")] + others, next: "a-1")),
                (200, Self.listing([Self.anonymous("a-2", extra: #","disabled":true,"providerUserInfo":[]"#)])),
            ],
            "POST \(Self.tenant)/accounts:delete": [(200, Self.ok)],
        ])
        let reply = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: Self.own))
        #expect(reply.ok == true, "\(reply.message ?? "")")
        #expect(reply.message == "Deleted 2 anonymous account(s) in this run's tenant")
        #expect(reply.result == .object(["deleted": .bool(true)]))
        #expect(reply.state == Self.own)
        let sent = await transport.sent
        #expect(sent.map(\.path) == [
            "\(Self.tenant)/accounts:batchGet", "\(Self.tenant)/accounts:batchGet",
            "\(Self.tenant)/accounts:delete", "\(Self.tenant)/accounts:delete",
        ])
        #expect(sent.suffix(2).map(\.body) == [.object(["localId": .string("a-1")]), .object(["localId": .string("a-2")])])
        #expect(await transport.sentQueries.prefix(2) == ["maxResults=1000", "maxResults=1000&nextPageToken=a-1"])
        #expect(await transport.sentHeaders.allSatisfy { $0["Authorization"] == "Bearer owner" })
    }

    @Test("The other steps by kind update each match in the tenant", arguments: [
        ("disable_user", "Disabled 2 anonymous", ["disableUser": JSONValue.bool(true)], ["disabled": JSONValue.bool(true)]),
        ("enable_user", "Enabled 2 anonymous", ["disableUser": .bool(false)], ["disabled": .bool(false)]),
        ("revoke_tokens", "Revoked tokens of 2 anonymous", ["validSince": .string("1800000000")], ["valid_since": .number(1_800_000_000)]),
    ])
    func updateByKind(tool: String, message: String, fields: [String: JSONValue], result: [String: JSONValue]) async throws {
        let transport = StubTransport([
            Self.list: [(200, Self.listing([Self.anonymous("a-1"), Self.anonymous("a-2")]))],
            "POST \(Self.tenant)/accounts:update": [(200, Self.ok)],
        ])
        let reply = try await handler(transport).handle(step(tool, #"{"kind":"anonymous"}"#, state: Self.own))
        #expect(reply.ok == true)
        #expect(reply.message?.hasPrefix(message) == true, "\(reply.message ?? "")")
        #expect(reply.result == .object(result))
        #expect(await transport.sent.suffix(2).map(\.body) == ["a-1", "a-2"].map {
            .object(fields.merging(["localId": .string($0)]) { first, _ in first })
        })
    }

    @Test("A kind with no match fails: the app never signed in, or never joined the tenant")
    func kindWithoutMatch() async throws {
        let transport = StubTransport([Self.list: [(200, #"{"kind":"identitytoolkit#DownloadAccountResponse"}"#)]])
        let reply = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: Self.own))
        #expect(reply.ok == false)
        #expect(reply.message?.hasPrefix("0 anonymous accounts in this run's tenant") == true)
        #expect(reply.result == ExtensionFailureKind.usageError.result)
    }

    @Test("A kind step without a tenant sends nothing: it can't reach the project every run shares", arguments: AuthHandler.steps)
    func kindNeverReachesTheProject(tool: String) async throws {
        var empty = Self.shared
        empty.tenant = ""
        for state in [Self.shared, empty] {
            let transport = StubTransport([
                "GET \(Self.project)/accounts:batchGet": [(200, Self.listing([Self.anonymous("a-1", tenant: nil)]))],
                "POST \(Self.project)/accounts:delete": [(200, Self.ok)],
                "POST \(Self.project)/accounts:update": [(200, Self.ok)],
            ])
            let reply = try await handler(transport).handle(step(tool, #"{"kind":"anonymous"}"#, state: state))
            #expect(reply.ok == false)
            #expect(reply.message?.contains("auth.tenantPerRun") == true)
            #expect(reply.result == ExtensionFailureKind.usageError.result)
            #expect(await transport.sent.isEmpty)
        }
    }

    @Test("The client itself refuses to list without a tenant")
    func clientListNeedsTenant() async throws {
        for tenant in [nil, ""] as [String?] {
            let transport = StubTransport([:])
            let client = EmulatorClient(host: "127.0.0.1:9099", projectId: "demo-example", tenant: tenant, transport: transport)
            await #expect(throws: AuthError.noRunPool(.firebaseEmulator)) { try await client.accounts(of: .anonymous) }
            await #expect(throws: AuthError.noRunPool(.firebaseEmulator)) { try await client.makeTenant() }
            #expect(await transport.sent.isEmpty)
        }
    }

    @Test("A listing that holds an account of the project or another tenant changes nothing", arguments: ["other-tenant", nil] as [String?])
    func foreignAccount(tenant: String?) async throws {
        let transport = StubTransport([
            Self.list: [(200, Self.listing([Self.anonymous("a-1"), Self.anonymous("x-1", tenant: tenant)]))],
            "POST \(Self.tenant)/accounts:delete": [(200, Self.ok)],
        ])
        let reply = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: Self.own))
        #expect(reply.ok == false)
        #expect(reply.result == ExtensionFailureKind.toolError.result)
        #expect(await transport.sent.count == 1)
    }

    @Test("A listing that makes no sense, or repeats its cursor, fails instead of looping", arguments: [
        #"{"users":{}}"#, #"{"users":["a"]}"#, AccountSelectorTests.listing([], next: "same"),
    ])
    func malformedListing(body: String) async throws {
        let transport = StubTransport([Self.list: [(200, body)]])
        let reply = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: Self.own))
        #expect(reply.result == ExtensionFailureKind.toolError.result)
    }

    // MARK: uid

    /// The account below, as the emulator returns it from a tenant.
    static func account(tenant: String) -> String {
        account.replacingOccurrences(of: #""localId":"u-1""#, with: #""localId":"u-1","tenantId":"\#(tenant)""#)
    }

    static let account =
        #"{"users":[{"localId":"u-1","email":"user@example.com","passwordHash":"fakeHash:salt=s1:password=secret123"}]}"#

    @Test("A uid of a shared account is protected as its email is: flow_end puts it back")
    func uidOfSharedAccount() async throws {
        let lookup = "POST \(Self.project)/accounts:lookup"
        let transport = StubTransport([
            lookup: [(200, Self.account), (200, Self.account), (200, Self.none)],
            "POST \(Self.project)/accounts:update": [(200, Self.ok)],
            "POST \(Self.project)/accounts:delete": [(200, Self.ok)],
            "POST \(Self.project)/accounts:batchCreate": [(200, #"{"error":[]}"#)],
        ])
        let handler = handler(transport)
        let disabled = try await handler.handle(step("disable_user", #"{"email":"User@example.com"}"#, state: Self.shared))
        #expect(await transport.sent.first?.body == .object(["email": .array([.string("User@example.com")])]))
        let state = try #require(disabled.state)
        let deleted = try await handler.handle(step("delete_user", #"{"uid":"u-1"}"#, state: state))
        #expect(deleted.message == "Deleted account u-1; flow_end recreates it")
        #expect(deleted.result == .object([
            "email": .string("user@example.com"), "local_id": .string("u-1"), "deleted": .bool(true),
        ]))
        #expect(await transport.sent.contains { $0.body == .object(["localId": .array([.string("u-1")])]) })
        // One original for the account, however the steps named it.
        #expect(deleted.state?.originals?.count == 1)
        let end = try await handler.handle(flowEnd(try #require(deleted.state)))
        #expect(end.message == "Restored 1 account(s)")
        #expect(await transport.sent.last?.body == .object(["localId": .string("u-1"), "password": .string("secret123")]))
    }

    @Test("A uid of an account without an email is restored by its uid")
    func uidWithoutEmail() async throws {
        let transport = StubTransport([
            "POST \(Self.project)/accounts:lookup": [(200, #"{"users":[\#(Self.anonymous("a-1", tenant: nil))]}"#), (200, #"{"users":[{"localId":"a-1","disabled":true}]}"#)],
            "POST \(Self.project)/accounts:update": [(200, Self.ok)],
        ])
        let reply = try await handler(transport).handle(step("disable_user", #"{"uid":"a-1"}"#, state: Self.shared))
        #expect(reply.message == "Disabled account a-1")
        #expect(reply.result == .object(["local_id": .string("a-1"), "disabled": .bool(true)]))
        #expect(reply.state?.originals?.keys.first == "a-1")
        let end = try await handler(transport).handle(flowEnd(try #require(reply.state)))
        #expect(end.ok == true)
        let bodies = await transport.sent.suffix(2).map(\.body)
        #expect(bodies == [
            .object(["localId": .array([.string("a-1")])]),
            .object(["localId": .string("a-1"), "disableUser": .bool(false)]),
        ])
    }

    @Test("A uid of the run's own account, by runAccounts or by tenant, leaves nothing to restore")
    func uidOfOwnAccount() async throws {
        var listed = Self.shared
        listed.runAccounts = ["USER@example.com"]
        for (state, base, account) in [
            (listed, Self.project, Self.account), (Self.own, Self.tenant, Self.account(tenant: "run-tenant")),
        ] {
            let transport = StubTransport([
                "POST \(base)/accounts:lookup": [(200, account)], "POST \(base)/accounts:delete": [(200, Self.ok)],
            ])
            let reply = try await handler(transport).handle(step("delete_user", #"{"uid":"u-1"}"#, state: state))
            #expect(reply.message == "Deleted account u-1")
            #expect(reply.state?.originals == nil)
        }
    }

    @Test("With a tenant, a lookup that answers with an account of the project or another tenant changes nothing")
    func foreignLookup() async throws {
        for account in [Self.account, Self.account(tenant: "other-tenant")] {
            for arguments in [#"{"uid":"u-1"}"#, #"{"email":"user@example.com"}"#] {
                let transport = StubTransport([
                    "POST \(Self.tenant)/accounts:lookup": [(200, account)],
                    "POST \(Self.tenant)/accounts:delete": [(200, Self.ok)],
                ])
                let reply = try await handler(transport).handle(step("delete_user", arguments, state: Self.own))
                #expect(reply.ok == false)
                #expect(reply.result == ExtensionFailureKind.toolError.result)
                #expect(await transport.sent.count == 1)
            }
        }
    }

    @Test("The message for a missing account names the run's tenant only when the run has one")
    func missingAccountMessage() async throws {
        for (state, base, message) in [
            (Self.shared, Self.project, "The auth emulator has no account with uid u-1"),
            (Self.own, Self.tenant, "The auth emulator has no account with uid u-1 in this run's tenant"),
        ] {
            let transport = StubTransport(["POST \(base)/accounts:lookup": [(200, Self.none)]])
            let reply = try await handler(transport).handle(step("delete_user", #"{"uid":"u-1"}"#, state: state))
            #expect(reply.message == message)
        }
    }

    @Test("With a tenant, a uid or email of the shared project isn't found and nothing changes")
    func sharedAccountFromTenant() async throws {
        for arguments in [#"{"uid":"u-1"}"#, #"{"email":"user@example.com"}"#] {
            let transport = StubTransport([
                "POST \(Self.tenant)/accounts:lookup": [(200, Self.none)],
                "POST \(Self.project)/accounts:lookup": [(200, Self.account)],
            ])
            let reply = try await handler(transport).handle(step("delete_user", arguments, state: Self.own))
            #expect(reply.ok == false)
            #expect(reply.message?.hasPrefix("The auth emulator has no account with ") == true)
            #expect(reply.result == ExtensionFailureKind.usageError.result)
            #expect(await transport.sent.map(\.path) == ["\(Self.tenant)/accounts:lookup"])
        }
    }

    // MARK: test-routes

    static let selectorRoutes: [String: AuthConfig.Route] = TestRoutesTests.routes.merging([
        "delete_user_by_kind": .init(method: "DELETE", path: "/_test/sessions/{session}/accounts/kind/{kind}"),
        "disable_user_by_uid": .init(method: "PUT", path: "/_test/accounts/id/{uid}/disabled"),
        "enable_user_by_uid": .init(method: "DELETE", path: "/_test/accounts/id/{uid}/disabled"),
        "revoke_tokens_by_uid": .init(method: "DELETE", path: "/_test/accounts/id/{uid}/tokens"),
    ]) { first, _ in first }

    /// A run on the backend above, in a session of its own or on the shared data.
    static func backend(session: String?) -> AuthState {
        AuthState(
            configPath: "/unused",
            backend: BackendState(
                baseURL: "http://127.0.0.1:8081", sessionHeader: session.map { _ in "X-Test-Session" }, session: session,
                routes: selectorRoutes))
    }

    @Test("A test-routes step by uid or kind calls the route of its selector, in the run's session")
    func testRoutesSelectors() async throws {
        let transport = StubTransport([
            "PUT /_test/accounts/id/a/1/disabled": [(204, "")],
            "DELETE /_test/sessions/run-session/accounts/kind/anonymous": [(200, ""), (404, "")],
        ])
        let state = Self.backend(session: "run-session")
        let uid = try await handler(transport).handle(step("disable_user", #"{"uid":"a/1"}"#, state: state))
        #expect(uid.message == "disable_user done for uid a/1")
        #expect(uid.result == .object(["local_id": .string("a/1"), "status": .number(204)]))
        let kind = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: state))
        #expect(kind.message == "delete_user done for kind anonymous")
        #expect(kind.result == .object(["status": .number(200)]))
        #expect(uid.state == state && kind.state == state)
        #expect(await transport.sentHeaders.allSatisfy { $0["X-Test-Session"] == "run-session" })

        let none = try await handler(transport).handle(step("delete_user", #"{"kind":"anonymous"}"#, state: state))
        #expect(none.message?.contains("delete_user_by_kind route answered 404") == true)
        #expect(none.result == ExtensionFailureKind.environmentError.result)
    }

    @Test("A selector with no route is a missing capability, and a kind outside a session is refused first")
    func testRoutesRefusals() async throws {
        let transport = StubTransport([:])
        for (state, arguments, kind, message) in [
            (TestRoutesTests.inSession, #"{"uid":"u-1"}"#, ExtensionFailureKind.missingCapability, "no disable_user_by_uid route"),
            (TestRoutesTests.inSession, #"{"kind":"anonymous"}"#, .missingCapability, "no disable_user_by_kind route"),
            (TestRoutesTests.shared, #"{"uid":"u-1"}"#, .missingCapability, "no disable_user_by_uid route"),
            (TestRoutesTests.shared, #"{"kind":"anonymous"}"#, .usageError, "Set auth.sessionHeader"),
        ] {
            let reply = try await handler(transport).handle(step("disable_user", arguments, state: state))
            #expect(reply.ok == false)
            #expect(reply.result == kind.result, "\(arguments): \(reply.message ?? "")")
            #expect(reply.message?.contains(message) == true, "\(reply.message ?? "")")
        }
        let provider = TestRoutesProvider(
            context: ProviderContext(
                environment: [:], transport: transport, now: { Date() }, makeSessionID: { "s" }, accountSettleTimeout: .zero))
        await #expect(throws: AuthError.noRunPool(.testRoutes)) {
            try await provider.perform("delete_user", on: .kind(.anonymous), state: Self.backend(session: nil))
        }
        #expect(await transport.sent.isEmpty)
    }

    @Test("Without a session, flow_end undoes changes by uid and by email, the last one first")
    func testRoutesRestoreByUid() async throws {
        let byUid = "/_test/accounts/id/u-1/disabled"
        let byEmail = "/_test/accounts/user@example.com/disabled"
        let transport = StubTransport([
            "PUT \(byUid)": [(204, "")], "DELETE \(byUid)": [(204, "")],
            "PUT \(byEmail)": [(204, "")], "DELETE \(byEmail)": [(204, "")],
            "DELETE /_test/accounts/id/u-2/tokens": [(204, "")],
        ])
        var state = Self.backend(session: nil)
        for (tool, arguments) in [
            ("disable_user", #"{"uid":"u-1"}"#), ("enable_user", #"{"email":"user@example.com"}"#), ("enable_user", #"{"uid":"u-1"}"#),
        ] {
            state = try #require(try await handler(transport).handle(step(tool, arguments, state: state)).state)
        }
        let end = try await handler(transport).handle(flowEnd(state))
        #expect(end.message == "Restored 2 account(s)")
        #expect(await transport.sent.suffix(2).map { "\($0.method) \($0.path)" } == ["PUT \(byEmail)", "DELETE \(byUid)"])

        let revoked = try await handler(transport).handle(
            step("revoke_tokens", #"{"uid":"u-2"}"#, state: Self.backend(session: nil)))
        let failed = try await handler(transport).handle(flowEnd(try #require(revoked.state)))
        #expect(failed.message == "Could not restore u-2: revoke_tokens can't be undone")
    }

    @Test("A route or template key by uid or kind takes its own placeholder, and a kind needs a pool per run", arguments: [
        (#""routes":{"delete_user_by_uid":{"method":"DELETE","path":"/a/{email}"}}"#, "delete_user_by_uid.path uses unknown placeholder {email}"),
        (#""routes":{"delete_user_by_uid":{"method":"DELETE","path":"/a"}}"#, "delete_user_by_uid.path must hold {uid}"),
        (#""routes":{"delete_user_by_kind":{"method":"DELETE","path":"/a/anonymous"}},"sessionHeader":"X-S","launchEnvironment":{"A":"{{sessionId}}"}"#, "must hold {kind}"),
        (#""routes":{"delete_user_by_kind":{"method":"DELETE","path":"/a/{kind}"}}"#, "auth.routes.delete_user_by_kind needs auth.sessionHeader"),
        (#""routes":{"delete_user":{"method":"DELETE","path":"/a/{uid}"}}"#, "unknown placeholder {uid}"),
        (#""routes":{"delete_user_by_email":{"method":"DELETE","path":"/a/{email}"}}"#, "is not a step"),
        (#""routes":{"release_by_uid":{"method":"DELETE","path":"/a/{uid}"}}"#, "is not a step"),
        (#""generatedTests":{"ios":{"delete_user_by_uid":"f({{email}})"}}"#, "unknown placeholder {{email}}; use {{uid}}"),
        (#""generatedTests":{"ios":{"delete_user_by_uid":"f()"}}"#, "must use {{uid}}"),
        (#""generatedTests":{"ios":{"delete_user_by_uid":"f(\"{{uid}}\")"}}"#, "quotes {{uid}}"),
        (#""generatedTests":{"ios":{"delete_user_by_kind":"f({{kind}})"}}"#, "auth.generatedTests.ios.delete_user_by_kind needs auth.tenantPerRun"),
        (#""tenantPerRun":true,"launchEnvironment":{"A":"{{sessionId}}"},"generatedTests":{"ios":{"delete_user_by_kind":"f()"}}"#, "must use {{kind}}"),
    ])
    func selectorKeyProblems(keys: String, problem: String) throws {
        let provider = keys.contains(#""routes""#)
            ? #""provider":"test-routes","baseURL":"http://127.0.0.1:8081""# : #""provider":"firebase-emulator","projectId":"p""#
        let config = try JSONDecoder().decode(AuthConfig.self, from: Data("{\(provider),\(keys)}".utf8))
        #expect(config.problem?.contains(problem) == true, "\(config.problem ?? "nil")")
    }

    @Test("A _by_kind template must read authSession, with either provider", arguments: [
        ("f({{kind}})", false), ("f({{kind}}, authSession: tenant)", false), ("f({{kind}}, authSession = tenant)", false),
        ("f({{kind}}, \"authSession\")", false), ("f({{kind}}, authSessions)", false), ("f({{kind}}, myauthSession)", false),
        ("f({{kind}}, authSession)", true), ("f({{kind}}, authSession: authSession)", true),
        ("f({{kind}}, authSession = authSession)", true), ("f({{kind}}, self.authSession)", true),
        (#"f({{kind}}, "\(authSession)")"#, true), (#"f({{kind}}, "$authSession")"#, true),
    ])
    func kindTemplateSession(template: String, accepted: Bool) throws {
        for (config, pool) in [
            (AuthConfig(
                provider: .firebaseEmulator, projectId: "p", launchEnvironment: ["A": "{{sessionId}}"],
                generatedTests: ["android": ["delete_user_by_kind": template]], tenantPerRun: true), "tenant id"),
            (AuthConfig(
                provider: .testRoutes, baseURL: "http://127.0.0.1:8081", sessionHeader: "X-S",
                launchEnvironment: ["A": "{{sessionId}}"], routes: ["release": .init(method: "DELETE", path: "/s/{session}")],
                generatedTests: ["android": ["delete_user_by_kind": template]]), "session id"),
        ] {
            if accepted {
                #expect(config.problem == nil)
            } else {
                #expect(config.problem?.contains("delete_user_by_kind must pass authSession, the test's own \(pool)") == true)
            }
        }
    }

    // MARK: tenantPerRun

    static let config = #"""
        {"provider":"firebase-emulator","host":"127.0.0.1:9099","projectId":"demo-example","tenantPerRun":true,
         "launchEnvironment":{"APP_AUTH_TENANT":"{{sessionId}}","APP_FIXED":"1"},
         "accounts":[{"email":"user@example.com","password":"secret123"}],
         "runAccounts":[{"name":"deleted","password":"secret123"}]}
        """#

    private func start(_ transport: StubTransport) async throws -> AuthReply {
        let url = try write(Self.config)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await handler(transport).handle(
            request(#"{"protocol":1,"verb":"flow_start","run":{"id":"r1"},"vars":{"auth_config":"\#(url.path)"}}"#))
    }

    @Test("flow_start makes the run's tenant, creates its accounts inside it and tells the app; flow_end leaves it")
    func tenantPerRun() async throws {
        let transport = StubTransport([
            "GET /": [(200, "{}")],
            Self.makeTenant: [(200, #"{"tenantId":"run-tenant","enableAnonymousUser":true}"#)],
            "POST \(Self.tenant)/accounts:lookup": [(200, Self.none)],
            "POST \(Self.tenant)/accounts": [(200, #"{"localId":"n-1"}"#)],
        ])
        let reply = try await start(transport)
        #expect(reply.ok == true, "\(reply.message ?? "")")
        #expect(reply.state?.tenant == "run-tenant")
        #expect(reply.launchEnvironment == ["APP_AUTH_TENANT": "run-tenant", "APP_FIXED": "1"])
        #expect(reply.vars?["deleted_email"] == "deleted-r1@example.test")
        #expect(await transport.sent.map(\.path) == [
            "/", "/identitytoolkit.googleapis.com/v2/projects/demo-example/tenants/run-tenant",
            "\(Self.tenant)/accounts:lookup", "\(Self.tenant)/accounts", "\(Self.tenant)/accounts",
        ])
        let count = await transport.sent.count
        let end = try await handler(transport).handle(flowEnd(try #require(reply.state)))
        #expect(end.ok == true)
        #expect(await transport.sent.count == count)
        #expect(try await handler(transport).handle(flowEnd(nil)).ok == true)
    }

    @Test("An emulator that doesn't make the tenant, or makes one without anonymous sign-in, fails flow_start", arguments: [
        #"{"tenantId":"other","enableAnonymousUser":true}"#, #"{"tenantId":"run-tenant","enableAnonymousUser":false}"#,
    ])
    func tenantNotMade(body: String) async throws {
        let transport = StubTransport(["GET /": [(200, "{}")], Self.makeTenant: [(200, body)]])
        #expect(try await start(transport).ok == false)
        #expect(await transport.sent.count == 2)
    }

    @Test("tenantPerRun and launchEnvironment are checked together", arguments: [
        (#""tenantPerRun":true"#, "the app would never join the run's tenant"),
        (#""tenantPerRun":true,"launchEnvironment":{"A":"fixed"}"#, "the app would never join the run's tenant"),
        (#""tenantPerRun":true,"launchEnvironment":{"A":"{{sessionId}}","B":"{{baseURL}}"}"#, "unknown placeholder {{baseURL}}"),
        (#""launchEnvironment":{"A":"{{sessionId}}"}"#, "needs auth.tenantPerRun"),
        (#""tenantPerRun":false,"launchEnvironment":{"A":"fixed"}"#, "needs auth.tenantPerRun"),
    ])
    func configProblems(keys: String, problem: String) throws {
        let config = try JSONDecoder().decode(
            AuthConfig.self, from: Data(#"{"provider":"firebase-emulator","projectId":"p",\#(keys)}"#.utf8))
        #expect(config.problem?.contains(problem) == true, "\(config.problem ?? "nil")")
    }

    @Test("tenantPerRun on test-routes is refused; the emulator without it stays valid")
    func configProviders() throws {
        let routes = try JSONDecoder().decode(
            AuthConfig.self,
            from: Data(
                #"{"provider":"test-routes","baseURL":"http://127.0.0.1:8081","tenantPerRun":true,"routes":{"disable_user":{"method":"PUT","path":"/a/{email}"}}}"#
                    .utf8))
        #expect(routes.problem?.contains("only for the firebase-emulator provider") == true)
        #expect(!routes.hasRunPool)
        let plain = AuthConfig(provider: .firebaseEmulator, projectId: "p")
        #expect(plain.problem == nil && !plain.hasRunPool)
        let own = AuthConfig(
            provider: .firebaseEmulator, projectId: "p", launchEnvironment: ["A": "{{sessionId}}"], tenantPerRun: true)
        #expect(own.problem == nil && own.hasRunPool)
    }

    // MARK: emit

    private func emit(_ auth: String, framework: String, _ arguments: [String: String], code: [String: String]? = nil) throws -> EmitReply {
        let url = try write(auth)
        defer { try? FileManager.default.removeItem(at: url) }
        return AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path]).handle(
            EmitRequest(
                framework: framework, phase: "step",
                step: .init(tool: "delete_user", arguments: arguments.mapValues { .string($0) }, expressions: code),
                protocols: code == nil ? nil : [1, 2]))
    }

    static let session = #""launchEnvironment":{"A":"{{sessionId}}"}"#
    static let templates = #"""
        "generatedTests":{
          "ios":{"delete_user":"try remove(email: {{email}})","delete_user_by_uid":"try remove(uid: {{uid}})",
                 "delete_user_by_kind":"try await removeAll({{kind}}, tenant: authSession)"},
          "android":{"delete_user":"remove(email = {{email}})","delete_user_by_uid":"remove(uid = {{uid}})",
                     "delete_user_by_kind":"removeAll({{kind}}, authSession)"}}
        """#

    @Test("A step by uid or kind calls the app's helper from its own template, with either provider", arguments: [
        #""provider":"firebase-emulator","projectId":"p","tenantPerRun":true"#,
        #""provider":"test-routes","baseURL":"http://127.0.0.1:8081","sessionHeader":"X-S","routes":{"release":{"method":"DELETE","path":"/s/{session}"}}"#,
    ])
    func emitSelectorTemplates(provider: String) throws {
        let auth = "{\(provider),\(Self.session),\(Self.templates)}"
        #expect(try emit(auth, framework: "xcuitest", ["uid": "u$1"]) == EmitReply(
            lines: [#"try remove(uid: "u$1")"#], requires: ["throws"]))
        #expect(try emit(auth, framework: "compose", ["uid": "u$1"]) == EmitReply(lines: [#"remove(uid = "u\$1")"#]))
        #expect(try emit(auth, framework: "xcuitest", ["kind": "anonymous"]) == EmitReply(
            lines: [#"try await removeAll("anonymous", tenant: authSession)"#], requires: ["throws", "async"]))
        #expect(try emit(auth, framework: "espresso", ["kind": "anonymous"]) == EmitReply(
            lines: [#"removeAll("anonymous", authSession)"#]))
        #expect(try emit(auth, framework: "xcuitest", ["uid": "${id}"], code: ["/uid": "account.uid"]).lines
            == ["try remove(uid: account.uid)"])
    }

    @Test("A test-routes step by uid or kind calls its route in a generated test")
    func emitSelectorRoutes() throws {
        let auth = #"""
            {"provider":"test-routes","baseURL":"http://127.0.0.1:8081","sessionHeader":"X-S",\#(Self.session),"routes":{
              "delete_user_by_uid":{"method":"DELETE","path":"/a/{uid}"},
              "delete_user_by_kind":{"method":"DELETE","path":"/s/{session}/{kind}"}}}
            """#
        #expect(try emit(auth, framework: "xcuitest", ["uid": "a/1"]).lines == [#"try authExpect("DELETE", "/a/a%2F1")"#])
        #expect(try emit(auth, framework: "compose", ["kind": "anonymous"]).lines
            == [#"authExpect("DELETE", "/s/${authSession}/anonymous")"#])
        let code = try emit(auth, framework: "xcuitest", ["uid": "${id}"], code: ["/uid": "account.uid"])
        #expect(code.ok == false)
        #expect(code.message?.contains("/uid") == true)
        #expect(try emit(auth, framework: "xcuitest", ["email": "a@example.com"]).message?.contains("no delete_user route") == true)
    }

    @Test("Without a template or a route, emit names the missing key; a kind without a pool is never written")
    func emitSelectorRefusals() throws {
        let emulator = #""provider":"firebase-emulator","projectId":"p""#
        let emailOnly = #""generatedTests":{"ios":{"delete_user":"f({{email}})"},"android":{"delete_user":"f({{email}})"}}"#
        let own = "{\(emulator),\"tenantPerRun\":true,\(Self.session),\(emailOnly)}"
        let routes = #""provider":"test-routes","baseURL":"http://127.0.0.1:8081","routes":{"delete_user":{"method":"DELETE","path":"/a/{email}"}}"#
        for (auth, framework, name, message) in [
            (own, "xcuitest", "uid", "auth.generatedTests.ios.delete_user_by_uid"),
            (own, "compose", "kind", "auth.generatedTests.android.delete_user_by_kind"),
            ("{\(emulator)}", "xcuitest", "kind", "auth.tenantPerRun"),
            ("{\(routes)}", "xcuitest", "uid", "no delete_user_by_uid route"),
            ("{\(routes)}", "compose", "kind", "auth.sessionHeader"),
        ] {
            let reply = try emit(auth, framework: framework, [name: name == "kind" ? "anonymous" : "u-1"])
            #expect(reply.ok == false)
            #expect(reply.lines == nil)
            #expect(reply.message?.contains(message) == true, "\(reply.message ?? "")")
        }
    }

    @Test("With tenantPerRun a generated test gets a tenant of its own, and no backend helpers")
    func emitTenant() throws {
        let url = try write(Self.config)
        defer { try? FileManager.default.removeItem(at: url) }
        let emitter = AuthEmitter(environment: [AuthHandler.configEnvironmentVariable: url.path])
        let swift = emitter.handle(EmitRequest(framework: "xcuitest", phase: "setup"))
        #expect(swift.lines == [
            #"app.launchEnvironment["APP_AUTH_TENANT"] = "\(authSession)""#, #"app.launchEnvironment["APP_FIXED"] = "1""#,
        ])
        #expect(swift.members?.count == 1)
        #expect(swift.members?.first?.contains("private let authSession = UUID().uuidString.lowercased()") == true)
        #expect(emitter.handle(EmitRequest(framework: "xcuitest", phase: "teardown")) == EmitReply())

        let kotlin = emitter.handle(EmitRequest(framework: "compose", platform: "android", phase: "setup"))
        #expect(kotlin.lines?.first == #"authLaunchExtras["APP_AUTH_TENANT"] = "${authSession}""#)
        #expect(kotlin.members?.count == 3)
        #expect(kotlin.members?.contains { $0.contains("authCall") } == false)
        #expect(kotlin.imports?.contains("java.util.UUID") == true)
        #expect(kotlin.imports?.contains("java.net.URL") == false)
        let teardown = emitter.handle(EmitRequest(framework: "compose", platform: "android", phase: "teardown"))
        #expect(teardown.lines == ["ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(authLaunchCallback)"])
    }
}
