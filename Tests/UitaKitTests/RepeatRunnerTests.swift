import Foundation
import Testing

@testable import UitaKit

/// What `amoo env list --json` lists in tests.
let runtimeListing = #"""
    {"runtimes": [
      {"runtime_id": "runtime-a", "device": "device-a", "port": 22093, "platform": "ios", "state": "running"},
      {"runtime_id": "runtime-b", "device": "device-b", "port": 22094, "platform": "ios", "state": "running"},
      {"runtime_id": "runtime-c", "device": "device-c", "port": 22095, "platform": "android", "state": "running"},
      {"runtime_id": "runtime-d", "device": "device-d", "port": 22096, "platform": "ios", "state": "stale"}
    ]}
    """#

/// Stands in for amoo: writes the report a run would leave, and fails the runs it is told to.
actor StubAmoo: CommandRunner {
    private let failing: [Int: String]
    private let extraSteps: [Int: String]
    private let exitsNonZero: Set<Int>
    private let withoutReport: Set<Int>
    private let garbageReport: Set<Int>
    private let rendezvous: Int
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var calls: [[String]] = []

    /// - Parameters:
    ///   - failing: run number → the failure kind that run stops with at step 3.
    ///   - extraSteps: run number → raw step JSON added to that run's report.
    ///   - exitsNonZero: runs that exit 1 whatever their steps say.
    ///   - withoutReport: runs that leave no `report.json`.
    ///   - garbageReport: runs whose `report.json` isn't JSON.
    ///   - rendezvous: the first runs wait until this many have started, so each worker of a pool
    ///     takes one before any finishes. A stub that answers at once otherwise lets one worker
    ///     take every run.
    init(
        failing: [Int: String] = [:], extraSteps: [Int: String] = [:], exitsNonZero: Set<Int> = [],
        withoutReport: Set<Int> = [], garbageReport: Set<Int> = [], rendezvous: Int = 1
    ) {
        self.failing = failing
        self.extraSteps = extraSteps
        self.exitsNonZero = exitsNonZero
        self.withoutReport = withoutReport
        self.garbageReport = garbageReport
        self.rendezvous = rendezvous
    }

    /// Holds a run until `rendezvous` runs have started, then lets them all go.
    private func meet() async {
        arrived += 1
        if arrived < rendezvous {
            await withCheckedContinuation { waiting.append($0) }
        } else if arrived == rendezvous {
            waiting.forEach { $0.resume() }
            waiting.removeAll()
        }
    }

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        if arguments.prefix(2) == ["env", "list"] {
            return CommandResult(status: 0, output: Data(runtimeListing.utf8))
        }
        calls.append(arguments)
        if arguments.first == "endpoint" {
            let listing = #"{"endpoints": [{"id": "a", "method": "get", "path": "/v1/tasks"}, {"id": "b", "method": "DELETE", "path": "/v1/tasks/{id}"}]}"#
            return CommandResult(status: 0, output: Data(listing.utf8))
        }
        guard let index = arguments.firstIndex(of: "--output-dir") else {
            return CommandResult(status: 2, output: Data())
        }
        await meet()
        let directory = URL(filePath: arguments[index + 1])
        let number = Int(directory.lastPathComponent.dropFirst(4)) ?? 0
        let kind = failing[number]
        let failed = kind.map {
            #", {"number": 3, "name": "Count", "tool": "assert_visible", "status": "failed", "result": {"failure_kind": "\#($0)"}}"#
        } ?? ""
        let extra = extraSteps[number].map { ", " + $0 } ?? ""
        let report = #"{"elapsed_ms": \#(1000 + number), "steps": [{"number": 1, "tool": "device_launch_app", "status": "passed"}\#(extra)\#(failed)]}"#
        if garbageReport.contains(number) {
            try Data("not json".utf8).write(to: directory.appending(path: "report.json"))
        } else if !withoutReport.contains(number) {
            try Data(report.utf8).write(to: directory.appending(path: "report.json"))
        }
        let session = #"{"schema": 1, "requests": 3, "unmatched": \#(number == 2 ? 1 : 0), "rejected": 0}"#
        try Data(session.utf8).write(to: directory.appending(path: "moq-session.json"))
        return CommandResult(status: kind == nil && !exitsNonZero.contains(number) ? 0 : 1, output: Data())
    }
}

/// Report steps carrying amoo's system-dialog fields. The dialogs are fictional.
enum DialogStep {
    static let saveSheet = #"{"title": "Save Password?", "actions": ["Not Now", "Save"], "system": true}"#
    static let answered = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "passed", "result": {"dismissed_dialog": \#(saveSheet)}}"#
    static let blocked = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "failed", "result": {"failure_kind": "selector_miss", "blocking_dialog": \#(saveSheet)}}"#
    static let answeredThenBlocked = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "failed", "result": {"failure_kind": "selector_miss", "dismissed_dialog": \#(saveSheet), "blocking_dialog": \#(saveSheet)}}"#
    static let appAlert = #"{"number": 2, "name": "Delete", "tool": "tap_element", "status": "failed", "result": {"blocking_dialog": {"title": "Delete all tasks?", "actions": ["Cancel", "Delete"], "system": false}}}"#
    static let passingWithDialog = #"{"number": 2, "name": "Front app", "tool": "current_app", "status": "passed", "result": {"blocking_dialog": \#(saveSheet)}}"#
    static let optionalBlocked = #"{"number": 2, "name": "Close tip", "tool": "tap_element", "status": "optional_failed", "result": {"blocking_dialog": \#(saveSheet)}}"#
    static let answeredNoSystemKey = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "passed", "result": {"dismissed_dialog": {"title": "Save Password?"}}}"#
    static let answeredAppAlert = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "passed", "result": {"dismissed_dialog": {"title": "Save Password?", "system": false}}}"#
    static let otherShape = #"{"number": 2, "name": "Sign in", "tool": "tap_element", "status": "failed", "result": {"failure_kind": "selector_miss", "dismissed_dialog": "Save Password?"}}"#
}

@Suite("RepeatRunner")
struct RepeatRunnerTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
    }

    @Test("Run counts: ln(0.05) / ln(1 − p), at least ten")
    func runCount() {
        #expect(RunCount.needed(failureRate: 0.2) == 14)
        #expect(RunCount.needed(failureRate: 0.1) == 29)
        #expect(RunCount.needed(failureRate: 0.5) == 10)
        #expect(RunCount.needed(failureRate: 0) == 10)
        #expect(RunCount.needed(failureRate: 1e-30) > RunCount.maximum)
        #expect(abs(RunCount.ruledOutFailureRate(afterPasses: 14) - 0.193) < 0.001)
    }

    @Test("Every run gets its own output directory and runtime, and the extra arguments")
    func spreadsRuns() async throws {
        let amoo = StubAmoo(rendezvous: 2)
        let output = directory()
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 6, runtimes: ["runtime-a", "runtime-b"], outputDirectory: output,
            extraArguments: ["--var", "moq_port=8095"])
        #expect(summary.runs == 6)
        #expect(summary.passed == 6)
        #expect(summary.failures == [])
        #expect(summary.fastestMs == 1001)
        #expect(summary.slowestMs == 1006)
        let calls = await amoo.calls
        #expect(calls.count == 6)
        #expect(calls.allSatisfy { $0.prefix(2) == ["flow", "flow.amoo.json"] && $0.suffix(2) == ["--var", "moq_port=8095"] })
        let runtimes = calls.compactMap { call in call.firstIndex(of: "--runtime-id").map { call[$0 + 1] } }
        #expect(Set(runtimes) == ["runtime-a", "runtime-b"])
        #expect(calls.allSatisfy { call in
            guard let device = call.firstIndex(of: "--device"), let port = call.firstIndex(of: "--port") else {
                return false
            }
            return [call[device + 1], call[port + 1]] == ["device-a", "22093"]
                || [call[device + 1], call[port + 1]] == ["device-b", "22094"]
        })
        #expect(Set(summary.outcomes.map(\.outputDirectory)).count == 6)
        #expect(summary.runsWithUnmatched == [2])
        #expect(summary.text.contains("6 of 6 runs passed (100%)"))
        #expect(summary.text.contains("Unmatched requests reached the mock session in runs 2"))
    }

    @Test("Failures are grouped by step, tool and failure kind, largest group first")
    func groupsFailures() async throws {
        let amoo = StubAmoo(failing: [1: "assertion_mismatch", 3: "timeout", 4: "assertion_mismatch"])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 5, runtimes: [], outputDirectory: directory())
        #expect(summary.passed == 2)
        #expect(summary.failures == [
            FailureGroup(
                failure: .init(step: 3, name: "Count", tool: "assert_visible", kind: "assertion_mismatch", reason: .assertion),
                runs: [1, 4]),
            FailureGroup(failure: .init(step: 3, name: "Count", tool: "assert_visible", kind: "timeout"), runs: [3]),
        ])
        #expect(summary.text.contains(#"2× step 3 assert_visible (assertion_mismatch) "Count" [assertion]: runs 1, 4"#))
        #expect(await amoo.calls.allSatisfy { !$0.contains("--runtime-id") })
    }

    @Test("Duplicate runtime IDs are refused before any flow starts")
    func duplicateRuntime() async throws {
        let amoo = StubAmoo()
        await #expect(throws: UitaError.invalidOption(name: "runtime-id", reason: "each runtime ID may be given only once")) {
            try await RepeatRunner(runner: amoo).run(
                flow: "flow.amoo.json", runs: 2, runtimes: ["runtime-a", "runtime-a"], outputDirectory: directory())
        }
        #expect(await amoo.calls.isEmpty)
    }

    @Test("A runtime that isn't listed, or isn't running, is refused before any run")
    func unknownRuntime() async {
        for id in ["runtime-x", "runtime-d"] {
            let amoo = StubAmoo()
            await #expect(throws: UitaError.invalidOption(name: "runtime-id", reason: id == "runtime-x" ? "runtime-x is not in amoo env list" : "runtime-d is stale, not running")) {
                try await RepeatRunner(runner: amoo).run(
                    flow: "flow.amoo.json", runs: 2, runtimes: [id], outputDirectory: directory())
            }
            #expect(await amoo.calls.isEmpty)
        }
    }

    @Test("Oversized runs stop before allocating jobs")
    func oversizedRuns() async {
        let amoo = StubAmoo()
        await #expect(throws: UitaError.self) {
            try await RepeatRunner(runner: amoo).run(
                flow: "flow.amoo.json", runs: RunCount.maximum + 1, runtimes: [], outputDirectory: directory())
        }
        #expect(await amoo.calls.isEmpty)
    }

    @Test("Zero runs is refused")
    func zeroRuns() async {
        await #expect(throws: UitaError.self) {
            try await RepeatRunner(runner: StubAmoo()).run(
                flow: "flow.amoo.json", runs: 0, runtimes: [], outputDirectory: directory())
        }
    }

    @Test("Bundle endpoint keys come from moq-author's listing")
    func bundleEndpoints() async throws {
        let keys = try await BundleEndpoints(runner: StubAmoo()).keys(ofBundleAt: "example.moqproj")
        #expect(keys == ["GET /v1/tasks", "DELETE /v1/tasks/{id}"])
    }

    @Test("Runs where amoo answered a system dialog, and runs where a step failed with one in front, are counted")
    func countsDialogs() async throws {
        let amoo = StubAmoo(
            extraSteps: [1: DialogStep.answered, 2: DialogStep.blocked, 3: DialogStep.answeredThenBlocked],
            exitsNonZero: [2, 3])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 4, runtimes: [], outputDirectory: directory())
        #expect(summary.runsWithDismissedDialog == [1, 3])
        #expect(summary.runsWithBlockingDialog == [2, 3])
        #expect(summary.outcomes.map(\.dismissedDialog) == [1, 0, 1, 0])
        #expect(summary.outcomes.map(\.blockingDialog) == [0, 1, 1, 0])
        #expect(summary.text.contains("A system dialog was answered in 2 of 4 runs: runs 1, 3"))
        #expect(summary.text.contains("A step failed with a system dialog in front in 2 of 4 runs: runs 2, 3"))
        #expect(summary.noSystemDialogMessage == nil)

        let all = try await RepeatRunner(runner: StubAmoo(extraSteps: [1: DialogStep.answered, 2: DialogStep.answered, 3: DialogStep.answered])).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: directory())
        #expect(all.text.contains("A system dialog was answered in all 3 runs"))
        #expect(!all.text.contains("failed with a system dialog"))

        let none = try await RepeatRunner(runner: StubAmoo()).run(
            flow: "flow.amoo.json", runs: 2, runtimes: [], outputDirectory: directory())
        #expect(!none.text.contains("system dialog"))
    }

    @Test("A dialog with no system value counts as the system's; one marked system false does not")
    func systemValue() async throws {
        let amoo = StubAmoo(extraSteps: [1: DialogStep.answeredNoSystemKey, 2: DialogStep.answeredAppAlert])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 2, runtimes: [], outputDirectory: directory())
        #expect(summary.runsWithDismissedDialog == [1])
    }

    @Test("The app's own alert, or a dialog named on a step that passed, is not a blocking system dialog; one on an optional step is")
    func blockingNeedsASystemDialogOnAStepThatDidNotPass() async throws {
        let amoo = StubAmoo(
            extraSteps: [1: DialogStep.appAlert, 2: DialogStep.passingWithDialog, 3: DialogStep.optionalBlocked],
            exitsNonZero: [1])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: directory())
        #expect(summary.runsWithBlockingDialog == [3])
        #expect(summary.outcomes[2].passed)
        #expect(summary.runsWithDismissedDialog == [])
    }

    @Test("A run with no report, or an unreadable one, counts in neither list")
    func unreadableReports() async throws {
        let amoo = StubAmoo(withoutReport: [1], garbageReport: [2])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: directory())
        #expect(summary.outcomes.map(\.dismissedDialog) == [nil, nil, 0])
        #expect(summary.outcomes.map(\.blockingDialog) == [nil, nil, 0])
        #expect(summary.runsWithDismissedDialog == [])
        #expect(summary.runsWithBlockingDialog == [])
        #expect(summary.noSystemDialogMessage?.contains("2 of 3 runs left no readable report.json") == true)
    }

    /// Exits with one status and leaves one report, or none, whatever it is asked to run.
    private struct FixedAmoo: CommandRunner {
        var status: Int32 = 0
        let report: String?

        func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
            if let report, let index = arguments.firstIndex(of: "--output-dir") {
                try Data(report.utf8).write(to: URL(filePath: arguments[index + 1]).appending(path: "report.json"))
            }
            return CommandResult(status: status, output: Data())
        }
    }

    private func runOnce(_ report: String?, status: Int32 = 0) async throws -> RepeatSummary {
        let output = directory()
        defer { try? FileManager.default.removeItem(at: output) }
        return try await RepeatRunner(runner: FixedAmoo(status: status, report: report)).run(
            flow: "flow.amoo.json", runs: 1, runtimes: [], outputDirectory: output)
    }

    private static let passedStep = #"{"number": 1, "tool": "device_launch_app", "status": "passed"}"#

    @Test("A command that exits 0 and writes no report passes nothing", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/true")))
    func commandThatIsNotAmoo() async throws {
        let output = directory()
        defer { try? FileManager.default.removeItem(at: output) }
        let summary = try await RepeatRunner(amoo: "/usr/bin/true").run(
            flow: "flow.amoo.json", runs: 2, runtimes: [], outputDirectory: output)
        #expect(summary.passed == 0)
        #expect(summary.outcomes.map(\.exitStatus) == [0, 0])
        #expect(summary.failures == [FailureGroup(failure: .init(kind: "report_missing", reason: .missingEvidence), runs: [1, 2])])
        #expect(summary.text.contains("2× amoo left no report.json [missing_evidence]: runs 1, 2"))
    }

    @Test(
        "Exit 0 without a passing report is not a pass, and the outcome says why",
        arguments: [
            (nil, "report_missing"),
            ("", "report_unreadable"),
            (#"{"elapsed_ms": 900, "steps": [{"number": 1, "tool": "tap_el"#, "report_unreadable"),
            ("{}", "report_empty"),
            (#"{"steps": []}"#, "report_empty"),
            (#"{"verdict": "pass", "steps": []}"#, "report_empty"),
            (#"{"verdict": "fail", "steps": [\#(passedStep)]}"#, "report_not_passed"),
            (#"{"verdict": "passed", "steps": [\#(passedStep)]}"#, "report_not_passed"),
            (#"{"stopped": true, "steps": [\#(passedStep)]}"#, "report_not_passed"),
            (#"{"steps": [{"number": 1, "tool": "tap_element"}]}"#, "report_not_passed"),
        ] as [(String?, String)])
    func zeroExitWithoutAPassingReport(report: String?, kind: String) async throws {
        let summary = try await runOnce(report)
        #expect(summary.passed == 0)
        #expect(summary.outcomes[0].exitStatus == 0)
        #expect(summary.outcomes[0].failure == .init(kind: kind, reason: .missingEvidence))
        #expect(summary.text.contains(" [missing_evidence]: runs 1"))
    }

    @Test("Exit 0 with a failed or unknown step is not a pass and names the step", arguments: ["failed", "unknown"])
    func zeroExitWithAStepThatDidNotPass(status: String) async throws {
        let summary = try await runOnce(#"{"steps": [\#(Self.passedStep), {"number": 2, "tool": "assert_visible", "status": "\#(status)"}]}"#)
        #expect(summary.passed == 0)
        #expect(summary.outcomes[0].failure == .init(step: 2, tool: "assert_visible", reason: .missingEvidence))
    }

    @Test("A nonzero exit is not a pass whatever the report says")
    func nonzeroExitWithAPassingReport() async throws {
        for report in [#"{"verdict": "pass", "steps": [\#(Self.passedStep)]}"#, #"{"steps": [\#(Self.passedStep)]}"#] {
            let summary = try await runOnce(report, status: 1)
            #expect(summary.passed == 0)
            #expect(summary.outcomes[0].exitStatus == 1)
        }
    }

    @Test("An optional failure passes, with a verdict and without one, and so does a result that isn't an object")
    func optionalFailurePasses() async throws {
        let optional = #"{"number": 2, "tool": "tap_element", "status": "optional_failed", "result": {"failure_kind": "selector_miss"}}"#
        let odd = #"{"number": 3, "tool": "other.step", "status": "passed", "result": "text"}"#
        for verdict in ["", #""verdict": "pass", "#] {
            let summary = try await runOnce(#"{\#(verdict)"steps": [\#(Self.passedStep), \#(optional), \#(odd)]}"#)
            #expect(summary.passed == 1)
            #expect(summary.outcomes[0].failure == nil)
        }
    }

    @Test("A dialog field of another shape is not counted and keeps the rest of the report")
    func otherShape() async throws {
        let amoo = StubAmoo(extraSteps: [1: DialogStep.otherShape], exitsNonZero: [1])
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 1, runtimes: [], outputDirectory: directory())
        #expect(summary.outcomes[0].dismissedDialog == 0)
        #expect(summary.outcomes[0].elapsedMs == 1001)
        #expect(summary.failures == [
            FailureGroup(failure: .init(step: 2, name: "Sign in", tool: "tap_element", kind: "selector_miss", reason: .assertion), runs: [1])
        ])
    }

    @Test("--expect-system-dialog has nothing to say when a run answered a dialog, and a message when none did")
    func noSystemDialogMessage() async throws {
        let answered = try await RepeatRunner(runner: StubAmoo(extraSteps: [2: DialogStep.answered])).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: directory())
        #expect(answered.noSystemDialogMessage == nil)

        let none = try await RepeatRunner(runner: StubAmoo(extraSteps: [3: DialogStep.blocked], exitsNonZero: [3])).run(
            flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: directory())
        let message = try #require(none.noSystemDialogMessage)
        #expect(message.hasPrefix("No run answered a system dialog"))
        #expect(message.contains("A step failed with one in front in runs 3."))
        #expect(!message.contains("readable"))

        let allPassed = try await RepeatRunner(runner: StubAmoo()).run(
            flow: "flow.amoo.json", runs: 2, runtimes: [], outputDirectory: directory())
        #expect(allPassed.passed == 2)
        #expect(allPassed.noSystemDialogMessage != nil)
    }

    @Test("--expect-system-dialog refuses a flow that never sets dismiss_system_dialogs, before any run")
    func refusesFlowWithoutDismissal() async throws {
        let folder = directory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ name: String, _ flow: String) throws -> String {
            let url = folder.appending(path: name)
            try Data(flow.utf8).write(to: url)
            return url.path
        }
        let launch = #"{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}"#
        let without = try write("without.amoo.json", #"{"platform": "ios", "steps": [\#(launch)]}"#)
        let amoo = StubAmoo()
        await #expect(throws: UitaError.invalidOption(
            name: "expect-system-dialog",
            reason: "\(without) never sets \"dismiss_system_dialogs\", so amoo answers no dialog")
        ) {
            try await RepeatRunner(runner: amoo).run(
                flow: without, runs: 2, runtimes: [], outputDirectory: directory(), expectSystemDialog: true)
        }
        #expect(await amoo.calls.isEmpty)

        let atTop = try write("top.amoo.json", #"{"platform": "ios", "dismiss_system_dialogs": true, "steps": [\#(launch)]}"#)
        let onStep = try write(
            "step.amoo.json",
            #"{"platform": "ios", "steps": [{"tool": "tap_element", "arguments": {"id": "sign-in", "dismiss_system_dialogs": "${answer}"}}]}"#)
        for flow in [atTop, onStep] {
            let summary = try await RepeatRunner(runner: StubAmoo()).run(
                flow: flow, runs: 1, runtimes: [], outputDirectory: directory(), expectSystemDialog: true)
            #expect(summary.runs == 1)
            #expect(summary.expectSystemDialog == true)
        }
        let disabled = try write(
            "off.amoo.json",
            #"{"platform": "ios", "dismiss_system_dialogs": false, "vars": {"retries": 3, "strict": true}, "steps": [\#(launch)]}"#)
        await #expect(throws: UitaError.invalidOption(
            name: "expect-system-dialog",
            reason: "\(disabled) never sets \"dismiss_system_dialogs\", so amoo answers no dialog")
        ) {
            try await RepeatRunner(runner: StubAmoo()).run(
                flow: disabled, runs: 1, runtimes: [], outputDirectory: directory(), expectSystemDialog: true)
        }

        let missing = StubAmoo()
        await #expect(throws: UitaError.self) {
            try await RepeatRunner(runner: missing).run(
                flow: folder.appending(path: "missing.amoo.json").path, runs: 1, runtimes: [],
                outputDirectory: directory(), expectSystemDialog: true)
        }
        #expect(await missing.calls.isEmpty)
    }

    @Test("Numbers and booleans in vars are read as the text they stand for")
    func scalarVars() throws {
        let flow = try JSONDecoder().decode(
            Flow.self,
            from: Data(#"{"vars": {"name": "a", "retries": 3, "ratio": 0.5, "strict": true, "list": [1]}, "steps": []}"#.utf8))
        #expect(flow.vars == ["name": "a", "retries": "3", "ratio": "0.5", "strict": "true"])
    }
}
