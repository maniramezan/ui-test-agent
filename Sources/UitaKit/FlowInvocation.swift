import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// How long one `amoo flow` call may take.
public enum RunTimeout {
    public static let standard = Duration.seconds(600)
    /// What a run stopped at its deadline reports as its exit status, as `timeout(1)` does.
    static let exitStatus: Int32 = 124
    /// About 31 years: a longer sleep overflows the clock.
    private static let longest = Duration.seconds(1_000_000_000)

    /// - Returns: nil for zero, which means no deadline.
    static func validated(_ timeout: Duration) throws -> Duration? {
        guard timeout >= .zero else {
            throw UitaError.invalidOption(name: "run-timeout", reason: "must be 0 (no limit) or more seconds")
        }
        return timeout == .zero ? nil : min(timeout, longest)
    }
}

/// What one `amoo flow` call left in its output directory.
struct FlowRunResult: Sendable, Equatable {
    var status: Int32
    var elapsedMs: Int?
    var failure: RunOutcome.Failure?
    var requests: Int?
    var unmatched: Int?
    var rejected: Int?
    var dismissedDialog: Int?
    var blockingDialog: Int?
    /// Whether `report.json` itself says the run passed. An exit status alone proves nothing: a
    /// command that isn't amoo, or a report that never got written, can exit 0 too.
    var reportPassed = false

    var passed: Bool {
        status == 0 && reportPassed
    }
}

/// What is wrong with the report of a run that did not pass, when no step and no `verdict_reason`
/// explains it; the outcome's `failure.kind`.
enum ReportProblem: String, CaseIterable {
    case missing = "report_missing"
    case unreadable = "report_unreadable"
    case empty = "report_empty"
    case notPassed = "report_not_passed"

    var explanation: String {
        switch self {
        case .missing: "amoo left no report.json"
        case .unreadable: "report.json can't be read"
        case .empty: "report.json lists no step"
        case .notPassed: "exit 0, but report.json doesn't say the run passed"
        }
    }
}

