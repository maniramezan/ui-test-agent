import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// How many runs it takes to see a flake.
public enum RunCount {
    public static let minimum = 10
    public static let maximum = 10_000

    /// Runs needed to see, with 95% confidence, at least one failure of a flow that fails
    /// `failureRate` of the time: n ≥ ln(0.05) / ln(1 − p), and never fewer than ten.
    public static func needed(failureRate: Double) -> Int {
        guard failureRate > 0, failureRate < 1 else {
            return minimum
        }
        let count = (log(0.05) / log1p(-failureRate)).rounded(.up)
        return max(minimum, Int(exactly: count) ?? Int.max)
    }

    /// The failure rate that `runs` straight passes rule out with 95% confidence.
    public static func ruledOutFailureRate(afterPasses runs: Int) -> Double {
        runs > 0 ? 1 - pow(0.05, 1 / Double(runs)) : 1
    }
}

/// One run of the flow.
public struct RunOutcome: Codable, Sendable, Equatable {
    /// Where a failed run stopped.
    public struct Failure: Codable, Sendable, Equatable, Hashable {
        public var step: Int?
        public var name: String?
        public var tool: String?
        /// amoo's classification of the failure, never its message text. For a run amoo ended before
        /// step 1 or a signal ended, its `verdict_reason`; for a failed cleanup, the extension's
        /// `failure_kind`; for one with no failed step otherwise, what is wrong with the report:
        /// `report_missing`, `report_unreadable`, `report_empty` or `report_not_passed`.
        public var kind: String?
        /// Why the run failed; nil when nothing uita knows says so.
        public var reason: FailureReason?

        public init(
            step: Int? = nil, name: String? = nil, tool: String? = nil, kind: String? = nil,
            reason: FailureReason? = nil
        ) {
            self.step = step
            self.name = name
            self.tool = tool
            self.kind = kind
            self.reason = reason
        }

        /// The failure as the text summaries print it.
        var text: String {
            place + (reason.map { " [\($0.rawValue)]" } ?? "")
        }

        private var place: String {
            if reason == .timeout {
                return "stopped at --run-timeout"
            }
            let kindText = kind.map { " (\($0))" } ?? ""
            guard step != nil || tool != nil || name != nil else {
                if reason == .cleanup {
                    return "cleanup after the last step\(kindText)"
                }
                if kind == FlowInvocation.interrupted {
                    return "ended by a signal"
                }
                if let problem = kind.flatMap(ReportProblem.init(rawValue:)) {
                    return problem == .missing && reason == .setup ? "amoo didn't start" : problem.explanation
                }
                return kind == nil ? "no failed step in the report" : "before any step\(kindText)"
            }
            let number = step.map { "step \($0)" } ?? "a step"
            return number + (tool.map { " \($0)" } ?? "") + kindText + (name.map { " \"\($0)\"" } ?? "")
        }
    }

    public var run: Int
    public var runtime: String?
    /// The run exited 0 and its `report.json` says it passed.
    public var passed: Bool
    public var exitStatus: Int32
    public var elapsedMs: Int?
    public var failure: Failure?
    /// From the run's `moq-session.json`, when the flow used a mock session.
    public var requests: Int?
    public var unmatched: Int?
    public var rejected: Int?
    /// From the run's `report.json`: steps where amoo answered a system dialog, and steps that did
    /// not pass with one in front. Nil when the run left no readable report.
    public var dismissedDialog: Int?
    public var blockingDialog: Int?
    public var outputDirectory: String
}

/// Failed runs that stopped at the same step for the same reason.
public struct FailureGroup: Codable, Sendable, Equatable {
    public var failure: RunOutcome.Failure
    public var runs: [Int]
}

/// What `uita repeat` reports.
public struct RepeatSummary: Codable, Sendable, Equatable {
    public var flow: String
    public var runs: Int
    public var passed: Int
    public var wallSeconds: Double
    public var expectSystemDialog: Bool?
    /// Per-run flow time in milliseconds, from amoo's reports.
    public var fastestMs: Int?
    public var medianMs: Int?
    public var slowestMs: Int?
    public var failures: [FailureGroup]
    /// Passing runs whose mock session saw requests no endpoint matched, or refused ones.
    public var runsWithUnmatched: [Int]
    public var runsWithRejected: [Int]
    /// Runs where amoo answered a system dialog, and runs where a step failed with one in front.
    public var runsWithDismissedDialog: [Int]
    public var runsWithBlockingDialog: [Int]
    public var outcomes: [RunOutcome]

