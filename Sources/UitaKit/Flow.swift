import ExtensionKit
import Foundation
import TelemetryKit

/// An amoo flow file (`*.amoo.json`), as far as `uita` needs to read it.
public struct Flow: Decodable, Sendable, Equatable {
    public struct Step: Decodable, Sendable, Equatable {
        public var name: String?
        public var tool: String
        public var optional: Bool?
        public var arguments: [String: JSONValue]?

        public init(name: String? = nil, tool: String, optional: Bool? = nil, arguments: [String: JSONValue]? = nil) {
            self.name = name
            self.tool = tool
            self.optional = optional
            self.arguments = arguments
        }

        var launchesApp: Bool {
            tool == "device_launch_app" || tool == "start_session"
        }

        /// The extension a `prefix.step` tool belongs to; nil for amoo's own tools.
        public var extensionPrefix: String? {
            guard let dot = tool.firstIndex(of: "."), dot != tool.startIndex else {
                return nil
            }
            return String(tool[..<dot])
        }

        /// The tool without its extension prefix.
        public var localTool: String {
            guard let dot = tool.firstIndex(of: ".") else {
                return tool
            }
            return String(tool[tool.index(after: dot)...])
        }
    }

    public var platform: String?
    public var terminateAppAtEnd: Bool?
    public var dismissSystemDialogs: Bool?
    public var extensions: [String]?
    public var vars: [String: String]?
    public var steps: [Step]

    enum CodingKeys: String, CodingKey {
        case platform
        case terminateAppAtEnd = "terminate_app_at_end"
        case dismissSystemDialogs = "dismiss_system_dialogs"
        case extensions
        case vars
        case steps
    }

    public init(
        platform: String? = nil,
        terminateAppAtEnd: Bool? = nil,
        dismissSystemDialogs: Bool? = nil,
        extensions: [String]? = nil,
        vars: [String: String]? = nil,
        steps: [Step]
    ) {
        self.platform = platform
        self.terminateAppAtEnd = terminateAppAtEnd
        self.dismissSystemDialogs = dismissSystemDialogs
        self.extensions = extensions
        self.vars = vars
        self.steps = steps
    }

    /// amoo takes numbers and booleans in `vars` as well as text, so they are read as the text they
    /// stand for.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platform = try container.decodeIfPresent(String.self, forKey: .platform)
        terminateAppAtEnd = try container.decodeIfPresent(Bool.self, forKey: .terminateAppAtEnd)
        dismissSystemDialogs = try container.decodeIfPresent(Bool.self, forKey: .dismissSystemDialogs)
        extensions = try container.decodeIfPresent([String].self, forKey: .extensions)
        vars = try container.decodeIfPresent([String: JSONValue].self, forKey: .vars)?.compactMapValues(Self.text)
        steps = try container.decode([Step].self, forKey: .steps)
    }

    private static func text(_ value: JSONValue) -> String? {
        switch value {
        case .string(let text):
            text
        case .bool(let flag):
            String(flag)
        case .number(let number):
            number == number.rounded() && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case .object, .array, .null:
            nil
        }
    }

    public static func load(from url: URL) throws -> Flow {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw UitaError.unreadable(path: url.path, reason: error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(Flow.self, from: data)
        } catch {
            throw UitaError.notAFlow(path: url.path, reason: String(describing: error))
        }
    }

    /// Whether amoo may answer a system dialog in this flow: the flow turns it on at the top, or a
    /// step names `dismiss_system_dialogs`, whose value may only be known at run time.
    public var answersSystemDialogs: Bool {
        dismissSystemDialogs == true || steps.contains { $0.arguments?["dismiss_system_dialogs"] != nil }
    }

    /// Whether the run starts `prefix`'s extension: a step of its own, or a declaration.
    public func uses(extension prefix: String) -> Bool {
        (extensions ?? []).contains(prefix) || steps.contains { $0.extensionPrefix == prefix }
    }

    /// `text` with each `${name}` filled in from the flow's `vars`, as amoo does it: left to right,
    /// a variable's own value resolved in turn. Nil when a name isn't in `vars` (its value only
    /// exists at run time) or a variable refers to itself.
    /// Text amoo masked (amoo `6f53d77`) is known only at run time too.
    public func resolved(_ text: String) -> String? {
        guard !text.contains(Self.redacted) else {
            return nil
        }
        return resolved(text, resolving: [])
    }

    /// The keys a launch step's `environment` sets, read as amoo reads it once its `${name}`s are
    /// filled: one `KEY=value` per line, or comma-separated on one line. Empty for any other step.
    public func launchEnvironmentKeys(of step: Step) -> [String] {
        guard step.launchesApp,
            case .string(let raw) = step.arguments?["environment"]
        else {
            return []
        }
        let environment = resolved(raw) ?? raw
        let separator: Character = environment.contains("\n") ? "\n" : ","
        return environment.split(separator: separator).compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            return parts.count == 2 && !key.isEmpty ? key : nil
        }
    }

    /// What amoo prints in place of a masked value.
    static let redacted = "<redacted>"

    private func resolved(_ text: String, resolving: [String]) -> String? {
        var output = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            output += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else {
                output += rest[open.lowerBound...]
                return output
            }
            let name = String(rest[open.upperBound..<close])
            guard let value = vars?[name], !resolving.contains(name),
                let filled = resolved(value, resolving: resolving + [name])
            else {
                return nil
            }
            output += filled
            rest = rest[rest.index(after: close)...]
        }
        return output + rest
    }

    /// The flow with `--var name=value` pairs from an amoo command line laid over its `vars`, as a
    /// run lays them.
    public func overriding(with arguments: [String]) -> Flow {
        var copy = self
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            var pair: Substring?
            if argument == "--var", arguments.index(after: index) < arguments.endIndex {
                index = arguments.index(after: index)
                pair = Substring(arguments[index])
            } else if argument.hasPrefix("--var=") {
                pair = argument.dropFirst("--var=".count)
            }
            if let pair, let equals = pair.firstIndex(of: "=") {
                var vars = copy.vars ?? [:]
                vars[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
                copy.vars = vars
            }
            index = arguments.index(after: index)
        }
        return copy
    }

    /// The 1-based numbers of amoo's `call` steps (amoo `64f59c7`), which amoo replaces with the
    /// called flow's steps when it loads this one.
    public var callSteps: [Int] {
        steps.indices.filter { steps[$0].tool == "call" }.map { $0 + 1 }
    }

    /// The flow with `names` taken out of its `vars`, so a `${name}` among them counts as known
    /// only at run time.
    public func withoutVariables(_ names: Set<String>) -> Flow {
        var copy = self
        copy.vars = vars?.filter { !names.contains($0.key) }
        return copy
    }

    /// The flow with other steps, such as amoo's expansion of its calls; its top-level settings
    /// and `vars` stay.
    public func replacingSteps(with steps: [Step]) -> Flow {
        var copy = self
        copy.steps = steps
        return copy
    }

    /// Whether every launch step has `${name}` in its `environment`, and there is
    /// at least one.
    public func launchesWith(variable name: String) -> Bool {
        let launches = steps.filter(\.launchesApp)
        return !launches.isEmpty && launches.allSatisfy { step in
            guard case .string(let environment) = step.arguments?["environment"] else {
                return false
            }
            return environment.contains("${\(name)}")
        }
    }

    /// A string argument of `step`, with flow variables filled in when they can be.
    public func string(_ name: String, of step: Step) -> String? {
        guard case .string(let text) = step.arguments?[name] else {
            return nil
        }
        return resolved(text)
    }
}

