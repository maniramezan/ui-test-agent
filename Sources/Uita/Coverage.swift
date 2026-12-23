import ArgumentParser
import Foundation
import TelemetryKit
import UitaKit

extension Uita {
    struct Coverage: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "coverage",
            abstract: "List the endpoint and variant pairs of a mock bundle that no flow selects or checks.",
            discussion: """
                A pair is covered when a flow selects it with moq.select_variant, or when it is \
                the endpoint's default variant and a flow's moq.assert_request expects at least one \
                request while no other variant is selected for it. Variants the server serves on \
                its own (a request match, a call count) are listed apart, as are endpoints no flow \
                checks and variants a flow selects that the bundle doesn't have. Pairs a scenario \
                selects aren't counted. A flow with a call step is read as amoo expands it \
                (amoo flow check). Reads the bundle with moq-author; needs no device. Exits 0 \
                whatever the coverage; a tool or usage failure exits non-zero.
                """
        )

        @Argument(help: "Flow files (*.amoo.json).")
        var flows: [String]

        @Option(name: .long, help: "The .moqproj bundle the flows run against.")
        var bundle: String

        @Option(name: .long, help: "The moq-author command that reads the bundle.")
        var moqAuthor = "moq-author"

        @Option(name: .long, help: "The amoo command that expands a flow's call steps.")
        var amoo = "amoo"

        @Flag(name: .long, help: "Print the report as JSON.")
        var json = false

        func run() async throws {
            try await Uita.recorded(Name("coverage")) { span in try await report(into: &span) }
        }

        private func report(into span: inout Span) async throws {
            let check = AmooFlowCheck(amoo: amoo)
            var loaded: [Flow] = []
            for path in flows {
                loaded.append(try await check.load(flowAt: path))
            }
            let endpoints = try await BundleVariants(moqAuthor: moqAuthor).endpoints(ofBundleAt: bundle)
            try Task.checkCancellation()
            let report = CoverageReport(flows: loaded, endpoints: endpoints)
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(report), as: UTF8.self))
            } else {
                print(report.text)
            }
            UitaSpans.coverage(report, into: &span)
        }
    }
}
