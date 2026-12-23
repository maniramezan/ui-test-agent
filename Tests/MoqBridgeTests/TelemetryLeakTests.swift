import Foundation
import TelemetryKit
import Testing

@testable import MoqBridge

/// Plants one marker in every input the extension reads that is not on telemetry's allowlist (paths,
/// ids, vars, step names and arguments, config contents, server bodies, the verb) and checks it
/// never reaches the record or the feedback link. The marker is shaped like a valid token, so the
/// token filter alone can't be what keeps it out.
@Suite("amoo-ext-moq telemetry leaks")
struct MoqTelemetryLeakTests {
    static let marker = "zzleakmarkerzz"

    private func configFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(Self.marker)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "moq.json")
        let json = """
            {"app":"\(Self.marker)","server":{"port":8080,"adminHost":"127.0.0.1","readinessPath":"/_admin/endpoints",
            "readinessTimeoutSeconds":1,"adminAuth":{"kind":"none"}},
            "platforms":{"ios":{"appHost":"127.0.0.1","requireSession":true,"launchEnvironment":
            {"APP_MOCK_BASE_URL":"{{baseURL}}/\(Self.marker)","APP_MOCK_SESSION":"{{sessionId}}"}},
            "android":{"appHost":"10.0.2.2","requireSession":true,"launchEnvironment":
            {"APP_MOCK_SESSION":"{{sessionId}}"}}}}
            """
        try Data(json.utf8).write(to: url)
        return url
    }

    private func call(_ transport: StubTransport) -> ExtensionCall {
        ExtensionCall(
            handler: ExtensionHandler(
                environment: ["MOQ_PORT": "18080", "AMOO_EXT_MOQ_CONFIG": "/\(Self.marker)/moq.json"],
                transport: transport, pollInterval: .milliseconds(5)),
            emitter: TestEmitter(environment: [:]))
    }

    private func expectClean(_ response: ExtensionCall.Response, _ label: String) throws {
        let record = String(decoding: try OTLPEncoding.encode(response.span), as: UTF8.self)
        #expect(!record.contains(Self.marker), "record of \(label)")
        let feedback = response.feedback ?? ""
        #expect(!feedback.contains(Self.marker), "feedback of \(label)")
        #expect(!(feedback.removingPercentEncoding ?? "").contains(Self.marker), "decoded feedback of \(label)")
    }

    private func state(configPath: String) throws -> String {
        let state = BridgeState(
            configPath: configPath, port: 18080, platform: .ios, sessionId: Self.marker,
            marks: [Self.marker: 1], capabilities: ["request-query", Self.marker])
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    private var run: String {
        #"{"id":"\#(Self.marker)","flow":"/\#(Self.marker).amoo.json","output_dir":"/\#(Self.marker)","platform":"ios","device_id":"\#(Self.marker)"}"#
    }

    @Test("No verb's record or feedback link carries a planted value")
    func verbs() async throws {
        let config = try configFile()
        let marked = #"{"\#(Self.marker)": "\#(Self.marker)"}"#
        let transport = StubTransport([
            "GET /_admin/endpoints": [.status(200, body: marked)],
            "POST /_admin/sessions": [.status(200, body: marked)],
            "GET /_admin/version": [.status(200, body: marked)],
            "POST /_admin/requests/query": [.status(500, body: marked)],
            "POST /_admin/requests/mark": [.status(200, body: marked)],
            "DELETE /_admin/sessions/\(Self.marker)": [.status(200, body: marked)],
        ])
        let state = try state(configPath: config.path)
        let vars = #"{"moq_config":"\#(config.path)","moq_port":"18080","\#(Self.marker)":"\#(Self.marker)"}"#
        let requests: [(String, String)] = [
            ("describe", #"{"protocol":1,"verb":"describe","run":\#(run)}"#),
            ("flow_start", #"{"protocol":1,"verb":"flow_start","run":\#(run),"vars":{"moq_config":"/\#(Self.marker)/x.json"}}"#),
            ("flow_start", #"{"protocol":1,"verb":"flow_start","run":\#(run),"vars":\#(vars)}"#),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"assert_request","name":"\#(Self.marker)","number":3,"arguments":{"endpoint":"GET /\#(Self.marker)","headers":[{"name":"\#(Self.marker)","equals":"\#(Self.marker)"}],"since":"\#(Self.marker)"}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"assert_request","number":4,"arguments":{"endpoint":"GET /\#(Self.marker)","times":2,"body":[{"path":"$.\#(Self.marker)","equals":{"\#(Self.marker)":"\#(Self.marker)"},"fingerprint_of":"\#(Self.marker)"}],"distinct":["header:\#(Self.marker)"],"increasing":["body:$.\#(Self.marker)"]}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"assert_request","arguments":{"endpoint":"GET /x","body":[{"path":"$.a","\#(Self.marker)":"\#(Self.marker)"}]}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"assert_request","arguments":{"endpoint":"GET /x","distinct":["\#(Self.marker)"]}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"\#(Self.marker)","arguments":{"\#(Self.marker)":1}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"mark","arguments":{"name":"\#(Self.marker)"}}}"#
            ),
            ("flow_end", #"{"protocol":1,"verb":"flow_end","run":\#(run),"state":\#(state),"passed":true}"#),
            ("\(Self.marker)", #"{"protocol":1,"verb":"\#(Self.marker)","run":\#(run)}"#),
            ("step", #"{"protocol":"\#(Self.marker)"}"#),
            ("step", Self.marker),
            ("emit", #"{"framework":"\#(Self.marker)","phase":"\#(Self.marker)"}"#),
        ]
        var classes: Set<FailureClass> = []
        for (verb, body) in requests {
            let response = await call(transport).respond(verb: verb, input: Data(body.utf8))
            try expectClean(response, "\(verb) \(body.prefix(60))")
            if let failureClass = response.span.failureClass {
                classes.insert(failureClass)
            }
        }
        #expect(classes.isSuperset(of: [.usage, .tool]))
    }

    @Test("A decoded emit request, answered or refused, leaks no planted value", arguments: [nil, [1, 2]] as [[Int]?])
    func emits(protocols: [Int]?) async throws {
        let config = try configFile()
        let vars = #"{"moq_config":"\#(config.path)","moq_port":"18080","\#(Self.marker)":"\#(Self.marker)"}"#
        let negotiated = try protocols.map { #","protocols":\#(String(decoding: try JSONEncoder().encode($0), as: UTF8.self))"# } ?? ""
        let head = #""protocol":1\#(negotiated),"verb":"emit","vars":\#(vars)"#
        let condition = #""body":[{"path":"$.\#(Self.marker)","in":["\#(Self.marker)",{"\#(Self.marker)":null}]}],"distinct":["claim:\#(Self.marker)"]"#
        // Each request, whether it is answered with code, and text its lines or refusal must hold.
        let requests: [(String, Bool, String)] = [
            (#"{\#(head),"framework":"xcuitest","phase":"setup"}"#, true, "createSession()"),
            (
                #"{\#(head),"framework":"xcuitest","phase":"step","step":{"tool":"assert_request","arguments":{"endpoint":"GET /\#(Self.marker)"}}}"#,
                true, "assertRequest(endpoint: \"GET /\(Self.marker)\")"
            ),
            (
                #"{\#(head),"framework":"compose","phase":"step","step":{"tool":"assert_request","arguments":{"endpoint":"GET /x",\#(condition),"increasing":["body:$.\#(Self.marker)"]}}}"#,
                true, "MoqRequestKey.Claim(\"\(Self.marker)\")"
            ),
            (
                #"{\#(head),"framework":"compose","phase":"step","step":{"tool":"assert_request","arguments":{"endpoint":"GET /x",\#(condition),"increasing":["\#(Self.marker)"]}}}"#,
                false, "'\(Self.marker)' is not a key"
            ),
            (#"{\#(head),"framework":"\#(Self.marker)","phase":"\#(Self.marker)"}"#, false, "does not generate \(Self.marker) code"),
        ]
        for (body, answered, expected) in requests {
            let response = await call(StubTransport([:])).respond(verb: "emit", input: Data(body.utf8))
            #expect(response.error == nil)
            let data = try #require(response.output)
            let reply = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(reply["protocol"] as? Int == (protocols == nil ? 1 : 2))
            if answered {
                #expect(reply["ok"] as? Bool != false, "\(reply)")
                let lines = try #require(reply["lines"] as? [String], "\(reply)")
                #expect(lines.joined(separator: "\n").contains(expected), "\(lines)")
            } else {
                #expect(reply["ok"] as? Bool == false)
                #expect((reply["message"] as? String)?.contains(expected) == true, "\(reply)")
            }
            try expectClean(response, "emit \(body.prefix(120))")
        }
    }

    @Test("A malformed server answer is our defect and gets a feedback link, in the reply and the record")
    func malformed() async throws {
        let config = try configFile()
        let transport = StubTransport([
            "GET /_admin/endpoints": [.status(200)],
            "POST /_admin/sessions": [.status(200, body: #"{"\#(Self.marker)": true}"#)],
        ])
        let body = #"{"protocol":1,"verb":"flow_start","run":\#(run),"vars":{"moq_config":"\#(config.path)","moq_port":"18080"}}"#
        let response = await call(transport).respond(verb: "flow_start", input: Data(body.utf8))
        #expect(response.span.failureClass == .tool)
        #expect(response.span.errorType == Name("BridgeError.malformedResponse"))
        let feedback = try #require(response.feedback)
        #expect(feedback.contains("issues/new?template=tool-failure.yml"))
        let reply = try #require(response.output.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect((reply["message"] as? String)?.contains("issues/new?template=tool-failure.yml") == true)
        #expect(reply["ok"] as? Bool == false)
        try expectClean(response, "malformed")
    }

    @Test("Empty stdin is a usage mistake, not our defect")
    func emptyInput() async {
        let response = await call(StubTransport([:])).respond(verb: "step", input: Data(" \n".utf8))
        #expect(response.span.failureClass == .usage)
        #expect(response.feedback == nil)
        #expect(response.error != nil)
    }

    @Test("A reply without a feedback link is the handler's reply, unchanged")
    func unchangedReply() async throws {
        let body = #"{"protocol":1,"verb":"describe"}"#
        let response = await call(StubTransport([:])).respond(verb: "describe", input: Data(body.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let direct = try encoder.encode(
            try await ExtensionHandler(environment: [:]).handle(
                try JSONDecoder().decode(ExtensionRequest.self, from: Data(body.utf8))))
        #expect(response.output == direct)
    }

    @Test("A missing capability is recorded by its fixed name, and a failed check is a verdict")
    func capabilityAndVerdict() async throws {
        let config = try configFile()
        let noQuery = BridgeState(configPath: config.path, port: 18080, platform: .ios, sessionId: "s", capabilities: [])
        let encoded = String(decoding: try JSONEncoder().encode(noQuery), as: UTF8.self)
        let body = #"{"protocol":1,"verb":"step","state":\#(encoded),"step":{"tool":"assert_no_rejected_requests","arguments":{}}}"#
        let response = await call(StubTransport([:])).respond(verb: "step", input: Data(body.utf8))
        #expect(response.span.failureClass == .environment)
        #expect(response.span.attributes[.capabilityMissing] == .name(Name("request-query")))
        #expect(response.span.attributes[.stepTool] == .token(.step("moq", "assert_no_rejected_requests", known: ExtensionHandler.steps)))
        #expect(response.feedback == nil)

        let noBody = BridgeState(
            configPath: config.path, port: 18080, platform: .ios, sessionId: "s", capabilities: ["request-query"])
        let noBodyState = String(decoding: try JSONEncoder().encode(noBody), as: UTF8.self)
        let bodyStep = #"{"protocol":1,"verb":"step","state":\#(noBodyState),"step":{"tool":"assert_request","arguments":{"endpoint":"GET /x","body":[{"path":"$.a","present":true}]}}}"#
        let bodyResponse = await call(StubTransport([:])).respond(verb: "step", input: Data(bodyStep.utf8))
        #expect(bodyResponse.span.attributes[.capabilityMissing] == .name(Name("request-body-predicates")))

        let withQuery = BridgeState(
            configPath: config.path, port: 18080, platform: .ios, sessionId: "s", capabilities: ["request-query"])
        let state = String(decoding: try JSONEncoder().encode(withQuery), as: UTF8.self)
        let transport = StubTransport([
            "POST /_admin/requests/query": [
                .status(
                    200,
                    body: #"{"ok":false,"count":2,"expected":0,"matched":[],"nearMisses":[],"unattributed":[],"message":"Expected 0, got 2"}"#)
            ]
        ])
        let check = #"{"protocol":1,"verb":"step","state":\#(state),"step":{"tool":"assert_no_rejected_requests","arguments":{}}}"#
        let verdict = await call(transport).respond(verb: "step", input: Data(check.utf8))
        #expect(verdict.span.failureClass == .verdict)
        #expect(verdict.span.errorType == nil)
        #expect(verdict.feedback == nil)
    }
}
