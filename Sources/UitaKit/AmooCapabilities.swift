import Foundation
import OSLog
import SwiftCommons

/// What the amoo a run uses can do, read from `amoo capabilities`, never from its version.
public struct AmooCapabilities: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", AmooCapabilities.self)

    /// The first amoo commit whose generated tests run steps before the launch where the flow has them.
    public static let preLaunchStepsCommit = "76d8d15"
    /// The first amoo commit that reports declaring a member several replies declare alike once.
    public static let memberDedupeCommit = "752e412"

    /// What `amoo capabilities` reports under `codegen`; each is false when amoo can't say.
    public struct Codegen: Sendable, Equatable {
        /// A generated test runs a flow's extension steps before the app's first launch when the
        /// flow has them there (`codegen.pre_launch_steps`).
        public var preLaunchSteps = false
        /// A member several emit replies declare alike is declared once (`codegen.member_dedupe`).
        public var memberDedupe = false

        public init(preLaunchSteps: Bool = false, memberDedupe: Bool = false) {
            self.preLaunchSteps = preLaunchSteps
            self.memberDedupe = memberDedupe
        }
    }

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Reply: Decodable {
        struct Codegen: Decodable {
            let preLaunchSteps: Bool?
            let memberDedupe: Bool?

            enum CodingKeys: String, CodingKey {
                case preLaunchSteps = "pre_launch_steps"
                case memberDedupe = "member_dedupe"
            }
        }

        let codegen: Codegen?
    }

    /// The `codegen` capabilities of this amoo, all false when it can't say.
    public func codegen() async -> Codegen {
        Self.logger.infoPublic("Reading amoo's codegen capabilities")
        do {
            let result = try await runner.run(amoo, ["capabilities"], output: nil)
            guard result.status == 0 else {
                Self.logger.error(
                    "amoo capabilities failed",
                    error: UitaError.notFound(amoo, status: result.status, option: "--amoo")
                        ?? .toolFailed(tool: amoo, reason: "exited \(result.status)"),
                    context: "feature=lint action=capabilities")
                return Codegen()
            }
            let reply = try JSONDecoder().decode(Reply.self, from: result.output).codegen
            let codegen = Codegen(
                preLaunchSteps: reply?.preLaunchSteps == true, memberDedupe: reply?.memberDedupe == true)
            Self.logger.infoPublic(
                "amoo codegen pre_launch_steps=\(codegen.preLaunchSteps) member_dedupe=\(codegen.memberDedupe)")
            return codegen
        } catch {
            Self.logger.error("Could not read amoo's capabilities", error: error, context: "feature=lint action=capabilities")
            return Codegen()
        }
    }
}
