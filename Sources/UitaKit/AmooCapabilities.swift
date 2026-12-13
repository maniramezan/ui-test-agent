import Foundation
import OSLog
import SwiftCommons

/// What the amoo a run uses can do, read from `amoo capabilities`, never from its version.
public struct AmooCapabilities: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", AmooCapabilities.self)

    /// The first amoo commit whose generated tests run steps before the launch where the flow has them.
    public static let preLaunchStepsCommit = "76d8d15"

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Reply: Decodable {
        struct Codegen: Decodable {
            let preLaunchSteps: Bool?

            enum CodingKeys: String, CodingKey {
                case preLaunchSteps = "pre_launch_steps"
            }
        }

        let codegen: Codegen?
    }

    /// Whether a generated test runs a flow's extension steps before the app's first launch when the
    /// flow has them there (`codegen.pre_launch_steps`). False when amoo can't say.
    public func supportsPreLaunchSteps() async -> Bool {
        Self.logger.infoPublic("Reading amoo's codegen capabilities")
        do {
            let result = try await runner.run(amoo, ["capabilities"], output: nil)
            guard result.status == 0 else {
                Self.logger.error(
                    "amoo capabilities failed", error: UitaError.toolFailed(tool: amoo, reason: "exited \(result.status)"),
                    context: "feature=lint action=capabilities")
                return false
            }
            let supported = try JSONDecoder().decode(Reply.self, from: result.output).codegen?.preLaunchSteps == true
            Self.logger.infoPublic("amoo codegen pre_launch_steps=\(supported)")
            return supported
        } catch {
            Self.logger.error("Could not read amoo's capabilities", error: error, context: "feature=lint action=capabilities")
            return false
        }
    }
}
