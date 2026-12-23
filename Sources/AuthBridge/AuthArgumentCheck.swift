import ExtensionKit

/// Reads an `auth.*` step's arguments, for a run, for `emit` and for `uita lint`, so the three
/// agree on what a step may pass.
public enum AuthArgumentCheck {
    /// The account, or accounts, the step acts on.
    static func selector(of tool: String, in arguments: [String: JSONValue]) throws -> AccountSelector {
        var parsed = StepArguments(arguments, accepted: StepCatalog.auth[tool])
        let selector = try AccountSelector(from: &parsed)
        try parsed.finish()
        return selector
    }

    /// The argument a run of `auth.<tool>` would refuse and why, or nil when its arguments parse
    /// or the tool isn't an auth step.
    public static func problem(tool: String, arguments: [String: JSONValue]) -> ArgumentError? {
        guard StepCatalog.auth[tool] != nil else {
            return nil
        }
        do {
            _ = try selector(of: tool, in: arguments)
            return nil
        } catch let error as ArgumentError {
            return error
        } catch {
            return nil
        }
    }
}
