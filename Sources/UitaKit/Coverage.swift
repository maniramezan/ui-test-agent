import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// One endpoint of a mock bundle and its response variants.
public struct BundleEndpoint: Codable, Sendable, Equatable {
    public struct Variant: Codable, Sendable, Equatable {
        public var name: String
        /// The other name an override may select the variant by.
        public var referenceName: String?
        /// Served by the server's own choice when a request matches, or on a given call, so a
        /// flow can't show it was served by selecting nothing.
        public var conditional: Bool

        public init(name: String, referenceName: String? = nil, conditional: Bool = false) {
            self.name = name
            self.referenceName = referenceName
            self.conditional = conditional
        }
    }

    /// `METHOD /path`, as `moq.*` steps name it.
    public var key: String
    public var variants: [Variant]
    /// The variant served when no flow selects one and no conditional variant applies: the
    /// declared default, else the first unconditional variant, as the server picks it.
    public var defaultVariant: String?

    public init(key: String, variants: [Variant], declaredDefault: String?) {
        self.key = key
        self.variants = variants
        defaultVariant = declaredDefault ?? variants.first { !$0.conditional }?.name
    }

    /// The variant an override names, by its name or its reference name.
    func variant(named identifier: String) -> Variant? {
        variants.first { $0.name == identifier } ?? variants.first { $0.referenceName == identifier }
    }
}

/// Reads a bundle's endpoints and their variants through `moq-author`, the bundle's own tool.
public struct BundleVariants: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", BundleVariants.self)

    private let runner: any CommandRunner
    private let moqAuthor: String

    public init(runner: any CommandRunner = ProcessRunner(), moqAuthor: String = "moq-author") {
        self.runner = runner
        self.moqAuthor = moqAuthor
    }

    private struct Listing: Decodable {
        struct Entry: Decodable {
            let id: String
            let method: String
            let path: String
        }

        let endpoints: [Entry]
    }

    private struct Detail: Decodable {
        struct Variant: Decodable {
            let name: String
            let referenceName: String?
            let isDefault: Bool?
            let requestMatch: JSONValue?
            let callCount: JSONValue?

            enum CodingKeys: String, CodingKey {
                case name
                case referenceName = "reference_name"
                case isDefault = "default"
                case requestMatch = "request_match"
                case callCount = "call_count"
            }
        }

        let variants: [Variant]
    }

    public func endpoints(ofBundleAt path: String) async throws -> [BundleEndpoint] {
        Self.logger.infoPublic("Reading a bundle's variants")
        let listing: Listing = try await read(["endpoint", "list", "--project", path], command: "endpoint list", bundle: path)
        var byKey: [String: BundleEndpoint] = [:]
        for entry in listing.endpoints {
            let detail: Detail = try await read(
                ["endpoint", "get", "--project", path, "--id", entry.id], command: "endpoint get", bundle: path)
            let key = FlowLinter.normalized("\(entry.method.uppercased()) \(entry.path)")
            let variants = detail.variants.map { variant in
                BundleEndpoint.Variant(
                    name: variant.name, referenceName: variant.referenceName,
                    conditional: [variant.requestMatch, variant.callCount].contains { $0 != nil && $0 != .null })
            }
            let declared = detail.variants.first { $0.isDefault == true }?.name
            if var existing = byKey[key] {
                existing.variants += variants.filter { variant in !existing.variants.contains { $0.name == variant.name } }
                byKey[key] = existing
            } else {
                byKey[key] = BundleEndpoint(key: key, variants: variants, declaredDefault: declared)
            }
        }
        Self.logger.infoPublic("Read a bundle's variants endpoints=\(byKey.count)")
        return byKey.values.sorted { $0.key < $1.key }
    }

    private func read<Output: Decodable>(_ arguments: [String], command: String, bundle: String) async throws -> Output {
        let result = try await runner.run(moqAuthor, arguments, output: nil)
        guard result.status == 0 else {
            let error = UitaError.notFound(moqAuthor, status: result.status, option: "--moq-author")
                ?? .toolFailed(tool: moqAuthor, reason: "\(command) exited \(result.status) for \(bundle)")
            Self.logger.error("moq-author failed", error: error, context: "command=\(command) status=\(result.status)")
            throw error
        }
        do {
            return try JSONDecoder().decode(Output.self, from: result.output)
        } catch {
            let failure = UitaError.unexpectedOutput(tool: moqAuthor, command: command)
            Self.logger.error("moq-author printed something uita can't read", error: failure, context: "command=\(command)")
            throw failure
        }
    }
}

/// Which of a bundle's endpoint and variant pairs the flows exercise.
public struct CoverageReport: Codable, Sendable, Equatable {
    public struct Pair: Codable, Sendable, Equatable, Hashable, Comparable {
        public var endpoint: String
        public var variant: String

        public init(endpoint: String, variant: String) {
            self.endpoint = endpoint
            self.variant = variant
        }

        public static func < (lhs: Pair, rhs: Pair) -> Bool {
            (lhs.endpoint, lhs.variant) < (rhs.endpoint, rhs.variant)
        }
    }

