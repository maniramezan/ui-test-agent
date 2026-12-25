import ExtensionKit
import Foundation

extension AppConfig: ConfigSchemaDescribed {
    /// The keys `amoo-ext-moq` reads. Each switch is exhaustive, so a key added to a type without
    /// an entry here doesn't compile.
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .app:
                    ConfigSchema.Property(key.rawValue, .string("The app's name, for messages."), required: true)
                case .server:
                    ConfigSchema.Property(key.rawValue, Server.configSchema, required: true)
                case .platforms:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(PlatformConfig.configSchema, "Per platform (ios, android): how the app reaches moqserver."),
                        required: true)
                case .generatedTests:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(
                            GeneratedTests.configSchema,
                            "Per platform (ios, android): who owns the moqserver session in tests amoo generates. Absent: the generated test owns it."
                        ))
                }
            },
            "The moqserver part of the per-app config.")
    }

    /// The top-level keys this extension reads.
    public static var sectionKeys: [String] { CodingKeys.allCases.map(\.rawValue) }

    static let noMoqSections =
        "no moq sections (server, platforms), which only a config for mocked runs has; check one with just an auth section with `uita doctor --config <file>`"

    /// Whether the file is meant for this extension: `app` alone names the app for an auth-only file.
    /// True for a file that isn't a JSON object, which has a problem of its own.
    static func hasMoqSections(in data: Data) -> Bool {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(let members) = value else {
            return true
        }
        return !Set(sectionKeys).subtracting([CodingKeys.app.rawValue]).isDisjoint(with: members.keys)
    }

    /// Unknown keys anywhere in the file's moq sections, and unknown top-level keys, as messages.
    /// The `auth` section is the auth extension's to check.
    static func unknownKeys(in data: Data) -> [String] {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(var members) = value else {
            return []
        }
        let topLevel = PerAppConfig.unknownTopLevelKeys(in: value)
        for key in members.keys where !CodingKeys.allCases.map(\.rawValue).contains(key) {
            members[key] = nil
        }
        return topLevel + configSchema.unknownKeys(in: .object(members)).map(\.message)
    }
}

extension AppConfig.Server: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .port:
                    ConfigSchema.Property(
                        key.rawValue, .integer(
                            "The port moqserver serves on.", minimum: ServerAddress.ports.lowerBound,
                            maximum: ServerAddress.ports.upperBound), required: true)
                case .adminHost:
                    ConfigSchema.Property(key.rawValue, .string(
                            "The host of moqserver's admin API: a hostname, an IPv4 address or an IPv6 address in brackets."), required: true)
                case .readinessPath:
                    ConfigSchema.Property(
                        key.rawValue, .string("A path that answers once moqserver is ready, starting with /."), required: true)
                case .readinessTimeoutSeconds:
                    ConfigSchema.Property(
                        key.rawValue, .number(
                            "How long to wait for readiness, in seconds.", exclusiveMinimum: 0,
                            maximum: maximumReadinessTimeoutSeconds), required: true)
                case .adminAuth:
                    ConfigSchema.Property(key.rawValue, AdminAuth.configSchema, required: true)
                }
            },
            "Where moqserver listens and how to reach its admin API.")
    }
}

extension AdminAuth: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        func property(_ key: CodingKeys) -> ConfigSchema.Property? {
            switch key {
            case .kind:
                nil
            case .tokenEnv:
                ConfigSchema.Property(
                    key.rawValue, .string("The environment variable holding the bearer token."), required: true)
            case .header:
                ConfigSchema.Property(key.rawValue, .string("The header the API key goes in."), required: true)
            case .valueEnv:
                ConfigSchema.Property(
                    key.rawValue, .string("The environment variable holding the API key."), required: true)
            }
        }
        return .tagged(
            tag: CodingKeys.kind.rawValue,
            [
                ConfigSchema.Variant("none", []),
                ConfigSchema.Variant("bearer", [CodingKeys.tokenEnv].compactMap(property)),
                ConfigSchema.Variant("apiKey", [CodingKeys.header, .valueEnv].compactMap(property)),
            ],
            "How the bridge authenticates to moqserver's admin API; credentials are named by environment variable.")
    }
}

extension AppConfig.PlatformConfig: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .appHost:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string(
                            "The host the app reaches moqserver at (10.0.2.2 from an Android emulator): a hostname, an IPv4 address or an IPv6 address in brackets."),
                        required: true)
                case .requireSession:
                    ConfigSchema.Property(
                        key.rawValue, .boolean("Advisory: whether this platform's moqserver should serve with --require-session. The bridge can't set the flag."),
                        required: true)
                case .launchEnvironment:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(.string("A launch value; may use {{baseURL}} and {{sessionId}}."), "Launch keys and values."),
                        required: true)
                }
            },
            "How the app on one platform reaches moqserver.")
    }
}

extension AppConfig.GeneratedTests: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .session:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string(
                            "Who opens and closes the session in a generated test.",
                            oneOf: SessionOwner.allCases.map(\.rawValue)),
                        required: true)
                case .client:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string(
                            "With harness: a Swift or Kotlin expression for the harness's blocking MoqClient for this test's session."
                        ))
                case .timeouts:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(
                            .string("The code for that timeout, in the client's unit: seconds (TimeInterval) in Swift, milliseconds (Long) in Kotlin."),
                            "A step's recorded timeout_ms, as a whole number, to the code the generated test writes in its place."))
                }
            },
            "Who owns the moqserver session in tests amoo generates for one platform.")
    }
}
