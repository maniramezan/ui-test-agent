/// The steps this repo's extensions offer and the arguments each one takes, so `uita lint` and the
/// extensions agree on what a flow may pass. A step that hands its entry to `StepArguments` can't
/// read a name missing here: the auth steps do, the moq steps not yet.
public enum StepCatalog {
    public static let moq: [String: Set<String>] = [
        "activate_scenario": ["name"],
        "select_variant": ["endpoint", "operation", "variant", "times"],
        "reset_variant": ["endpoint", "operation"],
        "mark": ["name"],
        "assert_request": ["endpoint", "times", "headers", "query", "claims", "since", "timeout_ms"],
        "assert_no_rejected_requests": ["since"],
        "assert_no_unmatched_requests": [],
        "assert_all_requests_carry_session": ["claims", "include_unattributed", "since"],
        "assert_session_reached": ["timeout_ms"],
    ]

    public static let auth: [String: Set<String>] = [
        "disable_user": ["email"],
        "enable_user": ["email"],
        "delete_user": ["email"],
        "revoke_tokens": ["email"],
    ]

    /// The arguments of `prefix.step`; nil when this repo doesn't offer that step.
    public static func arguments(of step: String, in prefix: String) -> Set<String>? {
        switch prefix {
        case "moq": moq[step]
        case "auth": auth[step]
        default: nil
        }
    }
}
