import ExtensionKit
import Foundation
import TelemetryKit

/// One run of the executable: a verb, amoo's request on stdin, and what goes back. Kept here, not
/// in the executable, so the telemetry record it makes can be tested for what it must never hold.
public struct ExtensionCall: Sendable {
    /// What the executable prints, and the record it keeps.
    public struct Response: Sendable {
        /// The JSON reply for stdout; nil when the call threw.
        public var output: Data?
        public var error: (any Error)?
        public var span: Span
        /// A feedback link's sentence, when the failure looks like our own defect.
        public var feedback: String?
    }

    private let handler: ExtensionHandler
    private let emitter: TestEmitter
    private let now: @Sendable () -> Date

    public init(
        handler: ExtensionHandler = ExtensionHandler(), emitter: TestEmitter = TestEmitter(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.handler = handler
        self.emitter = emitter
        self.now = now
    }

    public static func command(for verb: String) -> Name {
        switch verb {
        case "describe": Name("describe")
        case "flow_start": Name("flow_start")
        case "step": Name("step")
        case "flow_end": Name("flow_end")
        case "emit": Name("emit")
        default: .other
        }
    }

    public func respond(verb: String, input: Data) async -> Response {
        var span = Span(service: .amooExtMoq, command: Self.command(for: verb), start: now())
        var stepTool: Token?
        var protocolVersion: Int?
        var output: Data?
        var thrown: (any Error)?
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            guard !input.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else {
                throw ArgumentError(name: "stdin", reason: "empty; amoo sends one JSON request here")
            }
            if verb == "emit" {
                let request = try JSONDecoder().decode(EmitRequest.self, from: input)
                output = try encoder.encode(try emitter.handle(request))
            } else {
                let request = try JSONDecoder().decode(ExtensionRequest.self, from: input)
                protocolVersion = request.protocol
                if let tool = request.step?.tool {
                    let token = Token.step("moq", tool, known: ExtensionHandler.steps)
                    stepTool = token
                    span.attributes[.stepTool] = .token(token)
                }
                let (reply, error) = try await handler.handleReporting(request)
                output = try encoder.encode(reply)
                if let error {
                    span.fail(with: error)
                    if let capability = (error as? BridgeError)?.telemetryCapability {
                        span.attributes[.capabilityMissing] = .name(capability)
                    }
                } else if reply.ok == false {
                    span.failureClass = .verdict
                }
            }
            span.exitCode = 0
        } catch {
            thrown = error
            span.fail(with: error)
            span.exitCode = 1
        }
        span.end = now()
        let feedback = FeedbackLink.message(for: span, stepTool: stepTool, protocolVersion: protocolVersion)
        if let feedback, let data = output, var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let message = (object["message"] as? String).map { "\($0)\n\(feedback)" } ?? feedback
            object["message"] = message
            output = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        return Response(output: output, error: thrown, span: span, feedback: feedback)
    }
}
