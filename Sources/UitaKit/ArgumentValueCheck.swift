import AuthBridge
import ExtensionKit
import Foundation
import MoqBridge
import OSLog
import SwiftCommons

/// Finds `moq.*` and `auth.*` argument values their extension would refuse when the step runs,
/// such as `headers` given as an object, by parsing them exactly as a run does. Reports the first
/// problem of each step, as a run would. A `since` naming no mark is `undefined-mark`'s to report,
/// so it is taken as a mark here.
public enum ArgumentValueCheck {
    private static let logger = Logger.forType(subsystem: "UITestAgent", ArgumentValueCheck.self)
    static let rule = "invalid-argument"

    public static func findings(_ flow: Flow) async -> [Finding] {
        let marks = Set(
            flow.steps.filter { $0.extensionPrefix == "moq" && $0.localTool == "mark" }
                .compactMap { flow.string("name", of: $0) })
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() {
            guard let prefix = step.extensionPrefix,
                let accepted = StepCatalog.arguments(of: step.localTool, in: prefix),
                let known = resolved((step.arguments ?? [:]).filter { accepted.contains($0.key) }, in: flow)
            else {
                continue
            }
            var named = marks
            if case .string(let since) = known["since"], Double(since) == nil {
                named.insert(since)
            }
            let problem: ArgumentError?
            switch prefix {
            case "moq":
                problem = await MoqArgumentCheck.problem(tool: step.localTool, arguments: known, marks: named)
            case "auth":
                problem = AuthArgumentCheck.problem(tool: step.localTool, arguments: known)
            default:
                problem = nil
            }
            guard let problem else {
                continue
            }
            findings.append(
                Finding(
                    rule: rule, severity: .error, step: index + 1,
                    message: "\(step.tool), argument \(problem.name): \(problem.reason). amoo-ext-\(prefix) refuses it when the step runs."))
        }
        logger.infoPublic("Checked extension argument values findings=\(findings.count)")
        return findings
    }

    /// The arguments with the flow's `vars` filled in; nil when a `${name}` is left, since its
    /// value only exists at run time.
    static func resolved(_ arguments: [String: JSONValue], in flow: Flow) -> [String: JSONValue]? {
        var result: [String: JSONValue] = [:]
        for (name, value) in arguments {
            guard let filled = resolved(value, in: flow) else {
                return nil
            }
            result[name] = filled
        }
        return result
    }

    private static func resolved(_ value: JSONValue, in flow: Flow) -> JSONValue? {
        switch value {
        case .string(let text):
            return flow.resolved(text).map(JSONValue.string)
        case .array(let items):
            var filled: [JSONValue] = []
            for item in items {
                guard let item = resolved(item, in: flow) else {
                    return nil
                }
                filled.append(item)
            }
            return .array(filled)
        case .object(let fields):
            return resolved(fields, in: flow).map(JSONValue.object)
        case .number, .bool, .null:
            return value
        }
    }
}
