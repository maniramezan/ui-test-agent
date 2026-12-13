import Foundation
import Testing

@testable import UitaKit

/// Exits with one status for every command, as `/usr/bin/env` does for a tool it can't find (127)
/// or can't run (126).
private struct ExitingRunner: CommandRunner {
    let status: Int32

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        CommandResult(status: status, output: Data())
    }
}

/// Exits 127 for the first flow run only, as when amoo is replaced while a repeat runs.
private actor OnceMissingRunner: CommandRunner {
    private var started = 0

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        started += 1
        return CommandResult(status: started == 1 ? 127 : 1, output: Data())
    }
}

@Suite("Tools uita can't find")
struct ToolNotFoundTests {
    private static let amoo = "/nonexistent/amoo"
    private static let moqAuthor = "/nonexistent/moq-author"
    private static let missingAmoo = UitaError.toolFailed(
        tool: amoo, reason: "not found (exit 127). Put it on PATH, or give its path with --amoo <path>")
    private static let missingMoqAuthor = UitaError.toolFailed(
        tool: moqAuthor, reason: "not found (exit 127). Put it on PATH, or give its path with --moq-author <path>")

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Exit 127 is a tool not found and 126 one that can't run, each naming the option for its path, only when the lookup agrees")
    func statuses() {
        #expect(UitaError.notFound(Self.moqAuthor, status: 127, option: "--moq-author", locate: { _ in .missing }) == Self.missingMoqAuthor)
        #expect(
            UitaError.notFound(Self.amoo, status: 126, option: "--amoo", locate: { _ in .notExecutable })
                == .toolFailed(
                    tool: Self.amoo,
                    reason: "found but can't be run (exit 126). Make it executable, or give another path with --amoo <path>"))
        #expect(
            UitaError.notFound("amoo-wrapper", status: 127, option: "--amoo", locate: { _ in .executable }) == nil,
            "a wrapper whose own command is missing exits 127 too")
        #expect(UitaError.notFound("amoo", status: 126, option: "--amoo", locate: { _ in .executable }) == nil)
        for status: Int32 in [0, 1, 2, 64, 128] {
            #expect(UitaError.notFound("amoo", status: status, option: "--amoo", locate: { _ in .missing }) == nil)
        }
    }

    @Test("A tool is looked up as env looks it up: as a path, or in PATH, executable files first")
    func location() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appending(path: "tool")
        let plain = folder.appending(path: "plain")
        try Data().write(to: executable)
        try Data().write(to: plain)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try FileManager.default.createDirectory(at: folder.appending(path: "folder"), withIntermediateDirectories: true)
        let path = ["PATH": "/nonexistent:\(folder.path)"]
        #expect(ToolLocation.find(executable.path) == .executable)
        #expect(ToolLocation.find(plain.path) == .notExecutable)
        #expect(ToolLocation.find("tool", environment: path) == .executable)
        #expect(ToolLocation.find("plain", environment: path) == .notExecutable)
        #expect(ToolLocation.find("folder", environment: path) == .missing)
        #expect(ToolLocation.find("absent", environment: path) == .missing)
        #expect(ToolLocation.find("", environment: path) == .missing)
    }

    @Test("lint and coverage name --moq-author when moq-author isn't found or can't run")
    func moqAuthor() async throws {
        await #expect(throws: Self.missingMoqAuthor) {
            _ = try await BundleEndpoints(runner: ExitingRunner(status: 127), moqAuthor: Self.moqAuthor).keys(ofBundleAt: "example.moqproj")
        }
        await #expect(throws: Self.missingMoqAuthor) {
            _ = try await BundleVariants(runner: ExitingRunner(status: 127), moqAuthor: Self.moqAuthor).endpoints(ofBundleAt: "example.moqproj")
        }
        await #expect(throws: UitaError.toolFailed(tool: Self.moqAuthor, reason: "endpoint list exited 1 for example.moqproj")) {
            _ = try await BundleEndpoints(runner: ExitingRunner(status: 1), moqAuthor: Self.moqAuthor).keys(ofBundleAt: "example.moqproj")
        }
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appending(path: "moq-author")
        try Data().write(to: plain)
        await #expect(throws: UitaError.toolFailed(tool: plain.path, reason: "found but can't be run (exit 126). Make it executable, or give another path with --moq-author <path>")) {
            _ = try await BundleEndpoints(runner: ExitingRunner(status: 126), moqAuthor: plain.path).keys(ofBundleAt: "example.moqproj")
        }
    }

    @Test("A repeat goes on when only some runs exit 127, as when amoo is replaced mid-repeat")
    func someRunsMissing() async throws {
        let output = try directory()
        defer { try? FileManager.default.removeItem(at: output) }
        let summary = try await RepeatRunner(runner: OnceMissingRunner(), amoo: Self.amoo).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: output)
        #expect(summary.runs == 3)
        #expect(summary.outcomes.map(\.exitStatus).sorted() == [1, 1, 127])
    }

    @Test("flow check, the runtime lookup, repeat and faults name --amoo when amoo isn't found")
    func amoo() async throws {
        let runner = ExitingRunner(status: 127)
        let amoo = Self.amoo
        await #expect(throws: Self.missingAmoo) {
            _ = try await AmooFlowCheck(runner: runner, amoo: amoo).check(flowAt: "flow.amoo.json")
        }
        let output = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        await #expect(throws: Self.missingAmoo) {
            _ = try await RepeatRunner(runner: runner, amoo: amoo).run(
                flow: "flow.amoo.json", runs: 2, runtimes: ["runtime-a"], outputDirectory: output)
        }
        await #expect(throws: Self.missingAmoo, "every run exits 127, so repeat stops instead of counting failed runs") {
            _ = try await RepeatRunner(runner: runner, amoo: amoo).run(
                flow: "flow.amoo.json", runs: 2, runtimes: [], outputDirectory: output)
        }
        let flow = output.appending(path: "flow.amoo.json")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let launch = #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "APP_FAULT=${app_fault}"}}"#
        try Data(#"{"platform": "ios", "vars": {"app_fault": ""}, "steps": [\#(launch)]}"#.utf8).write(to: flow)
        await #expect(throws: Self.missingAmoo, "the baseline exits 127, so no fault runs") {
            _ = try await FaultRunner(runner: runner, amoo: amoo).run(
                flows: [flow.path], faults: ["omit-cookie"], runtimes: [], outputDirectory: output.appending(path: "faults"))
        }
    }

    @Test("amoo capabilities that can't run leave every capability off, for flow check to report")
    func capabilities() async {
        #expect(await AmooCapabilities(runner: ExitingRunner(status: 127), amoo: "amoo").codegen() == AmooCapabilities.Codegen())
    }

    @Test("flow check keeps the extensions amoo couldn't find")
    func unavailableExtensions() async throws {
        struct Reply: CommandRunner {
            func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
                let report = #"{"ok": false, "findings": [{"severity": "error", "code": "extension_unavailable", "key": "moq", "message": "Flow extension amoo-ext-moq is not installed."}, {"severity": "warning", "code": "undefined_variable", "key": "moq_port", "message": "${moq_port} is not defined."}]}"#
                return CommandResult(status: 1, output: Data(report.utf8))
            }
        }
        let result = try await AmooFlowCheck(runner: Reply()).check(flowAt: "flow.amoo.json")
        #expect(result.unavailableExtensions == ["moq"])
        #expect(result.withExpansion(of: AmooFlowCheck.Result(findings: [])).unavailableExtensions == ["moq"])
    }

    @Test("One hint per lint run names AMOO_EXTENSION_PATH, and uita's own directory when it holds every missing extension")
    func extensionHint() {
        let link = URL(filePath: "/opt/homebrew/bin")
        let cellar = URL(filePath: "/opt/homebrew/Cellar/ui-test-agent/1/bin")
        let environment = ["PATH": "/usr/bin:/bin", "AMOO_EXTENSION_PATH": "/opt/other"]
        func hint(_ missing: [[String]], _ directories: [URL] = [link, cellar], executable: @escaping (String) -> Bool) -> String? {
            AmooFlowCheck.extensionHint(
                missing: missing, uitaDirectories: directories, environment: environment, isExecutable: executable)
        }
        #expect(hint([[], []], executable: { _ in false }) == nil)
        let beside = hint([["moq"], [], ["moq", "auth"]], executable: { $0.hasPrefix(link.path + "/") })
        #expect(
            beside
                == "hint: amoo couldn't find amoo-ext-auth or amoo-ext-moq for 2 flows: they are in no AMOO_EXTENSION_PATH or PATH directory. They are next to uita: set AMOO_EXTENSION_PATH=/opt/homebrew/bin, as for a run."
        )
        #expect(hint([["moq"]], executable: { $0.hasPrefix(cellar.path + "/") })?.contains("AMOO_EXTENSION_PATH=\(cellar.path),") == true)
        let elsewhere = hint([["moq"]], executable: { $0.hasSuffix("amoo-ext-auth") })
        #expect(
            elsewhere
                == "hint: amoo couldn't find amoo-ext-moq for 1 flow: it is in no AMOO_EXTENSION_PATH or PATH directory. Set AMOO_EXTENSION_PATH to the directory that holds it (ui-test-agent's .build/debug for a build from source), as for a run, or put it on PATH."
        )
        #expect(
            hint([["moq"]], executable: { $0 == "/opt/other/amoo-ext-moq" || $0.hasPrefix(link.path + "/") }) == nil,
            "an extension uita finds, whose describe failed, is amoo's to explain")
        #expect(hint([["moq"]], executable: { $0 == "/bin/amoo-ext-moq" }) == nil)
        let home = NSHomeDirectory()
        #expect(
            AmooFlowCheck.extensionHint(
                missing: [["moq"]], uitaDirectories: [], environment: ["AMOO_EXTENSION_PATH": "~/extensions"],
                isExecutable: { $0 == "\(home)/extensions/amoo-ext-moq" }) == nil,
            "a ~ in an entry is expanded, as amoo expands it")
        #expect(hint([["weather"]], executable: { _ in false }) == nil, "another tool's extension")
        let spaced = URL(filePath: "/opt/My Tools/bin")
        #expect(
            hint([["moq"]], [spaced], executable: { $0.hasPrefix(spaced.path + "/") })?
                .contains("AMOO_EXTENSION_PATH='/opt/My Tools/bin',") == true)
        #expect(AmooFlowCheck.shellQuoted("it's here") == #"'it'\''s here'"#)
    }
}
