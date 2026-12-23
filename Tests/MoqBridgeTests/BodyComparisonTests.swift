import Foundation
import Testing

@testable import MoqBridge

/// `body`, `distinct` and `increasing` on `moq.assert_request`: the step sends the query the
/// clients send, keeps each value's JSON type, refuses a malformed item before sending, needs the
/// server's capability, and the generated test calls the clients' real API.
@Suite("Body conditions and comparisons")
struct BodyComparisonTests {
    private static let configPath: String = {
        URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "examples/moq.json")
            .path
    }()

    private static let allCapabilities = [
        "request-query", "request-query-parameters", "request-body-predicates", "request-query-distinct",
        "request-query-increasing",
    ]

    private static func state(capabilities: [String]? = allCapabilities) -> BridgeState {
        BridgeState(
            configPath: configPath, port: 18080, platform: .ios, sessionId: "S-1", marks: ["before-checkout": 100],
            capabilities: capabilities)
    }

    private static let passing = #"{"ok":true,"count":2,"matched":[],"nearMisses":[],"message":"2 requests matched"}"#
    private static let notDistinct = #"""
        {"ok":false,"count":2,"expected":2,"matched":[],"nearMisses":[],"undecided":[],
         "failedComparisons":[{"check":"distinct","key":"header:authorization","reason":"#1 and #2 sent the same value","requests":["r1","r2"]}],
         "message":"Expected exactly 2 request(s) to GET /v1/me, found 2, but header:authorization is not distinct."}
        """#
    private static let tooFew = #"{"ok":false,"count":1,"expected":2,"matched":[],"nearMisses":[],"message":"Expected 2, got 1"}"#

    private func run(
        _ arguments: String,
        state: BridgeState = BodyComparisonTests.state(),
        replies: [StubTransport.Reply] = [.status(200, body: BodyComparisonTests.passing)]
    ) async throws -> (ExtensionReply, [StubTransport.Sent]) {
        let transport = StubTransport(["POST /_admin/requests/query": replies])
        let encodedState = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        let request = try JSONDecoder().decode(
            ExtensionRequest.self,
            from: Data(
                #"{"protocol":1,"verb":"step","run":{"id":"r1","platform":"ios"},"state":\#(encodedState),"step":{"tool":"assert_request","number":1,"arguments":\#(arguments)}}"#
                    .utf8))
        let reply = try await ExtensionHandler(environment: [:], transport: transport).handle(request)
        return (reply, await transport.sent)
    }

    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: The step

    @Test("Every body operator is sent under the server's camelCase name, with its JSON type kept")
    func everyOperator() async throws {
        let (reply, sent) = try await run(
            #"""
            {"endpoint":"POST /v1/orders","times":1,"body":[
              {"path":"$.currency","in":["EUR","USD",5,null]},
              {"path":"$.items[*].qty","gt":0,"lte":10,"gte":"a","lt":2.5,"quantifier":"all"},
              {"path":"$.items[0]","equals":{"sku":"A1","qty":2,"gift":false,"note":null,"tags":["new",1.5]}},
              {"path":"$.coupon","present":false},
              {"path":"$.customer.email","ends_with":"@example.com","starts_with":"user","contains":"@",
               "matches_regex":"^u.+m$","ignore_case":true},
              {"path":"$.customer.password","fingerprint_of":"example-password"},
              {"path":"$.items","type":"array","length":2,"quantifier":"none"}]}
            """#)
        #expect(reply.ok == true)
        #expect(
            sent.first?.body
                == (try json(
                    #"""
                    {"endpoint":"POST /v1/orders","times":1,"body":[
                      {"path":"$.currency","in":["EUR","USD",5,null]},
                      {"path":"$.items[*].qty","gt":0,"lte":10,"gte":"a","lt":2.5,"quantifier":"all"},
                      {"path":"$.items[0]","equals":{"sku":"A1","qty":2,"gift":false,"note":null,"tags":["new",1.5]}},
                      {"path":"$.coupon","present":false},
                      {"path":"$.customer.email","endsWith":"@example.com","startsWith":"user","contains":"@",
                       "matchesRegex":"^u.+m$","ignoreCase":true},
                      {"path":"$.customer.password","fingerprintOf":"example-password"},
                      {"path":"$.items","type":"array","length":2,"quantifier":"none"}]}
                    """#)))
    }

    @Test(
        "equals keeps the type the flow wrote: a string is never read as a number or a boolean",
        arguments: [#""5""#, "5", "1", "0", "true", "null", #"{"a":[1,"1"]}"#, "[]"])
    func equalsKeepsType(_ operand: String) async throws {
        let (_, sent) = try await run(#"{"endpoint":"POST /v1/events","body":[{"path":"$.n","equals":\#(operand)}]}"#)
        #expect(
            sent.first?.body
                == (try json(#"{"endpoint":"POST /v1/events","body":[{"path":"$.n","equals":\#(operand)}]}"#)))
    }

    @Test("The defaults quantifier any and ignore_case false are not sent, as the Swift client never sends them")
    func defaultsNotSent() async throws {
        let (_, sent) = try await run(
            #"{"endpoint":"POST /v1/events","body":[{"path":"$.type","equals":"a","quantifier":"any","ignore_case":false}]}"#)
        #expect(
            sent.first?.body == (try json(#"{"endpoint":"POST /v1/events","body":[{"path":"$.type","equals":"a"}]}"#)))
    }

    @Test("distinct and increasing are sent as written; empty lists are left out")
    func comparisonKeys() async throws {
        let (_, sent) = try await run(
            #"""
            {"endpoint":"GET /v1/me","times":2,"distinct":["header:Authorization","query:page","body:$.user.id"],
             "increasing":["claim:iat"],"body":[]}
            """#)
        #expect(
            sent.first?.body
                == (try json(
                    #"""
                    {"endpoint":"GET /v1/me","times":2,"distinct":["header:Authorization","query:page","body:$.user.id"],
                     "increasing":["claim:iat"]}
                    """#)))
        let (_, emptySent) = try await run(#"{"endpoint":"GET /v1/me","distinct":[],"increasing":[]}"#)
        #expect(emptySent.first?.body == (try json(#"{"endpoint":"GET /v1/me"}"#)))
    }

    @Test(
        "A malformed body item or key fails the step by name before anything is sent",
        arguments: [
            (#"[{"equals":1}]"#, "body", "body[0]: needs a non-empty path"),
            (#"["$.a"]"#, "body", "body[0]: needs a non-empty path"),
            (#"[{"path":"$.a"}]"#, "body", "body[0]: needs an operator; present: true"),
            (#"[{"path":"$.a","ignore_case":true}]"#, "body", "body[0]: needs an operator"),
            (#"[{"path":"$.a","starts_wth":"x"}]"#, "body", "body[0].starts_wth: not a body operator"),
            (#"[{"path":"$.a","startsWith":"x"}]"#, "body", "body[0].startsWith: flow arguments are snake_case; write starts_with"),
            (#"[{"path":"$.a","contains":5}]"#, "body", "body[0].contains: must be a string"),
            (#"[{"path":"$.a","present":"true"}]"#, "body", "body[0].present: must be true or false"),
            (#"[{"path":"$.a","in":"x"}]"#, "body", "body[0].in: must be an array"),
            (#"[{"path":"$.a","gt":true}]"#, "body", "body[0].gt: must be a number or a string"),
            (#"[{"path":"$.a","length":"3"}]"#, "body", "body[0].length: must be a whole number from 0 to 2147483647"),
            (#"[{"path":"$.a","length":-1}]"#, "body", "body[0].length: must be a whole number from 0 to 2147483647"),
            (#"[{"path":"$.a","type":"date"}]"#, "body", "body[0].type: must be one of string, number"),
            (#"[{"path":"$.a","quantifier":"some","equals":1}]"#, "body", "body[0].quantifier: must be any, all or none"),
            (#"[{"path":"$.a","equals":9007199254740993}]"#, "body", "body[0].equals: holds a number of 2^53 or more, or -2^53 or less"),
            (#"[{"path":"$.a","in":[{"n":[12345678901234567890]}]}]"#, "body", "body[0].in: holds a number of 2^53"),
            (#"[{"path":"$.a","lt":-9007199254740992}]"#, "body", "body[0].lt: holds a number of 2^53 or more, or -2^53 or less"),
            (#"[{"path":"$.a","length":4294967296}]"#, "body", "body[0].length: must be a whole number from 0 to 2147483647"),
            (#"["authorization"]"#, "distinct", "distinct[0]: 'authorization' is not a key; use header:<name>"),
            (#"["cookie:session"]"#, "increasing", "increasing[0]: 'cookie:session' is not a key"),
            (#"["header:"]"#, "distinct", "distinct[0]: 'header:' is not a key"),
            (#"[7]"#, "distinct", "distinct[0]: must be a string"),
        ])
    func refusals(_ value: String, _ argument: String, _ message: String) async throws {
        let (reply, sent) = try await run(#"{"endpoint":"POST /v1/events","\#(argument)":\#(value)}"#, replies: [])
        #expect(reply.ok == false)
        #expect(reply.message?.contains("Argument \(message)") == true, "\(reply.message ?? "")")
        #expect(sent.isEmpty)
    }

    @Test(
        "Each argument needs its capability; a server without it is not asked",
        arguments: [
            (#""body":[{"path":"$.a","present":true}]"#, "request-body-predicates", "bcdfe6a"),
            (#""distinct":["header:Authorization"]"#, "request-query-distinct", "9e93779"),
            (#""increasing":["claim:iat"]"#, "request-query-increasing", "9e93779"),
        ])
    func capabilities(_ argument: String, _ capability: String, _ commit: String) async throws {
        let without = Self.allCapabilities.filter { $0 != capability }
        let (reply, sent) = try await run(
            #"{"endpoint":"GET /v1/me","times":2,\#(argument)}"#, state: Self.state(capabilities: without), replies: [])
        #expect(reply.ok == false)
        #expect(
            reply.message
                == "moq.assert_request needs moqserver capability '\(capability)', which this server doesn't report (GET /_admin/version); use moqserver \(commit) or later"
        )
        #expect(sent.isEmpty)
    }

    @Test("With several capabilities missing, body is named first")
    func capabilityOrder() async throws {
        let (reply, _) = try await run(
            #"{"endpoint":"GET /v1/me","times":2,"increasing":["claim:iat"],"distinct":["header:A"],"body":[{"path":"$.a","present":true}]}"#,
            state: Self.state(capabilities: ["request-query"]), replies: [])
        #expect(reply.message?.contains("'request-body-predicates'") == true)
    }

    @Test("A failed comparison ends the wait at once and fails with the server's verdict")
    func failedComparisonStopsPolling() async throws {
        let (reply, sent) = try await run(
            #"{"endpoint":"GET /v1/me","times":2,"distinct":["header:Authorization"],"timeout_ms":2000}"#,
            replies: [.status(200, body: Self.notDistinct), .status(200, body: Self.passing)])
        #expect(reply.ok == false)
        #expect(sent.count == 1)
        #expect(reply.message?.contains("header:authorization is not distinct") == true)
        guard case .object(var fields) = reply.result else {
            Issue.record("The result isn't an object")
            return
        }
        #expect(fields.removeValue(forKey: "failure_kind") == .string("request_check_failed"))
        #expect(.object(fields) == (try json(Self.notDistinct)))
    }

    @Test("A check with no failed comparison still waits for the requests")
    func countStillPolls() async throws {
        let (reply, sent) = try await run(
            #"{"endpoint":"GET /v1/me","times":2,"distinct":["header:Authorization"],"timeout_ms":2000}"#,
            replies: [.status(200, body: Self.tooFew), .status(200, body: Self.passing)])
        #expect(reply.ok == true)
        #expect(sent.count == 2)
    }

    @Test("Without body capture the server's 409 reason fails the step")
    func bodyCaptureOff() async throws {
        let (reply, _) = try await run(
            #"{"endpoint":"POST /v1/events","body":[{"path":"$.type","equals":"a"}]}"#,
            replies: [
                .status(409, body: #"{"error":"Body predicates need the server to run with --capture-request-bodies"}"#)
            ])
        #expect(reply.ok == false)
        #expect(reply.message?.hasSuffix("Body predicates need the server to run with --capture-request-bodies") == true)
    }

    // MARK: The generated test

    private func emit(_ arguments: String, framework: String) throws -> EmitReply {
        let arguments = try JSONDecoder().decode([String: JSONValue].self, from: Data(arguments.utf8))
        return try TestEmitter(environment: [:]).handle(
            EmitRequest(
                framework: framework, platform: framework == "xcuitest" ? "ios" : "android", phase: "step",
                step: .init(tool: "assert_request", arguments: arguments)))
    }

    private static let orderSample = #"""
        {"endpoint":"POST /v1/orders","times":1,"since":"before-checkout","timeout_ms":3000,
         "headers":[{"name":"Authorization","scheme":"Bearer"}],
         "body":[
           {"path":"$.currency","in":["EUR","USD"]},
           {"path":"$.items[*].qty","gt":0,"lte":10,"quantifier":"all"},
           {"path":"$.items[0]","equals":{"sku":"A1","qty":2,"gift":false,"note":null,"tags":["new",1.5]}},
           {"path":"$.coupon","present":false},
           {"path":"$.customer.email","ends_with":"@example.com","ignore_case":true},
           {"path":"$.customer.password","fingerprint_of":"example-password"},
           {"path":"$.items","type":"array","length":2}]}
        """#

    @Test("Swift: body conditions chain the client's expectations between query and claims")
    func swiftBody() throws {
        let reply = try emit(Self.orderSample, framework: "xcuitest")
        #expect(
            reply.lines == [
                #"_ = try moq().assertRequest(endpoint: "POST /v1/orders", times: 1, headers: [.scheme("Authorization", "Bearer")], body: [.oneOf("$.currency", ["EUR", "USD"]), .greaterThan("$.items[*].qty", 0).and(.atMost("$.items[*].qty", 10)).all(), .equals("$.items[0]", ["gift": false, "note": nil, "qty": 2, "sku": "A1", "tags": ["new", 1.5]]), .absent("$.coupon"), .endsWith("$.customer.email", "@example.com").ignoringCase(), .fingerprint("$.customer.password", of: "example-password"), .type("$.items", .array).and(.length("$.items", 2))], since: XCTUnwrap(moqMarkBeforeCheckout), timeout: 3)"#
            ])
        #expect(reply.requires == ["throws"])
    }

    @Test("Kotlin: body conditions use MoqBodyExpectation with kotlinx JSON elements, imported only when used")
    func kotlinBody() throws {
        let reply = try emit(Self.orderSample, framework: "compose")
        #expect(
            reply.lines == [
                #"moq().assertRequest("POST /v1/orders", times = 1, headers = listOf(MoqHeaderExpectation.Scheme("Authorization", "Bearer")), since = checkNotNull(moqMarkBeforeCheckout), timeoutMillis = 3000, body = listOf(MoqBodyExpectation.oneOf("\$.currency", listOf(JsonPrimitive("EUR"), JsonPrimitive("USD"))), MoqBodyExpectation.greaterThan("\$.items[*].qty", 0).and(MoqBodyExpectation.atMost("\$.items[*].qty", 10)).all(), MoqBodyExpectation.equalTo("\$.items[0]", JsonObject(mapOf("gift" to JsonPrimitive(false), "note" to JsonNull, "qty" to JsonPrimitive(2), "sku" to JsonPrimitive("A1"), "tags" to JsonArray(listOf(JsonPrimitive("new"), JsonPrimitive(1.5)))))), MoqBodyExpectation.absent("\$.coupon"), MoqBodyExpectation.endsWith("\$.customer.email", "@example.com").ignoringCase(), MoqBodyExpectation.fingerprint("\$.customer.password", "example-password"), MoqBodyExpectation.type("\$.items", MoqBodyExpectation.JsonType.ARRAY).and(MoqBodyExpectation.length("\$.items", 2))))"#
            ])
        #expect(
            reply.imports == [
                "com.moqserver.testsupport.MoqHeaderExpectation",
                "com.moqserver.testsupport.MoqBodyExpectation",
                "kotlinx.serialization.json.JsonArray",
                "kotlinx.serialization.json.JsonNull",
                "kotlinx.serialization.json.JsonObject",
                "kotlinx.serialization.json.JsonPrimitive",
            ])
    }

    private static let refreshSample = #"""
        {"endpoint":"GET /v1/tasks","times":2,"headers":[{"name":"Authorization","scheme":"Bearer"}],
         "distinct":["header:Authorization"],"increasing":["claim:iat"],"claims":{"sub":"user-1"}}
        """#

    @Test("Swift: distinct and increasing become MoqRequestKey cases before claims")
    func swiftKeys() throws {
        #expect(
            try emit(Self.refreshSample, framework: "xcuitest").lines == [
                #"_ = try moq().assertRequest(endpoint: "GET /v1/tasks", times: 2, headers: [.scheme("Authorization", "Bearer")], distinct: [.header("Authorization")], increasing: [.claim("iat")], claims: ["sub": "user-1"])"#
            ])
        #expect(
            try emit(#"{"endpoint":"GET /v1/tasks","times":2,"distinct":["query:page","body:$.id"]}"#, framework: "xcuitest")
                .lines == [#"_ = try moq().assertRequest(endpoint: "GET /v1/tasks", times: 2, distinct: [.query("page"), .body("$.id")])"#])
    }

    @Test("Kotlin: distinct and increasing become MoqRequestKey classes")
    func kotlinKeys() throws {
        let reply = try emit(Self.refreshSample, framework: "espresso")
        #expect(
            reply.lines == [
                #"moq().assertRequest("GET /v1/tasks", times = 2, headers = listOf(MoqHeaderExpectation.Scheme("Authorization", "Bearer")), claims = mapOf("sub" to "user-1"), distinct = listOf(MoqRequestKey.Header("Authorization")), increasing = listOf(MoqRequestKey.Claim("iat")))"#
            ])
        #expect(
            reply.imports == ["com.moqserver.testsupport.MoqHeaderExpectation", "com.moqserver.testsupport.MoqRequestKey"])
        #expect(
            try emit(#"{"endpoint":"GET /v1/tasks","times":2,"increasing":["query:page","body:$.seq"]}"#, framework: "compose")
                .lines == [#"moq().assertRequest("GET /v1/tasks", times = 2, increasing = listOf(MoqRequestKey.Query("page"), MoqRequestKey.Body("\$.seq")))"#])
    }

    @Test(
        "Each JSON operand kind is written as a literal both clients accept",
        arguments: [
            ("-3", "-3", "-3"),
            ("1.5", "1.5", "1.5"),
            ("1e-07", "1e-07", "1e-07"),
            ("3000000000", "3000000000", "3000000000"),
            ("2.0", "2", "2"),
            (#""a\"b\\c""#, #""a\"b\\c""#, #""a\"b\\c""#),
            ("true", "true", "true"),
            ("null", "nil", "JsonNull"),
            ("[]", "[]", "JsonArray(emptyList())"),
            ("{}", "[:]", "JsonObject(emptyMap())"),
            (#"[null,{"$x":1}]"#, #"[nil, ["$x": 1]]"#, #"JsonArray(listOf(JsonNull, JsonObject(mapOf("\$x" to JsonPrimitive(1)))))"#),
        ])
    func operands(_ operand: String, _ swift: String, _ kotlin: String) throws {
        let arguments = #"{"endpoint":"POST /v1/events","body":[{"path":"$.v","equals":\#(operand)}]}"#
        #expect(
            try emit(arguments, framework: "xcuitest").lines
                == [#"_ = try moq().assertRequest(endpoint: "POST /v1/events", body: [.equals("$.v", \#(swift))])"#])
        #expect(
            try emit(arguments, framework: "compose").lines
                == [#"moq().assertRequest("POST /v1/events", body = listOf(MoqBodyExpectation.equalTo("\$.v", \#(kotlin))))"#])
    }

    @Test("A regex keeps its backslashes and quotes, and a Kotlin path its dollar signs")
    func escaping() throws {
        let arguments = #"{"endpoint":"POST /v1/events","body":[{"path":"$['a$b']","matches_regex":"^\\d+\"$"}]}"#
        #expect(
            try emit(arguments, framework: "xcuitest").lines
                == [#"_ = try moq().assertRequest(endpoint: "POST /v1/events", body: [.matchesRegex("$['a$b']", "^\\d+\"$")])"#])
        #expect(
            try emit(arguments, framework: "compose").lines
                == [#"moq().assertRequest("POST /v1/events", body = listOf(MoqBodyExpectation.matchesRegex("\$['a\$b']", "^\\d+\"\$")))"#])
    }

    @Test("A control character is escaped, since neither language allows it raw in a literal")
    func controlCharacters() throws {
        let arguments = #"{"endpoint":"POST /v1/events","body":[{"path":"$.v","contains":"a\u0008b\u001fc\u007fd\te"}]}"#
        #expect(
            try emit(arguments, framework: "xcuitest").lines
                == [#"_ = try moq().assertRequest(endpoint: "POST /v1/events", body: [.contains("$.v", "a\u{8}b\u{1F}c\u{7F}d\te")])"#])
        #expect(
            try emit(arguments, framework: "compose").lines
                == [#"moq().assertRequest("POST /v1/events", body = listOf(MoqBodyExpectation.contains("\$.v", "a\u0008b\u001Fc\u007Fd\te")))"#])
    }

    @Test("A malformed body item makes emit answer ok: false with the reason")
    func emitRefusal() throws {
        let reply = try emit(#"{"endpoint":"POST /v1/events","body":[{"path":"$.a","endsWith":"x"}]}"#, framework: "xcuitest")
        #expect(reply.ok == false)
        #expect(reply.message?.contains("write ends_with") == true)
    }
}
