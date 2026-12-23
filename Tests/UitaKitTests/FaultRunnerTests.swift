import Foundation
import Testing

@testable import UitaKit

/// Stands in for amoo: fails a flow when the fault variable names a fault that flow catches.
actor FaultStubAmoo: CommandRunner {
    /// flow path → faults that make it fail. The empty name is the baseline.
    private let catches: [String: Set<String>]
    /// Faults whose runs exit 1 without reaching a step, as when a runtime goes away.
    private let unreachable: Set<String>
    /// Faults whose runs end with amoo's unknown verdict at step 4.
    private let undecided: Set<String>
    /// The step a failing run stops at.
    private let failedStep: String
    private let failedStatus: Int32
    private(set) var calls: [[String]] = []

    static let assertion = #"{"number": 4, "name": "Count", "tool": "assert_visible", "status": "failed", "result": {"failure_kind": "assertion_mismatch"}}"#

    init(
        catches: [String: Set<String>], unreachable: Set<String> = [], undecided: Set<String> = [],
        failedStep: String = assertion, failedStatus: Int32 = 1
    ) {
        self.failedStep = failedStep
        self.failedStatus = failedStatus
        self.catches = catches
        self.unreachable = unreachable
        self.undecided = undecided
    }

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        if arguments.prefix(2) == ["env", "list"] {
            return CommandResult(status: 0, output: Data(runtimeListing.utf8))
        }
        calls.append(arguments)
        guard let index = arguments.firstIndex(of: "--output-dir"), arguments.count > 1 else {
            return CommandResult(status: 2, output: Data())
        }
        let flow = arguments[1]
        let fault = arguments.last.map { $0.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) ?? "" } ?? ""
        if unreachable.contains(fault) {
            return CommandResult(status: 1, output: Data())
        }
        if undecided.contains(fault) {
            let report = #"{"steps": [{"number": 4, "tool": "assert_posture", "status": "unknown"}]}"#
            try Data(report.utf8).write(to: URL(filePath: arguments[index + 1]).appending(path: "report.json"))
            return CommandResult(status: 4, output: Data())
        }
        let fails = catches[flow, default: []].contains(fault)
        let failed = fails ? ", " + failedStep : ""
        let report = #"{"elapsed_ms": 1200, "steps": [{"number": 1, "tool": "device_launch_app", "status": "passed"}\#(failed)]}"#
        try Data(report.utf8).write(to: URL(filePath: arguments[index + 1]).appending(path: "report.json"))
        // A run takes a moment, as a real one does, so every worker gets a share: an instant answer
        // lets one worker take every run before the others start.
        try await Task.sleep(for: .milliseconds(20))
        return CommandResult(status: fails ? failedStatus : 0, output: Data())
    }
}

