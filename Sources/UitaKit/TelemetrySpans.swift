import Foundation
import TelemetryKit

/// What each uita command adds to its telemetry record: counts, and the tool, failure
/// kind and reason of failed runs, from closed lists. Never a path, a flow's or step's name, a fault's name or a message.
public enum UitaSpans {
    private struct FailureKey: Hashable {
        let tool: Token
        let kind: Token
        let reason: Token?

        init(_ failure: RunOutcome.Failure) {
            tool = .amooTool(failure.tool)
            kind = .failureKind(failure.kind)
            reason = failure.reason.map(Token.failureReason)
        }

        var sortKey: String {
            [tool.value, kind.value, reason?.value ?? ""].joined(separator: " ")
        }

        func attributes(count: Int) -> [AttributeKey: AttributeValue] {
            var attributes: [AttributeKey: AttributeValue] = [
                .flowStepTool: .token(tool), .flowFailureKind: .token(kind), .count: .int(count),
            ]
            attributes[.flowFailureReason] = reason.map(AttributeValue.token)
            return attributes
        }
    }

    /// One event per distinct tool, failure kind and reason among the failures, with how many runs. A
    /// failure without a reason has no reason attribute.
    static func failureEvents(_ failures: [RunOutcome.Failure]) -> [SpanEvent] {
        var counts: [FailureKey: Int] = [:]
        for failure in failures {
            counts[FailureKey(failure), default: 0] += 1
        }
        return counts.sorted { ($0.value, $0.key.sortKey) > ($1.value, $1.key.sortKey) }
            .map { SpanEvent(name: SpanEvent.runFailure, attributes: $0.key.attributes(count: $0.value)) }
    }

    public static func lint(flows: Int, findings: [Finding], into span: inout Span) {
        span.attributes[.flowsCount] = .int(flows)
        span.attributes[.findingsErrors] = .int(findings.count { $0.severity == .error })
        span.attributes[.findingsWarnings] = .int(findings.count { $0.severity == .warning })
    }

    /// Only the flow count: endpoint and variant names come from the user's bundle.
    public static func coverage(_ report: CoverageReport, into span: inout Span) {
        span.attributes[.flowsCount] = .int(report.flows)
    }

    public static func repeated(_ summary: RepeatSummary, runtimes: Int, into span: inout Span) {
        span.attributes[.runsCount] = .int(summary.runs)
        span.attributes[.runsPassed] = .int(summary.passed)
        span.attributes[.runtimesCount] = .int(runtimes)
        span.events = failureEvents(summary.outcomes.filter { !$0.passed }.map { $0.failure ?? .init() })
    }

    public static func faults(_ summary: FaultSummary, runtimes: Int, into span: inout Span) {
        let runs = summary.baseline + summary.results.flatMap(\.checks)
        span.attributes[.flowsCount] = .int(summary.flows.count)
        span.attributes[.faultsCount] = .int(summary.faults.count)
        span.attributes[.faultsCaught] = .int(summary.caught)
        span.attributes[.runsCount] = .int(runs.count)
        span.attributes[.runsPassed] = .int(runs.count { $0.passed })
        span.attributes[.runtimesCount] = .int(runtimes)
        span.events = failureEvents(runs.filter { !$0.passed }.map { $0.failure ?? .init() })
    }
}
