import Foundation
import OSLog
import SwiftCommons

/// Checks a `moq.*` step's argument values without a server, through the same parsing a run uses.
/// The step runs against a server that refuses every call, so a problem with an argument is
/// found exactly where a run would find it, and anything past parsing is out of scope.
public enum MoqArgumentCheck {
    private static let logger = Logger.forType(subsystem: "UITestAgent", MoqArgumentCheck.self)

    /// Thrown by the stand-in server: the step got past its arguments.
    private struct ReachedServer: Error {}

    private struct NoServer: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw ReachedServer()
        }
    }

    /// The argument a run of `moq.<tool>` would refuse and why, or nil when its arguments parse.
    /// - Parameter marks: the names of the flow's `moq.mark` steps, which `since` may name.
    public static func problem(
        tool: String, arguments: [String: JSONValue], marks: Set<String>
    ) async -> ArgumentError? {
        guard let accepted = StepCatalog.moq[tool] else {
            return nil
        }
        let client = AdminClient(
            baseURL: URL(string: "http://lint.invalid") ?? URL(filePath: "/"), auth: .none, transport: NoServer())
        var runner = StepRunner(
            client: client, session: "lint", marks: Dictionary(uniqueKeysWithValues: marks.map { ($0, 0) }))
        do {
            _ = try await runner.run(tool: tool, arguments: StepArguments(arguments, accepted: accepted))
            return nil
        } catch let error as ArgumentError {
            logger.debugPublic("A step's argument would be refused tool=\(tool)")
            return error
        } catch BridgeError.invalidArgument(let name, let reason) {
            logger.debugPublic("A step's argument would be refused tool=\(tool)")
            return ArgumentError(name: name, reason: reason)
        } catch is ReachedServer {
            return nil
        } catch {
            logger.error("A step failed before its first server call", error: error, context: "tool=\(tool)")
            return nil
        }
    }
}
