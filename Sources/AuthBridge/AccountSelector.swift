import ExtensionKit

/// The account, or accounts, an `auth.*` step acts on. A step takes exactly one of the arguments.
public enum AccountSelector: Sendable, Equatable {
    /// The arguments that select an account, as a flow spells them.
    public enum Argument: String, Sendable, CaseIterable {
        case email
        case uid
        case kind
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

    /// The selector as a message names it.
    var description: String {
        switch self {
        case .email(let email): "email \(email)"
        case .uid(let uid): "uid \(uid)"
        case .kind(let kind): "kind \(kind.rawValue)"
        }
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
