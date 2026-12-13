import ExtensionKit
import Foundation

/// The `lint` section of the per-app config: how `uita lint` treats the app's flows.
public struct LintConfig: Codable, Sendable, Equatable {
    /// Every warning about the app's flows is reported as an error, so it fails lint, as
    /// `--warnings-as-errors` does for one run.
    public var warningsAsErrors: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case warningsAsErrors
    }

    public init(warningsAsErrors: Bool? = nil) {
        self.warningsAsErrors = warningsAsErrors
    }

    private struct File: Decodable {
        let lint: LintConfig?
    }

    /// The `lint` section of the per-app config at `url`, nil when the file has none.
    /// - Throws: when the file can't be read or the section doesn't decode.
    public static func load(from url: URL) throws -> LintConfig? {
        try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).lint
    }
}

extension LintConfig: ConfigSchemaDescribed {
    /// The keys `uita lint` reads. The switch is exhaustive, so a key added without an entry here
    /// doesn't compile.
    public static var configSchema: ConfigSchema {
        .object(
            CodingKeys.allCases.map { key in
                switch key {
                case .warningsAsErrors:
                    ConfigSchema.Property(
                        key.rawValue,
                        .boolean("Report every warning about this app's flows as an error, so it fails uita lint."))
                }
            },
            "How uita lint treats this app's flows.")
    }
}
