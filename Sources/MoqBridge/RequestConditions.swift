import Foundation

/// One `body` item of `moq.assert_request`: a JSONPath plus the operators the selected nodes must
/// satisfy, as moqserver's `BodyPredicate` and the clients' `MoqBodyExpectation`.
///
/// Flow keys are snake_case and map word for word to the server's camelCase. Values keep the JSON
/// type the flow wrote: `"5"` stays a string and `5` a number, since a body condition compares
/// types. Only the shape is checked here; the server checks the path and how operators combine.
struct BodyCondition: Equatable {
    /// An operator as the flow names it, in the order a generated test chains them.
    enum Operator: String, CaseIterable {
        case present
        case equals
        case `in`
        case contains
        case startsWith = "starts_with"
        case endsWith = "ends_with"
        case matchesRegex = "matches_regex"
        case gt
        case gte
        case lt
        case lte
        case type
        case length
        case fingerprintOf = "fingerprint_of"

        /// The key moqserver reads.
        var wire: String {
            switch self {
            case .startsWith: "startsWith"
            case .endsWith: "endsWith"
            case .matchesRegex: "matchesRegex"
            case .fingerprintOf: "fingerprintOf"
            default: rawValue
            }
        }
    }

    static let jsonTypes = ["string", "number", "integer", "boolean", "null", "object", "array"]
    static let quantifiers = ["any", "all", "none"]
    /// 2^53: from here a `Double` can't hold every whole number, so an operand could change on the way.
    static let exactLimit = 9_007_199_254_740_992.0

    let path: String
    /// The operators set, in `Operator` order.
    let operators: [(Operator, JSONValue)]
    /// `all` or `none`; `any`, the default, is not sent, as the Swift client never sends it.
    let quantifier: String?
    let ignoreCase: Bool

    static func == (lhs: BodyCondition, rhs: BodyCondition) -> Bool {
        lhs.path == rhs.path && lhs.quantifier == rhs.quantifier && lhs.ignoreCase == rhs.ignoreCase
            && lhs.operators.map(\.0) == rhs.operators.map(\.0) && lhs.operators.map(\.1) == rhs.operators.map(\.1)
    }

    /// The query's `body` field.
    var wire: JSONValue {
        var fields: [String: JSONValue] = ["path": .string(path)]
        for (op, value) in operators {
            fields[op.wire] = value
        }
        fields["quantifier"] = quantifier.map(JSONValue.string)
        fields["ignoreCase"] = ignoreCase ? .bool(true) : nil
        return .object(fields)
    }

    static func parse(_ items: [JSONValue]) throws -> [BodyCondition] {
        try items.enumerated().map { index, item in try parse(item, label: "body[\(index)]") }
    }

    private static let camelCaseSpellings = [
        "startsWith": "starts_with", "endsWith": "ends_with", "matchesRegex": "matches_regex",
        "fingerprintOf": "fingerprint_of", "ignoreCase": "ignore_case",
    ]

    private static func parse(_ item: JSONValue, label: String) throws -> BodyCondition {
        guard case .object(let fields) = item, case .string(let path) = fields["path"], !path.isEmpty else {
            throw BridgeError.invalidArgument(name: label, reason: "needs a non-empty path, e.g. \"$.type\"")
        }
        var found: [Operator: JSONValue] = [:]
        var quantifier: String?
        var ignoreCase = false
        for (key, value) in fields where key != "path" {
            let name = "\(label).\(key)"
            if key == "ignore_case" {
                guard case .bool(let flag) = value else {
                    throw BridgeError.invalidArgument(name: name, reason: "must be true or false")
                }
                ignoreCase = flag
                continue
            }
            if key == "quantifier" {
                guard case .string(let text) = value, quantifiers.contains(text) else {
                    throw BridgeError.invalidArgument(name: name, reason: "must be any, all or none")
                }
                quantifier = text == "any" ? nil : text
                continue
            }
            if let snake = camelCaseSpellings[key] {
                throw BridgeError.invalidArgument(name: name, reason: "flow arguments are snake_case; write \(snake)")
            }
            guard let op = Operator(rawValue: key) else {
                throw BridgeError.invalidArgument(
                    name: name,
                    reason:
                        "not a body operator; use present, equals, in, contains, starts_with, ends_with, matches_regex, gt, gte, lt, lte, type, length, fingerprint_of, ignore_case or quantifier"
                )
            }
            try check(op, value, name: name)
            found[op] = value
        }
        guard !found.isEmpty else {
            throw BridgeError.invalidArgument(
                name: label, reason: "needs an operator; present: true checks that the path selects something")
        }
        let operators = Operator.allCases.compactMap { op in found[op].map { (op, $0) } }
        return BodyCondition(path: path, operators: operators, quantifier: quantifier, ignoreCase: ignoreCase)
    }

