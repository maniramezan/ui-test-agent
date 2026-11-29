import Foundation

/// Where telemetry keeps the user's choice and the records, following the XDG base directories.
public struct TelemetryPaths: Sendable, Equatable {
    /// `{"schema": 1, "enabled": true}` when the user turned telemetry on.
    public let consentFile: URL
    public let directory: URL

    public var spans: URL { directory.appending(path: "spans.jsonl") }
    public var previousSpans: URL { directory.appending(path: "spans.1.jsonl") }
    public var cursor: URL { directory.appending(path: "export.cursor") }
    public var lock: URL { directory.appending(path: "lock") }

    public init(environment: [String: String]) {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let config = Self.base(environment["XDG_CONFIG_HOME"]) ?? home.appending(path: ".config")
        let state = Self.base(environment["XDG_STATE_HOME"]) ?? home.appending(path: ".local/state")
        consentFile = config.appending(path: "uita/telemetry.json")
        directory = state.appending(path: "uita/telemetry")
    }

    /// The XDG spec ignores a relative path.
    private static func base(_ raw: String?) -> URL? {
        guard let raw, raw.hasPrefix("/") else {
            return nil
        }
        return URL(filePath: raw)
    }
}

/// Whether telemetry is on, and what decided it.
public struct Consent: Sendable, Equatable {
    public enum Source: String, Sendable {
        case otelSDKDisabled = "OTEL_SDK_DISABLED"
        case doNotTrack = "DO_NOT_TRACK"
        case environment = "UITA_TELEMETRY"
        case consentFile = "consent file"
        case notChosen = "not turned on"
    }

    public var enabled: Bool
    public var source: Source

    public static let environmentVariable = "UITA_TELEMETRY"

    /// `OTEL_SDK_DISABLED` and `DO_NOT_TRACK` turn it off whatever else is set. Then
    /// `UITA_TELEMETRY` decides when set: `1`, `true`, `on` or `yes` is on, any other value off,
    /// so CI can turn it on without the file. Then the consent file. Off unless something turned
    /// it on.
    public static func resolve(environment: [String: String], paths: TelemetryPaths) -> Consent {
        if environment["OTEL_SDK_DISABLED"]?.lowercased() == "true" {
            return Consent(enabled: false, source: .otelSDKDisabled)
        }
        if let value = environment["DO_NOT_TRACK"], value == "1" || value.lowercased() == "true" {
            return Consent(enabled: false, source: .doNotTrack)
        }
        if let value = environment[environmentVariable], !value.isEmpty {
            let on = ["1", "true", "on", "yes"].contains(value.lowercased())
            return Consent(enabled: on, source: .environment)
        }
        struct File: Decodable {
            let enabled: Bool
        }
        if let data = try? Data(contentsOf: paths.consentFile),
            let file = try? JSONDecoder().decode(File.self, from: data)
        {
            return Consent(enabled: file.enabled, source: .consentFile)
        }
        return Consent(enabled: false, source: .notChosen)
    }

    /// Writes the user's choice; `uita telemetry on` and `off` call it.
    public static func save(enabled: Bool, paths: TelemetryPaths) throws {
        try FileManager.default.createDirectory(
            at: paths.consentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = #"{"schema": 1, "enabled": \#(enabled)}"# + "\n"
        try Data(body.utf8).write(to: paths.consentFile, options: .atomic)
    }
}

/// Where and how to send records, from OpenTelemetry's standard exporter variables. The traces
/// variants win over the general ones, as the specification says.
public enum ExportSettings: Sendable, Equatable {
    /// No endpoint is set: records stay in the local file.
    case off
    /// The endpoint wants a protocol this exporter doesn't speak; only `http/json` is supported.
    case unsupportedProtocol(String)
    case invalidEndpoint
    case ready(url: URL, headers: [String: String], timeout: Duration)

    /// The specification's default is 10 s; a step shouldn't wait that long on a collector.
    public static let defaultTimeout = Duration.seconds(2)

    public static func resolve(environment: [String: String]) -> ExportSettings {
        func value(_ name: String) -> String? {
            let traces = environment["OTEL_EXPORTER_OTLP_TRACES_\(name)"].flatMap { $0.isEmpty ? nil : $0 }
            return traces ?? environment["OTEL_EXPORTER_OTLP_\(name)"].flatMap { $0.isEmpty ? nil : $0 }
        }
        if environment["OTEL_TRACES_EXPORTER"]?.lowercased() == "none" {
            return .off
        }
        let url: URL
        if let traces = environment["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"], !traces.isEmpty {
            guard let parsed = URL(string: traces), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
                return .invalidEndpoint
            }
            url = parsed
        } else if let base = environment["OTEL_EXPORTER_OTLP_ENDPOINT"], !base.isEmpty {
            let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
            guard let parsed = URL(string: trimmed + "/v1/traces"), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
                return .invalidEndpoint
            }
            url = parsed
        } else {
            return .off
        }
        if let wanted = value("PROTOCOL"), wanted != "http/json" {
            return .unsupportedProtocol(wanted)
        }
        var headers: [String: String] = [:]
        for pair in (value("HEADERS") ?? "").split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespaces).removingPercentEncoding ?? String($0)
            }
            if parts.count == 2, !parts[0].isEmpty {
                headers[parts[0]] = parts[1]
            }
        }
        let timeout = value("TIMEOUT").flatMap { Int($0) }.map { Duration.milliseconds($0) } ?? defaultTimeout
        return .ready(url: url, headers: headers, timeout: timeout)
    }
}
