import ExtensionKit
import Testing

@testable import MoqBridge

@Suite("MoqArgumentCheck")
struct MoqArgumentCheckTests {
    @Test("Arguments a run accepts pass; a malformed one is named with the run's reason")
    func values() async {
        let good: [String: JSONValue] = [
            "endpoint": .string("GET /v1/tasks"), "times": .string("1"),
            "headers": .array([.object(["name": .string("Authorization"), "scheme": .string("Bearer")])]),
        ]
        #expect(await MoqArgumentCheck.problem(tool: "assert_request", arguments: good, marks: []) == nil)
        let bad: [String: JSONValue] = ["endpoint": .string("GET /v1/tasks"), "query": .object([:])]
        let problem = await MoqArgumentCheck.problem(tool: "assert_request", arguments: bad, marks: [])
        #expect(problem?.name == "query")
    }

    @Test("since may name a mark the flow defines")
    func marks() async {
        let arguments: [String: JSONValue] = ["since": .string("before")]
        #expect(await MoqArgumentCheck.problem(tool: "assert_no_rejected_requests", arguments: arguments, marks: ["before"]) == nil)
        #expect(await MoqArgumentCheck.problem(tool: "assert_no_rejected_requests", arguments: arguments, marks: [])?.name == "since")
    }

    @Test("A step the catalog doesn't list is not checked")
    func unknownStep() async {
        #expect(await MoqArgumentCheck.problem(tool: "no_such_step", arguments: [:], marks: []) == nil)
    }

    static let minimal: [String: [String: JSONValue]] = [
        "activate_scenario": ["name": .string("s")],
        "select_variant": ["endpoint": .string("GET /v1/tasks"), "variant": .string("ok")],
        "reset_variant": ["endpoint": .string("GET /v1/tasks")],
        "mark": ["name": .string("m")],
        "assert_request": ["endpoint": .string("GET /v1/tasks"), "timeout_ms": .number(600_000)],
        "assert_no_rejected_requests": [:],
        "assert_no_unmatched_requests": [:],
        "assert_all_requests_carry_session": [:],
        "assert_session_reached": ["timeout_ms": .number(600_000)],
    ]

    @Test("Every catalog step with valid arguments passes, without waiting out its timeout")
    func everyStep() async {
        #expect(Set(Self.minimal.keys) == Set(StepCatalog.moq.keys))
        let start = ContinuousClock.now
        for (tool, arguments) in Self.minimal {
            #expect(await MoqArgumentCheck.problem(tool: tool, arguments: arguments, marks: []) == nil, "\(tool)")
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("A since that isn't a finite number or a mark is refused")
    func nonFiniteSince() async {
        for text in ["nan", "inf", "infinity"] {
            let problem = await MoqArgumentCheck.problem(
                tool: "assert_no_rejected_requests", arguments: ["since": .string(text)], marks: [])
            #expect(problem?.name == "since", "\(text)")
        }
    }
}
