/// The steps this repo's extensions offer, what each one does and the arguments it takes, so `describe`,
/// `uita` and the extensions agree on what a flow may use. A step that hands its entry to
/// `StepArguments` can't read a name missing here, and both the moq and the auth steps do.
public enum StepCatalog {
    /// One extension as its `describe` reply declares it.
    package struct Extension: Sendable {
        /// Static text: amoo prints it, and can mask only the secrets it knows.
        package let description: String
        package let steps: [Step]
    }

    package struct Step: Sendable {
        package let name: String
        /// Static text, as `Extension.description`.
        package let description: String
        package let arguments: Set<String>
        package let check: Check?
        /// Arguments that each make this a check a later request could fail, whatever `check` covers: a wait
        /// before the step matters when the call has one that isn't false or null.
        package let needsSettleWhen: [String]

        init(
            _ name: String, _ description: String, arguments: Set<String> = [], check: Check? = nil,
            needsSettleWhen: [String] = []
        ) {
            self.name = name
            self.description = description
            self.arguments = arguments
            self.check = check
            self.needsSettleWhen = needsSettleWhen
        }

        /// The step's object in the `describe` reply.
        package var wire: JSONValue {
            var fields: [String: JSONValue] = ["name": .string(name), "description": .string(description)]
            fields["check"] = check?.wire
            if !needsSettleWhen.isEmpty {
                fields["needs_settle_when"] = .array(needsSettleWhen.map(JSONValue.string))
            }
            return .object(fields)
        }
    }

    /// A check that passes now and that one more request arriving later could fail. A step that waits
    /// for something to happen, or changes something, has none.
    package enum Check: Sendable {
        /// The step expects exactly the whole number in this argument; without it, the call is no such check.
        case exactCount(argument: String)
        /// The step always expects that something didn't happen.
        case absence

        var wire: JSONValue {
            switch self {
            case .exactCount(let argument): .object(["kind": .string("exact_count"), "argument": .string(argument)])
            case .absence: .object(["kind": .string("absence")])
            }
        }
    }

    package static let moqExtension = Extension(
        description: "Drives a moqserver mock server in a session of the run's own: picks the responses the app gets and checks the requests it sent.",
        steps: [
            Step("activate_scenario", "Selects every variant a bundle scenario names, replacing all selections.", arguments: ["name"]),
            Step(
                "select_variant", "Answers an endpoint with the named variant, until it is reset or for the next `times` requests.",
                arguments: ["endpoint", "operation", "variant", "times"]),
            Step(
                "reset_variant", "Returns an endpoint to the server's own choice of variant.", arguments: ["endpoint", "operation"]),
            Step("mark", "Names the current server time, for `since` in later checks.", arguments: ["name"]),
            Step(
                "assert_request",
                "Checks the matching requests the app sent: exactly `times` of them, or at least one without it.",
                arguments: [
                    "endpoint", "times", "headers", "query", "body", "distinct", "increasing", "claims", "since", "timeout_ms",
                ],
                check: .exactCount(argument: "times"), needsSettleWhen: ["distinct", "increasing"]),
            Step(
                "assert_no_rejected_requests", "Checks that no request broke an auth, cookie or value rule.",
                arguments: ["since"], check: .absence),
            Step("assert_no_unmatched_requests", "Checks that no request missed the mock bundle.", check: .absence),
            Step(
                "assert_all_requests_carry_session", "Checks that no request reached the server without the run's session.",
                arguments: ["claims", "include_unattributed", "since"], check: .absence),
            Step(
                "assert_session_reached", "Checks that at least one request reached the run's session.", arguments: ["timeout_ms"]),
        ])

    package static let authExtension = Extension(
        description: "Changes the test accounts a run owns, on an auth emulator or through the app backend's test routes.",
        steps: [
            Step("disable_user", "Disables the selected account or accounts.", arguments: accountSelectors),
            Step("enable_user", "Enables the selected account or accounts.", arguments: accountSelectors),
            Step("delete_user", "Deletes the selected account or accounts.", arguments: accountSelectors),
            Step("revoke_tokens", "Revokes the tokens of the selected account or accounts.", arguments: accountSelectors),
        ])

    /// Each moq step's arguments.
    public static let moq = arguments(of: moqExtension)
    /// Each auth step's arguments.
    public static let auth = arguments(of: authExtension)

    /// A step takes exactly one of these.
    private static let accountSelectors: Set<String> = ["email", "uid", "kind"]

    private static func arguments(of declared: Extension) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: declared.steps.map { ($0.name, $0.arguments) })
    }

    /// The arguments of `prefix.step`; nil when this repo doesn't offer that step.
    public static func arguments(of step: String, in prefix: String) -> Set<String>? {
        switch prefix {
        case "moq": moq[step]
        case "auth": auth[step]
        default: nil
        }
    }
}
