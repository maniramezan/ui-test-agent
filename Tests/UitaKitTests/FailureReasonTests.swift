import ExtensionKit
import Foundation
import Testing

@testable import UitaKit

/// One `amoo flow` call that exits with a status and leaves a report, or can't be started at all.
private struct OneRunAmoo: CommandRunner {
    struct NotStarted: Error {}

    var status: Int32?
    var report: String?

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        guard let status else {
            throw NotStarted()
        }
        if let report, let index = arguments.firstIndex(of: "--output-dir") {
            try Data(report.utf8).write(to: URL(filePath: arguments[index + 1]).appending(path: "report.json"))
        }
        return CommandResult(status: status, output: Data())
    }
}

@Suite("Failure reasons")
struct FailureReasonTests {
    private func failure(
        _ report: String?, status: Int32? = 1, amoo: String = "amoo", leftover: String? = nil
    ) async throws -> RunOutcome.Failure? {
        let directory = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        if let leftover {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(leftover.utf8).write(to: directory.appending(path: "report.json"))
        }
        let result = await FlowInvocation(runner: OneRunAmoo(status: status, report: report), amoo: amoo, timeout: nil).run(
            flow: "flow.amoo.json", runtime: nil, directory: directory, extraArguments: [])
        #expect(!result.passed)
        return result.failure
    }

    private func reason(ofStep tool: String, result: String, stepStatus: String = "failed", status: Int32 = 1) async throws -> FailureReason? {
        let step = #"{"number": 2, "tool": "\#(tool)", "status": "\#(stepStatus)", "result": \#(result)}"#
        let failure = try #require(try await failure(#"{"steps": [\#(step)]}"#, status: status))
        #expect(failure.step == 2)
        return failure.reason
    }

