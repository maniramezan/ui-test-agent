import Foundation
import OSLog
import SwiftCommons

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
    /// Why the failed step says nothing about the app, or nil when it does (or no step failed).
    var notAboutApp: String?

    var passed: Bool {
        status == 0 && reportPassed
    }
}

/// Why a run that exited 0 did not pass when no step explains it; the outcome's `failure.kind`.
enum ReportProblem: String {
    case missing = "report_missing"
    case unreadable = "report_unreadable"
    case empty = "report_empty"
    case notPassed = "report_not_passed"

    var explanation: String {
        switch self {
        case .missing: "exit 0, but amoo left no report.json"
        case .unreadable: "exit 0, but report.json can't be read"
        case .empty: "exit 0, but report.json lists no step"
        case .notPassed: "exit 0, but report.json doesn't say the run passed"
        }
    }
}

/// Runs a flow once with `amoo flow` and reads amoo's report and the bridge's session record.
struct FlowInvocation: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", FlowInvocation.self)

    let runner: any CommandRunner
    let amoo: String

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
            result.status = try await runner.run(
                amoo, arguments, output: directory.appending(path: "amoo.log")
            ).status
        } catch {
            Self.logger.error("A flow run could not start", error: error, context: "directory=\(directory.lastPathComponent)")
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
            // A run amoo can't decide (exit 4) marks its step "unknown" and has no failed one.
            if !result.passed,
                let failed = report.steps?.first(where: { $0.status == "failed" })
                    ?? report.steps?.first(where: { $0.status == "unknown" })
            {
                result.failure = .init(
                    step: failed.number, name: failed.name, tool: failed.tool, kind: failed.result?.failureKind)
                result.notAboutApp = failed.notAboutApp
            }
        }
        if result.status == 0, !result.passed {
            if result.failure == nil {
                let problem: ReportProblem =
                    if let report {
                        report.steps?.isEmpty == false ? .notPassed : .empty
                    } else {
                        FileManager.default.fileExists(atPath: reportURL.path) ? .unreadable : .missing
                    }
                result.failure = .init(kind: problem.rawValue)
            }
            Self.logger.infoPublic("A run exited 0 without a passing report kind=\(result.failure?.kind ?? "none")")
        }
        if let session = Self.read(SessionRecord.self, at: directory.appending(path: "moq-session.json")) {
            result.requests = session.requests
            result.unmatched = session.unmatched
            result.rejected = session.rejected
        }
        return result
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

            /// Why this failed step says nothing about the app, or nil when it does. A reason this
            /// build doesn't know counts as saying nothing.
            var notAboutApp: String? {
                if result?.failureClass == "precondition" {
                    return "a failed precondition"
                }
                if result?.blockingDialog?.isSystem == true {
                    return "a system dialog was in front"
                }
                if let scope = result?.failureScope {
                    return "a device or companion failure (\(scope))"
                }
                if let kind = result?.failureKind {
                    return Self.appKinds.contains(kind) ? nil : "amoo could not judge the app"
                }
                if let code = result?.code {
                    return Self.appCodes.contains(code) ? nil : "a setup or tool error (\(code))"
                }
                // A request check moqserver answered carries that answer; one that couldn't run has no result.
                if tool?.hasPrefix("moq.assert_") == true, result?.ok == false {
                    return nil
                }
                if result?.verdict == "fail", [nil, "succeeded"].contains(result?.executionStatus) {
                    return nil
                }
                return "amoo gave no reason that points at the app"
            }
        }

        let elapsedMs: Int?
        let steps: [Step]?
        /// `pass`, `fail` or `unknown`, from amoo `690cb20` on.
        let verdict: String?
        let stopped: Bool?

        enum CodingKeys: String, CodingKey {
            case elapsedMs = "elapsed_ms"
            case steps
            case verdict
            case stopped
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
/// free.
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
    /// - Returns: the results in the jobs' order.
    static func run<Job: Sendable, Result: Sendable>(
        _ jobs: [Job], runtimes: [Runtime], _ body: @escaping @Sendable (Job, Runtime?) async -> Result
    ) async -> [Result] {
        let queue = Queue(count: jobs.count)
        let workers: [Runtime?] = runtimes.isEmpty ? [nil] : runtimes
        let indexed = await withTaskGroup(of: [(Int, Result)].self) { group in
            for runtime in workers {
                group.addTask {
                    var done: [(Int, Result)] = []
                    while let index = await queue.take() {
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
