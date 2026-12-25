import ExtensionKit
import Foundation
import TelemetryKit
import Testing

@testable import UitaKit

/// uita's records hold counts and amoo's own names only: a planted value in a flow path, a step or
/// fault name, an output directory, a runtime id or a failure kind written by hand never shows up.
@Suite("uita telemetry spans")
struct TelemetrySpanTests {
    static let marker = "zzleakmarkerzz"

    private func record(_ span: Span) throws -> String {
        String(decoding: try OTLPEncoding.encode(span), as: UTF8.self)
    }

    private func outcome(_ run: Int, passed: Bool, tool: String? = "tap_element", kind: String? = "timed_out", reason: FailureReason? = nil)
        -> RunOutcome
    {
        var outcome = RunOutcome(
            run: run, runtime: Self.marker, passed: passed, exitStatus: passed ? 0 : 1,
            outputDirectory: "/\(Self.marker)/run-\(run)")
        outcome.dismissedDialog = 1
        outcome.blockingDialog = 1
        if !passed {
            outcome.failure = .init(step: 3, name: Self.marker, tool: tool, kind: kind, reason: reason)
        }
        return outcome
    }

    @Test("repeat: counts and one event per amoo tool and failure kind")
    func repeated() throws {
        let summary = RepeatSummary(
            flow: "/\(Self.marker).amoo.json",
            outcomes: [
                outcome(1, passed: true), outcome(2, passed: false), outcome(3, passed: false),
                outcome(4, passed: false, tool: "\(Self.marker).step", kind: Self.marker),
            ],
            wallSeconds: 1)
        var span = Span(service: .uita, command: Name("repeat"), start: Date())
        UitaSpans.repeated(summary, runtimes: 2, into: &span)
        #expect(span.attributes[.runsCount] == .int(4))
        #expect(span.attributes[.runsPassed] == .int(1))
        #expect(span.attributes[.runtimesCount] == .int(2))
        #expect(Set(span.attributes.keys) == [.runsCount, .runsPassed, .runtimesCount])
        #expect(span.events.map { $0.attributes[.count] } == [.int(2), .int(1)])
        #expect(span.events[0].attributes[.flowStepTool] == .token(.amooTool("tap_element")))
        #expect(span.events[0].attributes[.flowFailureKind] == .token(.other))
        #expect(span.events[1].attributes[.flowStepTool] == .token(.other))
        #expect(!(try record(span)).contains(Self.marker))
    }

    @Test("The kinds uita gives a run no step explains are recorded by name")
    func runKinds() {
        for kind in ReportProblem.allCases.map(\.rawValue) + FlowInvocation.refusals + [FlowInvocation.interrupted] {
            #expect(Token.failureKind(kind).value == kind)
        }
    }

    @Test("repeat: failures that differ only in their reason are events of their own, without one when there is none")
    func failureReasons() throws {
        let kind = "request_check_failed"
        let summary = RepeatSummary(
            flow: "flow",
            outcomes: [
                outcome(1, passed: false, tool: "moq.assert_request", kind: kind, reason: .assertion),
                outcome(2, passed: false, tool: "moq.assert_request", kind: kind, reason: .assertion),
                outcome(3, passed: false, tool: "moq.assert_request", kind: kind, reason: .missingEvidence),
                outcome(4, passed: false, tool: "moq.assert_request", kind: kind),
            ],
            wallSeconds: 1)
        var span = Span(service: .uita, command: Name("repeat"), start: Date())
        UitaSpans.repeated(summary, runtimes: 1, into: &span)
        #expect(span.events.map { $0.attributes[.count] } == [.int(2), .int(1), .int(1)])
        #expect(
            span.events.map { $0.attributes[.flowFailureReason] } == [
                .token(.failureReason(.assertion)), .token(.failureReason(.missingEvidence)), nil,
            ])
        #expect(span.events.allSatisfy { $0.attributes[.flowFailureKind] == .token(.failureKind(kind)) })
        #expect(try record(span).contains("uita.flow.failure_reason"))
    }

    @Test("faults: counts only, never a fault's or flow's name")
    func faults() throws {
        func check(_ fault: String?, passed: Bool) -> FaultCheck {
            FaultCheck(
                flow: "/\(Self.marker).amoo.json", fault: fault, runtime: Self.marker, passed: passed,
                exitStatus: passed ? 0 : 1,
                failure: passed ? nil : .init(step: 2, name: Self.marker, tool: "assert_visible", kind: "assertion_mismatch", reason: .assertion),
                outputDirectory: "/\(Self.marker)")
        }
        let summary = FaultSummary(
            flows: ["/\(Self.marker).amoo.json"], faults: [Self.marker, "b"], baseline: [check(nil, passed: true)],
            results: [
                FaultResult(fault: Self.marker, checks: [check(Self.marker, passed: false)]),
                FaultResult(fault: "b", checks: [check("b", passed: true)]),
            ],
            wallSeconds: 1)
        var span = Span(service: .uita, command: Name("faults"), start: Date())
        UitaSpans.faults(summary, runtimes: 1, into: &span)
        #expect(span.attributes[.faultsCount] == .int(2))
        #expect(span.attributes[.faultsCaught] == .int(1))
        #expect(span.attributes[.runsCount] == .int(3))
        #expect(span.attributes[.runsPassed] == .int(2))
        #expect(!(try record(span)).contains(Self.marker))
    }

    @Test("lint: flow and finding counts")
    func lint() throws {
        let findings = [
            Finding(rule: Self.marker, severity: .error, step: 1, message: Self.marker),
            Finding(rule: Self.marker, severity: .warning, step: nil, message: Self.marker),
        ]
        var span = Span(service: .uita, command: Name("lint"), start: Date())
        UitaSpans.lint(flows: 3, findings: findings, into: &span)
        #expect(span.attributes[.findingsErrors] == .int(1))
        #expect(span.attributes[.findingsWarnings] == .int(1))
        #expect(!(try record(span)).contains(Self.marker))
    }

    @Test("coverage: the flow count only, never an endpoint or variant name")
    func coverage() throws {
        let endpoint = BundleEndpoint(
            key: "GET /\(Self.marker)", variants: [.init(name: Self.marker)], declaredDefault: Self.marker)
        let flow = try JSONDecoder().decode(
            Flow.self,
            from: Data(#"{"steps": [{"tool": "moq.select_variant", "arguments": {"endpoint": "GET /x", "variant": "y"}}]}"#.utf8))
        var span = Span(service: .uita, command: Name("coverage"), start: Date())
        UitaSpans.coverage(CoverageReport(flows: [flow], endpoints: [endpoint]), into: &span)
        #expect(span.attributes == [.flowsCount: .int(1)])
        #expect(!(try record(span)).contains(Self.marker))
    }

    @Test("A tool's unreadable output is our defect; its link names neither the tool's path nor the command line")
    func unexpectedOutput() throws {
        var span = Span(service: .uita, command: Name("repeat"), start: Date())
        span.fail(with: UitaError.unexpectedOutput(tool: "/\(Self.marker)/amoo", command: "env list"))
        #expect(span.failureClass == .tool)
        let feedback = try #require(FeedbackLink.message(for: span))
        #expect(!(feedback.removingPercentEncoding ?? feedback).contains(Self.marker))
        span.fail(with: UitaError.notAFlow(path: "/\(Self.marker)", reason: Self.marker))
        #expect(span.failureClass == .usage)
        #expect(FeedbackLink.message(for: span) == nil)
    }
}
