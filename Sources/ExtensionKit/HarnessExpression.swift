import Foundation

/// A Swift or Kotlin expression from the per-app config that names something the app's own test
/// harness provides, for the code of a generated test.
public enum HarnessExpression {
    /// The expression as a member access can follow it: as written when it is a plain name, member
    /// or call chain, else in parentheses so what follows binds to all of it.
    public static func grouped(_ expression: String) -> String {
        let expression = expression.trimmingCharacters(in: .whitespaces)
        let chain = /[A-Za-z_][A-Za-z0-9_]*(\(\))?(\.[A-Za-z_][A-Za-z0-9_]*(\(\))?)*/
        return expression.wholeMatch(of: chain) != nil ? expression : "(\(expression))"
    }

    /// The `try` or `await` the expression starts with, or nil.
    public static func leadingEffect(of expression: String) -> String? {
        (expression.trimmingCharacters(in: .whitespaces).prefixMatch(of: /(try|await)(?!\w)/)?.output.1).map(String.init)
    }
}
