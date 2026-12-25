extension DecodingError {
    /// What a config file got wrong, in words for the person who wrote it: the key's path from the
    /// top, then the problem.
    package var problem: String {
        switch self {
        case .keyNotFound(let key, let context):
            "\(Self.path(context.codingPath + [key])) is missing"
        case .valueNotFound(_, let context), .typeMismatch(_, let context):
            Self.located(context)
        case .dataCorrupted(let context):
            context.codingPath.isEmpty ? "not valid JSON" : Self.located(context)
        @unknown default:
            "can't be read"
        }
    }

    private static func located(_ context: Context) -> String {
        context.codingPath.isEmpty
            ? context.debugDescription : "\(path(context.codingPath)): \(context.debugDescription)"
    }

    /// `platforms.ios.appHost`, and `accounts[0].email` for an array's item.
    private static func path(_ keys: [any CodingKey]) -> String {
        keys.reduce(into: "") { path, key in
            if let index = key.intValue {
                path += "[\(index)]"
            } else {
                path += path.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
    }
}