    @Test("The reasons and the extensions' kinds are closed lists, spelled as they are reported")
    func names() {
        #expect(FailureReason.allCases.map(\.rawValue) == [
            "setup", "missing_evidence", "unsupported_capability", "assertion", "timeout", "cleanup",
        ])
        #expect(Dictionary(uniqueKeysWithValues: ExtensionFailureKind.allCases.map { ($0.rawValue, $0.reason) }) == [
            "missing_capability": .unsupportedCapability, "capture_off": .missingEvidence, "usage_error": .setup,
            "environment_error": .setup, "tool_error": .setup, "request_check_failed": .assertion,
            "request_check_undecided": .missingEvidence,
        ])
    }

    @Test("amoo that didn't start is setup, and an earlier run's report in the directory isn't read")
    func notStarted() async throws {
        let expected = RunOutcome.Failure(kind: "report_missing", reason: .setup)
        let old = #"{"steps": [{"number": 1, "tool": "assert_visible", "status": "failed", "result": {"failure_kind": "assertion_mismatch"}}]}"#
        #expect(try await failure(nil, status: nil, leftover: old) == expected)
        #expect(try await failure(nil, status: 127, amoo: "/nonexistent/amoo") == expected)
        #expect(expected.text == "amoo didn't start [setup]")
    }

    @Test("No readable report is missing evidence whatever the exit status", arguments: [0, 1, 4, 137] as [Int32])
    func noReport(status: Int32) async throws {
        #expect(try await failure(nil, status: status) == .init(kind: "report_missing", reason: .missingEvidence))
        #expect(try await failure("not json", status: status) == .init(kind: "report_unreadable", reason: .missingEvidence))
    }

    @Test("A run amoo ended before step 1 is setup, with amoo's verdict_reason as its kind",
        arguments: ["flow_refused", "flow_error", "extension_not_started"])
    func endedBeforeStepOne(kind: String) async throws {
        let report = #"{"verdict": "fail", "verdict_reason": "\#(kind)", "steps": []}"#
        for status: Int32 in [1, 64] {
            let failure = try #require(try await failure(report, status: status))
            #expect(failure == .init(kind: kind, reason: .setup))
            #expect(failure.text == "before any step (\(kind)) [setup]")
        }
        #expect(try await failure(report, status: 0) == .init(kind: "report_empty", reason: .missingEvidence))
    }

    @Test("A report with no step and no known verdict_reason has a kind and no reason")
    func emptyReport() async throws {
        #expect(try await failure(#"{"steps": []}"#) == .init(kind: "report_empty"))
        #expect(try await failure(#"{"steps": [], "verdict_reason": "something_new"}"#) == .init(kind: "report_empty"))
    }

    @Test("A verdict_reason of a run whose steps ran classifies nothing")
    func verdictReasonAfterSteps() async throws {
        let steps = #"[{"number": 1, "tool": "tap_element", "status": "passed"}]"#
        #expect(try await failure(#"{"verdict": "fail", "verdict_reason": "flow_error", "steps": \#(steps)}"#) == nil)
        #expect(try await failure(#"{"verdict": "unknown", "steps": \#(steps)}"#, status: 4) == .init(reason: .missingEvidence))
    }

    @Test("A run a signal ended is missing evidence, unless a step had already failed", arguments: [130, 143] as [Int32])
    func interrupted(status: Int32) async throws {
        func report(_ steps: String, verdict: String = "unknown", reason: String = "interrupted") -> String {
            #"{"verdict": "\#(verdict)", "verdict_reason": "\#(reason)", "message": "Interrupted by SIGTERM.", "stopped": true, "steps": [\#(steps)]}"#
        }
        let passed = #"{"number": 1, "tool": "tap_element", "status": "passed"}"#
        let ended = RunOutcome.Failure(kind: "interrupted", reason: .missingEvidence)
        #expect(ended.text == "ended by a signal [missing_evidence]")
        #expect(try await failure(report(""), status: status) == ended)
        #expect(try await failure(report(passed), status: status) == ended)
        let inFlight = #"{"number": 2, "tool": "wait_for", "status": "unknown", "result": {"failure_kind": "interrupted"}}"#
        #expect(
            try await failure(report("\(passed), \(inFlight)"), status: status)
                == .init(step: 2, tool: "wait_for", kind: "interrupted", reason: .missingEvidence))
        let missed = #"{"number": 2, "tool": "tap_element", "status": "failed", "result": {"failure_kind": "selector_miss"}}"#
        #expect(
            try await failure(report(missed, verdict: "fail", reason: "selector_miss"), status: status)
                == .init(step: 2, tool: "tap_element", kind: "selector_miss", reason: .assertion))
    }

    @Test("A failed cleanup is the reason only when nothing else says why the run didn't pass")
    func cleanup() async throws {
        let released = #"{"extension": "moq", "ok": true, "message": "Released"}"#
        let warned = #"{"extension": "moq", "ok": false, "message": "No request reached it"}"#
        let failed = #"{"extension": "auth", "ok": false, "message": "Not restored", "failure_kind": "environment_error"}"#
        func report(_ step: String, teardown: String, verdict: String = "pass") -> String {
            #"{"verdict": "\#(verdict)", "steps": [\#(step)], "teardown": [\#(teardown)]}"#
        }
        let passed = #"{"number": 1, "tool": "tap_element", "status": "passed"}"#
        let expected = RunOutcome.Failure(kind: "environment_error", reason: .cleanup)
        #expect(expected.text == "cleanup after the last step (environment_error) [cleanup]")
        #expect(try await failure(report(passed, teardown: "\(released), \(warned), \(failed)"), status: 143) == expected)
        #expect(try await failure(report(passed, teardown: failed), status: 130) == expected)

        let undecided = report(passed, teardown: failed, verdict: "unknown")
        #expect(try await failure(undecided, status: 4) == .init(reason: .missingEvidence))
        for (kind, reason) in [("selector_miss", FailureReason.assertion), ("something_new", nil)] {
            let step = #"{"number": 1, "tool": "tap_element", "status": "failed", "result": {"failure_kind": "\#(kind)"}}"#
            #expect(
                try await failure(report(step, teardown: failed, verdict: "fail"))
                    == .init(step: 1, tool: "tap_element", kind: kind, reason: reason))
        }
        let notStarted = #"{"verdict": "fail", "verdict_reason": "extension_not_started", "steps": [], "teardown": [\#(failed)]}"#
        #expect(try await failure(notStarted) == .init(kind: "extension_not_started", reason: .setup))
    }

    @Test("A signal after the last step is an interruption when no cleanup failed", arguments: [130, 143] as [Int32])
    func interruptedAfterLastStep(status: Int32) async throws {
        let ended = RunOutcome.Failure(kind: "interrupted", reason: .missingEvidence)
        let steps = #"[{"number": 1, "tool": "tap_element", "status": "passed"}]"#
        #expect(try await failure(#"{"verdict": "pass", "steps": \#(steps)}"#, status: status) == ended)
        let warned = #"[{"extension": "moq", "ok": false, "message": "No request reached it"}]"#
        #expect(
            try await failure(#"{"verdict": "pass", "steps": \#(steps), "teardown": \#(warned)}"#, status: status) == ended)
    }

    @Test("A run that failed for something else after its steps isn't blamed on a failed cleanup")
    func failedRecording() async throws {
        let report = #"{"verdict": "fail", "steps": [{"number": 1, "tool": "tap_element", "status": "passed"}], "teardown": [{"extension": "auth", "ok": false, "message": "Not restored", "failure_kind": "environment_error"}]}"#
        #expect(try await failure(report, status: 1) == nil)
        #expect(try await failure(report, status: 143) == .init(kind: "interrupted", reason: .missingEvidence))
    }

    @Test("A failed cleanup doesn't fail a run that passed")
    func cleanupAfterPass() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = #"{"verdict": "pass", "steps": [{"number": 1, "tool": "tap_element", "status": "passed"}], "teardown": [{"extension": "auth", "ok": false, "message": "Not restored", "failure_kind": "environment_error"}]}"#
        let result = await FlowInvocation(runner: OneRunAmoo(status: 0, report: report), amoo: "amoo", timeout: nil).run(
            flow: "flow.amoo.json", runtime: nil, directory: directory, extraArguments: [])
        #expect(result.passed)
        #expect(result.failure == nil)
    }

    @Test("Exit 0, exit 4 and an unknown step are missing evidence, whatever the step says")
    func undecided() async throws {
        let mismatch = #"{"failure_kind": "assertion_mismatch"}"#
        #expect(try await reason(ofStep: "assert_visible", result: mismatch) == .assertion)
        #expect(try await reason(ofStep: "assert_visible", result: mismatch, status: 0) == .missingEvidence)
        #expect(try await reason(ofStep: "assert_visible", result: mismatch, status: 4) == .missingEvidence)
        #expect(try await reason(ofStep: "assert_visible", result: mismatch, stepStatus: "unknown") == .missingEvidence)
    }

    @Test(
        "A failed step's reason comes from amoo's and the extensions' closed fields, setup first",
        arguments: [
            ("assert_visible", #"{"failure_kind": "assertion_mismatch", "failure_class": "precondition"}"#, .setup),
            ("tap_element", #"{"failure_kind": "selector_miss", "blocking_dialog": {"system": true}}"#, .setup),
            ("tap_element", #"{"failure_kind": "selector_miss", "blocking_dialog": {"system": false}}"#, .assertion),
            ("assert_visible", #"{"failure_kind": "assertion_mismatch", "failure_scope": "companion_channel"}"#, .setup),
            ("set_text", #"{"code": "element_not_actionable"}"#, .assertion),
            ("fill_field", #"{"code": "invalid_argument"}"#, nil),
            ("assert_visible", #"{"failure_kind": "observation_failed"}"#, nil),
            ("audit_accessibility_native", #"{"verdict": "fail"}"#, .assertion),
            ("audit_accessibility_native", #"{"verdict": "fail", "executionStatus": "failed"}"#, nil),
            ("moq.assert_request", #"{"ok": false}"#, .assertion),
            ("moq.assert_request", #"{"ok": false, "failure_kind": "request_check_failed"}"#, .assertion),
            ("moq.assert_request", #"{"ok": false, "failure_kind": "request_check_undecided"}"#, .missingEvidence),
            ("moq.assert_request", #"{"failure_kind": "capture_off"}"#, .missingEvidence),
            ("moq.select_variant", #"{"failure_kind": "missing_capability"}"#, .unsupportedCapability),
            ("moq.select_variant", #"{"failure_kind": "usage_error"}"#, .setup),
            ("auth.disable_user", #"{"failure_kind": "missing_capability"}"#, .unsupportedCapability),
            ("auth.disable_user", #"{"failure_kind": "environment_error"}"#, .setup),
            ("auth.disable_user", #"{"failure_kind": "tool_error"}"#, .setup),
            ("other.step", #"{"failure_kind": "request_check_failed"}"#, nil),
            ("moq.assert_request", #"{"ok": false, "failure_kind": "something_new"}"#, nil),
        ] as [(String, String, FailureReason?)])
    func steps(tool: String, result: String, expected: FailureReason?) async throws {
        #expect(try await reason(ofStep: tool, result: result) == expected)
    }

    @Test("The JSON names the reason in snake_case and leaves it out when there is none")
    func json() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func encoded(_ failure: RunOutcome.Failure) throws -> String {
            String(decoding: try encoder.encode(failure), as: UTF8.self)
        }
        #expect(try encoded(.init(kind: "report_missing", reason: .missingEvidence)) == #"{"kind":"report_missing","reason":"missing_evidence"}"#)
        #expect(try encoded(.init(step: 2)) == #"{"step":2}"#)
    }

    @Test("Failures at one step with different reasons are different groups, and the text tells them apart")
    func groups() {
        func outcome(_ run: Int, _ reason: FailureReason?) -> RunOutcome {
            var outcome = RunOutcome(run: run, passed: false, exitStatus: 1, outputDirectory: "/out")
            outcome.failure = .init(step: 2, tool: "tap_element", kind: "selector_miss", reason: reason)
            return outcome
        }
        let summary = RepeatSummary(
            flow: "flow", outcomes: [outcome(1, .assertion), outcome(2, .setup), outcome(3, .assertion)], wallSeconds: 1)
        #expect(summary.failures.map(\.runs) == [[1, 3], [2]])
        #expect(summary.text.contains("2× step 2 tap_element (selector_miss) [assertion]: runs 1, 3"))
        #expect(summary.text.contains("1× step 2 tap_element (selector_miss) [setup]: runs 2"))
    }
}
