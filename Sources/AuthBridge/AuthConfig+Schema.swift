import ExtensionKit
import Foundation

extension AuthConfig: ConfigSchemaDescribed {
    /// The `auth` section's keys. Each switch is exhaustive, so a key added to a type without an
    /// entry here doesn't compile.
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .provider:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string("Where account steps act.", oneOf: Provider.allCases.map(\.rawValue)),
                        required: true)
                case .host:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string("firebase-emulator: host:port of the emulator; falls back to \(hostEnvironmentVariable)."))
                case .projectId:
                    ConfigSchema.Property(key.rawValue, .string("firebase-emulator: the emulator project."))
                case .baseURL:
                    ConfigSchema.Property(key.rawValue, .string("test-routes: the backend as this Mac reaches it; loopback only."))
                case .sessionHeader:
                    ConfigSchema.Property(
                        key.rawValue, .string("test-routes: the header that names a run's own data set on the backend."))
                case .launchEnvironment:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(
                            .string("A launch value; may use {{sessionId}} and, with test-routes, {{baseURL}}."),
                            "test-routes, or firebase-emulator with tenantPerRun (where {{sessionId}} is the run's tenant): launch keys for the app."))
                case .routes:
                    ConfigSchema.Property(
                        key.rawValue, .map(Route.configSchema, "test-routes: a route per step name, for a step by email; <step>_by_uid and <step>_by_kind for the other selectors; plus \(releaseRoute)."))
                case .generatedTests:
                    ConfigSchema.Property(
                        key.rawValue,
                        .map(
                            generatedTestsSchema,
                            "Per platform (ios, android): the app's own helper per auth step in tests amoo generates, and who owns the test's tenant or session."))
                case .accounts:
                    ConfigSchema.Property(
                        key.rawValue,
                        .array(DeclaredAccount.configSchema, "firebase-emulator: accounts flow_start creates when they are missing."))
                case .runAccounts:
                    ConfigSchema.Property(
                        key.rawValue,
                        .array(
                            RunAccount.configSchema,
                            "firebase-emulator: accounts each run creates for itself, for steps that change or delete an account."))
                case .tenantPerRun:
                    ConfigSchema.Property(
                        key.rawValue,
                        .boolean(
                            "firebase-emulator: give each run a tenant of its own, with accounts and runAccounts in it; the app joins it through launchEnvironment's {{sessionId}}."
                        ))
                }
            },
            "Where the flow's account steps act (amoo-ext-auth).")
    }

    private static var generatedTestsSchema: ConfigSchema {
        let steps = AccountSelector.Argument.configKeys.sorted(by: { $0.key < $1.key }).map { key, selector in
            ConfigSchema.Property(
                key,
                .string(
                    "A one-line call to the app's helper; uses {{\(selector.rawValue)}}"
                        + (selector == .kind ? " and authSession, the test's own tenant or session id." : ".")))
        }
        return .object(
            [
                ConfigSchema.Property(
                    sessionOwnerKey,
                    .string(
                        "harness: the app's test harness makes the test's tenant or session, launches the app with launchEnvironment's values and ends it; needs sessionId. Absent: the generated test does.",
                        oneOf: [harnessOwner])),
                ConfigSchema.Property(
                    sessionIdKey,
                    .string(
                        "With session harness: a Swift or Kotlin expression for the harness's tenant or session id, a String; authSession returns it.")),
            ] + steps,
            "One platform's templates, by step name; <step>_by_uid and <step>_by_kind for a step by uid or kind.")
    }

    /// Unknown keys in the `auth` section and unknown top-level keys, as messages. The other
    /// sections are the moq extension's to check.
    static func unknownKeys(in data: Data) -> [String] {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(let members) = value else {
            return []
        }
        let topLevel = PerAppConfig.unknownTopLevelKeys(in: value)
        guard let auth = members[PerAppConfig.authKey] else {
            return topLevel
        }
        return topLevel + configSchema.unknownKeys(in: auth, at: PerAppConfig.authKey).map(\.message)
    }
}

extension AuthConfig.Route: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .method:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string("The HTTP method.", oneOf: AuthConfig.methods.sorted()),
                        required: true)
                case .path:
                    ConfigSchema.Property(key.rawValue, .string("The path; may hold {session} and {email}, or must hold {uid} or {kind} under a _by_uid or _by_kind key."), required: true)
                }
            },
            "One backend route.")
    }
}

extension AuthConfig.RunAccount: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .name:
                    ConfigSchema.Property(
                        key.rawValue,
                        .string("Lowercase letters, digits and _; the flow gets <name>_email and <name>_password."),
                        required: true)
                case .password:
                    ConfigSchema.Property(key.rawValue, .string("At least 6 characters, the emulator's minimum."), required: true)
                case .claims:
                    ConfigSchema.Property(
                        key.rawValue, .map(.any("A claim value."), "Custom claims, set as the account's custom attributes."))
                }
            },
            "An account each run creates for itself at flow start, with a fresh email.")
    }
}

extension AuthConfig.DeclaredAccount: ConfigSchemaDescribed {
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .email:
                    ConfigSchema.Property(key.rawValue, .string("The account's email."), required: true)
                case .password:
                    ConfigSchema.Property(key.rawValue, .string("At least 6 characters, the emulator's minimum."), required: true)
                case .claims:
                    ConfigSchema.Property(
                        key.rawValue, .map(.any("A claim value."), "Custom claims, set as the account's custom attributes."))
                }
            },
            "A test account the run makes sure exists before its first step.")
    }
}
