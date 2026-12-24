/// Why a run failed, in the closed list every tool here reports. A failure none of them fits has no
/// reason, never a catch-all one.
public enum FailureReason: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    /// The run never got to judge the app: amoo, an extension, a server or the device wasn't ready.
    case setup
    /// The run left nothing that says whether the app is right.
    case missingEvidence = "missing_evidence"
    /// A tool or server is too old, or not configured, for what the flow asks.
    case unsupportedCapability = "unsupported_capability"
    /// A check, an element or a request didn't match what the flow expects of the app.
    case assertion
    /// The run was stopped at its deadline.
    case timeout
    /// Every step passed, a signal then ended the run, and an extension says it couldn't put back what it
    /// set up.
    case cleanup
}

/// The `failure_kind`s an extension gives a failed `moq.*` or `auth.*` step, or a `flow_end` that left
/// something behind, in its reply's `result`, each with the reason of a failed step.
public enum ExtensionFailureKind: String, Sendable, Equatable, CaseIterable {
    /// The server lacks a capability, or the config a route, that the step needs.
    case missingCapability = "missing_capability"
    /// The server doesn't record what the check asks about.
    case captureOff = "capture_off"
    /// A flow or config needs fixing.
    case usageError = "usage_error"
    /// Something outside the extension is missing or refusing.
    case environmentError = "environment_error"
    /// A defect in the extension.
    case toolError = "tool_error"
    /// The server answered a request check with no.
    case requestCheckFailed = "request_check_failed"
    /// The server answered a request check with no, and could not decide some of the requests.
    case requestCheckUndecided = "request_check_undecided"

    public var reason: FailureReason {
        switch self {
        case .missingCapability: .unsupportedCapability
        case .captureOff, .requestCheckUndecided: .missingEvidence
        case .usageError, .environmentError, .toolError: .setup
        case .requestCheckFailed: .assertion
        }
    }

    /// The key amoo and uita read the kind from in a step's `result`.
    public static let resultKey = "failure_kind"

    /// The `result` of a step that failed before it had one of its own, and of a failed `flow_end`.
    public var result: JSONValue {
        .object([Self.resultKey: .string(rawValue)])
    }
}