/// Runs a flow once with `amoo flow` and reads amoo's report and the bridge's session record.
struct FlowInvocation: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", FlowInvocation.self)

    let runner: any CommandRunner
    let amoo: String
    /// Nil lets a run take as long as it takes.
    let timeout: Duration?

    /// - Parameter extraArguments: go after uita's own arguments, as they are.
    func run(flow: String, runtime: Runtime?, directory: URL, extraArguments: [String]) async -> FlowRunResult {
        var arguments = ["flow", flow, "--output-dir", directory.path]
        if let runtime {
            arguments += ["--device", runtime.device, "--port", String(runtime.port), "--runtime-id", runtime.id]
        }
        arguments += extraArguments
        var result = FlowRunResult(status: -1)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for leftover in ["report.json", "moq-session.json"] {
                let url = directory.appending(path: leftover)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
            guard let status = try await status(of: arguments, log: directory.appending(path: "amoo.log")) else {
                Self.logger.infoPublic("A run was stopped at its deadline")
                // A report amoo wrote while it was being stopped says nothing about the app.
                result.status = RunTimeout.exitStatus
                result.failure = .init(reason: .timeout)
                return result
            }
            result.status = status
        } catch {
            Self.logger.error("A flow run could not start", error: error, context: "directory=\(directory.lastPathComponent)")
            // Whatever an earlier run left in the directory says nothing about this one.
            result.failure = .init(kind: ReportProblem.missing.rawValue, reason: .setup)
            return result
        }
        let reportURL = directory.appending(path: "report.json")
        let report = Self.read(Report.self, at: reportURL)
        if let report {
            result.reportPassed = report.passed
            result.elapsedMs = report.elapsedMs
            result.dismissedDialog = report.steps.map { $0.count { $0.result?.dismissedDialog?.isSystem == true } }
            result.blockingDialog = report.steps.map { steps in
                steps.count { step in
                    ["failed", "optional_failed"].contains(step.status) && step.result?.blockingDialog?.isSystem == true
                }
            }
        }
        if !result.passed {
            if let report {
                result.failure = Self.failure(in: report, status: result.status)
            } else {
                let notStarted = UitaError.notFound(amoo, status: result.status, option: "--amoo") != nil
                let problem: ReportProblem =
                    FileManager.default.fileExists(atPath: reportURL.path) ? .unreadable : .missing
                result.failure = .init(kind: problem.rawValue, reason: notStarted ? .setup : .missingEvidence)
            }
            Self.logger.infoPublic(
                "A run did not pass status=\(result.status) reason=\(result.failure?.reason?.rawValue ?? "none")")
        }
        if let session = Self.read(SessionRecord.self, at: directory.appending(path: "moq-session.json")) {
            result.requests = session.requests
            result.unmatched = session.unmatched
            result.rejected = session.rejected
        }
        return result
    }

    private enum Finish {
        case exited(Result<Int32, any Error>)
        case deadline
        case cancelled
    }

    /// Runs amoo against the deadline.
    /// - Returns: amoo's exit status, or nil when the deadline came first; amoo has ended by then too.
    private func status(of arguments: [String], log: URL) async throws -> Int32? {
        guard let timeout else {
            return try await runner.run(amoo, arguments, output: log).status
        }
        return try await withThrowingTaskGroup(of: Finish.self) { group in
            group.addTask {
                do {
                    return .exited(.success(try await runner.run(amoo, arguments, output: log).status))
                } catch {
                    return .exited(.failure(error))
                }
            }
            group.addTask {
                do {
                    // Time the computer spends asleep doesn't count: amoo makes no progress then.
                    try await Task.sleep(for: timeout, clock: .suspending)
                    return .deadline
                } catch {
                    return .cancelled
                }
            }
            defer { group.cancelAll() }
            while let finish = try await group.next() {
                switch finish {
                case .exited(let status): return try status.get()
                case .deadline: return nil
                case .cancelled: continue
                }
            }
            throw CancellationError()
        }
    }

    /// The `verdict_reason`s amoo gives a run it ended before step 1.
    static let refusals: Set = ["flow_refused", "flow_error", "extension_not_started"]

    /// amoo's `verdict_reason`, and the `failure_kind` of the step in flight, when a signal ended a run it
    /// couldn't decide; also uita's kind for a run a signal ended after its last step.
    static let interrupted = "interrupted"
    /// What amoo exits with when SIGINT or SIGTERM ended the run, whatever its verdict.
    private static let signalStatuses: Set<Int32> = [130, 143]

    /// Where and why a run that did not pass stopped, or nil when its report names no failed step and
    /// neither the report nor the exit status says more.
    private static func failure(in report: Report, status: Int32) -> RunOutcome.Failure? {
        // Exit 4 is amoo's "unknown" verdict, and exit 0 contradicts a failure: neither proves anything.
        let undecided = [0, 4].contains(status)
        let steps = report.steps ?? []
        // A run amoo can't decide marks its step "unknown" and has no failed one.
        if let failed = steps.first(where: { $0.status == "failed" }) ?? steps.first(where: { $0.status == "unknown" }) {
            return .init(
                step: failed.number, name: failed.name, tool: failed.tool, kind: failed.result?.failureKind,
                reason: undecided || failed.status == "unknown" ? .missingEvidence : failed.failureReason)
        }
        if report.verdictReason == interrupted {
            return .init(kind: interrupted, reason: .missingEvidence)
        }
        if steps.isEmpty {
            if !undecided, let refusal = report.verdictReason, refusals.contains(refusal) {
                return .init(kind: refusal, reason: .setup)
            }
            return .init(kind: ReportProblem.empty.rawValue, reason: undecided ? .missingEvidence : nil)
        }
        if signalStatuses.contains(status) {
            // The signal came after the last step. A `fail` verdict has another cause, such as a recording
            // that didn't save, so a failed cleanup doesn't explain it.
            if report.verdict != "fail", let kind = report.failedCleanup {
                return .init(kind: kind, reason: .cleanup)
            }
            return .init(kind: interrupted, reason: .missingEvidence)
        }
        guard undecided else {
            return nil
        }
        return .init(kind: status == 0 ? ReportProblem.notPassed.rawValue : nil, reason: .missingEvidence)
    }

    private static func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// The parts of amoo's `report.json` uita reads.
    private struct Report: Decodable {
        struct Step: Decodable {
            struct Result: Decodable {
                /// A system dialog amoo answered or found in front. uita reads only whether it is
                /// one of the system's own; its title and buttons stay in the report.
                struct Dialog: Decodable {
                    let system: Bool?

                    var isSystem: Bool {
                        system != false
                    }
                }

                let failureKind: String?
                let failureClass: String?
                let failureScope: String?
                let code: String?
                /// An audit's or accessibility check's own judgement, and whether it could run.
                let verdict: String?
                let executionStatus: String?
                /// moqserver's answer to a request check.
                let ok: Bool?
                let dismissedDialog: Dialog?
                let blockingDialog: Dialog?

                enum CodingKeys: String, CodingKey {
                    case failureKind = "failure_kind"
                    case failureClass = "failure_class"
                    case failureScope = "failure_scope"
                    case code
                    case verdict
                    case executionStatus
                    case ok
                    case dismissedDialog = "dismissed_dialog"
                    case blockingDialog = "blocking_dialog"
                }

                /// A field of another shape counts as none instead of making the whole report
                /// unreadable: an extension's result can hold anything.
                init(from decoder: any Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    failureKind = try? container.decodeIfPresent(String.self, forKey: .failureKind)
                    failureClass = try? container.decodeIfPresent(String.self, forKey: .failureClass)
                    failureScope = try? container.decodeIfPresent(String.self, forKey: .failureScope)
                    code = try? container.decodeIfPresent(String.self, forKey: .code)
                    verdict = try? container.decodeIfPresent(String.self, forKey: .verdict)
                    executionStatus = try? container.decodeIfPresent(String.self, forKey: .executionStatus)
                    ok = try? container.decodeIfPresent(Bool.self, forKey: .ok)
                    dismissedDialog = try? container.decodeIfPresent(Dialog.self, forKey: .dismissedDialog)
                    blockingDialog = try? container.decodeIfPresent(Dialog.self, forKey: .blockingDialog)
                }
            }

            let number: Int?
            let name: String?
            let tool: String?
            let status: String?
            let result: Result?

            enum CodingKeys: String, CodingKey {
                case number, name, tool, status, result
            }

            /// A result that isn't an object counts as none.
            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                number = try container.decodeIfPresent(Int.self, forKey: .number)
                name = try container.decodeIfPresent(String.self, forKey: .name)
                tool = try container.decodeIfPresent(String.self, forKey: .tool)
                status = try container.decodeIfPresent(String.self, forKey: .status)
                result = try? container.decodeIfPresent(Result.self, forKey: .result)
            }

            /// amoo's `failure_kind`s for a check, an element or a tap outcome the app got wrong. The
            /// others say amoo couldn't look, the device was in another state, or a dialog intervened.
            private static let appKinds: Set = [
                "assertion_mismatch", "selector_miss", "expectation_not_met", "start_covered",
                "checked_reports_selection",
            ]
            /// The same for amoo's error `code`s, on results without a `failure_kind`.
            private static let appCodes: Set = [
                "element_not_found", "element_not_actionable", "ambiguous_selector", "index_out_of_range",
                "parent_not_found", "not_reached", "target_covered",
            ]

            private var isOurExtensionStep: Bool {
                ["moq.", "auth."].contains { tool?.hasPrefix($0) == true }
            }

            /// Why this failed step failed, or nil when nothing uita knows says so.
            var failureReason: FailureReason? {
                if result?.failureClass == "precondition" || result?.blockingDialog?.isSystem == true
                    || result?.failureScope != nil
                {
                    return .setup
                }
                if let kind = result?.failureKind {
                    if isOurExtensionStep, let known = ExtensionFailureKind(rawValue: kind) {
                        return known.reason
                    }
                    return Self.appKinds.contains(kind) ? .assertion : nil
                }
                if let code = result?.code {
                    return Self.appCodes.contains(code) ? .assertion : nil
                }
                // From an extension that sends no kind: only a check moqserver answered carries an `ok`.
                if tool?.hasPrefix("moq.assert_") == true, result?.ok == false {
                    return .assertion
                }
                if result?.verdict == "fail", [nil, "succeeded"].contains(result?.executionStatus) {
                    return .assertion
                }
                return nil
            }
        }

        /// What an extension said at `flow_end`.
        struct Teardown: Decodable {
            let ok: Bool?
            /// From amoo `0866f86` on. A warning without one doesn't say something was left behind.
            let failureKind: String?

            enum CodingKeys: String, CodingKey {
                case ok
                case failureKind = "failure_kind"
            }
        }

        let elapsedMs: Int?
        let steps: [Step]?
        let teardown: [Teardown]?
        /// `pass`, `fail` or `unknown`, from amoo `690cb20` on.
        let verdict: String?
        /// What decided a run that didn't pass; for one no step of which ran, why, from amoo `6e8e244` on.
        let verdictReason: String?
        let stopped: Bool?

        enum CodingKeys: String, CodingKey {
            case elapsedMs = "elapsed_ms"
            case steps
            case teardown
            case verdict
            case verdictReason = "verdict_reason"
            case stopped
        }

        /// The kind of the first failed `flow_end` that names one.
        var failedCleanup: String? {
            teardown?.first { $0.ok == false && $0.failureKind != nil }?.failureKind
        }

        /// amoo's verdict decides; a report without one passes when every step passed or was an
        /// optional failure and the run wasn't cut short. A report with no step proves nothing.
        var passed: Bool {
            guard let steps, !steps.isEmpty else {
                return false
            }
            if let verdict {
                return verdict == "pass"
            }
            return stopped != true && steps.allSatisfy { ["passed", "optional_failed"].contains($0.status) }
        }
    }

    /// The bridge's `moq-session.json`.
    private struct SessionRecord: Decodable {
        let requests: Int?
        let unmatched: Int?
        let rejected: Int?
    }
}

