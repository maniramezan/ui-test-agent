import Foundation
import OSLog
import SwiftCommons

/// One flow run, with or without a fault.
public struct FaultCheck: Codable, Sendable, Equatable {
    public var flow: String
    /// Nil for the baseline run.
    public var fault: String?
    public var runtime: String?
    public var passed: Bool
    public var exitStatus: Int32
    public var elapsedMs: Int?
    public var failure: RunOutcome.Failure?
    public var outputDirectory: String
    /// Why the failed step says nothing about the app; for the text summary, not in the JSON.
    var notAboutApp: String?

    enum CodingKeys: String, CodingKey {
        case flow, fault, runtime, passed, exitStatus, elapsedMs, failure, outputDirectory
    }

    /// Whether the run shows the app misbehaving. Exit 4 is amoo's "unknown" verdict, and exit 0
    /// contradicts a failure, so neither proves anything.
    var catchesFault: Bool {
        !passed && failure != nil && ![0, 4].contains(exitStatus) && notAboutApp == nil
    }
}

/// Whether any flow noticed one fault.
public struct FaultResult: Codable, Sendable, Equatable {
    public enum Verdict: String, Codable, Sendable {
        /// A check, an element or a request of some flow failed with the fault in the app.
        case caught
        /// Every flow passed with the fault in the app.
        case survived
        /// Nothing in the app was seen to fail, but some run didn't pass (setup failed, a runtime or
        /// server went away, a system dialog was in front), so the fault may have been missed.
        case inconclusive
    }

    public var fault: String
    public var verdict: Verdict
    /// The runs in which a step failed because of the app: the flows that caught the fault.
    public var caughtBy: [FaultCheck]
    /// Every run with this fault, passed or not.
    public var checks: [FaultCheck]

    init(fault: String, checks: [FaultCheck]) {
        self.fault = fault
        self.checks = checks
        caughtBy = checks.filter(\.catchesFault)
        if !caughtBy.isEmpty {
            verdict = .caught
        } else if checks.contains(where: { !$0.passed }) {
            verdict = .inconclusive
        } else {
            verdict = .survived
        }
    }
}

/// What `uita faults` reports.
public struct FaultSummary: Codable, Sendable, Equatable {
    public var flows: [String]
    public var faults: [String]
    /// Every flow once with no fault. A flow that fails here is left out of the fault runs.
    public var baseline: [FaultCheck]
    /// Empty when no flow passed its baseline run.
    public var results: [FaultResult]
    public var wallSeconds: Double
    public var caught: Int
    /// Caught faults over faults run; 0 when none was run.
    public var killRate: Double
    /// Every flow passed with no fault and every fault was caught.
    public var allCaught: Bool

    init(flows: [String], faults: [String], baseline: [FaultCheck], results: [FaultResult], wallSeconds: Double) {
        self.flows = flows
        self.faults = faults
        self.baseline = baseline
        self.results = results
        self.wallSeconds = wallSeconds
        caught = results.count { $0.verdict == .caught }
        killRate = results.isEmpty ? 0 : Double(caught) / Double(results.count)
        allCaught = baseline.allSatisfy(\.passed) && !results.isEmpty && caught == results.count
    }

