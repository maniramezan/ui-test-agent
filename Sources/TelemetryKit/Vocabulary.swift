import ExtensionKit
import Foundation

/// The tools' version, reported as `service.version` and in feedback links.
public enum ToolInfo {
    public static let version = "0.1.0"
}

/// Which of this repo's tools a record comes from.
public enum Service: String, Sendable, CaseIterable {
    case uita
    case amooExtMoq = "amoo-ext-moq"
    case amooExtAuth = "amoo-ext-auth"
}

/// A name fixed in this repo's source. Only a string literal can make one, so a value that came
/// from a flow, a config, a server or the command line can never become a `Name`.
public struct Name: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let value: String

    public init(_ literal: StaticString) {
        value = literal.withUTF8Buffer { String(decoding: $0, as: UTF8.self) }
    }

    public var description: String {
        value
    }

    public static let other = Name("_OTHER")
}

/// A machine name that comes from amoo or an extension: a step's tool or a failure kind. Only
/// names on a closed list pass; anything else, including a name a flow made up, becomes `_OTHER`.
/// When amoo adds a name the record loses that detail until the list here grows; it never leaks.
public struct Token: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let value: String

    private init(_ raw: String?) {
        if let raw, Self.shaped(raw) {
            value = raw
        } else {
            value = Name.other.value
        }
    }

    private init(exactly value: String) {
        self.value = value
    }

    public var description: String {
        value
    }

    public static let other = Token(exactly: Name.other.value)

    /// One of an extension's own steps, `<prefix>.<tool>`, when `known` lists the tool.
    public static func step(_ prefix: StaticString, _ tool: String?, known: [String]) -> Token {
        guard let tool, known.contains(tool) else {
            return .other
        }
        return Token("\(Name(prefix).value).\(tool)")
    }

    /// A step's tool as amoo's report names it: amoo's own tools by name, an extension's step as
    /// `moq.step` or `auth.step`.
    public static func amooTool(_ raw: String?) -> Token {
        guard let raw else {
            return .other
        }
        if raw.hasPrefix("moq.") {
            return Token(exactly: "moq.step")
        }
        if raw.hasPrefix("auth.") {
            return Token(exactly: "auth.step")
        }
        return amooTools.contains(raw) ? Token(exactly: raw) : .other
    }

    /// The `failure_kind` of a failed step, amoo's or an extension's, or uita's kind for a run no step explains.
    public static func failureKind(_ raw: String?) -> Token {
        guard let raw, failureKinds.contains(raw) else {
            return .other
        }
        return Token(exactly: raw)
    }

    /// Why a run failed, from the closed list every tool reports.
    public static func failureReason(_ reason: FailureReason) -> Token {
        Token(exactly: reason.rawValue)
    }

    /// amoo's tools, from its tool catalog and flow runner.
    static let amooTools: Set<String> = [
        "activate_application", "analyze_ai_testability", "assert_absent", "assert_accessibility_journey", "assert_checked",
        "assert_enabled", "assert_posture", "assert_screen_changed", "assert_selected", "assert_selected_count",
        "assert_state_description",
        "assert_talkback_speech", "assert_value", "assert_visible", "audit_accessibility",
        "audit_accessibility_native", "audit_app", "audit_security", "check_accessibility", "clear_location",
        "clear_text", "companion_status", "companion_warm", "compile_session_to_plan", "current_app",
        "describe_screen", "device_boot", "device_health", "device_install_app", "device_launch_app",
        "device_pull_app_file", "device_shutdown", "device_terminate_app", "device_uninstall_app", "device_wake",
        "dismiss_keyboard", "dismiss_system_dialogs", "double_tap", "drag", "end_session", "fill_field",
        "find_element_by_description", "find_elements", "get_capabilities", "get_posture", "get_run_telemetry",
        "get_screen_context", "get_session_report", "get_verification_report", "get_view_hierarchy",
        "highlight_a11y_issues",
        "is_keyboard_visible", "list_apps", "list_devices", "list_sessions", "long_press", "navigate_to", "open_url",
        "pinch", "press_back", "press_home", "press_key", "record_video", "reset_companion", "run_steps",
        "screenshot", "scroll", "scroll_to_element", "session_startup_status", "set_appearance",
        "set_display_preset", "set_location", "set_orientation", "set_permission", "set_posture", "set_target_app",
        "set_text", "start_recording", "start_session", "stop_recording", "suggest_test_actions", "swipe",
        "swipe_in_direction", "take_screenshot", "tap", "tap_element", "test_talkback", "test_voiceover",
        "type_text", "wait_for", "webview_dom", "webview_eval",
    ]

    /// The failure kinds amoo's own steps and this repo's extensions report, and those uita gives a run no
    /// step explains: amoo's `verdict_reason` for a run it ended before step 1, or what is wrong with the report.
    static let failureKinds: Set<String> = [
        "assertion_mismatch", "checked_reports_selection", "expectation_not_met", "expectation_unverified",
        "interrupted", "observation_failed", "posture_mismatch", "posture_not_controllable", "posture_unknown",
        "posture_unsupported", "selector_miss", "start_covered", "system_dialog_after_gesture", "unsupported_property",
        "accessibility_not_granted", "change_refused", "desktop_session_missing", "device_hub_accessibility_error",
        "device_hub_busy", "device_hub_controls_missing", "device_hub_device_not_shown", "device_hub_invalid_copy",
        "device_hub_multiple_copies", "device_hub_name_ambiguous", "device_hub_not_running",
        "device_hub_selection_changed", "device_hub_timeout", "posture_not_reached", "unsupported_host",
        "missing_capability", "capture_off", "usage_error", "environment_error", "tool_error",
        "request_check_failed", "request_check_undecided",
        "flow_refused", "flow_error", "extension_not_started",
        "report_missing", "report_unreadable", "report_empty", "report_not_passed",
    ]

    private static func shaped(_ raw: String) -> Bool {
        guard (1...60).contains(raw.count) else {
            return false
        }
        return raw.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "_" || scalar == "."
        }
    }
}

