import ExtensionKit
import Foundation
import Testing

@testable import UitaKit

@Suite("FlowLinter")
struct FlowLinterTests {
    static let endpoints: Set<String> = ["GET /v1/tasks", "DELETE /v1/tasks", "DELETE /v1/tasks/{id}"]

    private func flow(_ json: String) throws -> Flow {
        try JSONDecoder().decode(Flow.self, from: Data(json.utf8))
    }

    private func lint(_ json: String, endpoints: Set<String>? = FlowLinterTests.endpoints) throws -> [Finding] {
        FlowLinter(
            endpoints: endpoints, workingDirectory: URL(filePath: "/work"),
            fileExists: { $0 == "/work/moq.json" }
        ).lint(try flow(json))
    }

    static let good = """
        {
          "platform": "ios",
          "terminate_app_at_end": true,
          "vars": {"moq_config": "moq.json", "app_id": "com.example.app"},
          "steps": [
            {"tool": "device_launch_app", "arguments": {"app_id": "${app_id}"}},
            {"tool": "tap_element", "arguments": {"id": "signIn.submit", "expect_id": "tasks.count"}},
            {"tool": "moq.assert_session_reached", "arguments": {"timeout_ms": 5000}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks/", "times": 1}},
            {"tool": "moq.mark", "arguments": {"name": "before-delete"}},
            {"tool": "tap_element", "arguments": {"label": "Delete"}},
            {"tool": "assert_visible", "arguments": {"id": "tasks.count"}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "delete /v1/tasks/{id}", "since": "before-delete"}}
          ]
        }
        """

    @Test("A flow that follows the rules has no findings")
    func clean() throws {
        #expect(try lint(Self.good) == [])
    }

