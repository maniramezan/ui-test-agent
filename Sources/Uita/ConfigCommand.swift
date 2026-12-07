import ArgumentParser
import Foundation
import TelemetryKit
import UitaKit

extension Uita {
    struct ConfigCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "config",
            abstract: "Work with the per-app config file the extensions read.",
            subcommands: [Schema.self]
        )

        struct Schema: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print the per-app config's JSON Schema.",
                discussion: """
                    The same schema is checked in as schemas/app-config.schema.json. It describes \
                    the keys and their types; the extensions' own checks (and uita lint's \
                    config-invalid rule) still apply on top of it.
                    """
            )

            func run() async throws {
                try await Uita.recorded(Name("config schema")) { _ in
                    print(AppConfigDocument.jsonSchema, terminator: "")
                }
            }
        }
    }
}
