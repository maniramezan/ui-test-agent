import ExtensionKit
import Foundation
import Testing

@testable import UitaKit

@Suite("Coverage")
struct CoverageTests {
    static let endpoints = [
        BundleEndpoint(
            key: "GET /v1/tasks",
            variants: [
                .init(name: "ok"), .init(name: "empty"), .init(name: "serverError", referenceName: "failure"),
                .init(name: "doneOnly", conditional: true),
            ],
            declaredDefault: "ok"),
        BundleEndpoint(
            key: "DELETE /v1/tasks/{id}", variants: [.init(name: "noContent"), .init(name: "notFound")],
            declaredDefault: "noContent"),
        BundleEndpoint(key: "GET /v1/me", variants: [.init(name: "ok"), .init(name: "unauthorized")], declaredDefault: nil),
    ]

    private func flow(_ steps: String, vars: String = "{}") throws -> Flow {
        try JSONDecoder().decode(Flow.self, from: Data(#"{"vars": \#(vars), "steps": [\#(steps)]}"#.utf8))
    }

    private func pair(_ endpoint: String, _ variant: String) -> CoverageReport.Pair {
        .init(endpoint: endpoint, variant: variant)
    }

    @Test("A selected variant, or a checked endpoint's default, is covered; the rest is listed")
    func pairs() throws {
        let first = try flow(
            #"""
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks/", "variant": "${v}", "times": 1}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "get /v1/tasks"}}
            """#, vars: #"{"v": "empty"}"#)
        let second = try flow(
            #"""
            {"tool": "moq.select_variant", "arguments": {"endpoint": "DELETE /v1/tasks/{id}", "variant": "gone"}},
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/me", "variant": "${later}"}},
            {"tool": "moq.activate_scenario", "arguments": {"name": "s"}}
            """#)
        let report = CoverageReport(flows: [first, second], endpoints: Self.endpoints)
        #expect(report.pairs == 7)
        #expect(report.covered == [pair("GET /v1/tasks", "empty"), pair("GET /v1/tasks", "ok")])
        #expect(report.conditional == [pair("GET /v1/tasks", "doneOnly")])
        #expect(report.unchecked == ["DELETE /v1/tasks/{id}", "GET /v1/me"])
        #expect(report.unknown == [pair("DELETE /v1/tasks/{id}", "gone")])
        #expect(report.unresolvedSteps == 1)
        #expect(report.scenarioSteps == 1)
        #expect(report.text.contains("2 of 7"))
        #expect(report.text.contains("activate a scenario"))
    }

    @Test("A default is covered only by a check that expects a request while nothing else is selected")
    func defaults() throws {
        let none = try flow(#"{"tool": "moq.assert_request", "arguments": {"endpoint": "DELETE /v1/tasks/{id}", "times": "${n}"}}"#, vars: #"{"n": "0"}"#)
        let overridden = try flow(
            #"""
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/me", "variant": "unauthorized"}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/me"}}
            """#)
        let reset = try flow(
            #"""
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "empty"}},
            {"tool": "moq.reset_variant", "arguments": {"endpoint": "GET /v1/tasks"}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "times": 1}}
            """#)
        let report = CoverageReport(flows: [none, overridden, reset], endpoints: Self.endpoints)
        #expect(
            report.covered == [
                pair("GET /v1/me", "unauthorized"), pair("GET /v1/tasks", "empty"), pair("GET /v1/tasks", "ok"),
            ])
        #expect(report.unchecked.isEmpty)
    }

    @Test("A scenario or unresolved selection cannot prove default coverage until reset")
    func uncertainDefaults() throws {
        let check = #"{"tool":"moq.assert_request","arguments":{"endpoint":"GET /v1/me"}}"#
        let reset = #"{"tool":"moq.reset_variant","arguments":{"endpoint":"GET /v1/me"}}"#
        for selection in [
            #"{"tool":"moq.activate_scenario","arguments":{"name":"empty"}}"#,
            #"{"tool":"moq.select_variant","arguments":{"endpoint":"GET /v1/me","variant":"${later}"}}"#,
        ] {
            let unknown = try flow([selection, check].joined(separator: ","))
            let cleared = try flow([selection, reset, check].joined(separator: ","))
            #expect(CoverageReport(flows: [unknown], endpoints: Self.endpoints).covered.isEmpty)
            #expect(CoverageReport(flows: [cleared], endpoints: Self.endpoints).covered == [pair("GET /v1/me", "ok")])
        }
    }

    @Test("A variant is selected by its reference name, and a selected conditional variant counts")
    func identifiers() throws {
        let selected = try flow(
            #"""
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "failure"}},
            {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "doneOnly"}}
            """#)
        let report = CoverageReport(flows: [selected], endpoints: Self.endpoints)
        #expect(report.covered == [pair("GET /v1/tasks", "doneOnly"), pair("GET /v1/tasks", "serverError")])
        #expect(report.unknown.isEmpty)
        #expect(report.conditional.isEmpty)
        #expect(report.pairs == 8)
    }

    @Test("With no declared default, the first unconditional variant is the one served")
    func undeclaredDefault() {
        let endpoint = BundleEndpoint(
            key: "GET /x", variants: [.init(name: "matched", conditional: true), .init(name: "plain")], declaredDefault: nil)
        #expect(endpoint.defaultVariant == "plain")
    }

    @Test("Variants, defaults and conditions come from moq-author's endpoint list and get")
    func bundle() async throws {
        let endpoints = try await BundleVariants(runner: MoqAuthorStub()).endpoints(ofBundleAt: "example.moqproj")
        #expect(
            endpoints == [
                BundleEndpoint(
                    key: "GET /v1/tasks",
                    variants: [.init(name: "ok", referenceName: "ok"), .init(name: "doneOnly", conditional: true)],
                    declaredDefault: "ok")
            ])
    }

    @Test("A moq-author that fails names the bundle; one that prints something else is unreadable output")
    func bundleFailures() async throws {
        await #expect(throws: UitaError.toolFailed(tool: "moq-author", reason: "endpoint get exited 1 for example.moqproj")) {
            _ = try await BundleVariants(runner: MoqAuthorStub(get: .fails)).endpoints(ofBundleAt: "example.moqproj")
        }
        await #expect(throws: UitaError.unexpectedOutput(tool: "moq-author", command: "endpoint get")) {
            _ = try await BundleVariants(runner: MoqAuthorStub(get: .garbled)).endpoints(ofBundleAt: "example.moqproj")
        }
    }
}

private struct MoqAuthorStub: CommandRunner {
    enum Get {
        case works, fails, garbled
    }

    var get = Get.works

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        switch (Array(arguments.prefix(2)), get) {
        case (["endpoint", "list"], _):
            let listing = #"{"endpoints": [{"id": "get-v1-tasks", "method": "get", "path": "/v1/tasks/", "variant_count": 2}]}"#
            return CommandResult(status: 0, output: Data(listing.utf8))
        case (["endpoint", "get"], .works):
            let detail = """
                {"id": "get-v1-tasks", "variants": [{"name": "ok", "reference_name": "ok", "default": true, "status": 200},
                {"name": "doneOnly", "request_match": {"query": {"status": "done"}}, "status": 200}]}
                """
            return CommandResult(status: 0, output: Data(detail.utf8))
        case (["endpoint", "get"], .garbled):
            return CommandResult(status: 0, output: Data("not json".utf8))
        default:
            return CommandResult(status: 1, output: Data())
        }
    }
}
