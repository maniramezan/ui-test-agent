import ExtensionKit
import Foundation
import OSLog
import SwiftCommons

/// What a tool calls to keep a record: nothing happens unless the user turned telemetry on, and
/// nothing a record holds can come from the user's flows, configs, apps or servers.
public struct Telemetry: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", Telemetry.self)

    public let environment: [String: String]
    public let paths: TelemetryPaths
    private let transport: any HTTPTransport
    private let host: HostInfo

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.init(environment: environment, transport: transport, host: .current)
    }

    init(environment: [String: String], transport: any HTTPTransport, host: HostInfo) {
        self.environment = environment
        paths = TelemetryPaths(environment: environment)
        self.transport = transport
        self.host = host
    }

    public var consent: Consent {
        Consent.resolve(environment: environment, paths: paths)
    }

    public var exportSettings: ExportSettings {
        ExportSettings.resolve(environment: environment)
    }

    public var store: SpanStore {
        SpanStore(paths: paths)
    }

    /// Appends the span to the local file when telemetry is on. Never throws and never prints.
    public func record(_ span: Span) {
        guard consent.enabled else {
            return
        }
        do {
            try store.append(try OTLPEncoding.encode(span, host: host))
            Self.logger.debugPublic("Recorded a span service=\(span.service.rawValue) command=\(span.command.value)")
        } catch {
            Self.logger.error("Could not record a span", error: error, context: "service=\(span.service.rawValue)")
        }
    }

    public enum ExportOutcome: Sendable, Equatable {
        case disabled
        case noEndpoint
        case unsupportedProtocol(String)
        case invalidEndpoint
        case sent(lines: Int)
        case failed
    }

    /// Sends what hasn't been sent yet when telemetry is on and an endpoint is set. A failure only
    /// leaves the lines for next time.
    @discardableResult
    public func export() async -> ExportOutcome {
        guard consent.enabled else {
            return .disabled
        }
        switch exportSettings {
        case .off:
            return .noEndpoint
        case .unsupportedProtocol(let wanted):
            return .unsupportedProtocol(wanted)
        case .invalidEndpoint:
            return .invalidEndpoint
        case .ready(let url, let headers, let timeout):
            Self.logger.debugPublic("Exporting spans")
            return await withTaskGroup(of: ExportOutcome.self) { group in
                group.addTask { await send(url: url, headers: headers, timeout: timeout) }
                group.addTask {
                    try? await Task.sleep(for: timeout + .milliseconds(250))
                    return .failed
                }
                let first = await group.next() ?? .failed
                group.cancelAll()
                return first
            }
        }
    }

    /// A transport timeout only bounds idle time, so `export` also races this against the clock.
    private func send(url: URL, headers: [String: String], timeout: Duration) async -> ExportOutcome {
        do {
            let exporter = OTLPExporter(transport: transport)
            var delivered = true
            let count = try await store.exportPending { lines in
                delivered = await exporter.send(lines, url: url, headers: headers, timeout: timeout)
                return delivered
            }
            Self.logger.debugPublic("Exported spans lines=\(count) delivered=\(delivered)")
            return delivered ? .sent(lines: count) : .failed
        } catch {
            Self.logger.error("Could not export spans", error: error, context: "action=export")
            return .failed
        }
    }
}

/// A prefilled "new issue" link for a failure that looks like our own defect. The person opens
/// it, reads it, writes what happened and submits it themselves; nothing is sent on its own.
public enum FeedbackLink {
    public static let repository = "https://github.com/maniramezan/ui-test-agent"
    public static let template = "tool-failure.yml"
    /// Well under GitHub's limits, so the link opens everywhere.
    public static let maximumLength = 2000

    public static func url(
        service: Service, command: Name, errorType: Name, stepTool: Token? = nil, protocolVersion: Int? = nil
    ) -> URL? {
        url(
            service: service, command: command, errorType: errorType, stepTool: stepTool,
            protocolVersion: protocolVersion, host: .current)
    }

    static func url(
        service: Service, command: Name, errorType: Name, stepTool: Token?, protocolVersion: Int?, host: HostInfo
    ) -> URL? {
        var diagnostics = [
            "tool: \(service.rawValue) \(ToolInfo.version)",
            "command: \(command.value)",
            "error: \(errorType.value)",
        ]
        if let stepTool {
            diagnostics.append("step tool: \(stepTool.value)")
        }
        if let protocolVersion {
            diagnostics.append("protocol: \(protocolVersion)")
        }
        diagnostics.append("os: \(host.osType) \(host.osVersion) \(host.arch)")
        var components = URLComponents(string: "\(repository)/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "template", value: template),
            URLQueryItem(name: "title", value: "[\(service.rawValue)] \(command.value): \(errorType.value)"),
            URLQueryItem(name: "diagnostics", value: diagnostics.joined(separator: "\n")),
        ]
        guard let url = components?.url, url.absoluteString.utf8.count <= maximumLength else {
            return nil
        }
        return url
    }

    /// The sentence a tool prints with the link.
    public static func message(service: Service, link: URL) -> String {
        "This looks like a bug in \(service.rawValue), or it reached a server it doesn't expect. If it's a bug, please report it: the form opens prefilled with only the tool, its version, the command, the error and step names, the extension protocol's version, the OS and the CPU type, and nothing is sent until you submit it: \(link.absoluteString)"
    }

    /// The link and its sentence when `span` failed in a way that is our own defect.
    public static func message(for span: Span, stepTool: Token? = nil, protocolVersion: Int? = nil) -> String? {
        guard span.failureClass == .tool, let errorType = span.errorType,
            let link = url(
                service: span.service, command: span.command, errorType: errorType, stepTool: stepTool,
                protocolVersion: protocolVersion)
        else {
            return nil
        }
        return message(service: span.service, link: link)
    }
}
