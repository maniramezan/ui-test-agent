import ExtensionKit
import Foundation
import TelemetryKit
import Testing

@testable import AuthBridge

/// Plants one marker in every input the auth extension reads that is not on telemetry's allowlist
/// (config, emails, hosts, routes, session ids, step names, server bodies, the verb) and checks it
/// never reaches the record or the feedback link.
@Suite("amoo-ext-auth telemetry leaks")
struct AuthTelemetryLeakTests {
    static let marker = "zzleakmarkerzz"

    private func configFile(_ section: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(Self.marker)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "moq.json")
        try Data("{\(section)}".utf8).write(to: url)
        return url
    }

    private func expectClean(_ response: AuthCall.Response, _ label: String) throws {
        let record = String(decoding: try OTLPEncoding.encode(response.span), as: UTF8.self)
        #expect(!record.contains(Self.marker), "record of \(label)")
        let feedback = response.feedback ?? ""
        #expect(!feedback.contains(Self.marker), "feedback of \(label)")
        #expect(!(feedback.removingPercentEncoding ?? "").contains(Self.marker), "decoded feedback of \(label)")
    }

    @Test("No verb's record or feedback link carries a planted value")
    func verbs() async throws {
        let marker = Self.marker
        let routes = """
            "routes": {
              "release": { "method": "DELETE", "path": "/\(marker)/{session}" },
              "disable_user": { "method": "PUT", "path": "/\(marker)/{email}" }
            }
            """
        let routesConfig = try configFile("""
            "auth": {"provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "sessionHeader": "X-\(marker)",
            "launchEnvironment": {"\(marker)": "{{sessionId}}"}, \(routes)}
            """)
        let emulatorConfig = try configFile("""
            "auth": {"provider": "firebase-emulator", "host": "127.0.0.1:9099", "projectId": "demo-\(marker)"}
            """)
        let backend = BackendState(
            baseURL: "http://127.0.0.1:8081", sessionHeader: "X-\(marker)", session: marker,
            routes: [
                "release": .init(method: "DELETE", path: "/\(marker)/{session}"),
                "disable_user": .init(method: "PUT", path: "/\(marker)/{email}"),
            ])
        let state = String(
            decoding: try JSONEncoder().encode(AuthState(configPath: routesConfig.path, backend: backend)), as: UTF8.self)
        let emulatorState = String(
            decoding: try JSONEncoder().encode(
                AuthState(configPath: emulatorConfig.path, host: "127.0.0.1:9099", projectId: "demo-\(marker)")),
            as: UTF8.self)
        let run = #"{"id":"\#(marker)","flow":"/\#(marker)","output_dir":"/\#(marker)","platform":"ios","device_id":"\#(marker)"}"#
        let email = "\(marker)@example.com"
        let body = #"{"\#(marker)": "\#(marker)"}"#
        let transport = StubTransport([
            "PUT /\(marker)/\(email)": [(500, body)],
            "DELETE /\(marker)/\(marker)": [(404, body)],
            "POST /identitytoolkit.googleapis.com/v1/projects/demo-\(marker)/accounts:lookup": [(200, body)],
        ])
        let requests: [(String, String)] = [
            ("describe", #"{"protocol":1,"verb":"describe","run":\#(run)}"#),
            ("flow_start", #"{"protocol":1,"verb":"flow_start","run":\#(run),"vars":{"auth_config":"/\#(marker)/x.json"}}"#),
            ("flow_start", #"{"protocol":1,"verb":"flow_start","run":\#(run),"vars":{"auth_config":"\#(routesConfig.path)"}}"#),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"disable_user","name":"\#(marker)","arguments":{"email":"\#(email)"}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(emulatorState),"step":{"tool":"disable_user","arguments":{"email":"\#(email)"}}}"#
            ),
            (
                "step",
                #"{"protocol":1,"verb":"step","run":\#(run),"state":\#(state),"step":{"tool":"\#(marker)","arguments":{"email":"\#(email)"}}}"#
            ),
            ("flow_end", #"{"protocol":1,"verb":"flow_end","run":\#(run),"state":\#(state),"passed":true}"#),
            ("\(marker)", #"{"protocol":1,"verb":"\#(marker)","run":\#(run)}"#),
            ("step", #"{"protocol":7,"verb":"step"}"#),
            ("step", marker),
            (
                "emit",
                #"{"framework":"xcuitest","phase":"step","vars":{"auth_config":"\#(routesConfig.path)"},"step":{"tool":"disable_user","arguments":{"email":"\#(email)"}}}"#
            ),
            ("emit", #"{"framework":"\#(marker)","phase":"\#(marker)"}"#),
        ]
        var classes: Set<FailureClass> = []
        for (verb, request) in requests {
            let call = AuthCall(handler: AuthHandler(environment: [:], transport: transport, makeSessionID: { marker }))
            let response = await call.respond(verb: verb, input: Data(request.utf8))
            try expectClean(response, "\(verb) \(request.prefix(60))")
            if let failureClass = response.span.failureClass {
                classes.insert(failureClass)
            }
        }
        #expect(classes.isSuperset(of: [.usage, .environment, .tool]))
    }
}