    /// The summary as the lines `uita faults` prints.
    public var text: String {
        let usable = baseline.filter(\.passed).count
        var lines = ["Baseline: \(usable) of \(baseline.count) flows passed with no fault"]
        for check in baseline where !check.passed {
            lines.append("  left out \(check.flow): \(Self.describe(check.failure))")
        }
        guard !results.isEmpty else {
            lines.append("No fault was run: every flow failed with no fault.")
            return lines.joined(separator: "\n")
        }
        lines.append(
            "Kill rate: \(caught) of \(results.count) faults caught (\(Self.percent(killRate))) in \(Int(wallSeconds.rounded())) s"
        )
        for result in results {
            switch result.verdict {
            case .survived:
                lines.append("  survived \(result.fault)")
            case .inconclusive:
                let stopped = result.checks.filter { !$0.passed }
                lines.append(
                    "  inconclusive \(result.fault): \(stopped.count) run(s) didn't pass, for reasons that say nothing about the app:")
                for check in stopped {
                    let why = check.notAboutApp.map { ", \($0)" } ?? ""
                    lines.append(
                        "    \(check.flow): \(Self.describe(check.failure))\(why), exit \(check.exitStatus), see \(check.outputDirectory)")
                }
            case .caught:
                lines.append("  caught \(result.fault) by \(result.caughtBy.count) of \(usable) flows:")
                for check in result.caughtBy {
                    lines.append("    \(check.flow): \(Self.describe(check.failure))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ failure: RunOutcome.Failure?) -> String {
        guard let failure else {
            return "failed before any step"
        }
        if let problem = failure.reportProblem {
            return problem
        }
        let step = failure.step.map { "step \($0)" } ?? "a step"
        let tool = failure.tool.map { " \($0)" } ?? ""
        let kind = failure.kind.map { " (\($0))" } ?? ""
        let name = failure.name.map { " \"\($0)\"" } ?? ""
        return "\(step)\(tool)\(kind)\(name)"
    }

    private static func percent(_ value: Double) -> String {
        let scaled = (value * 1000).rounded() / 10
        return scaled == scaled.rounded() ? "\(Int(scaled))%" : "\(scaled)%"
    }
}

/// Runs flows against an app launched with each fault in turn, to see which faults no flow
/// catches. The fault reaches the app through a flow variable the flows put in their launch
/// environment; uita never knows the app's own launch key.
public struct FaultRunner: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", FaultRunner.self)

    public static let defaultVariable = "app_fault"

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Job: Sendable {
        let flow: String
        let fault: String?
        let directory: URL
    }

    /// - Parameters:
    ///   - flows: flow files of one platform, each using `${variable}` in a step argument.
    ///   - variable: the flow variable that carries the fault's name; the baseline sets it empty.
    ///   - runtimes: amoo runtime ids to spread the runs over, one worker each, all for the flows'
    ///     platform.
    ///   - extraArguments: passed to every `amoo flow` call, before uita's own `--var`.
    public func run(
        flows: [String], faults: [String], variable: String = defaultVariable, runtimes: [String],
        outputDirectory: URL, extraArguments: [String] = []
    ) async throws -> FaultSummary {
        try Self.validate(variable: variable)
        let faults = try Self.validated(faults: faults)
        var seen: Set<String> = []
        let flows = flows.filter { seen.insert($0).inserted }
        let expander = AmooFlowCheck(runner: runner, amoo: amoo)
        var loaded: [String: Flow] = [:]
        for path in flows {
            loaded[path] = try await expander.load(
                flowAt: path, extraArguments: extraArguments)
        }
        let (names, platform) = try Self.check(flows: flows, variable: variable, loaded: loaded)
        let runtimes = try await Runtime.resolve(runtimes, runner: runner, amoo: amoo)
        if let platform, let other = runtimes.first(where: { $0.platform != nil && $0.platform != platform }) {
            throw UitaError.invalidOption(
                name: "runtime-id", reason: "\(other.id) is \(other.platform ?? "?"), the flows are \(platform)")
        }
        let started = Date()
        Self.logger.infoPublic("Fault run starting flows=\(flows.count) faults=\(faults.count)")

        let baselineJobs = flows.map { flow in
            Job(
                flow: flow, fault: nil,
                directory: outputDirectory.appending(path: "baseline").appending(path: names[flow] ?? "flow"))
        }
        let baseline = await run(baselineJobs, variable: variable, runtimes: runtimes, extraArguments: extraArguments)
        if baseline.allSatisfy({ [126, 127].contains($0.exitStatus) }),
            let error = baseline.first.flatMap({ UitaError.notFound(amoo, status: $0.exitStatus, option: "--amoo") })
        {
            Self.logger.error("amoo didn't start", error: error, context: "feature=faults")
            throw error
        }
        let usable = baseline.filter(\.passed).map(\.flow)
        Self.logger.infoPublic("Baseline finished passed=\(usable.count) of=\(flows.count)")

        var results: [FaultResult] = []
        if !usable.isEmpty {
            let jobs = faults.flatMap { fault in
                usable.map { flow in
                    Job(
                        flow: flow, fault: fault,
                        directory: outputDirectory.appending(path: "faults").appending(path: fault)
                            .appending(path: names[flow] ?? "flow"))
                }
            }
            let checks = await run(jobs, variable: variable, runtimes: runtimes, extraArguments: extraArguments)
            let grouped = Dictionary(grouping: checks, by: \.fault)
            results = faults.map { FaultResult(fault: $0, checks: grouped[$0] ?? []) }
        }
        let summary = FaultSummary(
            flows: flows, faults: faults, baseline: baseline, results: results,
            wallSeconds: Date().timeIntervalSince(started))
        Self.logger.infoPublic("Fault run finished caught=\(summary.caught) of=\(summary.results.count)")
        return summary
    }

    private func run(
        _ jobs: [Job], variable: String, runtimes: [Runtime], extraArguments: [String]
    ) async -> [FaultCheck] {
        let invocation = FlowInvocation(runner: runner, amoo: amoo)
        return await WorkPool.run(jobs, runtimes: runtimes) { job, runtime in
            let result = await invocation.run(
                flow: job.flow, runtime: runtime, directory: job.directory,
                extraArguments: extraArguments + ["--var", "\(variable)=\(job.fault ?? "")"])
            Self.logger.infoPublic("Flow run finished fault=\(job.fault ?? "none") passed=\(result.passed) aboutApp=\(result.notAboutApp == nil)")
            return FaultCheck(
                flow: job.flow, fault: job.fault, runtime: runtime?.id, passed: result.passed,
                exitStatus: result.status, elapsedMs: result.elapsedMs, failure: result.failure,
                outputDirectory: job.directory.path, notAboutApp: result.notAboutApp)
        }
    }

    /// Fault names become directory names and a launch-environment value, so they are kept to
    /// letters, digits, `.`, `_` and `-`.
    static func validate(variable: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard !variable.isEmpty, variable.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            throw UitaError.invalidOption(
                name: "fault-var", reason: "\(variable) may hold only letters, digits and '_'")
        }
    }

    /// Duplicates go, ignoring case, since names that differ only in case would share a
    /// directory on a case-insensitive disk.
    static func validated(faults: [String]) throws -> [String] {
        var seen: Set<String> = []
        let unique = faults.filter { seen.insert($0.lowercased()).inserted }
        guard !unique.isEmpty else {
            throw UitaError.invalidOption(name: "fault", reason: "give at least one")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        for fault in unique {
            let ascii = fault.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
            guard ascii, !fault.hasPrefix(".") else {
                throw UitaError.invalidOption(
                    name: "fault", reason: "\(fault) may hold only letters, digits, '.', '_' and '-'")
            }
        }
        return unique
    }

    /// Loads every flow before any run, so a mistake costs no device time.
    /// - Returns: each flow's directory name (its folder and file name, without `.amoo.json`),
    ///   and the flows' platform when they name one.
    /// - Parameter loaded: flows already read, by path, with their calls expanded; any other path
    ///   is read from its file.
    static func check(
        flows: [String], variable: String, loaded: [String: Flow] = [:]
    ) throws -> (names: [String: String], platform: String?) {
        guard !flows.isEmpty else {
            throw UitaError.invalidOption(name: "flows", reason: "give at least one")
        }
        var platforms: Set<String> = []
        var names: [String: String] = [:]
        var taken: Set<String> = []
        for path in flows {
            let flow = try loaded[path] ?? Flow.load(from: URL(filePath: path))
            guard flow.launchesWith(variable: variable) else {
                throw UitaError.invalidOption(
                    name: "flows",
                    reason: "\(path) must launch the app and include ${\(variable)} in every launch environment")
            }
            if let platform = flow.platform {
                platforms.insert(platform)
            }
            let url = URL(filePath: path)
            var stem = url.lastPathComponent
            for suffix in [".amoo.json", ".json"] where stem.hasSuffix(suffix) {
                stem.removeLast(suffix.count)
                break
            }
            let folder = url.deletingLastPathComponent().lastPathComponent
            let base = folder.isEmpty || folder == "." ? stem : "\(folder)-\(stem)"
            var name = base
            var suffix = 2
            while taken.contains(name.lowercased()) {
                name = "\(base)-\(suffix)"
                suffix += 1
            }
            taken.insert(name.lowercased())
            names[path] = name
        }
        guard platforms.count <= 1 else {
            throw UitaError.invalidOption(
                name: "flows",
                reason: "the flows are for \(platforms.sorted().joined(separator: " and ")); run once per platform")
        }
        return (names, platforms.first)
    }
}