/// An amoo runtime (`amoo env up`): the device it drives and its companion's port. `amoo flow`
/// takes `--runtime-id` only as proof of ownership, so the device and port go with it.
public struct Runtime: Sendable, Equatable, Decodable {
    public var id: String
    public var device: String
    public var port: Int
    public var platform: String?
    public var state: String?

    enum CodingKeys: String, CodingKey {
        case id = "runtime_id"
        case device
        case port
        case platform
        case state
    }

    /// Looks the ids up in `amoo env list --json`, in the order given.
    static func resolve(_ ids: [String], runner: any CommandRunner, amoo: String) async throws -> [Runtime] {
        guard !ids.isEmpty else {
            return []
        }
        guard Set(ids).count == ids.count else {
            throw UitaError.invalidOption(name: "runtime-id", reason: "each runtime ID may be given only once")
        }
        let result = try await runner.run(amoo, ["env", "list", "--json"], output: nil)
        guard result.status == 0 else {
            throw UitaError.notFound(amoo, status: result.status, option: "--amoo")
                ?? .toolFailed(tool: amoo, reason: "env list exited \(result.status)")
        }
        struct Listing: Decodable {
            let runtimes: [Runtime]
        }
        let listing: Listing
        do {
            listing = try JSONDecoder().decode(Listing.self, from: result.output)
        } catch {
            throw UitaError.unexpectedOutput(tool: amoo, command: "env list")
        }
        return try ids.map { id in
            guard let runtime = listing.runtimes.first(where: { $0.id == id }) else {
                throw UitaError.invalidOption(name: "runtime-id", reason: "\(id) is not in amoo env list")
            }
            guard runtime.state == nil || runtime.state == "running" else {
                throw UitaError.invalidOption(
                    name: "runtime-id", reason: "\(id) is \(runtime.state ?? "unknown"), not running")
            }
            return runtime
        }
    }
}

