import Foundation
import TelemetryKit

/// What each uita command adds to its telemetry record: counts, and amoo's own tool and failure
/// names for failed runs. Never a path, a flow's or step's name, a fault's name or a message.
public enum UitaSpans {
    /// One event per distinct amoo tool and failure kind among the failures, with how many runs.
    static func failureEvents(_ failures: [RunOutcome.Failure]) -> [SpanEvent] {
        var counts: [[Token]: Int] = [:]
        for failure in failures {
            counts[[Token.amooTool(failure.tool), Token.failureKind(failure.kind)], default: 0] += 1
        }
        return counts.sorted { ($0.value, $0.key[0].value, $0.key[1].value) > ($1.value, $1.key[0].value, $1.key[1].value) }
            .map { key, count in
                SpanEvent(
                    name: SpanEvent.runFailure,
                    attributes: [.flowStepTool: .token(key[0]), .flowFailureKind: .token(key[1]), .count: .int(count)])
            }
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
