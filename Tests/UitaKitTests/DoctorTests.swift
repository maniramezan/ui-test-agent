import ExtensionKit
import Foundation
import TelemetryKit
import Testing

@testable import UitaKit

/// Answers amoo, the extensions' `--version` and their `describe` from fields a test sets.
private struct ToolStub: CommandRunner {
    var amooStatus: Int32 = 0
    var amoo =
        #"{"binary":{"path":"/tools/amoo"},"version":"1.2.3","codegen":{"pre_launch_steps":true,"member_dedupe":true}}"#
    var version = ToolInfo.version
    var descriptionProtocol = 1
    var dropsStep = false
    /// Changes the `describe` reply's text, its keys sorted.
    var rewrite: @Sendable (String) -> String = { $0 }

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        if arguments == ["capabilities"] {
            return CommandResult(status: amooStatus, output: Data(amoo.utf8))
        }
        if arguments == ["--version"] {
            return CommandResult(status: 0, output: Data("\(version)\n".utf8))
        }
        let path = try #require(arguments.last)
        var reply = FlowReply<JSONValue>(
            describing: path.hasSuffix("amoo-ext-moq") ? StepCatalog.moqExtension : StepCatalog.authExtension)
        reply.protocol = descriptionProtocol
        reply.steps = reply.steps.map { Array($0.dropFirst(dropsStep ? 1 : 0)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(reply), as: UTF8.self)
        return CommandResult(status: 0, output: Data(rewrite(json).utf8))
    }
}

