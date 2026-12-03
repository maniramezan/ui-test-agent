import ExtensionKit

/// Reads an `auth.*` step's arguments, for a run, for `emit` and for `uita lint`, so the three
/// agree on what a step may pass.
public enum AuthArgumentCheck {
    /// The account the step acts on.
    static func email(of tool: String, in arguments: [String: JSONValue]) throws -> String {
        var parsed = StepArguments(arguments, accepted: StepCatalog.auth[tool])
        let email = try parsed.string("email")
        try parsed.finish()
        return email
    }

    /// The argument a run of `auth.<tool>` would refuse and why, or nil when its arguments parse
    /// or the tool isn't an auth step.
    public static func problem(tool: String, arguments: [String: JSONValue]) -> ArgumentError? {
        guard StepCatalog.auth[tool] != nil else {
            return nil
        }
        do {
            _ = try email(of: tool, in: arguments)
            return nil
        } catch let error as ArgumentError {
            return error
        } catch {
            return nil
        }
    }
}
