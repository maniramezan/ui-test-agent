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
        let reader = PipeReader()
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                Self.logger.error("Could not start a command", error: error, context: "executable=\(executable)")
                process.terminationHandler = nil
                continuation.resume(throwing: UitaError.toolFailed(tool: executable, reason: error.localizedDescription))
                return
            }
            if output == nil {
                reader.start(reading: pipe.fileHandleForReading)
            }
        }
        let data = output == nil ? await reader.collected() : Data()
        Self.logger.debugPublic("\(executable) exited status=\(status) bytes=\(data.count)")
        return CommandResult(status: status, output: data)
    }
}

/// Reads a pipe to its end on a thread of its own while the command runs. A command whose output
/// outgrows the pipe's buffer blocks until someone reads, so reading only after it exits would
/// wait forever.
private final class PipeReader: @unchecked Sendable {
    private let group = DispatchGroup()
    private var data = Data()

    func start(reading handle: FileHandle) {
        group.enter()
        DispatchQueue.global().async {
            self.data = handle.readDataToEndOfFile()
            self.group.leave()
        }
    }

    /// Everything read, once the writer has closed its end; empty if reading never started.
    func collected() async -> Data {
        await withCheckedContinuation { continuation in
            group.notify(queue: .global()) {
                continuation.resume(returning: self.data)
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

/// Runs `amoo flow check`, amoo's device-free check of a flow against its own rules: keys, tools,
/// tool arguments and their values, variables, and the steps its extensions offer.
public struct AmooFlowCheck: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", AmooFlowCheck.self)
    static let rule = "amoo-check"

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Report: Decodable {
        struct Item: Decodable {
            let severity: String
            let code: String
            let step: Int?
            let message: String
        }

        let findings: [Item]
    }

    /// amoo's findings for the flow at `path`, as lint findings of the rule `amoo-check`.
    /// - Parameter extraArguments: passed on after the flow, e.g. `--var name=value` for a variable
    ///   the run gives only on its command line.
    public func findings(forFlowAt path: String, extraArguments: [String] = []) async throws -> [Finding] {
        Self.logger.debugPublic("Checking a flow with amoo extraArguments=\(extraArguments.count)")
        let result = try await runner.run(
            amoo, ["flow", "check", URL(filePath: path).standardizedFileURL.path, "--json"] + extraArguments,
            output: nil)
        guard result.status == 0 || result.status == 1 else {
            let reason: String
            switch result.status {
            case 126, 127:
                reason = "not found or not runnable (exit \(result.status))"
            case 64:
                reason = "flow check refused its arguments (exit 64): an amoo without `flow check` (it needs 7978ba4 or later), or an argument after -- that flow check doesn't take"
            default:
                reason = "flow check exited \(result.status) without a report"
            }
            let error = UitaError.toolFailed(tool: amoo, reason: reason)
            Self.logger.error("amoo flow check could not run", error: error, context: "status=\(result.status)")
            throw error
        }
        guard let report = try? JSONDecoder().decode(Report.self, from: result.output) else {
            let error = UitaError.unexpectedOutput(tool: amoo, command: "flow check")
            Self.logger.error("amoo flow check printed no report", error: error, context: "status=\(result.status)")
            throw error
        }
        Self.logger.infoPublic("amoo flow check findings=\(report.findings.count)")
        return report.findings.map { item in
            Finding(
                rule: Self.rule, severity: item.severity == "warning" ? .warning : .error, step: item.step,
                message: "\(item.message) (\(item.code))")
        }
    }
}