    public var flows: Int
    /// Every unconditional pair the bundle has, and every conditional one a flow selects.
    public var pairs: Int
    /// Pairs a flow selects, or the default variant of an endpoint a flow checks for at least one
    /// request while nothing else is selected for it.
    public var covered: [Pair]
    public var uncovered: [Pair]
    /// Variants the server serves on its own when a request matches or on a given call, which no
    /// flow selects. Coverage can't tell whether a run got them.
    public var conditional: [Pair]
    /// Endpoints no `moq.assert_request` names.
    public var unchecked: [String]
    /// Pairs a flow selects that the bundle doesn't have: a typo, or a variant since removed.
    public var unknown: [Pair]
    /// `moq.*` steps whose endpoint or variant is missing or only known at run time.
    public var unresolvedSteps: Int
    /// `moq.activate_scenario` steps; the pairs a scenario selects aren't counted.
    public var scenarioSteps: Int

    /// Builds the report from flows already read and the bundle's endpoints.
    public init(flows: [Flow], endpoints: [BundleEndpoint]) {
        let byKey = Dictionary(endpoints.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var selected: Set<Pair> = []
        var servedDefaults: Set<String> = []
        var checked: Set<String> = []
        var unresolved = 0
        var scenarios = 0
        for flow in flows {
            var overridden: Set<String> = []
            for step in flow.steps where step.extensionPrefix == "moq" {
                let endpoint = flow.string("endpoint", of: step).map(FlowLinter.normalized)
                switch step.localTool {
                case "select_variant":
                    if step.arguments?["times"] == nil {
                        if let endpoint {
                            overridden.insert(endpoint)
                        } else {
                            overridden = Set(byKey.keys)
                        }
                    }
                    guard let endpoint, let variant = flow.string("variant", of: step) else {
                        unresolved += 1
                        continue
                    }
                    let name = byKey[endpoint]?.variant(named: variant)?.name ?? variant
                    selected.insert(Pair(endpoint: endpoint, variant: name))
                case "reset_variant":
                    if let endpoint {
                        overridden.remove(endpoint)
                    }
                case "activate_scenario":
                    scenarios += 1
                    overridden = Set(byKey.keys)
                case "assert_request":
                    guard let endpoint else {
                        if step.arguments?["endpoint"] != nil {
                            unresolved += 1
                        }
                        continue
                    }
                    checked.insert(endpoint)
                    if !Self.expectsNone(step, in: flow), !overridden.contains(endpoint) {
                        servedDefaults.insert(endpoint)
                    }
                default:
                    continue
                }
            }
        }
        var all: Set<Pair> = []
        var covered: Set<Pair> = []
        var conditional: Set<Pair> = []
        for endpoint in endpoints {
            for variant in endpoint.variants {
                let pair = Pair(endpoint: endpoint.key, variant: variant.name)
                let isSelected = selected.contains(pair)
                if variant.conditional && !isSelected {
                    conditional.insert(pair)
                    continue
                }
                all.insert(pair)
                if isSelected || (variant.name == endpoint.defaultVariant && servedDefaults.contains(endpoint.key)) {
                    covered.insert(pair)
                }
            }
        }
        let known = Set(endpoints.flatMap { endpoint in endpoint.variants.map { Pair(endpoint: endpoint.key, variant: $0.name) } })
        self.flows = flows.count
        pairs = all.count
        self.covered = covered.sorted()
        uncovered = all.subtracting(covered).sorted()
        self.conditional = conditional.sorted()
        unchecked = Set(endpoints.map(\.key)).subtracting(checked).sorted()
        unknown = selected.subtracting(known).sorted()
        unresolvedSteps = unresolved
        scenarioSteps = scenarios
    }

    /// Whether an `assert_request` checks that no request was sent (`times: 0`).
    private static func expectsNone(_ step: Flow.Step, in flow: Flow) -> Bool {
        switch step.arguments?["times"] {
        case .number(let value):
            return value == 0
        case .string(let text):
            return flow.resolved(text).flatMap(Double.init) == 0
        default:
            return false
        }
    }

    public var text: String {
        var lines = [
            "Coverage: \(covered.count) of \(pairs) endpoint and variant pairs selected or checked by \(flows) "
                + (flows == 1 ? "flow" : "flows")
        ]
        if !uncovered.isEmpty {
            lines.append("Not selected or checked by any flow:")
            lines += uncovered.map { "  \($0.endpoint) → \($0.variant)" }
        }
        if !conditional.isEmpty {
            lines.append("Served by the server's choice on a matching request or call, so not judged:")
            lines += conditional.map { "  \($0.endpoint) → \($0.variant)" }
        }
        if !unchecked.isEmpty {
            lines.append("Endpoints no moq.assert_request checks:")
            lines += unchecked.map { "  \($0)" }
        }
        if !unknown.isEmpty {
            lines.append("Selected but not in the bundle:")
            lines += unknown.map { "  \($0.endpoint) → \($0.variant)" }
        }
        if unresolvedSteps > 0 {
            lines.append("\(unresolvedSteps) step(s) name an endpoint or variant only known at run time, or none, and were left out.")
        }
        if scenarioSteps > 0 {
            lines.append("\(scenarioSteps) step(s) activate a scenario; the pairs a scenario selects aren't counted.")
        }
        return lines.joined(separator: "\n")
    }
}
