import Foundation

/// The shape of a part of the per-app config. Each config type builds its own from an exhaustive
/// switch over its coding keys, so a key added without a schema entry doesn't compile. The same
/// description refuses unknown keys when a config loads and prints the published JSON Schema.
public indirect enum ConfigSchema: Sendable, Equatable {
    public struct Property: Sendable, Equatable {
        public var name: String
        public var schema: ConfigSchema
        public var required: Bool

        public init(_ name: String, _ schema: ConfigSchema, required: Bool = false) {
            self.name = name
            self.schema = schema
            self.required = required
        }
    }

    /// One shape of a tagged object: the tag's value and the properties that go with it.
    public struct Variant: Sendable, Equatable {
        public var tag: String
        public var properties: [Property]

        public init(_ tag: String, _ properties: [Property]) {
            self.tag = tag
            self.properties = properties
        }
    }

    case string(String, oneOf: [String]? = nil)
    case integer(String, minimum: Int? = nil, maximum: Int? = nil)
    case number(String, exclusiveMinimum: Double? = nil, maximum: Double? = nil)
    case boolean(String)
    /// Any JSON value.
    case any(String)
    case array(ConfigSchema, String)
    /// An object whose keys are free, each holding a value of one shape.
    case map(ConfigSchema, String)
    /// An object with known keys only.
    case object([Property], String)
    /// An object whose `tag` member picks its other keys.
    case tagged(tag: String, [Variant], String)

    /// A key this shape doesn't know, as a dotted path, with the keys its object takes.
    public struct UnknownKey: Sendable, Equatable {
        public var path: String
        public var expected: [String]

        public var message: String {
            "unknown key \(path)" + (expected.isEmpty ? "" : "; expected one of \(expected.sorted().joined(separator: ", "))")
        }
    }

    /// The keys a config holds where this shape knows none, in key order.
    public func unknownKeys(in value: JSONValue, at path: String = "") -> [UnknownKey] {
        switch (self, value) {
        case (.array(let item, _), .array(let values)):
            return values.enumerated().flatMap { item.unknownKeys(in: $0.element, at: "\(path)[\($0.offset)]") }
        case (.map(let item, _), .object(let members)):
            return members.keys.sorted().flatMap { item.unknownKeys(in: members[$0] ?? .null, at: Self.join(path, $0)) }
        case (.object(let properties, _), .object(let members)):
            return Self.unknownKeys(properties, members, path)
        case (.tagged(let tag, let variants, _), .object(let members)):
            guard case .string(let value) = members[tag], let variant = variants.first(where: { $0.tag == value }) else {
                return []
            }
            return Self.unknownKeys([Property(tag, .string(""))] + variant.properties, members, path)
        default:
            return []
        }
    }

    /// The JSON Schema (draft 2020-12) for this shape.
    public var jsonSchema: JSONValue {
        switch self {
        case .string(let description, let oneOf):
            var schema: [String: JSONValue] = ["type": .string("string")]
            if !description.isEmpty {
                schema["description"] = .string(description)
            }
            if let oneOf {
                schema["enum"] = .array(oneOf.map(JSONValue.string))
            }
            return .object(schema)
        case .integer(let description, let minimum, let maximum):
            var schema: [String: JSONValue] = ["type": .string("integer"), "description": .string(description)]
            if let minimum {
                schema["minimum"] = .number(Double(minimum))
            }
            if let maximum {
                schema["maximum"] = .number(Double(maximum))
            }
            return .object(schema)
        case .number(let description, let exclusiveMinimum, let maximum):
            var schema: [String: JSONValue] = ["type": .string("number"), "description": .string(description)]
            if let exclusiveMinimum {
                schema["exclusiveMinimum"] = .number(exclusiveMinimum)
            }
            if let maximum {
                schema["maximum"] = .number(maximum)
            }
            return .object(schema)
        case .boolean(let description):
            return .object(["type": .string("boolean"), "description": .string(description)])
        case .any(let description):
            return .object(["description": .string(description)])
        case .array(let item, let description):
            return .object(["type": .string("array"), "items": item.jsonSchema, "description": .string(description)])
        case .map(let item, let description):
            return .object([
                "type": .string("object"), "additionalProperties": item.jsonSchema, "description": .string(description),
            ])
        case .object(let properties, let description):
            return Self.objectSchema(properties, description: description)
        case .tagged(let tag, let variants, let description):
            return .object([
                "description": .string(description),
                "oneOf": .array(
                    variants.map { variant in
                        Self.objectSchema(
                            [Property(tag, .string("", oneOf: [variant.tag]), required: true)] + variant.properties,
                            description: nil)
                    }),
            ])
        }
    }

    private static func objectSchema(_ properties: [Property], description: String?) -> JSONValue {
        var schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(Dictionary(uniqueKeysWithValues: properties.map { ($0.name, $0.schema.jsonSchema) })),
            "additionalProperties": .bool(false),
        ]
        let required = properties.filter(\.required).map(\.name).sorted()
        if !required.isEmpty {
            schema["required"] = .array(required.map(JSONValue.string))
        }
        if let description {
            schema["description"] = .string(description)
        }
        return .object(schema)
    }

    private static func unknownKeys(_ properties: [Property], _ members: [String: JSONValue], _ path: String) -> [UnknownKey] {
        var found: [UnknownKey] = []
        for key in members.keys.sorted() {
            let member = members[key] ?? .null
            if let property = properties.first(where: { $0.name == key }) {
                found += property.schema.unknownKeys(in: member, at: join(path, key))
            } else {
                found.append(UnknownKey(path: join(path, key), expected: properties.map(\.name)))
            }
        }
        return found
    }

    private static func join(_ path: String, _ key: String) -> String {
        path.isEmpty ? key : "\(path).\(key)"
    }
}

/// A config type that describes its own keys.
public protocol ConfigSchemaDescribed {
    static var configSchema: ConfigSchema { get }
}

/// The per-app config file as a whole. Each extension reads its own sections and leaves the
/// others alone, so the top-level keys are listed here for both.
public enum PerAppConfig {
    public enum Source: String, CaseIterable, Sendable {
        case moq
        case auth

        public var variable: String { rawValue + "_config" }
        public var environmentVariable: String { "AMOO_EXT_" + rawValue.uppercased() + "_CONFIG" }

        public func selection(
            vars: [String: String], environment: [String: String]
        ) -> (name: String, path: String)? {
            if let path = vars[variable] {
                return (variable, path)
            }
            if self == .auth, let path = vars[Source.moq.variable] {
                return (Source.moq.variable, path)
            }
            return environment[environmentVariable].map { (environmentVariable, $0) }
        }
    }

    /// `$schema` lets an editor find the published schema.
    public static let schemaKey = "$schema"
    /// The section `amoo-ext-auth` reads.
    public static let authKey = "auth"
    /// The section `uita lint` reads.
    public static let lintKey = "lint"
    /// Every top-level key a per-app config may hold. A test keeps it equal to the moq keys plus
    /// `auth`, `lint` and `$schema`.
    public static let topLevelKeys: Set<String> = [schemaKey, "app", "server", "platforms", "generatedTests", authKey, lintKey]

    /// Unknown top-level keys, as messages.
    public static func unknownTopLevelKeys(in value: JSONValue) -> [String] {
        guard case .object(let members) = value else {
            return []
        }
        let expected = topLevelKeys.sorted().joined(separator: ", ")
        return members.keys.sorted().filter { !topLevelKeys.contains($0) }.map {
            "unknown key \($0); expected one of \(expected)"
        }
    }
}
