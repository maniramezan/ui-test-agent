import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// What a finished command left behind.
public struct CommandResult: Sendable, Equatable {
    public var status: Int32
    public var output: Data

    public init(status: Int32, output: Data) {
        self.status = status
        self.output = output
    }
}

/// Runs one command to its end. Swapped for a stub in tests.
public protocol CommandRunner: Sendable {
    /// - Parameter output: where stdout and stderr go; nil collects stdout into the result.
    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult
}

/// Runs commands found on `PATH`.
public struct ProcessRunner: CommandRunner {
    private static let logger = Logger.forType(subsystem: "UITestAgent", ProcessRunner.self)

    public init() {}

    public func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        let pipe = Pipe()
        if let output {
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
        }
        Self.logger.debugPublic("Starting \(executable) arguments=\(arguments.count)")
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                let data = output == nil ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
                Self.logger.debugPublic("\(executable) exited status=\(finished.terminationStatus)")
                continuation.resume(returning: CommandResult(status: finished.terminationStatus, output: data))
            }
            do {
                try process.run()
            } catch {
                Self.logger.error("Could not start a command", error: error, context: "executable=\(executable)")
                process.terminationHandler = nil
                continuation.resume(throwing: UitaError.toolFailed(tool: executable, reason: error.localizedDescription))
            }
        }
    }
}

/// Reads a mock bundle's endpoint keys through `moq-author`, the bundle's own tool.
public struct BundleEndpoints: Sendable {
    private let runner: any CommandRunner
    private let moqAuthor: String

    public init(runner: any CommandRunner = ProcessRunner(), moqAuthor: String = "moq-author") {
        self.runner = runner
        self.moqAuthor = moqAuthor
    }

    private struct Listing: Decodable {
        struct Endpoint: Decodable {
            let method: String
            let path: String
        }

        let endpoints: [Endpoint]
    }

    /// `METHOD /path` for every endpoint of the bundle at `path`.
    public func keys(ofBundleAt path: String) async throws -> Set<String> {
        let result = try await runner.run(moqAuthor, ["endpoint", "list", "--project", path], output: nil)
        guard result.status == 0 else {
            throw UitaError.toolFailed(
                tool: moqAuthor, reason: "endpoint list exited \(result.status) for \(path)")
        }
        do {
            let listing = try JSONDecoder().decode(Listing.self, from: result.output)
            return Set(listing.endpoints.map { "\($0.method.uppercased()) \($0.path)" })
        } catch {
            throw UitaError.unexpectedOutput(tool: moqAuthor, command: "endpoint list")
        }
    }
}

/// Reads the arguments of amoo's own tools through `amoo capabilities --tool`, amoo's schema query.
public struct AmooToolSchemas: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", AmooToolSchemas.self)
    /// A tool every amoo lists, asked for once a tool is refused, to tell a tool amoo doesn't have
    /// from an amoo that refuses the query itself.
    static let probeTool = "get_capabilities"

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Capability: Decodable {
        struct Arguments: Decodable {
            let properties: [String: JSONValue]?
        }

        let arguments: Arguments
    }

    private enum Answer {
        case schema(Set<String>)
        case refused
    }

    /// amoo's own tools the flows' steps use: every step without an extension prefix.
    public static func tools(of flows: [Flow]) -> Set<String> {
        Set(flows.flatMap { $0.steps.filter { $0.extensionPrefix == nil }.map(\.tool) })
    }

    /// The arguments of each of `tools` amoo lists. A tool amoo refuses (a flow-only step such as
    /// `wait_for`, or a misspelt or missing tool) is left out, once amoo has shown it answers the
    /// query for a tool it has.
    public func arguments(of tools: Set<String>) async throws -> [String: Set<String>] {
        Self.logger.infoPublic("Reading amoo tool schemas tools=\(tools.count)")
        let answers = try await withThrowingTaskGroup(of: (String, Answer).self) { group in
            for tool in tools {
                group.addTask { (tool, try await answer(for: tool)) }
            }
            var answers: [String: Answer] = [:]
            for try await (tool, answer) in group {
                answers[tool] = answer
            }
            return answers
        }
        var schemas: [String: Set<String>] = [:]
        for (tool, answer) in answers {
            if case .schema(let arguments) = answer {
                schemas[tool] = arguments
            }
        }
        if schemas.count < answers.count, !tools.contains(Self.probeTool) {
            guard case .schema = try await answer(for: Self.probeTool) else {
                let error = UitaError.toolFailed(
                    tool: amoo, reason: "capabilities --tool \(Self.probeTool) was refused; uita lint needs an amoo that answers `capabilities --tool`")
                Self.logger.error("amoo refused the schema query", error: error, context: "probe=\(Self.probeTool)")
                throw error
            }
        }
        Self.logger.infoPublic("Read amoo tool schemas listed=\(schemas.count) of=\(tools.count)")
        return schemas
    }

    private func answer(for tool: String) async throws -> Answer {
        let result = try await runner.run(amoo, ["capabilities", "--tool", tool], output: nil)
        if result.status == 0 {
            guard let capability = try? JSONDecoder().decode(Capability.self, from: result.output) else {
                let error = UitaError.unexpectedOutput(tool: amoo, command: "capabilities --tool")
                Self.logger.error("amoo capabilities printed no schema", error: error, context: "status=0")
                throw error
            }
            return .schema(Set((capability.arguments.properties ?? [:]).keys))
        }
        if result.status == 126 || result.status == 127 {
            let error = UitaError.toolFailed(tool: amoo, reason: "not found or not runnable (exit \(result.status))")
            Self.logger.error("amoo could not be run", error: error, context: "status=\(result.status)")
            throw error
        }
        Self.logger.debugPublic("amoo refused capabilities for a tool status=\(result.status)")
        return .refused
    }
}
