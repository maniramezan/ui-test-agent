import Foundation

/// amoo's `emit` request (mobile-testing docs/flow-extensions.md, "Generated tests"): asks an
/// extension for the test code of its setup, its teardown, or one of its steps.
public struct EmitRequest: Decodable, Sendable {
    public struct Step: Decodable, Sendable {
        public var tool: String
        public var arguments: [String: JSONValue]?
        /// Protocol 2: a JSON Pointer into `arguments` to the code, in the request's framework,
        /// that holds the whole value there (a bare expression or a complete string literal).
        public var expressions: [String: String]?
        /// Protocol 2: the same pointers to `whole` or `interpolated`.
        public var expressionForms: [String: String]?

        enum CodingKeys: String, CodingKey {
            case tool
            case arguments
            case expressions
            case expressionForms = "expression_forms"
        }

        public init(
            tool: String, arguments: [String: JSONValue]? = nil, expressions: [String: String]? = nil,
            expressionForms: [String: String]? = nil
        ) {
            self.tool = tool
            self.arguments = arguments
            self.expressions = expressions
            self.expressionForms = expressionForms
        }
    }

    public var `protocol`: Int
    /// The versions amoo reads an `emit` reply in (amoo `3068130`); nil from older builds, which
    /// read version 1 only.
    public var protocols: [Int]?
    public var verb: String
    /// `xcuitest`, `espresso` or `compose`.
    public var framework: String

    /// Whether the framework's tests are Kotlin (`espresso`, `compose`) rather than Swift.
    public var isKotlin: Bool {
        framework == "espresso" || framework == "compose"
    }

    /// Whether the app's test context says its harness, not amoo's generated code, launches the
    /// app: `harnessLaunchesApp` for XCUITest, a `launchWrapper` for Espresso and Compose (amoo
    /// `1da5c33` launches through it in both).
    public var harnessLaunchesApp: Bool {
        guard case .object(let context) = testContext else {
            return false
        }
        if framework == "xcuitest" {
            return context["harnessLaunchesApp"] == .bool(true)
        }
        if isKotlin, case .string(let wrapper) = context["launchWrapper"] {
            return !wrapper.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    /// Whether a Kotlin test's launch keys go back to amoo as `launch_environment` (protocol 2,
    /// amoo `3068130`), rather than through the extension's own lifecycle callback. amoo must read
    /// protocol 2; a `launchWrapper`, even an empty one, must have `{{extras}}`, or amoo stops
    /// generation; and the context must name no `relaunchHelper`, since a relaunch through the
    /// app's helper may build a fresh intent, which only a callback reaches.
    public var placesKotlinLaunchEnvironment: Bool {
        guard isKotlin, replyProtocol == 2 else {
            return false
        }
        guard case .object(let context) = testContext else {
            return true
        }
        if case .string = context["relaunchHelper"] {
            return false
        }
        if case .string(let wrapper) = context["launchWrapper"] {
            return wrapper.contains("{{extras}}")
        }
        return true
    }

    public var platform: String?
    /// `setup`, `teardown` or `step`.
    public var phase: String
    /// The app's test context, as amoo read it; nil when the app has none.
    public var testContext: JSONValue?
    /// The flow's `vars` plus `amoo generate test --var` overrides: what `flow_start` gets from
    /// `amoo flow`. Nil from amoo builds that don't send it.
    public var vars: [String: String]?
    public var step: Step?
    /// Protocol 2: flow variables the test context maps to code; each is absent from `vars`.
    public var varExpressions: [String: String]?

    /// The version this extension answers in: 2 when amoo reads it, else 1.
    public var replyProtocol: Int {
        protocols?.contains(2) == true ? 2 : 1
    }

    /// A refusal when one of `names`, the variables an extension reads its config from while the
    /// test is written, is mapped to code: amoo then leaves it out of `vars`, and the extension
    /// would quietly fall back to another config.
    public func refusingMappedConfig(_ names: [String]) -> EmitReply? {
        guard let mapped = names.first(where: { varExpressions?[$0] != nil }) else {
            return nil
        }
        return .unsupported(
            "\(mapped) is mapped to code in the test context's varExpressions, but the extension reads its config from it while the test is written; give it a literal value")
    }

    enum CodingKeys: String, CodingKey {
        case `protocol`
        case protocols
        case varExpressions = "var_expressions"
        case verb
        case framework
        case platform
        case phase
        case testContext = "test_context"
        case vars
        case step
    }

    public init(
        framework: String, platform: String? = nil, phase: String, testContext: JSONValue? = nil,
        vars: [String: String]? = nil, step: Step? = nil, protocols: [Int]? = nil,
        varExpressions: [String: String]? = nil
    ) {
        self.protocol = 1
        self.protocols = protocols
        self.varExpressions = varExpressions
        self.verb = "emit"
        self.framework = framework
        self.platform = platform
        self.phase = phase
        self.testContext = testContext
        self.vars = vars
        self.step = step
    }
}

/// The code for one `emit` request. `ok: false` with a message means this part can't be written
/// for the framework, and amoo stops generation naming it.
public struct EmitReply: Encodable, Sendable, Equatable {
    public var `protocol` = 1
    public var ok: Bool?
    public var message: String?
    /// Modules (Swift) or fully qualified names (Kotlin) to import.
    public var imports: [String]?
    /// Declarations on the test class.
    public var members: [String]?
    /// The phase's statements.
    public var lines: [String]?
    /// `throws` and/or `async`: what the surrounding function needs.
    public var requires: [String]?
    /// Protocol 2, setup only: a launch key to the code for its value, which amoo sets where the
    /// test launches the app.
    public var launchEnvironment: [String: String]?

    enum CodingKeys: String, CodingKey {
        case `protocol`
        case ok
        case message
        case imports
        case members
        case lines
        case requires
        case launchEnvironment = "launch_environment"
    }

    public init(
        ok: Bool? = nil, message: String? = nil, imports: [String]? = nil, members: [String]? = nil,
        lines: [String]? = nil, requires: [String]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.imports = imports
        self.members = members
        self.lines = lines
        self.requires = requires
    }

    public static func unsupported(_ message: String) -> EmitReply {
        EmitReply(ok: false, message: message)
    }
}