/// Answers by path and keeps every request; a path without an answer refuses the connection.
private actor ServerStub: HTTPTransport {
    private let answers: [String: (Int, String)]
    private(set) var requests: [URLRequest] = []

    init(_ answers: [String: (Int, String)]) {
        self.answers = answers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        guard let (status, body) = answers["\(url.port ?? 0)\(url.path())"] else {
            throw URLError(.cannotConnectToHost)
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}

@Suite("uita doctor")
struct DoctorTests {
    private static let capabilities = [
        "request-query", "limited-overrides", "request-query-parameters", "request-body-predicates",
        "request-query-distinct", "request-query-increasing", "server-settings",
    ]
    private static let settings =
        #"{"requireSession":true,"captureRequestHeaders":true,"captureRequestQuery":true,"captureRequestBodies":65536}"#

    private static func answers(
        capabilities: [String] = capabilities, settings: String = settings
    ) -> [String: (Int, String)] {
        let names = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        return [
            "8080/_admin/endpoints": (200, "[]"),
            "8080/_admin/version": (200, #"{"version":null,"commit":null,"capabilities":[\#(names)]}"#),
            "8080/_admin/settings": (200, settings),
            "8081/": (404, ""),
        ]
    }

    private static let moqSections = """
        "app": "sample",
        "server": {"port": 8080, "adminHost": "127.0.0.1", "readinessPath": "/_admin/endpoints",
          "readinessTimeoutSeconds": 30, "adminAuth": ADMIN_AUTH},
        "platforms": {"ios": {"appHost": "127.0.0.1", "requireSession": true,
          "launchEnvironment": {"APP_MOCK_SESSION": "{{sessionId}}"}}}
        """
    private static let authSection = """
        "auth": {"provider": "test-routes", "baseURL": "http://127.0.0.1:8081",
          "routes": {"disable_user": {"method": "PUT", "path": "/_test/{email}"}}}
        """

    /// A folder with both extensions and moq-author as executable files, and a config.
    private final class Workspace {
        let folder: URL
        var environment: [String: String]

        init(extensions: [String] = ["amoo-ext-moq", "amoo-ext-auth", "moq-author"]) throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "uita-doctor-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in extensions {
                let file = folder.appending(path: name)
                try Data().write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
            environment = ["PATH": folder.path]
        }

        deinit {
            try? FileManager.default.removeItem(at: folder)
        }

        func write(_ sections: String..., adminAuth: String = #"{"kind": "none"}"#, as name: String = "moq.json") throws {
            let text = "{\(sections.joined(separator: ","))}".replacingOccurrences(of: "ADMIN_AUTH", with: adminAuth)
            try Data(text.utf8).write(to: folder.appending(path: name))
        }

        func doctor(_ tools: ToolStub = ToolStub(), _ server: ServerStub = ServerStub([:])) -> Doctor {
            Doctor(environment: environment, currentDirectory: folder, runner: tools, transport: server)
        }
    }

    private func check(_ id: DoctorReport.CheckID, in report: DoctorReport) throws -> DoctorReport.Check {
        try #require(report.checks.first { $0.id == id })
    }

    private func expect(
        _ id: DoctorReport.CheckID, _ status: DoctorReport.Status, _ reason: FailureReason? = nil,
        in report: DoctorReport, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let found = try check(id, in: report)
        #expect(found.status == status, "\(found)", sourceLocation: sourceLocation)
        #expect(found.reason == reason, "\(found)", sourceLocation: sourceLocation)
    }

    @Test("Everything in place passes each check once, with only GETs, and the JSON keys stay as documented")
    func allPass() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections, Self.authSection)
        let server = ServerStub(Self.answers())
        let report = await workspace.doctor(ToolStub(), server).run(config: "moq.json")
        #expect(report.checks.map(\.id) == DoctorReport.CheckID.allCases)
        #expect(report.checks.allSatisfy { $0.status == .pass && $0.reason == nil }, "\(report.text)")
        #expect(report.ok)
        let requests = await server.requests
        #expect(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
        #expect(
            requests.compactMap { $0.url?.path() } == ["/_admin/endpoints", "/_admin/version", "/_admin/settings", "/"])

        let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(report))
        guard case .object(let top) = json, case .object(let amoo) = top["amoo"],
            case .array(let extensions) = top["extensions"], case .object(let first) = extensions.first,
            case .object(let moqserver) = top["moqserver"], case .array(let checks) = top["checks"],
            case .object(let passed) = checks.first
        else {
            Issue.record("Unexpected JSON shape: \(json)")
            return
        }
        #expect(Set(top.keys) == ["schema", "ok", "checks", "amoo", "extensions", "moqserver"])
        #expect(top["schema"] == .number(1))
        #expect(top["ok"] == .bool(true))
        #expect(amoo == ["path": .string("/tools/amoo"), "version": .string("1.2.3")])
        #expect(Set(first.keys) == ["name", "path", "version", "protocol"])
        #expect(extensions.count == 2)
        #expect(Set(moqserver.keys) == ["capabilities", "settings"], "a build from source has no version or commit")
        #expect(moqserver["settings"] == (try JSONDecoder().decode(JSONValue.self, from: Data(Self.settings.utf8))))
        #expect(Set(passed.keys) == ["id", "status", "message"])
    }

    @Test("Without a config only the tools are checked, and a missing extension or moq-author warns")
    func noConfig() async throws {
        let workspace = try Workspace(extensions: [])
        let server = ServerStub([:])
        let report = await workspace.doctor(ToolStub(), server).run()
        #expect(report.checks.map(\.id) == [.amoo, .amooCodegen, .moqAuthor, .extensionMoq, .extensionAuth])
        try expect(.moqAuthor, .warn, .setup, in: report)
        try expect(.extensionMoq, .warn, .setup, in: report)
        try expect(.extensionAuth, .warn, .setup, in: report)
        #expect(report.ok)
        #expect(report.extensions.isEmpty)
        #expect(await server.requests.isEmpty)
        #expect(report.text.contains("No per-app config given"))
    }

    @Test("An amoo that doesn't answer fails, leaving its capabilities unverified; one without a capability fails on it")
    func amoo() async throws {
        let workspace = try Workspace()
        let silent = await workspace.doctor(ToolStub(amooStatus: 1)).run()
        try expect(.amoo, .fail, .setup, in: silent)
        try expect(.amooCodegen, .warn, .missingEvidence, in: silent)
        #expect(silent.amoo == nil)
        #expect(!silent.ok)

        let old = await workspace.doctor(ToolStub(amoo: #"{"version":"1.0.0","codegen":{"pre_launch_steps":true}}"#)).run()
        try expect(.amoo, .pass, in: old)
        try expect(.amooCodegen, .fail, .unsupportedCapability, in: old)
        let message = try check(.amooCodegen, in: old).message
        #expect(message.contains("member_dedupe") && !message.contains("pre_launch_steps"))
        #expect(message.contains("upgrade to amoo 752e412 (0.6.0+103) or later"))
    }

    @Test("A bad extension fails only when the config needs it")
    func extensions() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        let server = ServerStub(Self.answers())
        let cases: [(ToolStub, FailureReason)] = [
            (ToolStub(version: "0.0.1"), .setup),
            (ToolStub(descriptionProtocol: 2), .unsupportedCapability),
            (ToolStub(dropsStep: true), .unsupportedCapability),
        ]
        for (tools, reason) in cases {
            let report = await workspace.doctor(tools, server).run(config: "moq.json")
            try expect(.extensionMoq, .fail, reason, in: report)
            try expect(.extensionAuth, .warn, reason, in: report)
            #expect(report.extensions.count == 2)
        }
        let missing = try Workspace(extensions: [])
        try missing.write(Self.moqSections)
        let report = await missing.doctor(ToolStub(), server).run(config: "moq.json")
        try expect(.extensionMoq, .fail, .setup, in: report)
    }

    @Test("An extension that leaves out a check or a description, or only names its steps, fails; its wording is free")
    func declaredMetadata() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        let server = ServerStub(Self.answers())
        let rewrites: [@Sendable (String) -> String] = [
            { $0.replacing(#""check":{"kind":"absence"},"#, with: "") },
            { $0.replacing(#""argument":"times""#, with: #""argument":"count""#) },
            { $0.replacing(#""description":""#, with: #""summary":""#) },
            { _ in #"{"protocol":1,"steps":["mark"]}"# },
        ]
        for rewrite in rewrites {
            let report = await workspace.doctor(ToolStub(rewrite: rewrite), server).run(config: "moq.json")
            try expect(.extensionMoq, .fail, .unsupportedCapability, in: report)
        }
        let reworded = ToolStub(rewrite: { $0.replacing(#""description":""#, with: #""description":"Reworded. "#) })
        try expect(.extensionMoq, .pass, in: await workspace.doctor(reworded, server).run(config: "moq.json"))
    }

    @Test("describe reaches a real executable on its stdin")
    func describeScript() async throws {
        let workspace = try Workspace(extensions: [])
        let file = workspace.folder.appending(path: "it's an extension")
        try Data("#!/bin/sh\necho \"$1:$(cat)\"\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let result = try await ProcessRunner().run(
            "/bin/sh", ["-c", Doctor.describeScript, "sh", #"{"a":"%s"}"#, file.path], output: nil)
        #expect(result == CommandResult(status: 0, output: Data("describe:{\"a\":\"%s\"}\n".utf8)))
    }

    @Test("A config that can't be read, isn't valid or has no section fails, and what depends on it is unverified")
    func config() async throws {
        let workspace = try Workspace()
        let absent = await workspace.doctor().run(config: "absent.json")
        try expect(.config, .fail, .setup, in: absent)
        #expect(!absent.checks.contains { $0.id == .moqserver })

        try workspace.write(Self.moqSections, Self.authSection, #""typo": 1"#)
        let server = ServerStub([:])
        let invalid = await workspace.doctor(ToolStub(), server).run(config: "moq.json")
        try expect(.config, .fail, .setup, in: invalid)
        for id in [DoctorReport.CheckID.moqserver, .moqserverCapabilities, .moqserverSettings, .authBackend] {
            try expect(id, .warn, .missingEvidence, in: invalid)
        }
        #expect(await server.requests.isEmpty)

        try workspace.write(Self.authSection.replacingOccurrences(of: "127.0.0.1", with: "user:planted@127.0.0.1"))
        let userInfo = await workspace.doctor().run(config: "moq.json")
        try expect(.config, .fail, .setup, in: userInfo)
        #expect(!userInfo.text.contains("planted"))

        try workspace.write(#""app": "sample""#)
        try expect(.config, .fail, .setup, in: await workspace.doctor().run(config: "moq.json"))
    }

    @Test("Without --config each extension's variable names its file, which must have that extension's section")
    func environmentConfigs() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        try workspace.write(Self.authSection, as: "auth.json")
        workspace.environment["AMOO_EXT_MOQ_CONFIG"] = "moq.json"
        workspace.environment["AMOO_EXT_AUTH_CONFIG"] = "auth.json"
        let both = await workspace.doctor(ToolStub(), ServerStub(Self.answers())).run()
        #expect(both.checks.map(\.id) == DoctorReport.CheckID.allCases)
        #expect(both.ok, "\(both.text)")

        workspace.environment["AMOO_EXT_AUTH_CONFIG"] = "moq.json"
        let wrong = await workspace.doctor(ToolStub(), ServerStub(Self.answers())).run()
        try expect(.config, .fail, .setup, in: wrong)
        try expect(.authBackend, .warn, .missingEvidence, in: wrong)
    }

    @Test("A server that doesn't answer or refuses the credentials fails, and nothing printed holds the credential")
    func moqserver() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections, adminAuth: #"{"kind": "bearer", "tokenEnv": "ADMIN_TOKEN"}"#)
        let unset = ServerStub(Self.answers())
        try expect(
            .moqserver, .fail, .setup, in: await workspace.doctor(ToolStub(), unset).run(config: "moq.json"))
        #expect(await unset.requests.isEmpty)

        workspace.environment["ADMIN_TOKEN"] = "planted-token"
        var echoing = Self.answers()
        echoing["8080/_admin/settings"] = (500, #"{"reason":"Bearer planted-token"}"#)
        var refusing = Self.answers()
        refusing["8080/_admin/version"] = (401, "")
        for (answers, status) in [
            ([:], DoctorReport.Status.fail), (refusing, .fail), (echoing, .pass),
        ] {
            let server = ServerStub(answers)
            let report = await workspace.doctor(ToolStub(), server).run(config: "moq.json")
            try expect(.moqserver, status, status == .fail ? .setup : nil, in: report)
            try expect(.moqserverSettings, .warn, .missingEvidence, in: report)
            let sent = await server.requests
            #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer planted-token" })
            #expect(sent.filter { $0.url?.path() == "/_admin/endpoints" }.count == 1, "one readiness probe")
            let printed = report.text + String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
            #expect(!printed.contains("planted-token") && !printed.contains("Bearer"))
        }
    }

    @Test("--port wins over MOQ_PORT, which wins over the config, and a bad MOQ_PORT fails before any request")
    func ports() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        workspace.environment["MOQ_PORT"] = "9001"
        for (port, expected) in [(nil, 9001), (9002, 9002)] as [(Int?, Int)] {
            let server = ServerStub([:])
            _ = await workspace.doctor(ToolStub(), server).run(config: "moq.json", port: port)
            #expect(await server.requests.map { $0.url?.port } == [expected])
        }
        workspace.environment["MOQ_PORT"] = "none"
        let server = ServerStub([:])
        try expect(.moqserver, .fail, .setup, in: await workspace.doctor(ToolStub(), server).run(config: "moq.json"))
        #expect(await server.requests.isEmpty)
    }

    @Test("Only request-query is needed by whole steps; a server without server-settings is never asked for them")
    func capabilities() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        let older = ServerStub(Self.answers(capabilities: ["request-query", "limited-overrides"]))
        let report = await workspace.doctor(ToolStub(), older).run(config: "moq.json")
        try expect(.moqserverCapabilities, .warn, .unsupportedCapability, in: report)
        try expect(.moqserverSettings, .warn, .missingEvidence, in: report)
        #expect(report.ok)
        #expect(report.moqserver?.settings == nil)
        #expect(await !older.requests.contains { $0.url?.path() == "/_admin/settings" })

        var answers = Self.answers()
        answers["8080/_admin/version"] = (404, "")
        let oldest = await workspace.doctor(ToolStub(), ServerStub(answers)).run(config: "moq.json")
        try expect(.moqserverCapabilities, .fail, .unsupportedCapability, in: oldest)
    }

    @Test("Capture off is missing evidence, a requireSession no platform asks for is setup, and capture comes first")
    func settings() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.moqSections)
        func report(_ settings: String) async -> DoctorReport {
            await workspace.doctor(ToolStub(), ServerStub(Self.answers(settings: settings))).run(config: "moq.json")
        }
        let off = await report(
            #"{"requireSession":false,"captureRequestHeaders":true,"captureRequestQuery":false,"captureRequestBodies":0}"#)
        try expect(.moqserverSettings, .warn, .missingEvidence, in: off)
        let message = try check(.moqserverSettings, in: off).message
        #expect(message.contains("--capture-request-query") && message.contains("--capture-request-bodies"))
        #expect(!message.contains("--capture-request-headers") && message.contains("--require-session"))
        #expect(off.ok)
        let lenient = await report(
            #"{"requireSession":false,"captureRequestHeaders":true,"captureRequestQuery":true,"captureRequestBodies":1}"#)
        try expect(.moqserverSettings, .warn, .setup, in: lenient)
    }

    @Test("The auth check asks the backend's or emulator's root only, and fails when nothing answers")
    func authBackend() async throws {
        let workspace = try Workspace()
        try workspace.write(Self.authSection)
        let down = ServerStub([:])
        let report = await workspace.doctor(ToolStub(), down).run(config: "moq.json")
        try expect(.authBackend, .fail, .setup, in: report)
        #expect(!report.checks.contains { $0.id == .moqserver })
        #expect(await down.requests.map(\.httpMethod) == ["GET"])

        try workspace.write(#""auth": {"provider": "firebase-emulator", "projectId": "demo-sample"}"#)
        workspace.environment["FIREBASE_AUTH_EMULATOR_HOST"] = "127.0.0.1:9099"
        let emulator = ServerStub(["9099/": (200, "{}")])
        try expect(
            .authBackend, .pass, in: await workspace.doctor(ToolStub(), emulator).run(config: "moq.json"))
        #expect(await emulator.requests.map(\.httpMethod) == ["GET"])
    }
}
