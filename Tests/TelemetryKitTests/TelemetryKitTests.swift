import ExtensionKit
import ExtensionKit
import Foundation
import Testing

@testable import TelemetryKit

/// Collects what would have gone to a collector.
actor CapturingTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    private let status: Int

    init(status: Int = 200) {
        self.status = status
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url ?? URL(filePath: "/")
        return (Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) ?? .init())
    }
}

func scratchEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
    let home = FileManager.default.temporaryDirectory.appending(path: "telemetry-\(UUID().uuidString)")
    return ["HOME": home.path].merging(extra) { _, new in new }
}

let fixedHost = HostInfo(osType: "darwin", osVersion: "1.2.3", arch: "arm64")

@Suite("Telemetry vocabulary")
struct VocabularyTests {
    @Test("The attribute keys are exactly the documented list")
    func keys() {
        #expect(AttributeKey.allCases.map(\.rawValue) == [
            "process.exit.code", "error.type", "uita.failure.class", "uita.step.tool", "uita.capability.missing",
            "uita.flow.step.tool", "uita.flow.failure_kind", "uita.flow.failure_reason", "uita.count", "uita.runs.count", "uita.runs.passed",
            "uita.runtimes.count", "uita.flows.count", "uita.findings.errors", "uita.findings.warnings",
            "uita.faults.count", "uita.faults.caught",
        ])
        #expect(FailureClass.allCases.map(\.rawValue) == ["tool", "environment", "usage", "verdict"])
    }

    @Test("Tokens pass only listed names")
    func tokens() {
        #expect(Token.amooTool("tap_element").value == "tap_element")
        #expect(Token.amooTool("highlight_a11y_issues").value == "highlight_a11y_issues")
        #expect(Token.amooTool("moq.assert_request").value == "moq.step")
        #expect(Token.amooTool("auth.zzleakmarkerzz").value == "auth.step")
        #expect(Token.failureKind("assertion_mismatch").value == "assertion_mismatch")
        #expect(Token.failureKind("start_covered").value == "start_covered")
        #expect(Token.failureKind("interrupted").value == "interrupted")
        for kind in ExtensionFailureKind.allCases {
            #expect(Token.failureKind(kind.rawValue).value == kind.rawValue)
        }
        for reason in FailureReason.allCases {
            #expect(Token.failureReason(reason).value == reason.rawValue)
        }
        #expect(Token.step("moq", "mark", known: ["mark"]).value == "moq.mark")
        #expect(Token.step("moq", "zzleakmarkerzz", known: ["mark"]) == .other)
        for dropped in [nil, "", "zzleakmarkerzz", "Tap Element", "/Users/someone/flow.json", "acme.do_thing", "tap_element\n"] {
            #expect(Token.amooTool(dropped) == .other)
            #expect(Token.failureKind(dropped) == .other)
        }
    }

    @Test("Errors that aren't ours are a tool defect, except transport and cancellation")
    func classification() {
        struct Foreign: Error {}
        #expect(ErrorClassification.of(Foreign()).failureClass == .tool)
        #expect(ErrorClassification.of(Foreign()).name == .other)
        #expect(ErrorClassification.of(URLError(.timedOut)).failureClass == .environment)
        #expect(ErrorClassification.of(CancellationError()).failureClass == .environment)
        #expect(ErrorClassification.of(CocoaError(.fileWriteNoPermission)).failureClass == .environment)
        #expect(ErrorClassification.of(POSIXError(.ENOTDIR)).failureClass == .environment)
    }
}

@Suite("Telemetry encoding")
struct EncodingTests {
    @Test("A span is one OTLP/JSON request with the resource, scope and status")
    func encode() throws {
        let span = Span(
            service: .amooExtMoq, command: Name("step"), start: Date(timeIntervalSince1970: 10),
            end: Date(timeIntervalSince1970: 10.5), exitCode: 0, failureClass: .environment,
            errorType: Name("BridgeError.missingCapability"),
            attributes: [.stepTool: .token(.step("moq", "assert_request", known: ["assert_request"])), .capabilityMissing: .name(Name("request-query"))])
        let data = try OTLPEncoding.encode(
            span, host: fixedHost, traceId: String(repeating: "a", count: 32), spanId: String(repeating: "b", count: 16))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let resourceSpans = try #require(object["resourceSpans"] as? [[String: Any]])
        let resource = try #require((resourceSpans[0]["resource"] as? [String: Any])?["attributes"] as? [[String: Any]])
        let resourceKeys = resource.compactMap { $0["key"] as? String }
        #expect(resourceKeys == ["service.name", "service.version", "os.type", "os.version", "host.arch"])
        let scope = try #require((resourceSpans[0]["scopeSpans"] as? [[String: Any]])?.first)
        let encoded = try #require((scope["spans"] as? [[String: Any]])?.first)
        #expect(encoded["name"] as? String == "amoo-ext-moq step")
        #expect(encoded["startTimeUnixNano"] as? String == "10000000000")
        #expect(encoded["endTimeUnixNano"] as? String == "10500000000")
        #expect((encoded["status"] as? [String: Any])?["code"] as? Int == 2)
        #expect(text.contains(#"{"key":"uita.capability.missing","value":{"stringValue":"request-query"}}"#))
        #expect(text.contains(#"{"key":"process.exit.code","value":{"intValue":"0"}}"#))
    }

