import ArgumentParser
import ExtensionKit
import Foundation
import TelemetryKit
import UitaKit

extension Uita {
    struct Doctor: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "doctor",
            abstract: "Check that the tools and servers a run needs are there and new enough, without a device.",
            discussion: """
                Checks amoo, moq-author and the two extensions, then, with a per-app config, the \
                config itself, the moqserver on its port and the auth emulator or backend. Sends \
                servers only GETs and opens no session. Each check passes, warns or fails, with a \
                reason unless it passes. Devices are `amoo doctor`'s job. Exits 1 when a check \
                fails; warnings alone exit 0, and a usage mistake exits 64.
                """
        )

        @Option(name: .long, help: "The per-app config (default: the files AMOO_EXT_MOQ_CONFIG and AMOO_EXT_AUTH_CONFIG name).")
        var config: String?

        @Option(name: .long, help: "moqserver's port (default: MOQ_PORT, then the config's server.port).")
        var port: Int?

        @Option(name: .long, help: "The amoo command.")
        var amoo = "amoo"

        @Option(name: .long, help: "The moq-author command.")
        var moqAuthor = "moq-author"

        @Flag(name: .long, help: "Print the report as JSON.")
        var json = false

        func validate() throws {
            if config?.isEmpty == true {
                throw ValidationError("--config is empty")
            }
            if let problem = port.flatMap(ServerAddress.portProblem) {
                throw ValidationError("--port \(problem)")
            }
        }

        func run() async throws {
            try await Uita.recorded(Name("doctor")) { _ in
                let report = await UitaKit.Doctor(amoo: amoo, moqAuthor: moqAuthor).run(config: config, port: port)
                try Task.checkCancellation()
                if json {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    print(String(decoding: try encoder.encode(report), as: UTF8.self))
                } else {
                    print(report.text)
                }
                if !report.ok {
                    throw ExitCode.failure
                }
            }
        }
    }
}