/// Why a command or call didn't succeed.
public enum FailureClass: String, Sendable, Equatable, CaseIterable {
    /// A defect in our tool: worth a feedback ticket.
    case tool
    /// Something outside the tool is missing or refusing: a server, a credential, a capability.
    case environment
    /// The command line, a flow or a config needs fixing.
    case usage
    /// The tool worked and its answer is "no": a failed check, a failed run, a lint error.
    case verdict

    var isError: Bool {
        self != .verdict
    }
}

/// Every attribute a record can carry. Adding one is a reviewed change to this list and to the
/// snapshot test that pins it.
public enum AttributeKey: String, Sendable, CaseIterable {
    case exitCode = "process.exit.code"
    case errorType = "error.type"
    case failureClass = "uita.failure.class"
    case stepTool = "uita.step.tool"
    case capabilityMissing = "uita.capability.missing"
    case flowStepTool = "uita.flow.step.tool"
    case flowFailureKind = "uita.flow.failure_kind"
    case flowFailureReason = "uita.flow.failure_reason"
    case count = "uita.count"
    case runsCount = "uita.runs.count"
    case runsPassed = "uita.runs.passed"
    case runtimesCount = "uita.runtimes.count"
    case flowsCount = "uita.flows.count"
    case findingsErrors = "uita.findings.errors"
    case findingsWarnings = "uita.findings.warnings"
    case faultsCount = "uita.faults.count"
    case faultsCaught = "uita.faults.caught"
}

/// An attribute value. There is no case for arbitrary text.
public enum AttributeValue: Sendable, Equatable {
    case int(Int)
    case bool(Bool)
    case name(Name)
    case token(Token)
}

/// A point in a span with its own attributes, such as one group of failed runs.
public struct SpanEvent: Sendable, Equatable {
    public var name: Name
    public var attributes: [AttributeKey: AttributeValue]

    public init(name: Name, attributes: [AttributeKey: AttributeValue]) {
        self.name = name
        self.attributes = attributes
    }

    public static let runFailure = Name("uita.run.failure")
}

/// One command or extension call, as it is stored and exported.
public struct Span: Sendable, Equatable {
    public var service: Service
    public var command: Name
    public var start: Date
    public var end: Date
    public var exitCode: Int?
    public var failureClass: FailureClass?
    public var errorType: Name?
    public var attributes: [AttributeKey: AttributeValue]
    public var events: [SpanEvent]

    public init(
        service: Service, command: Name, start: Date, end: Date? = nil, exitCode: Int? = nil,
        failureClass: FailureClass? = nil, errorType: Name? = nil,
        attributes: [AttributeKey: AttributeValue] = [:], events: [SpanEvent] = []
    ) {
        self.service = service
        self.command = command
        self.start = start
        self.end = end ?? start
        self.exitCode = exitCode
        self.failureClass = failureClass
        self.errorType = errorType
        self.attributes = attributes
        self.events = events
    }

    /// Records `error` as the span's outcome.
    public mutating func fail(with error: any Error) {
        let classified = ErrorClassification.of(error)
        errorType = classified.name
        failureClass = classified.failureClass
    }
}

/// An error of ours that names itself and says whose problem it is. Each conformance is an
/// exhaustive switch, so a new case can't compile until it is classified.
public protocol TelemetryClassified: Error {
    var telemetryName: Name { get }
    var failureClass: FailureClass { get }
}

extension ExtensionFailureKind {
    /// The kind of a failed step whose error has none of its own. A step reports a verdict in its
    /// reply and never throws one, so a thrown verdict is our defect.
    public init(_ failureClass: FailureClass) {
        self =
            switch failureClass {
            case .usage: .usageError
            case .environment: .environmentError
            case .tool, .verdict: .toolError
            }
    }
}

public enum ErrorClassification {
    public static func of(_ error: any Error) -> (name: Name, failureClass: FailureClass) {
        switch error {
        case let classified as any TelemetryClassified:
            (classified.telemetryName, classified.failureClass)
        case is DecodingError:
            (Name("DecodingError"), .tool)
        case is EncodingError:
            (Name("EncodingError"), .tool)
        case is URLError:
            (Name("URLError"), .environment)
        case is CancellationError:
            (Name("CancellationError"), .environment)
        case is CocoaError:
            (Name("CocoaError"), .environment)
        case is POSIXError:
            (Name("POSIXError"), .environment)
        default:
            (Name.other, .tool)
        }
    }
}

extension ArgumentError: TelemetryClassified {
    public var telemetryName: Name {
        name == "protocol" ? Name("ArgumentError.protocol") : Name("ArgumentError")
    }

    /// A protocol mismatch means amoo and the extension need matching versions; anything else is
    /// a flow's step argument.
    public var failureClass: FailureClass {
        name == "protocol" ? .environment : .usage
    }
}