    @Test("A verdict is not an error status")
    func verdict() throws {
        let span = Span(service: .uita, command: Name("repeat"), start: Date(), exitCode: 1, failureClass: .verdict)
        let text = String(decoding: try OTLPEncoding.encode(span, host: fixedHost), as: UTF8.self)
        #expect(text.contains(#""status":{}"#))
    }
}

@Suite("Telemetry consent and settings")
struct SettingsTests {
    @Test("Off unless turned on; anything that turns it off wins")
    func consent() throws {
        let environment = scratchEnvironment()
        let paths = TelemetryPaths(environment: environment)
        #expect(Consent.resolve(environment: environment, paths: paths) == Consent(enabled: false, source: .notChosen))
        try Consent.save(enabled: true, paths: paths)
        #expect(Consent.resolve(environment: environment, paths: paths) == Consent(enabled: true, source: .consentFile))
        for (name, value, source) in [
            ("UITA_TELEMETRY", "0", Consent.Source.environment), ("DO_NOT_TRACK", "1", .doNotTrack),
            ("OTEL_SDK_DISABLED", "true", .otelSDKDisabled),
        ] {
            let off = environment.merging([name: value]) { _, new in new }
            #expect(Consent.resolve(environment: off, paths: paths) == Consent(enabled: false, source: source))
        }
        let both = environment.merging(["UITA_TELEMETRY": "1", "DO_NOT_TRACK": "1"]) { _, new in new }
        #expect(Consent.resolve(environment: both, paths: paths).enabled == false)
        try Consent.save(enabled: false, paths: paths)
        let forced = environment.merging(["UITA_TELEMETRY": "1"]) { _, new in new }
        #expect(Consent.resolve(environment: forced, paths: paths) == Consent(enabled: true, source: .environment))
        try Consent.save(enabled: true, paths: paths)
        for value in ["false", "off", "no", "2"] {
            let off = environment.merging(["UITA_TELEMETRY": value]) { _, new in new }
            #expect(Consent.resolve(environment: off, paths: paths).enabled == false, "UITA_TELEMETRY=\(value)")
        }
    }

    @Test("Paths follow XDG and ignore a relative base")
    func paths() {
        let paths = TelemetryPaths(environment: ["HOME": "/h", "XDG_STATE_HOME": "/s", "XDG_CONFIG_HOME": "relative"])
        #expect(paths.consentFile.path == "/h/.config/uita/telemetry.json")
        #expect(paths.spans.path == "/s/uita/telemetry/spans.jsonl")
    }

    @Test("Export settings come from the standard variables, traces first")
    func export() {
        #expect(ExportSettings.resolve(environment: [:]) == .off)
        #expect(
            ExportSettings.resolve(environment: ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:4318/"])
                == .ready(url: URL(string: "http://127.0.0.1:4318/v1/traces")!, headers: [:], timeout: .seconds(2)))
        #expect(
            ExportSettings.resolve(environment: [
                "OTEL_EXPORTER_OTLP_ENDPOINT": "http://a", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://b/x",
                "OTEL_EXPORTER_OTLP_HEADERS": "k=v%20w, j = 2", "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT": "500",
            ]) == .ready(url: URL(string: "http://b/x")!, headers: ["k": "v w", "j": "2"], timeout: .milliseconds(500)))
        #expect(
            ExportSettings.resolve(environment: ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://a", "OTEL_EXPORTER_OTLP_PROTOCOL": "grpc"])
                == .unsupportedProtocol("grpc"))
        #expect(ExportSettings.resolve(environment: ["OTEL_EXPORTER_OTLP_ENDPOINT": "ftp://a"]) == .invalidEndpoint)
        #expect(ExportSettings.resolve(environment: ["OTEL_EXPORTER_OTLP_ENDPOINT": "httpx://a"]) == .invalidEndpoint)
        #expect(
            ExportSettings.resolve(environment: ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://a", "OTEL_TRACES_EXPORTER": "none"])
                == .off)
    }
}

@Suite("Telemetry store and export")
struct StoreTests {
    private func span(_ command: StaticString = "lint") -> Span {
        Span(service: .uita, command: Name(command), start: Date(timeIntervalSince1970: 1), exitCode: 0)
    }

