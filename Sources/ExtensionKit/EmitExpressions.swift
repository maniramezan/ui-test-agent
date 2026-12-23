import Foundation

/// Protocol 2 of `emit` (amoo `3068130`, docs/flow-extensions.md "Variables as code"): argument values
/// the generated test reads from the app's own code, such as a test account's email.
///
/// An emitter writes each value as an ordinary string literal. So before it runs, every value amoo
/// sent code for becomes a placeholder string; afterwards each placeholder, written as a whole
/// string literal, becomes that code. A placeholder written anywhere else (inside a longer literal,
/// as part of a name, parsed as a number) can't take code, and the step is refused.
public struct EmitExpressions: Sendable {
    /// Placeholder text to the code amoo sent and the pointer it came from.
    private let codes: [String: (code: String, pointer: String)]

    /// No expressions: what a protocol-1 request, or a step without `expressions`, carries.
    public static let none = EmitExpressions(codes: [:])

    private init(codes: [String: (code: String, pointer: String)]) {
        self.codes = codes
    }

    public var isEmpty: Bool { codes.isEmpty }

    /// The step's arguments with each value `expressions` names replaced by a placeholder, and the
    /// expressions to put back.
    /// - Throws: when a pointer names no string value in the arguments.
    public static func preparing(_ step: EmitRequest.Step) throws -> (EmitRequest.Step, EmitExpressions) {
        guard let expressions = step.expressions, !expressions.isEmpty else {
            return (step, .none)
        }
        var arguments = JSONValue.object(step.arguments ?? [:])
        var codes: [String: (code: String, pointer: String)] = [:]
        for (index, pointer) in expressions.keys.sorted().enumerated() {
            let placeholder = "\(prefix)\(index)\(suffix)"
            guard let tokens = Self.tokens(of: pointer),
                let replaced = Self.replacing(in: arguments, at: tokens[...], with: placeholder)
            else {
                throw ArgumentError(
                    name: pointer, reason: "amoo sent code for it, but the step has no text value there")
            }
            arguments = replaced
            codes[placeholder] = (expressions[pointer] ?? "", pointer)
        }
        guard case .object(let fields) = arguments else {
            return (step, .none)
        }
        var prepared = step
        prepared.arguments = fields
        return (prepared, EmitExpressions(codes: codes))
    }

    /// Whether `text` is a placeholder, for an emitter that must wrap a string literal by type
    /// (Swift's `MoqJSONValue` takes `.string(…)` around a `String` expression).
    public static func isPlaceholder(_ text: String) -> Bool {
        text.hasPrefix(prefix) && text.hasSuffix(suffix)
    }

    /// `reply` with each placeholder's quoted literal replaced by its code.
    /// - Returns: a refusal naming the argument when a placeholder appears anywhere but as a whole
    ///   string literal, or not at all.
    public func placing(in reply: EmitReply) -> EmitReply {
        guard !isEmpty, reply.ok != false else {
            return reply
        }
        var placed = reply
        var lines = reply.lines ?? []
        for (placeholder, entry) in codes {
            let quoted = "\"\(placeholder)\""
            let written = lines.contains { $0.contains(quoted) }
            lines = lines.map { $0.replacingOccurrences(of: quoted, with: entry.code) }
            let elsewhere =
                lines.contains { $0.contains(placeholder) }
                || (reply.members ?? []).contains { $0.contains(placeholder) }
                || (reply.imports ?? []).contains { $0.contains(placeholder) }
            guard written, !elsewhere else {
                return .unsupported(
                    "\(entry.pointer) comes from code in the generated test (varExpressions), but this step writes that argument as part of other code, so it needs a literal value")
            }
        }
        placed.lines = lines
        return placed
    }

    /// `message` with each placeholder named by its argument, for a refusal the emitter raised
    /// while reading a placeholder as a value of another type.
    public func describing(_ message: String) -> String {
        guard !isEmpty else {
            return message
        }
        let named = codes.reduce(message) { text, entry in
            text.replacingOccurrences(of: entry.key, with: "code for \(entry.value.pointer)")
        }
        // Only when the refusal is about an argument that carries code, as a top-level name
        // ("Argument times: …") or a pointer.
        let involved = codes.values.map(\.pointer).filter { pointer in
            let top = Self.tokens(of: pointer)?.first ?? pointer
            return message.contains(pointer) || message.contains("Argument \(top):") || message.contains("\(top):")
        }
        guard !involved.isEmpty else {
            return named
        }
        let list = involved.sorted().joined(separator: ", ")
        return named
            + ". \(list) \(involved.count == 1 ? "comes" : "come") from code in the generated test (varExpressions), and an argument read as a number, a boolean or a name needs a literal value"
    }

    // Letters and digits only, so no language's string escaping changes them, and
    // random per process, so no literal in a flow or a config can be one.
    private static let prefix = "AMOOEXPR" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "N"
    private static let suffix = "X7Q3"

    /// An RFC 6901 pointer's reference tokens, `~1` read as `/` and `~0` as `~`; nil when the
    /// pointer doesn't start at the root.
    public static func tokens(of pointer: String) -> [String]? {
        guard pointer.hasPrefix("/") else {
            return nil
        }
        return pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    private static func replacing(in value: JSONValue, at tokens: ArraySlice<String>, with text: String) -> JSONValue? {
        guard let token = tokens.first else {
            guard case .string = value else {
                return nil
            }
            return .string(text)
        }
        let rest = tokens.dropFirst()
        switch value {
        case .object(var fields):
            guard let child = fields[token], let replaced = replacing(in: child, at: rest, with: text) else {
                return nil
            }
            fields[token] = replaced
            return .object(fields)
        case .array(var items):
            guard let index = Int(token), items.indices.contains(index),
                let replaced = replacing(in: items[index], at: rest, with: text)
            else {
                return nil
            }
            items[index] = replaced
            return .array(items)
        default:
            return nil
        }
    }
}