    private static func check(_ op: Operator, _ value: JSONValue, name: String) throws {
        switch (op, value) {
        case (.present, .bool):
            return
        case (.present, _):
            throw BridgeError.invalidArgument(name: name, reason: "must be true or false")
        case (.equals, _):
            try checkExact(value, name: name)
        case (.in, .array):
            try checkExact(value, name: name)
        case (.in, _):
            throw BridgeError.invalidArgument(name: name, reason: "must be an array")
        case (.contains, .string), (.startsWith, .string), (.endsWith, .string), (.matchesRegex, .string),
            (.fingerprintOf, .string):
            return
        case (.contains, _), (.startsWith, _), (.endsWith, _), (.matchesRegex, _), (.fingerprintOf, _):
            throw BridgeError.invalidArgument(name: name, reason: "must be a string")
        case (.gt, .string), (.gte, .string), (.lt, .string), (.lte, .string):
            return
        case (.gt, .number), (.gte, .number), (.lt, .number), (.lte, .number):
            try checkExact(value, name: name)
        case (.gt, _), (.gte, _), (.lt, _), (.lte, _):
            throw BridgeError.invalidArgument(name: name, reason: "must be a number or a string")
        case (.type, .string(let text)) where jsonTypes.contains(text):
            return
        case (.type, _):
            throw BridgeError.invalidArgument(
                name: name, reason: "must be one of \(jsonTypes.joined(separator: ", "))")
        case (.length, .number(let number)) where number >= 0 && number.rounded() == number
            && number <= Double(Int32.max):
            return
        case (.length, _):
            throw BridgeError.invalidArgument(name: name, reason: "must be a whole number from 0 to \(Int32.max)")
        }
    }

    /// Refuses a number the bridge can't carry exactly, at any depth.
    private static func checkExact(_ value: JSONValue, name: String) throws {
        switch value {
        case .number(let number) where abs(number) >= exactLimit:
            throw BridgeError.invalidArgument(
                name: name, reason: "holds a number of 2^53 or more, or -2^53 or less, which the bridge can't carry exactly")
        case .array(let items):
            try items.forEach { try checkExact($0, name: name) }
        case .object(let members):
            try members.values.forEach { try checkExact($0, name: name) }
        default:
            return
        }
    }
}

/// One `distinct` or `increasing` key: `header:<name>`, `query:<name>`, `claim:<name>` or
/// `body:<path>`, sent as the flow wrote it, as the clients' `MoqRequestKey`.
struct RequestKey: Equatable {
    static let sources = ["header", "query", "claim", "body"]

    let source: String
    let name: String

    var wire: JSONValue { .string("\(source):\(name)") }

    static func parse(_ items: [JSONValue], argument: String) throws -> [RequestKey] {
        try items.enumerated().map { index, item in
            let label = "\(argument)[\(index)]"
            let usage = "use header:<name>, query:<name>, claim:<name> or body:<path>"
            guard case .string(let text) = item else {
                throw BridgeError.invalidArgument(name: label, reason: "must be a string; \(usage)")
            }
            guard let colon = text.firstIndex(of: ":"), sources.contains(String(text[..<colon])),
                text.index(after: colon) < text.endIndex
            else {
                throw BridgeError.invalidArgument(name: label, reason: "'\(text)' is not a key; \(usage)")
            }
            return RequestKey(source: String(text[..<colon]), name: String(text[text.index(after: colon)...]))
        }
    }
}