    @Test("Nothing is written while telemetry is off")
    func off() throws {
        let telemetry = Telemetry(environment: scratchEnvironment(), transport: CapturingTransport(), host: fixedHost)
        telemetry.record(span())
        _ = try telemetry.store.lines()
        try telemetry.store.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: telemetry.paths.directory.path))
    }

    @Test("Records rotate past the size cap, keeping one older file")
    func rotation() throws {
        let store = SpanStore(paths: TelemetryPaths(environment: scratchEnvironment()), rotationBytes: 100)
        for index in 0..<5 {
            try store.append(Data(String(repeating: "\(index)", count: 40).utf8))
        }
        let lines = try store.lines().map { String(decoding: $0, as: UTF8.self) }
        #expect(lines.count == 3)
        #expect(lines.first?.hasPrefix("2") == true)
        #expect(lines.last?.hasPrefix("4") == true)
        try store.deleteAll()
        #expect(try store.lines().isEmpty)
    }

    @Test("Export sends each line once, and keeps lines a collector refused")
    func export() async throws {
        let environment = scratchEnvironment(["UITA_TELEMETRY": "1", "OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:4318"])
        let refused = CapturingTransport(status: 503)
        let failing = Telemetry(environment: environment, transport: refused, host: fixedHost)
        failing.record(span("lint"))
        failing.record(span("repeat"))
        #expect(await failing.export() == .failed)

        let transport = CapturingTransport()
        let telemetry = Telemetry(environment: environment, transport: transport, host: fixedHost)
        #expect(await telemetry.export() == .sent(lines: 2))
        #expect(await telemetry.export() == .sent(lines: 0))
        telemetry.record(span("faults"))
        #expect(await telemetry.export() == .sent(lines: 1))
        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests[0].url?.absoluteString == "http://127.0.0.1:4318/v1/traces")
        #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(requests[0].httpBody)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((object["resourceSpans"] as? [Any])?.count == 2)
    }

    @Test("A cursor past the end of a replaced file starts over")
    func staleCursor() async throws {
        let environment = scratchEnvironment(["UITA_TELEMETRY": "1", "OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:4318"])
        let transport = CapturingTransport()
        let telemetry = Telemetry(environment: environment, transport: transport, host: fixedHost)
        telemetry.record(span("lint"))
        telemetry.record(span("repeat"))
        #expect(await telemetry.export() == .sent(lines: 2))
        try FileManager.default.removeItem(at: telemetry.paths.spans)
        telemetry.record(span("faults"))
        #expect(await telemetry.export() == .sent(lines: 1))
    }

    @Test("A collector that never answers can't hold an export past its timeout")
    func deadline() async {
        actor Stalled: HTTPTransport {
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                try await Task.sleep(for: .seconds(30))
                throw URLError(.timedOut)
            }
        }
        let environment = scratchEnvironment([
            "UITA_TELEMETRY": "1", "OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:4318", "OTEL_EXPORTER_OTLP_TIMEOUT": "100",
        ])
        let telemetry = Telemetry(environment: environment, transport: Stalled(), host: fixedHost)
        telemetry.record(span())
        let started = ContinuousClock.now
        #expect(await telemetry.export() == .failed)
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    @Test("Without consent nothing is exported, even with an endpoint")
    func noConsent() async {
        let transport = CapturingTransport()
        let telemetry = Telemetry(
            environment: scratchEnvironment(["OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:4318"]), transport: transport)
        #expect(await telemetry.export() == .disabled)
        #expect(await transport.requests.isEmpty)
    }
}

@Suite("Feedback links")
struct FeedbackTests {
    @Test("The link names the template and holds only the allowlisted fields")
    func link() throws {
        let url = try #require(
            FeedbackLink.url(
                service: .amooExtMoq, command: Name("step"), errorType: Name("BridgeError.malformedResponse"),
                stepTool: .step("moq", "assert_request", known: ["assert_request"]), protocolVersion: 1, host: fixedHost))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(url.absoluteString.hasPrefix("https://github.com/maniramezan/ui-test-agent/issues/new?"))
        #expect(items.first { $0.name == "template" }?.value == "tool-failure.yml")
        #expect(items.first { $0.name == "title" }?.value == "[amoo-ext-moq] step: BridgeError.malformedResponse")
        #expect(
            items.first { $0.name == "diagnostics" }?.value == """
                tool: amoo-ext-moq \(ToolInfo.version)
                command: step
                error: BridgeError.malformedResponse
                step tool: moq.assert_request
                protocol: 1
                os: darwin 1.2.3 arm64
                """)
        #expect(url.absoluteString.utf8.count <= FeedbackLink.maximumLength)
    }

    @Test("Only a tool defect gets a link")
    func onlyTool() {
        var span = Span(service: .uita, command: Name("lint"), start: Date(), errorType: Name("UitaError.unexpectedOutput"))
        for failureClass in [FailureClass.environment, .usage, .verdict] {
            span.failureClass = failureClass
            #expect(FeedbackLink.message(for: span) == nil)
        }
        span.failureClass = .tool
        #expect(FeedbackLink.message(for: span)?.contains("issues/new?template=tool-failure.yml") == true)
    }
}