public enum UitaError: Error, Equatable, LocalizedError {
    case unreadable(path: String, reason: String)
    case notAFlow(path: String, reason: String)
    case toolFailed(tool: String, reason: String)
    case invalidOption(name: String, reason: String)
    /// A tool printed something uita can't read: its output format changed under us.
    case unexpectedOutput(tool: String, command: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let path, let reason):
            "Can't read \(path): \(reason)"
        case .notAFlow(let path, let reason):
            "\(path) is not an amoo flow: \(reason)"
        case .toolFailed(let tool, let reason):
            "\(tool) failed: \(reason)"
        case .invalidOption(let name, let reason):
            "\(name): \(reason)"
        case .unexpectedOutput(let tool, let command):
            "\(tool) \(command) printed something uita can't read"
        }
    }
}

/// Where `/usr/bin/env`, which starts every tool uita runs, would find a command.
public enum ToolLocation: Sendable, Equatable {
    case executable
    case notExecutable
    case missing

    /// `tool` as a path when it has a `/`, else the first executable file of that name in a `PATH`
    /// directory, or failing that, the first file of that name.
    public static func find(_ tool: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> ToolLocation {
        guard !tool.isEmpty else {
            return .missing
        }
        let fileManager = FileManager.default
        let candidates = tool.contains("/")
            ? [tool]
            : (environment["PATH"] ?? "").split(separator: ":").map { URL(filePath: String($0)).appending(path: tool).path }
        let files = candidates.filter { path in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        if files.contains(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return .executable
        }
        return files.isEmpty ? .missing : .notExecutable
    }
}

extension UitaError {
    /// `tool` wasn't found or can't run, naming `option`, which takes its path; nil otherwise. `env`
    /// exits 127 when it finds no such command and 126 when it can't run the one it found, but a
    /// wrapper script exits 127 too when its own command is missing, so the tool is looked up first.
    public static func notFound(
        _ tool: String, status: Int32, option: String,
        locate: (String) -> ToolLocation = { ToolLocation.find($0) }
    ) -> UitaError? {
        switch status {
        case 127 where locate(tool) == .missing:
            .toolFailed(tool: tool, reason: "not found (exit 127). Put it on PATH, or give its path with \(option) <path>")
        case 126 where locate(tool) == .notExecutable:
            .toolFailed(tool: tool, reason: "found but can't be run (exit 126). Make it executable, or give another path with \(option) <path>")
        default:
            nil
        }
    }
}

extension UitaError: TelemetryClassified {
    public var telemetryName: Name {
        switch self {
        case .unreadable: Name("UitaError.unreadable")
        case .notAFlow: Name("UitaError.notAFlow")
        case .toolFailed: Name("UitaError.toolFailed")
        case .invalidOption: Name("UitaError.invalidOption")
        case .unexpectedOutput: Name("UitaError.unexpectedOutput")
        }
    }

    public var failureClass: FailureClass {
        switch self {
        case .unreadable, .notAFlow, .invalidOption: .usage
        case .toolFailed: .environment
        case .unexpectedOutput: .tool
        }
    }
}