    @Test("A launched app that isn't ended is an error with a mock session, a warning without")
    func appLifetime() throws {
        let mocked = try lint(Self.good.replacingOccurrences(of: #""terminate_app_at_end": true,"#, with: ""))
        #expect(mocked.map(\.rule) == ["terminate-app-at-end"])
        #expect(mocked.first?.severity == .error)
        let plain = try lint(#"{"steps": [{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}]}"#)
        #expect(plain.map(\.severity) == [.warning])
        let noLaunch = try lint(#"{"steps": [{"tool": "moq.mark", "arguments": {"name": "a"}}]}"#)
        #expect(noLaunch == [])
    }

    @Test("A mocked flow that launches an app must check the session was reached, before other request checks")
    func sessionReached() throws {
        let missing = try lint(
            Self.good.replacingOccurrences(
                of: #"{"tool": "moq.assert_session_reached", "arguments": {"timeout_ms": 5000}},"#, with: ""))
        #expect(missing.map(\.rule) == ["session-reached"])
        #expect(missing.first?.severity == .error)

        let late = try lint(
            """
            {"terminate_app_at_end": true, "steps": [
              {"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}},
              {"tool": "moq.assert_no_rejected_requests"},
              {"tool": "moq.assert_session_reached"}
            ]}
            """)
        #expect(late == [
            Finding(
                rule: "session-reached", severity: .warning, step: 2,
                message: "moq.assert_no_rejected_requests runs before moq.assert_session_reached (step 3). Check the session was reached first, so this step can't pass on an empty history.")
        ])
    }

    @Test("Variables alone don't start an extension")
    func extensionNotStarted() throws {
        let moq = try lint(#"{"vars": {"moq_port": "8095"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(moq.map(\.rule) == ["extension-not-started"])
        let declared = try lint(#"{"extensions": ["moq"], "vars": {"moq_port": "8095"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(declared == [])
        let auth = try lint(#"{"vars": {"auth_config": "moq.json"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(auth.map(\.rule) == ["extension-not-started"])
        let authStep = try lint(
            #"{"vars": {"auth_config": "moq.json"}, "steps": [{"tool": "auth.disable_user", "arguments": {"email": "user@example.com"}}]}"#
        )
        #expect(authStep == [])
    }

    @Test("A config path that doesn't exist where amoo runs is an error")
    func configMissing() throws {
        let findings = try lint(
            #"{"extensions": ["moq"], "vars": {"moq_config": "configs/moq.json"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(findings.map(\.rule) == ["config-missing"])
        #expect(findings.first?.message.contains("configs/moq.json") == true)
    }

    @Test("since must name an earlier mark; a number or a run-time variable is left alone")
    func undefinedMark() throws {
        let findings = try lint(
            """
            {"steps": [
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "start"}},
              {"tool": "moq.mark", "arguments": {"name": "start"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "start"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "1800000000"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "${from_outside}"}}
            ]}
            """)
        #expect(findings.map(\.rule) == ["undefined-mark"])
        #expect(findings.first?.step == 1)
    }

    @Test("An endpoint key the bundle doesn't have is an error with the closest key; no bundle, no check")
    func unknownEndpoint() throws {
        let json = #"{"steps": [{"tool": "moq.select_variant", "arguments": {"endpoint": "DELETE /v1/task/{id}", "variant": "notFound"}}]}"#
        let findings = try lint(json)
        #expect(findings.map(\.rule) == ["unknown-endpoint"])
        #expect(findings.first?.message.contains(#"Closest: "DELETE /v1/tasks/{id}""#) == true)
        #expect(try lint(json, endpoints: nil) == [])
    }

    @Test("A tap needs an outcome on itself or an observing step right after it")
    func tapOutcome() throws {
        let findings = try lint(
            """
            {"steps": [
              {"tool": "tap_element", "arguments": {"id": "a"}},
              {"tool": "tap_element", "arguments": {"id": "b", "expect_label": "Done"}},
              {"tool": "tap_element", "arguments": {"id": "c"}},
              {"tool": "wait_for", "arguments": {"id": "d"}},
              {"tool": "tap_element", "arguments": {"id": "e"}}
            ]}
            """)
        #expect(findings.map(\.rule) == ["tap-outcome", "tap-outcome"])
        #expect(findings.map(\.step) == [1, 5])
        #expect(findings.allSatisfy { $0.severity == .warning })
    }

    @Test("The example's flows are clean")
    func exampleFlows() throws {
        let examples = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "examples")
        let directory = examples.appending(path: "flows/ios")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".amoo.json") }
        #expect(!files.isEmpty)
        let linter = FlowLinter(workingDirectory: examples)
        for file in files {
            #expect(linter.lint(try Flow.load(from: file)) == [], "\(file.lastPathComponent)")
        }
    }

    @Test("An argument a tool doesn't take is an error, for amoo's tools and the extensions' steps")
    func unknownArguments() throws {
        let json = """
            {
              "steps": [
                {"tool": "fill_field", "arguments": {"id": "signIn.email", "text": "a"}},
                {"tool": "wait_for", "arguments": {"id": "tasks.list", "anything": 1}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "time": 1}},
                {"tool": "moq.assert_no_unmatched_requests", "arguments": {"since": "x"}},
                {"tool": "auth.disable_user", "arguments": {"email": "a@example.com"}},
                {"tool": "other.step", "arguments": {"anything": 1}}
              ]
            }
            """
        let findings = FlowLinter(toolArguments: ["fill_field": ["id", "value", "first"]])
            .lint(try flow(json)).filter { $0.rule == "unknown-argument" }
        try #require(findings.count == 3)
        #expect(findings.map(\.step) == [1, 3, 4])
        #expect(findings.allSatisfy { $0.severity == .error })
        #expect(findings[0].message.contains("It takes first, id, value."))
        #expect(findings[1].message.contains("Did you mean times?"))
        #expect(findings[2].message.contains("It takes no arguments."))
    }

    @Test("A long argument list points to amoo's schema query instead of being printed")
    func longArgumentList() throws {
        let accepted: Set<String> = ["a1", "b1", "c1", "d1", "e1", "f1", "g1", "h1", "i1"]
        let findings = FlowLinter(toolArguments: ["tap_element": accepted])
            .lint(try flow(#"{"steps": [{"tool": "tap_element", "arguments": {"expect_absent_id": "x"}}]}"#))
        #expect(findings.first { $0.rule == "unknown-argument" }?.message.contains("amoo capabilities --tool tap_element") == true)
    }

    @Test("A short name gets no near-miss hint from a one-letter argument")
    func shortNameHint() throws {
        let findings = FlowLinter(toolArguments: ["tap": ["x", "y", "unit"]])
            .lint(try flow(#"{"steps": [{"tool": "tap", "arguments": {"id": "a"}}]}"#))
        let message = try #require(findings.first { $0.rule == "unknown-argument" }?.message)
        #expect(!message.contains("Did you mean"))
        #expect(message.contains("It takes unit, x, y."))
    }

    @Test("Tool schemas come from amoo capabilities; a tool amoo refuses is left unchecked")
    func toolSchemas() async throws {
        let schemas = try await AmooToolSchemas(runner: CapabilitiesStub())
            .arguments(of: ["fill_field", "wait_for", "no_arguments"])
        #expect(schemas == ["fill_field": ["id", "value"], "no_arguments": []])
    }

    @Test("An amoo that refuses the query itself fails lint instead of skipping every tool")
    func queryRefused() async throws {
        await #expect(throws: UitaError.self) {
            _ = try await AmooToolSchemas(runner: CapabilitiesStub(refusesQuery: true)).arguments(of: ["fill_field"])
        }
    }

    @Test("A schema amoo can't have printed is a tool defect, not a skipped tool")
    func unreadableSchema() async throws {
        await #expect(throws: UitaError.unexpectedOutput(tool: "amoo", command: "capabilities --tool")) {
            _ = try await AmooToolSchemas(runner: CapabilitiesStub()).arguments(of: ["garbled"])
        }
    }

    @Test("The tools to read are amoo's own, not the extensions' steps")
    func toolsOfFlows() throws {
        let tools = AmooToolSchemas.tools(of: [try flow(Self.good)])
        #expect(tools == ["device_launch_app", "tap_element", "assert_visible"])
    }
}

/// Answers `amoo capabilities --tool` as amoo does: a schema, a refusal for a tool it doesn't
/// list, or output amoo never prints.
private struct CapabilitiesStub: CommandRunner {
    /// Refuse every call, as an amoo whose `capabilities` has no `--tool` does.
    var refusesQuery = false

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        let refusal = CommandResult(status: 1, output: Data(#"{"code": "invalid_argument", "message": "x"}"#.utf8))
        if refusesQuery {
            return refusal
        }
        switch arguments.last {
        case "fill_field":
            let schema = #"{"arguments": {"additionalProperties": false, "properties": {"id": {"type": "string"}, "value": {"type": "string"}}}}"#
            return CommandResult(status: 0, output: Data(schema.utf8))
        case "get_capabilities":
            return CommandResult(status: 0, output: Data(#"{"arguments": {"properties": {"tool": {"type": "string"}}}}"#.utf8))
        case "no_arguments":
            return CommandResult(status: 0, output: Data(#"{"arguments": {"type": "object"}}"#.utf8))
        case "garbled":
            return CommandResult(status: 0, output: Data("not json".utf8))
        default:
            return refusal
        }
    }
}