    public var passRate: Double {
        runs == 0 ? 0 : Double(passed) / Double(runs)
    }

    init(flow: String, outcomes: [RunOutcome], wallSeconds: Double) {
        self.flow = flow
        self.outcomes = outcomes.sorted { $0.run < $1.run }
        runs = outcomes.count
        passed = outcomes.count { $0.passed }
        self.wallSeconds = wallSeconds
        let times = outcomes.compactMap(\.elapsedMs).sorted()
        fastestMs = times.first
        slowestMs = times.last
        medianMs = times.isEmpty ? nil : times[times.count / 2]
        var groups: [RunOutcome.Failure: [Int]] = [:]
        for outcome in self.outcomes where !outcome.passed {
            groups[outcome.failure ?? RunOutcome.Failure(), default: []].append(outcome.run)
        }
        failures = groups.map { FailureGroup(failure: $0.key, runs: $0.value) }
            .sorted { ($1.runs.count, $0.runs[0]) < ($0.runs.count, $1.runs[0]) }
        runsWithUnmatched = self.outcomes.filter { ($0.unmatched ?? 0) > 0 }.map(\.run)
        runsWithRejected = self.outcomes.filter { ($0.rejected ?? 0) > 0 }.map(\.run)
        runsWithDismissedDialog = self.outcomes.filter { ($0.dismissedDialog ?? 0) > 0 }.map(\.run)
        runsWithBlockingDialog = self.outcomes.filter { ($0.blockingDialog ?? 0) > 0 }.map(\.run)
    }

    /// Why `--expect-system-dialog` fails, or nil when amoo answered a system dialog in at least
    /// one run.
    public var noSystemDialogMessage: String? {
        guard runsWithDismissedDialog.isEmpty else {
            return nil
        }
        var message = "No run answered a system dialog, and --expect-system-dialog needs at least one: passes that"
            + " never met the dialog say nothing about it. Check that the device shows it and that the flow sets"
            + " \"dismiss_system_dialogs\": true."
        let unread = outcomes.count { $0.dismissedDialog == nil }
        if unread > 0 {
            message += " \(unread) of \(runs) runs left no readable report.json."
        }
        if !runsWithBlockingDialog.isEmpty {
            message += " A step failed with one in front in runs \(Self.list(runsWithBlockingDialog))."
        }
        return message
    }

    /// The summary as the lines `uita repeat` prints.
    public var text: String {
        var lines = ["\(passed) of \(runs) runs passed (\(Self.percent(passRate))) in \(Int(wallSeconds.rounded())) s"]
        if let fastestMs, let medianMs, let slowestMs {
            lines.append("Flow time: fastest \(fastestMs) ms, median \(medianMs) ms, slowest \(slowestMs) ms")
        }
        if failures.isEmpty, runs > 0 {
            lines.append(
                "No failures: a failure rate above \(Self.percent(RunCount.ruledOutFailureRate(afterPasses: runs))) is unlikely (95%)."
            )
        }
        for group in failures {
            lines.append("\(group.runs.count)× \(group.failure.text): runs \(Self.list(group.runs))")
        }
        if !runsWithUnmatched.isEmpty {
            lines.append(
                "Unmatched requests reached the mock session in runs \(Self.list(runsWithUnmatched))"
            )
        }
        if !runsWithRejected.isEmpty {
            lines.append(
                "The mock server refused requests in runs \(Self.list(runsWithRejected))")
        }
        if !runsWithDismissedDialog.isEmpty {
            lines.append(
                runsWithDismissedDialog.count == runs
                    ? "A system dialog was answered in all \(runs) runs"
                    : "A system dialog was answered in \(runsWithDismissedDialog.count) of \(runs) runs: runs \(Self.list(runsWithDismissedDialog))"
            )
        }
        if !runsWithBlockingDialog.isEmpty {
            lines.append(
                "A step failed with a system dialog in front in \(runsWithBlockingDialog.count) of \(runs) runs: runs \(Self.list(runsWithBlockingDialog))"
            )
        }
        return lines.joined(separator: "\n")
    }

    private static func list(_ runs: [Int]) -> String {
        runs.map(String.init).joined(separator: ", ")
    }

