import ExtensionKit

/// The account, or accounts, an `auth.*` step acts on. A step takes exactly one of the arguments.
public enum AccountSelector: Sendable, Equatable {
    /// The arguments that select an account, as a flow spells them.
    public enum Argument: String, Sendable, CaseIterable {
        case email
        case uid
        case kind

        /// What `auth.routes` and `auth.generatedTests` call `step` with this selector:
        /// `delete_user`, `delete_user_by_uid`, `delete_user_by_kind`.
        func configKey(for step: String) -> String {
            self == .email ? step : "\(step)_by_\(rawValue)"
        }

        /// Every key `configKey(for:)` makes from this build's steps, with its selector.
        static let configKeys: [String: Argument] = Dictionary(
            uniqueKeysWithValues: AuthHandler.steps.flatMap { step in
                allCases.map { ($0.configKey(for: step), $0) }
            })
    }

    /// A kind of account a provider can list.
    public enum Kind: String, Sendable, CaseIterable {
        /// Signed in without any credential.
        case anonymous
    }

    case email(String)
    /// The provider's own id for the account.
    case uid(String)
    /// Every account of the kind in the run's own user pool.
    case kind(Kind)

    public var argument: Argument {
        switch self {
        case .email: .email
        case .uid: .uid
        case .kind: .kind
        }
    }

    /// The argument's value, as a route's path or a template takes it.
    var value: String {
        switch self {
        case .email(let email): email
        case .uid(let uid): uid
        case .kind(let kind): kind.rawValue
        }
    }

    /// The selector as a message names it.
    var description: String {
        "\(argument.rawValue) \(value)"
    }

    /// Reads the one selector among a step's arguments.
    init(from arguments: inout StepArguments) throws {
        let email = try arguments.optionalString(Argument.email.rawValue)
        let uid = try arguments.optionalString(Argument.uid.rawValue)
        let kind = try arguments.optionalString(Argument.kind.rawValue)
        switch (email, uid, kind) {
        case (let email?, nil, nil):
            self = .email(email)
        case (nil, let uid?, nil):
            self = .uid(uid)
        case (nil, nil, let name?):
            guard let kind = Kind(rawValue: name) else {
                throw ArgumentError(
                    name: Argument.kind.rawValue, reason: "must be \(Kind.allCases.map(\.rawValue).joined(separator: " or "))")
            }
            self = .kind(kind)
        default:
            throw ArgumentError(
                name: Argument.allCases.map(\.rawValue).joined(separator: ", "), reason: "give exactly one of them")
        }
    }
}