/// Spreads jobs over amoo runtimes, one worker per runtime, each taking the next job when it is
/// free. Once its task is cancelled no job is taken any more.
enum WorkPool {
    private actor Queue {
        private var next = 0
        private let count: Int

        init(count: Int) {
            self.count = count
        }

        func take() -> Int? {
            guard next < count else {
                return nil
            }
            defer { next += 1 }
            return next
        }
    }

    /// - Parameter runtimes: empty runs the jobs one after another with no runtime named.
    /// - Returns: the results in the jobs' order; after a cancellation, only those of the jobs taken.
    static func run<Job: Sendable, Result: Sendable>(
        _ jobs: [Job], runtimes: [Runtime], _ body: @escaping @Sendable (Job, Runtime?) async -> Result
    ) async -> [Result] {
        let queue = Queue(count: jobs.count)
        let workers: [Runtime?] = runtimes.isEmpty ? [nil] : runtimes
        let indexed = await withTaskGroup(of: [(Int, Result)].self) { group in
            for runtime in workers {
                group.addTask {
                    var done: [(Int, Result)] = []
                    while !Task.isCancelled, let index = await queue.take() {
                        done.append((index, await body(jobs[index], runtime)))
                    }
                    return done
                }
            }
            var all: [(Int, Result)] = []
            for await done in group {
                all += done
            }
            return all
        }
        return indexed.sorted { $0.0 < $1.0 }.map(\.1)
    }
}