    private static func percent(_ value: Double) -> String {
        let scaled = (value * 1000).rounded() / 10
        return scaled == scaled.rounded() ? "\(Int(scaled))%" : "\(scaled)%"
    }
}

/// Runs one flow many times with `amoo flow`, spread over the given amoo runtimes, and groups
/// the failures by where and why they stopped.
public struct RepeatRunner: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", RepeatRunner.self)

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    /// - Parameters:
    ///   - runtimes: amoo runtime ids to spread the runs over, one worker each; each run gets its
    ///     runtime's device and port. Empty runs them one after another on whatever
    ///     `extraArguments` select.
    ///   - extraArguments: passed to every `amoo flow` call as they are.
    ///   - expectSystemDialog: refuses, before any run, a flow that never turns on amoo's
    ///     `dismiss_system_dialogs`, since no run of it could answer one.
    ///   - runTimeout: how long each `amoo flow` call may take; zero for no limit.
    /// - Throws: `CancellationError` when cancelled, once every run under way has been stopped.
    public func run(
        flow: String, runs: Int, runtimes: [String], outputDirectory: URL, extraArguments: [String] = [],
        expectSystemDialog: Bool = false, runTimeout: Duration = RunTimeout.standard
    ) async throws -> RepeatSummary {
        let timeout = try RunTimeout.validated(runTimeout)
        guard (1...RunCount.maximum).contains(runs) else {
            throw UitaError.invalidOption(name: "runs", reason: "must be between 1 and \(RunCount.maximum)")
        }
        if expectSystemDialog,
            !(try await AmooFlowCheck(runner: runner, amoo: amoo)
                .load(flowAt: flow, extraArguments: extraArguments).answersSystemDialogs)
        {
            Self.logger.infoPublic("Refused a flow that never answers system dialogs")
            throw UitaError.invalidOption(
                name: "expect-system-dialog",
                reason: "\(flow) never sets \"dismiss_system_dialogs\", so amoo answers no dialog")
        }
        let runtimes = try await Runtime.resolve(runtimes, runner: runner, amoo: amoo)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let started = Date()
        Self.logger.infoPublic("Repeating a flow runs=\(runs) workers=\(max(runtimes.count, 1))")
        let outcomes = await WorkPool.run(Array(1...runs), runtimes: runtimes) { number, runtime in
            await self.once(
                flow: flow, number: number, runtime: runtime, outputDirectory: outputDirectory,
                extraArguments: extraArguments, timeout: timeout)
        }
        try Task.checkCancellation()
        // Every run exiting as `env` does for a command it can't start means amoo never ran; one such
        // run among others (amoo replaced mid-repeat) leaves the summary to tell.
        if outcomes.allSatisfy({ [126, 127].contains($0.exitStatus) }),
            let error = outcomes.first.flatMap({ UitaError.notFound(amoo, status: $0.exitStatus, option: "--amoo") })
        {
            Self.logger.error("amoo didn't start", error: error, context: "feature=repeat")
            throw error
        }
        var summary = RepeatSummary(flow: flow, outcomes: outcomes, wallSeconds: Date().timeIntervalSince(started))
        summary.expectSystemDialog = expectSystemDialog
        Self.logger.infoPublic("Repeated a flow runs=\(summary.runs) passed=\(summary.passed)")
        return summary
    }

    private func once(
        flow: String, number: Int, runtime: Runtime?, outputDirectory: URL, extraArguments: [String],
        timeout: Duration?
    ) async -> RunOutcome {
        let directory = outputDirectory.appending(path: String(format: "run-%03d", number))
        let result = await FlowInvocation(runner: runner, amoo: amoo, timeout: timeout).run(
            flow: flow, runtime: runtime, directory: directory, extraArguments: extraArguments)
        var outcome = RunOutcome(
            run: number, runtime: runtime?.id, passed: result.passed, exitStatus: result.status,
            outputDirectory: directory.path)
        outcome.elapsedMs = result.elapsedMs
        outcome.failure = result.failure
        outcome.requests = result.requests
        outcome.unmatched = result.unmatched
        outcome.rejected = result.rejected
        outcome.dismissedDialog = result.dismissedDialog
        outcome.blockingDialog = result.blockingDialog
        Self.logger.infoPublic(
            "Run \(number) finished passed=\(outcome.passed) dismissed=\(outcome.dismissedDialog.map(String.init) ?? "nil") blocking=\(outcome.blockingDialog.map(String.init) ?? "nil")"
        )
        return outcome
    }
}
