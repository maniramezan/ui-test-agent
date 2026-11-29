import Foundation

/// The machine a record comes from, as OpenTelemetry's resource semantic conventions name it.
public struct HostInfo: Sendable, Equatable {
    public var osType: String
    public var osVersion: String
    public var arch: String

    init(osType: String, osVersion: String, arch: String) {
        self.osType = osType
        self.osVersion = osVersion
        self.arch = arch
    }

    public static var current: HostInfo {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
            let type = "darwin"
        #elseif os(Linux)
            let type = "linux"
        #else
            let type = "unknown"
        #endif
        #if arch(arm64)
            let arch = "arm64"
        #elseif arch(x86_64)
            let arch = "amd64"
        #else
            let arch = "unknown"
        #endif
        return HostInfo(
            osType: type, osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            arch: arch)
    }
}

/// Writes a span as one OTLP/JSON `ExportTraceServiceRequest`, the line format of the local file
/// and the body sent to a collector.
public enum OTLPEncoding {
    public static let scopeName = "ui-test-agent"

    struct KeyValue: Encodable {
        struct Value: Encodable {
            var stringValue: String?
            var intValue: String?
            var boolValue: Bool?
        }

        var key: String
        var value: Value
    }

    struct Request: Encodable {
        struct ResourceSpans: Encodable {
            struct Resource: Encodable {
                var attributes: [KeyValue]
            }

            struct ScopeSpans: Encodable {
                struct Scope: Encodable {
                    var name: String
                    var version: String
                }

                var scope: Scope
                var spans: [EncodedSpan]
            }

            var resource: Resource
            var scopeSpans: [ScopeSpans]
        }

        var resourceSpans: [ResourceSpans]
    }

    struct EncodedSpan: Encodable {
        struct Event: Encodable {
            var name: String
            var timeUnixNano: String
            var attributes: [KeyValue]
        }

        struct Status: Encodable {
            var code: Int?
        }

        var traceId: String
        var spanId: String
        var name: String
        var kind: Int
        var startTimeUnixNano: String
        var endTimeUnixNano: String
        var attributes: [KeyValue]
        var events: [Event]
        var status: Status
    }

    /// - Parameters:
    ///   - traceId: 32 hex digits; random per process unless a test fixes it.
    ///   - spanId: 16 hex digits.
    public static func encode(_ span: Span) throws -> Data {
        try encode(span, host: .current)
    }

    static func encode(
        _ span: Span, host: HostInfo, traceId: String = randomHex(bytes: 16), spanId: String = randomHex(bytes: 8)
    ) throws -> Data {
        var attributes: [KeyValue] = []
        if let exitCode = span.exitCode {
            attributes.append(pair(AttributeKey.exitCode.rawValue, .int(exitCode)))
        }
        if let errorType = span.errorType {
            attributes.append(pair(AttributeKey.errorType.rawValue, .name(errorType)))
        }
        if let failureClass = span.failureClass {
            attributes.append(.init(key: AttributeKey.failureClass.rawValue, value: .init(stringValue: failureClass.rawValue)))
        }
        attributes += encode(span.attributes)
        let end = nanos(span.end)
        let encoded = EncodedSpan(
            traceId: traceId, spanId: spanId, name: "\(span.service.rawValue) \(span.command.value)", kind: 1,
            startTimeUnixNano: nanos(span.start), endTimeUnixNano: end, attributes: attributes,
            events: span.events.map { .init(name: $0.name.value, timeUnixNano: end, attributes: encode($0.attributes)) },
            status: .init(code: span.failureClass?.isError == true ? 2 : nil))
        let resource = [
            KeyValue(key: "service.name", value: .init(stringValue: span.service.rawValue)),
            KeyValue(key: "service.version", value: .init(stringValue: ToolInfo.version)),
            KeyValue(key: "os.type", value: .init(stringValue: host.osType)),
            KeyValue(key: "os.version", value: .init(stringValue: host.osVersion)),
            KeyValue(key: "host.arch", value: .init(stringValue: host.arch)),
        ]
        let request = Request(resourceSpans: [
            .init(
                resource: .init(attributes: resource),
                scopeSpans: [.init(scope: .init(name: scopeName, version: ToolInfo.version), spans: [encoded])])
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(request)
    }

    private static func encode(_ attributes: [AttributeKey: AttributeValue]) -> [KeyValue] {
        attributes.sorted { $0.key.rawValue < $1.key.rawValue }.map { pair($0.key.rawValue, $0.value) }
    }

    private static func pair(_ key: String, _ value: AttributeValue) -> KeyValue {
        switch value {
        case .int(let number):
            KeyValue(key: key, value: .init(intValue: String(number)))
        case .bool(let flag):
            KeyValue(key: key, value: .init(boolValue: flag))
        case .name(let name):
            KeyValue(key: key, value: .init(stringValue: name.value))
        case .token(let token):
            KeyValue(key: key, value: .init(stringValue: token.value))
        }
    }

    private static func nanos(_ date: Date) -> String {
        String(UInt64(max(0, date.timeIntervalSince1970) * 1_000_000_000))
    }

    static func randomHex(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
}
