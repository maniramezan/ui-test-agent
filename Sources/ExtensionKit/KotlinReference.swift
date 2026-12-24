import Foundation

/// Reads of a generated test's own Kotlin properties inside a string literal.
public enum KotlinReference {
    /// `parts`, each already escaped for a Kotlin string literal, joined by reads of the property
    /// `name`: `$name`, or `${name}` where the text after it would continue the name.
    ///
    /// ktlint's `string-template` rule refuses braces that aren't needed. Each read is written
    /// here, never found in the finished literal, so an escaped `\${name}` in `parts` stays as it is.
    public static func joining(_ parts: [String], with name: String) -> String {
        guard let first = parts.first else {
            return ""
        }
        return parts.dropFirst().reduce(into: first) { result, part in
            let needsBraces = part.unicodeScalars.first.map(continuesName) ?? false
            result += (needsBraces ? "${\(name)}" : "$\(name)") + part
        }
    }

    /// Whether `scalar` can follow a letter in a Kotlin identifier: a letter, a letter number, a
    /// decimal digit or `_`.
    private static func continuesName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .letterNumber,
            .decimalNumber:
            true
        default:
            scalar == "_"
        }
    }
}
