import ExtensionKit
import Foundation
import TelemetryKit

public enum BridgeError: Error, Equatable, LocalizedError {
    case configUnreadable(path: String, reason: String)
    case configInvalid(path: String, problems: [String])
    case configNotGiven
    case platformNotConfigured(platform: String, app: String)
    case unknownPlatform(String?)
    case unknownPlaceholder(name: String)
    case missingAdminCredential(environmentVariable: String)
    case serverNotReady(url: String, seconds: Double)
    case adminUnauthorized(url: String)
    case unexpectedStatus(method: String, url: String, status: Int, reason: String? = nil)
    case malformedResponse(url: String)
    case invalidArgument(name: String, reason: String)
    case unsupportedProtocol(Int)
    case noSession
    case missingCapability(String, step: String)
    /// moqserver's 409 to a request query: it was started without the capture flag the check needs.
    case captureOff(url: String, reason: String?)

    public var errorDescription: String? {
        switch self {
        case .configUnreadable(let path, let reason):
            "Can't read config \(path): \(reason)"
        case .configInvalid(let path, let problems):
            "Config \(path) is invalid:\n" + problems.map { "  - \($0)" }.joined(separator: "\n")
        case .configNotGiven:
            "No per-app config: set the flow variable \(ExtensionHandler.configVariable) or the environment variable \(ExtensionHandler.configEnvironmentVariable)"
        case .platformNotConfigured(let platform, let app):
            "Config for \(app) has no platforms.\(platform)"
        case .unknownPlatform(let platform):
            "Run platform \(platform.map { "'\($0)'" } ?? "(none)") is not ios or android"
        case .unknownPlaceholder(let name):
            "Unknown launch placeholder {{\(name)}}"
        case .missingAdminCredential(let variable):
            "Admin credential environment variable \(variable) is not set"
        case .serverNotReady(let url, let seconds):
            "moqserver did not answer \(url) within \(seconds.formatted())s; start it first (for example the app's serve script)"
        case .adminUnauthorized(let url):
            "moqserver refused admin credentials at \(url) (401)"
        case .unexpectedStatus(let method, let url, let status, let reason):
            "\(method) \(url) answered \(status)" + (reason.map { ": \($0)" } ?? "")
        case .malformedResponse(let url):
            "Unexpected response body from \(url)"
        case .invalidArgument(let name, let reason):
            "Argument \(name): \(reason)"
        case .unsupportedProtocol(let version):
            "amoo sent protocol \(version); this amoo-ext-moq speaks protocol \(ExtensionReply.protocolVersion)"
        case .noSession:
            "No moqserver session for this run; flow_start did not succeed"
        case .missingCapability(let capability, let step):
            "moq.\(step) needs moqserver capability '\(capability)', which this server doesn't report (GET /_admin/version); use moqserver \(ExtensionHandler.firstServerCommit(with: capability)) or later"
        case .captureOff(let url, let reason):
            "POST \(url) answered 409" + (reason.map { ": \($0)" } ?? "")
        }
    }
}

extension BridgeError: TelemetryClassified {
    public var telemetryName: Name {
        switch self {
        case .configUnreadable: Name("BridgeError.configUnreadable")
        case .configInvalid: Name("BridgeError.configInvalid")
        case .configNotGiven: Name("BridgeError.configNotGiven")
        case .platformNotConfigured: Name("BridgeError.platformNotConfigured")
        case .unknownPlatform: Name("BridgeError.unknownPlatform")
        case .unknownPlaceholder: Name("BridgeError.unknownPlaceholder")
        case .missingAdminCredential: Name("BridgeError.missingAdminCredential")
        case .serverNotReady: Name("BridgeError.serverNotReady")
        case .adminUnauthorized: Name("BridgeError.adminUnauthorized")
        case .unexpectedStatus: Name("BridgeError.unexpectedStatus")
        case .malformedResponse: Name("BridgeError.malformedResponse")
        case .invalidArgument: Name("BridgeError.invalidArgument")
        case .unsupportedProtocol: Name("BridgeError.unsupportedProtocol")
        case .noSession: Name("BridgeError.noSession")
        case .missingCapability: Name("BridgeError.missingCapability")
        case .captureOff: Name("BridgeError.captureOff")
        }
    }

    public var failureClass: FailureClass {
        switch self {
        case .configUnreadable, .configInvalid, .configNotGiven, .platformNotConfigured, .unknownPlatform,
            .unknownPlaceholder, .invalidArgument:
            .usage
        case .missingAdminCredential, .serverNotReady, .adminUnauthorized, .unexpectedStatus, .unsupportedProtocol,
            .noSession, .missingCapability, .captureOff:
            .environment
        case .malformedResponse:
            .tool
        }
    }

    /// The `failure_kind` a step or `flow_end` that threw this error replies with.
    var failureKind: ExtensionFailureKind {
        switch self {
        case .missingCapability:
            .missingCapability
        case .captureOff:
            .captureOff
        case .configUnreadable, .configInvalid, .configNotGiven, .platformNotConfigured, .unknownPlatform,
            .unknownPlaceholder, .missingAdminCredential, .serverNotReady, .adminUnauthorized, .unexpectedStatus,
            .malformedResponse, .invalidArgument, .unsupportedProtocol, .noSession:
            ExtensionFailureKind(failureClass)
        }
    }

    /// The missing capability as a fixed name; one this build doesn't know is `_OTHER`.
    var telemetryCapability: Name? {
        guard case .missingCapability(let capability, _) = self else {
            return nil
        }
        switch capability {
        case "request-query": return Name("request-query")
        case "request-query-parameters": return Name("request-query-parameters")
        case "limited-overrides": return Name("limited-overrides")
        case "request-body-predicates": return Name("request-body-predicates")
        case "request-query-distinct": return Name("request-query-distinct")
        case "request-query-increasing": return Name("request-query-increasing")
        default: return .other
        }
    }
}