@Suite("FaultRunner")
struct FaultRunnerTests {
    private let launch = #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "APP_BASE_URL=http://127.0.0.1:8081\nAPP_FAULT=${app_fault}"}}"#

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
    }

    private func write(_ name: String, platform: String = "ios", steps: String? = nil, in folder: URL) throws -> String {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let flow = #"{"platform": "\#(platform)", "vars": {"app_fault": ""}, "steps": [\#(steps ?? launch)]}"#
        try Data(flow.utf8).write(to: url)
        return url.path
    }

    @Test("Duplicate runtime IDs are refused before any flow starts")
    func duplicateRuntime() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let flow = try write("ios/delete.amoo.json", in: folder)
        let amoo = FaultStubAmoo(catches: [:])
        await #expect(throws: UitaError.invalidOption(name: "runtime-id", reason: "each runtime ID may be given only once")) {
            try await FaultRunner(runner: amoo).run(
                flows: [flow], faults: ["skip-confirm"], runtimes: ["runtime-a", "runtime-a"], outputDirectory: folder)
        }
        #expect(await amoo.calls.isEmpty)
    }

    @Test("A fault no flow fails on survives; the others name the flows that caught them")
    func killRate() async throws {
        let folder = directory()
        let delete = try write("ios/delete.amoo.json", in: folder)
        let filter = try write("ios/filter.amoo.json", in: folder)
        let amoo = FaultStubAmoo(catches: [delete: ["skip-confirm"], filter: ["ignore-filter", "skip-confirm"]])
        let output = folder.appending(path: "out")
        let summary = try await FaultRunner(runner: amoo).run(
            flows: [delete, filter], faults: ["skip-confirm", "ignore-filter", "drop-auth"],
            runtimes: ["runtime-a", "runtime-b"], outputDirectory: output, extraArguments: ["--var", "moq_port=8095"])

        #expect(summary.baseline.allSatisfy { $0.passed })
        #expect(summary.results.map(\.fault) == ["skip-confirm", "ignore-filter", "drop-auth"])
        #expect(summary.results.map { $0.caughtBy.map(\.flow) } == [[delete, filter], [filter], []])
        #expect(summary.caught == 2)
        #expect(!summary.allCaught)
        #expect(summary.text.contains("Kill rate: 2 of 3 faults caught (66.7%)"))
        #expect(summary.text.contains("  survived drop-auth"))
        #expect(summary.results.map(\.verdict) == [.caught, .caught, .survived])
        #expect(summary.results[2].checks.count == 2)
        #expect(summary.text.contains(#"\#(filter): step 4 assert_visible (assertion_mismatch) "Count""#))

        let calls = await amoo.calls
        #expect(calls.count == 2 + 3 * 2)
        #expect(calls.allSatisfy { $0.suffix(4).prefix(2) == ["--var", "moq_port=8095"] })
        #expect(calls.prefix(2).allSatisfy { $0.last == "app_fault=" })
        let runtimes = calls.compactMap { call in call.firstIndex(of: "--runtime-id").map { call[$0 + 1] } }
        #expect(Set(runtimes) == ["runtime-a", "runtime-b"])
        let all = summary.baseline + summary.results.flatMap(\.checks)
        #expect(Set(all.map(\.outputDirectory)).count == 8)
        let directories = Set(summary.results.flatMap(\.caughtBy).map(\.outputDirectory) + summary.baseline.map(\.outputDirectory))
        #expect(directories.contains(output.appending(path: "baseline/ios-delete").path))
        #expect(directories.contains(output.appending(path: "faults/ignore-filter/ios-filter").path))
    }

    @Test("A flow that fails with no fault is left out of the fault runs")
    func baselineFailure() async throws {
        let folder = directory()
        let good = try write("ios/good.amoo.json", in: folder)
        let broken = try write("ios/broken.amoo.json", in: folder)
        let amoo = FaultStubAmoo(catches: [good: ["a"], broken: [""]])
        let summary = try await FaultRunner(runner: amoo).run(
            flows: [good, broken], faults: ["a"], runtimes: [], outputDirectory: folder.appending(path: "out"))
        #expect(summary.baseline.map(\.passed) == [true, false])
        #expect(summary.results.map { $0.caughtBy.map(\.flow) } == [[good]])
        #expect(!summary.allCaught)
        #expect(summary.text.contains("Baseline: 1 of 2 flows passed with no fault"))
        let faultCalls = await amoo.calls.dropFirst(2)
        #expect(faultCalls.allSatisfy { $0[1] == good })
    }

    @Test("Every fault caught and a clean baseline is the only passing result")
    func allCaught() async throws {
        let folder = directory()
        let flow = try write("android/flow.amoo.json", platform: "android", in: folder)
        let summary = try await FaultRunner(runner: FaultStubAmoo(catches: [flow: ["a", "b"]])).run(
            flows: [flow], faults: ["a", "b", "a"], runtimes: [], outputDirectory: folder.appending(path: "out"))
        #expect(summary.faults == ["a", "b"])
        #expect(summary.allCaught)
        #expect(summary.killRate == 1)
    }

    @Test("A run that stops before any step catches nothing, and a reused directory's old report doesn't count")
    func inconclusive() async throws {
        let folder = directory()
        let flow = try write("ios/flow.amoo.json", in: folder)
        let output = folder.appending(path: "out")
        let stale = output.appending(path: "faults/gone/ios-flow")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let old = #"{"steps": [{"number": 2, "tool": "tap_element", "status": "failed"}]}"#
        try Data(old.utf8).write(to: stale.appending(path: "report.json"))
        let summary = try await FaultRunner(runner: FaultStubAmoo(catches: [:], unreachable: ["gone"])).run(
            flows: [flow], faults: ["gone"], runtimes: [], outputDirectory: output)
        #expect(summary.results.map(\.verdict) == [.inconclusive])
        #expect(summary.results[0].caughtBy.isEmpty)
        #expect(summary.caught == 0)
        #expect(!summary.allCaught)
        #expect(summary.text.contains("inconclusive gone: 1 run(s) didn't pass, for reasons that say nothing about the app"))
        #expect(summary.text.contains("\(flow): failed before any step, exit 1, see "))
    }

    private func verdict(ofStep tool: String, result: String?, status: Int32 = 1) async throws -> FaultSummary {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let flow = try write("ios/flow.amoo.json", in: folder)
        let fields = result.map { #", "result": \#($0)"# } ?? ""
        let step = #"{"number": 4, "tool": "\#(tool)", "status": "failed"\#(fields)}"#
        return try await FaultRunner(
            runner: FaultStubAmoo(catches: [flow: ["a"]], failedStep: step, failedStatus: status)
        ).run(flows: [flow], faults: ["a"], runtimes: [], outputDirectory: folder.appending(path: "out"))
    }

    @Test(
        "A failed check, element or request catches the fault",
        arguments: [
            ("assert_visible", #"{"failure_kind": "assertion_mismatch", "passed": false}"#),
            ("tap_element", #"{"code": "element_not_found", "failure_kind": "selector_miss"}"#),
            ("tap_element", #"{"failure_kind": "expectation_not_met"}"#),
            ("tap_element", #"{"failure_kind": "selector_miss", "blocking_dialog": {"title": "Delete all tasks?", "system": false}}"#),
            ("set_text", #"{"code": "element_not_actionable"}"#),
            ("scroll_to_element", #"{"code": "not_reached"}"#),
            ("audit_accessibility_native", #"{"verdict": "fail", "executionStatus": "succeeded"}"#),
            ("moq.assert_request", #"{"ok": false, "count": 0}"#),
            ("moq.assert_no_rejected_requests", #"{"ok": false, "count": 1}"#),
        ])
    func appFailuresCatch(tool: String, result: String) async throws {
        let summary = try await verdict(ofStep: tool, result: result)
        #expect(summary.results.map(\.verdict) == [.caught])
        #expect(summary.allCaught)
    }

    @Test(
        "A step that failed for a reason outside the app is inconclusive",
        arguments: [
            ("assert_visible", #"{"failure_kind": "assertion_mismatch", "failure_class": "precondition"}"#),
            ("set_posture", #"{"code": "posture_not_controllable", "failure_kind": "device_hub_busy", "failure_class": "precondition"}"#),
            ("tap_element", #"{"failure_kind": "selector_miss", "blocking_dialog": {"title": "Save Password?", "system": true}}"#),
            ("swipe_in_direction", #"{"code": "system_dialog_after_gesture", "failure_kind": "system_dialog_after_gesture"}"#),
            ("assert_visible", #"{"failure_kind": "observation_failed"}"#),
            ("assert_visible", #"{"failure_kind": "assertion_mismatch", "failure_scope": "companion_channel"}"#),
            ("start_session", #"{"code": "startup_failed"}"#),
            ("tap_element", #"{"code": "deadline_exceeded"}"#),
            ("fill_field", #"{"code": "invalid_argument"}"#),
            ("audit_accessibility_native", #"{"verdict": "fail", "executionStatus": "failed"}"#),
            ("device_launch_app", #"{"verified": false}"#),
            ("moq.select_variant", nil),
            ("moq.assert_request", nil),
            ("auth.disable_user", nil),
        ] as [(String, String?)])
    func setupFailuresAreInconclusive(tool: String, result: String?) async throws {
        let summary = try await verdict(ofStep: tool, result: result)
        #expect(summary.results.map(\.verdict) == [.inconclusive])
        #expect(summary.results[0].caughtBy.isEmpty)
        #expect(summary.results[0].checks[0].failure?.step == 4)
        #expect(!summary.allCaught)
        #expect(summary.text.contains("step 4 \(tool)"))
        let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        #expect(!json.contains("notAboutApp"))
    }

    @Test("A failed step under exit 0 or 4 catches nothing", arguments: [0, 4] as [Int32])
    func contradictoryExit(status: Int32) async throws {
        let summary = try await verdict(ofStep: "assert_visible", result: #"{"failure_kind": "assertion_mismatch"}"#, status: status)
        #expect(summary.results.map(\.verdict) == [.inconclusive])
    }

    @Test("An unknown verdict catches nothing and keeps the step it stopped at")
    func unknownVerdict() async throws {
        let folder = directory()
        let flow = try write("ios/flow.amoo.json", in: folder)
        let summary = try await FaultRunner(runner: FaultStubAmoo(catches: [:], undecided: ["a"])).run(
            flows: [flow], faults: ["a"], runtimes: [], outputDirectory: folder.appending(path: "out"))
        #expect(summary.results.map(\.verdict) == [.inconclusive])
        #expect(summary.results[0].checks.map { $0.failure?.step } == [4])
    }

    @Test("No fault runs when every flow fails with no fault")
    func noUsableFlow() async throws {
        let folder = directory()
        let flow = try write("ios/flow.amoo.json", in: folder)
        let amoo = FaultStubAmoo(catches: [flow: [""]])
        let summary = try await FaultRunner(runner: amoo).run(
            flows: [flow], faults: ["a"], runtimes: [], outputDirectory: folder.appending(path: "out"))
        #expect(summary.results.isEmpty)
        #expect(!summary.allCaught)
        #expect(summary.text.contains("No fault was run"))
        #expect(await amoo.calls.count == 1)
    }

    @Test("A custom fault variable is the one set")
    func customVariable() async throws {
        let folder = directory()
        let launch = #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "BUG=${bug}"}}"#
        let flow = try write("ios/flow.amoo.json", steps: launch, in: folder)
        let amoo = FaultStubAmoo(catches: [flow: ["a"]])
        let summary = try await FaultRunner(runner: amoo).run(
            flows: [flow], faults: ["a"], variable: "bug", runtimes: [], outputDirectory: folder.appending(path: "out"))
        #expect(summary.allCaught)
        #expect(await amoo.calls.map { $0.last } == ["bug=", "bug=a"])
    }

    @Test("Flow directory names stay distinct")
    func names() throws {
        let folder = directory()
        let paths = try ["a/x-2.amoo.json", "a/x.amoo.json", "b/a/x.amoo.json", "c/A/X.amoo.json"].map {
            try write($0, in: folder)
        }
        let names = try FaultRunner.check(flows: paths, variable: "app_fault").names
        #expect(names.values.map { $0.lowercased() }.count == Set(names.values.map { $0.lowercased() }).count)
        #expect(names[paths[0]] == "a-x-2")
        #expect(names[paths[1]] == "a-x")
        #expect(names[paths[2]] == "a-x-3")
    }

    @Test("Mistakes are refused before any run")
    func refusals() async throws {
        let folder = directory()
        let ios = try write("ios/a.amoo.json", in: folder)
        let android = try write("android/a.amoo.json", platform: "android", in: folder)
        let unwired = try write(
            "ios/b.amoo.json", steps: #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}"#,
            in: folder)
        let elsewhere = try write(
            "ios/c.amoo.json",
            steps: #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}, {"tool": "fill_field", "arguments": {"id": "f", "value": "${app_fault}"}}"#,
            in: folder)
        let amoo = FaultStubAmoo(catches: [:])
        let runner = FaultRunner(runner: amoo)
        let output = folder.appending(path: "out")
        func option(_ name: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                Issue.record("expected --\(name) to be refused")
            } catch UitaError.invalidOption(let refused, _) {
                #expect(refused == name)
            } catch {
                Issue.record("unexpected \(error)")
            }
        }
        await option("flows") { _ = try await runner.run(flows: [ios, android], faults: ["a"], runtimes: [], outputDirectory: output) }
        await option("flows") { _ = try await runner.run(flows: [unwired], faults: ["a"], runtimes: [], outputDirectory: output) }
        await option("flows") { _ = try await runner.run(flows: [elsewhere], faults: ["a"], runtimes: [], outputDirectory: output) }
        let caller = try write(
            "ios/d.amoo.json", steps: #"{"tool": "call", "arguments": {"flow": "lib/launch.amoo.json"}}"#, in: folder)
        let wired = Flow.Step(tool: "device_launch_app", arguments: ["environment": .string("APP_FAULT=${app_fault}")])
        let bare = Flow.Step(tool: "device_launch_app", arguments: ["app_id": .string("com.example.app")])
        let read = try Flow.load(from: URL(filePath: caller))
        #expect(throws: UitaError.self) { try FaultRunner.check(flows: [caller], variable: "app_fault") }
        _ = try FaultRunner.check(
            flows: [caller], variable: "app_fault", loaded: [caller: read.replacingSteps(with: [wired])])
        #expect(throws: UitaError.self) {
            try FaultRunner.check(
                flows: [caller], variable: "app_fault", loaded: [caller: read.replacingSteps(with: [wired, bare])])
        }
        await option("flows") { _ = try await runner.run(flows: [], faults: ["a"], runtimes: [], outputDirectory: output) }
        await option("runtime-id") {
            _ = try await runner.run(flows: [ios], faults: ["a"], runtimes: ["runtime-c"], outputDirectory: output)
        }
        await option("fault-var") {
            _ = try await runner.run(flows: [ios], faults: ["a"], variable: "x=y", runtimes: [], outputDirectory: output)
        }
        for bad in [[], ["../up"], ["a,b"], [".hidden"]] {
            await option("fault") { _ = try await runner.run(flows: [ios], faults: bad, runtimes: [], outputDirectory: output) }
        }
        #expect(await amoo.calls.isEmpty)
        #expect(try FaultRunner.validated(faults: ["a", "A", "b"]) == ["a", "b"])
    }

    @Test("Every launch must carry the variable in its environment")
    func launches() {
        let wired = Flow.Step(tool: "device_launch_app", arguments: ["environment": .string("K=${v}")])
        let bare = Flow.Step(tool: "device_launch_app", arguments: ["app_id": .string("com.example.app")])
        let session = Flow.Step(tool: "start_session", arguments: wired.arguments)
        #expect(Flow(steps: [session]).launchesWith(variable: "v"))
        #expect(!Flow(steps: [wired, .init(tool: "start_session")]).launchesWith(variable: "v"))
        #expect(Flow(steps: [wired]).launchesWith(variable: "v"))
        #expect(!Flow(steps: [wired, bare]).launchesWith(variable: "v"))
        #expect(!Flow(steps: [wired]).launchesWith(variable: "w"))
        #expect(!Flow(steps: []).launchesWith(variable: "v"))
    }
}
