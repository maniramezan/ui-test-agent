import AuthBridge
import ExtensionKit
import Foundation
import MoqBridge

/// The per-app config file as one document: the moq sections, the `auth` and `lint` sections and
/// `$schema`.
public enum AppConfigDocument {
    /// Where the published schema lives in this repo.
    public static let schemaPath = "schemas/app-config.schema.json"

    /// No section is required at the top: `amoo-ext-moq` needs `app`, `server` and `platforms`,
    /// `amoo-ext-auth` only `auth`.
    public static var schema: ConfigSchema {
        guard case .object(let moq, _) = AppConfig.configSchema else {
            preconditionFailure("AppConfig's schema is an object")
        }
        let properties =
            [ConfigSchema.Property(PerAppConfig.schemaKey, .string("The JSON Schema this file follows, for editors."))]
            + moq.map { ConfigSchema.Property($0.name, $0.schema) }
            + [ConfigSchema.Property(PerAppConfig.authKey, AuthConfig.configSchema)]
            + [ConfigSchema.Property(PerAppConfig.lintKey, LintConfig.configSchema)]
        return .object(
            properties,
            "One app's per-app config for ui-test-agent's extensions and uita. amoo-ext-moq needs app, server and platforms; amoo-ext-auth needs auth; uita lint reads lint."
        )
    }

    /// The published JSON Schema, as the file in `schemaPath` holds it.
    public static var jsonSchema: String {
        guard case .object(var members) = schema.jsonSchema else {
            preconditionFailure("The document's schema is an object")
        }
        members["$schema"] = .string("https://json-schema.org/draft/2020-12/schema")
        members["title"] = .string("ui-test-agent per-app config")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(JSONValue.object(members))) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Everything wrong with the config file at `url`, empty when both extensions can use it.
    /// Unknown keys come first; the extensions' own checks run once the keys are known, for each
    /// section the file has.
    public static func problems(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(let members) = value else {
            return ["not a JSON object"]
        }
        let unknown = schema.unknownKeys(in: value).map(\.message)
        guard unknown.isEmpty else {
            return unknown
        }
        var problems: [String] = []
        // `app` alone names the app for an auth-only file; the moq sections start at `server`.
        if !Set(AppConfig.sectionKeys).subtracting(["app"]).isDisjoint(with: members.keys) {
            do {
                _ = try AppConfig.load(from: url)
            } catch let error as BridgeError {
                if case .configInvalid(_, let found) = error {
                    problems += found
                } else {
                    problems.append(error.localizedDescription)
                }
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        if members[PerAppConfig.lintKey] != nil {
            do {
                _ = try LintConfig.load(from: url)
            } catch DecodingError.typeMismatch(_, let context) {
                let path = context.codingPath.map(\.stringValue).joined(separator: ".")
                problems.append(path == PerAppConfig.lintKey ? "lint must be an object" : "\(path) must be true or false")
            } catch {
                problems.append("lint: \(error.localizedDescription)")
            }
        }
        if members[PerAppConfig.authKey] != nil {
            do {
                _ = try AuthConfig.load(from: url)
            } catch let error as AuthError {
                if case .configInvalid(_, let found) = error {
                    problems.append(found)
                } else {
                    problems.append(error.localizedDescription)
                }
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        return problems
    }
}
