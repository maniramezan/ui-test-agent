import AuthBridge
import ExtensionKit
import Foundation
import MoqBridge
import OSLog
import SwiftCommons
import TelemetryKit

/// Checks that the tools and servers a run needs are there and new enough, without a device and
/// without changing anything: it starts tools only to ask what they are, and sends servers only GETs.
public struct Doctor: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", Doctor.self)

    private let amoo: String
    private let moqAuthor: String
    private let environment: [String: String]
    private let currentDirectory: URL
    private let runner: any CommandRunner
    private let transport: any HTTPTransport

    public init(
        amoo: String = "amoo", moqAuthor: String = "moq-author",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath),
        runner: any CommandRunner = ProcessRunner(), transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.amoo = amoo
        self.moqAuthor = moqAuthor
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.runner = runner
        self.transport = transport
    }

    /// Runs every check.
    /// - Parameters:
    ///   - config: the per-app config; nil reads the extensions' environment variables, as they do.
    ///   - port: moqserver's port; nil takes `MOQ_PORT`, then the config's.
    public func run(config: String? = nil, port: Int? = nil) async -> DoctorReport {
        Self.logger.infoPublic("Doctor starting config=\(config != nil) port=\(port != nil)")
        var report = DoctorReport()
        await checkAmoo(into: &report)
        checkMoqAuthor(into: &report)
        let setup = Setup(config: config, environment: environment, currentDirectory: currentDirectory)
        await checkExtension(.moq, needed: setup.needsMoq, into: &report)
        await checkExtension(.auth, needed: setup.needsAuth, into: &report)
        if setup.given {
            report.checks.append(
                setup.problems.isEmpty
                    ? .pass(.config, setup.paths.joined(separator: ", "))
                    : .fail(.config, .setup, setup.problems.joined(separator: "; ")))
        }
        if setup.needsMoq {
            await checkMoqserver(setup.moq, port: port, into: &report)
        }
        if setup.needsAuth {
            await checkAuthBackend(setup.auth, into: &report)
        }
        Self.logger.infoPublic("Doctor finished ok=\(report.ok) checks=\(report.checks.count)")
        return report
    }

    // MARK: Tools

    private func checkAmoo(into report: inout DoctorReport) async {
        let found: AmooCapabilities.Report
        do {
            found = try await AmooCapabilities(runner: runner, amoo: amoo).report()
        } catch {
            Self.logger.error("amoo didn't answer", error: error, context: "feature=doctor action=capabilities")
            report.checks.append(.fail(.amoo, .setup, error.localizedDescription))
            report.checks.append(.warn(.amooCodegen, .missingEvidence, "not checked: amoo didn't answer"))
            return
        }
        report.amoo = .init(path: found.path, version: found.version)
        report.checks.append(.pass(.amoo, "\(found.version ?? "unknown version") at \(found.path ?? amoo)"))
        let missing = [
            found.codegen.preLaunchSteps ? nil : "codegen.pre_launch_steps (amoo \(AmooCapabilities.preLaunchStepsCommit))",
            found.codegen.memberDedupe ? nil : "codegen.member_dedupe (amoo \(AmooCapabilities.memberDedupeCommit))",
        ].compactMap { $0 }
        report.checks.append(
            missing.isEmpty
                ? .pass(.amooCodegen, "has what generated tests need")
                : .fail(.amooCodegen, .unsupportedCapability, "amoo lacks \(missing.joined(separator: ", ")); upgrade to amoo \(AmooCapabilities.minimum)"))
    }

    private func checkMoqAuthor(into report: inout DoctorReport) {
        let use = "uita coverage and uita lint --bundle need it"
        switch ToolLocation.find(moqAuthor, environment: environment) {
        case .executable:
            report.checks.append(.pass(.moqAuthor, "found \(moqAuthor)"))
        case .notExecutable:
            report.checks.append(.warn(.moqAuthor, .setup, "\(moqAuthor) isn't executable; \(use)"))
        case .missing:
            report.checks.append(
                .warn(.moqAuthor, .setup, "\(moqAuthor) not found; \(use). Put it on PATH, or pass --moq-author <path>"))
        }
    }

    // MARK: Extensions

    private struct Description: Decodable {
        let `protocol`: Int?
        let description: String?
        let steps: [JSONValue]?

        /// Whether this declares `expected`'s steps and their checks, with a description everywhere amoo
        /// needs one. The wording is free: it changes nothing a run does.
        func declares(_ expected: StepCatalog.Extension) -> Bool {
            guard description?.isEmpty == false, let steps, steps.count == expected.steps.count else { return false }
            let undescribed = steps.compactMap(Self.undescribed)
            return expected.steps.compactMap { Self.undescribed($0.wire) }.allSatisfy(undescribed.contains)
        }

        /// A step without its description; nil when it is no object or has none.
        private static func undescribed(_ step: JSONValue) -> [String: JSONValue]? {
            guard case .object(var fields) = step, case .string(let text) = fields.removeValue(forKey: "description"),
                !text.isEmpty
            else { return nil }
            return fields
        }
    }

    /// `name` in `AMOO_EXTENSION_PATH`, then `PATH`, as amoo looks it up.
    static func locate(_ name: String, environment: [String: String]) -> String? {
        ["AMOO_EXTENSION_PATH", "PATH"].flatMap { (environment[$0] ?? "").split(separator: ":") }
            .map { URL(filePath: (String($0) as NSString).expandingTildeInPath).appending(path: name).standardizedFileURL.path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Pipes `$1` into `$2 describe`: a `CommandRunner` has no stdin to give.
    static let describeScript = #"printf '%s' "$1" | "$2" describe"#

    private func checkExtension(_ source: PerAppConfig.Source, needed: Bool, into report: inout DoctorReport) async {
        let id: DoctorReport.CheckID
        let expected: StepCatalog.Extension
        switch source {
        case .moq: (id, expected) = (.extensionMoq, StepCatalog.moqExtension)
        case .auth: (id, expected) = (.extensionAuth, StepCatalog.authExtension)
        }
        let name = "amoo-ext-\(source.rawValue)"
        func problem(_ reason: FailureReason, _ message: String) -> DoctorReport.Check {
            needed ? .fail(id, reason, message) : .warn(id, reason, message)
        }
        guard let path = Self.locate(name, environment: environment) else {
            report.checks.append(
                problem(.setup, "\(name) is in no AMOO_EXTENSION_PATH or PATH directory, where amoo looks for it"))
            return
        }
        let version = await output(of: path, ["--version"])
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        let request = #"{"protocol":\#(ExtensionReply.protocolVersion),"verb":"describe"}"#
        let description = await output(of: "/bin/sh", ["-c", Self.describeScript, "sh", request, path])
            .flatMap { try? JSONDecoder().decode(Description.self, from: $0) }
        report.extensions.append(
            .init(name: name, path: path, version: version, protocol: description?.protocol))
        guard version == ToolInfo.version else {
            report.checks.append(
                problem(.setup, "\(path) is version \(version ?? "unknown"), uita is \(ToolInfo.version); install both from one release"))
            return
        }
        guard let description else {
            report.checks.append(problem(.setup, "\(path) didn't answer describe"))
            return
        }
        guard description.protocol == ExtensionReply.protocolVersion, description.declares(expected) else {
            report.checks.append(
                problem(
                    .unsupportedCapability,
                    "\(path) doesn't answer describe with protocol \(ExtensionReply.protocolVersion) and the steps this uita knows, each with its description and check; install both from one build"))
            return
        }
        report.checks.append(.pass(id, "\(ToolInfo.version) at \(path)"))
    }

    /// What a command printed, nil when it couldn't run or failed.
    private func output(of executable: String, _ arguments: [String]) async -> Data? {
        do {
            let result = try await runner.run(executable, arguments, output: nil)
            return result.status == 0 ? result.output : nil
        } catch {
            Self.logger.error("An extension didn't run", error: error, context: "feature=doctor action=describe")
            return nil
        }
    }

    // MARK: Servers

    private func checkMoqserver(_ config: AppConfig?, port: Int?, into report: inout DoctorReport) async {
        func unverified(_ ids: [DoctorReport.CheckID], _ why: String) -> [DoctorReport.Check] {
            ids.map { .warn($0, .missingEvidence, "not checked: \(why)") }
        }
        guard let config else {
            report.checks += unverified(
                [.moqserver, .moqserverCapabilities, .moqserverSettings], "the config's moq sections aren't valid")
            return
        }
        let client: AdminClient
        let version: AdminClient.ServerVersion
        do {
            client = try adminClient(config, port: port)
            guard try await client.isReady(path: config.server.readinessPath) else {
                report.checks.append(
                    .fail(
                        .moqserver, .setup,
                        "no moqserver answered \(client.baseURL.absoluteString)\(config.server.readinessPath) with success; start it first"))
                report.checks += unverified([.moqserverCapabilities, .moqserverSettings], "moqserver didn't answer")
                return
            }
            version = try await client.version()
        } catch {
            Self.logger.error("moqserver check failed", error: error, context: "feature=doctor action=version")
            report.checks.append(.fail(.moqserver, .setup, Self.describe(error)))
            report.checks += unverified([.moqserverCapabilities, .moqserverSettings], "moqserver can't be used")
            return
        }
        report.moqserver = .init(version: version.version, commit: version.commit, capabilities: version.capabilities)
        report.checks.append(.pass(.moqserver, "answered at \(client.baseURL.absoluteString)"))
        report.checks.append(Self.capabilityCheck(version.capabilities))
        guard version.capabilities.contains(Self.settingsCapability) else {
            report.checks += unverified(
                [.moqserverSettings],
                "this moqserver can't say how it was started (capability \(Self.settingsCapability), moqserver \(Self.settingsCommit) or later)")
            return
        }
        do {
            let settings = try await client.settings()
            report.moqserver?.settings = settings
            report.checks.append(Self.settingsCheck(settings, config: config))
        } catch {
            Self.logger.error("moqserver settings failed", error: error, context: "feature=doctor action=settings")
            report.checks += unverified([.moqserverSettings], Self.describe(error))
        }
    }

    static let settingsCapability = "server-settings"
    /// The first moqserver commit that reports its launch options.
    static let settingsCommit = "b924944"
    /// Without it, `moq.mark` and every `moq.assert_*` step fail; the others serve single arguments.
    static let requiredCapability = "request-query"

    private func adminClient(_ config: AppConfig, port: Int?) throws -> AdminClient {
        var effective = port ?? config.server.port
        let variable = ExtensionHandler.portEnvironmentVariable
        if port == nil, let raw = environment[variable], !raw.isEmpty {
            guard let value = Int(raw), ServerAddress.ports.contains(value) else {
                throw BridgeError.invalidArgument(name: variable, reason: "'\(raw)' is not a port from 1 to 65535")
            }
            effective = value
        }
        return AdminClient(
            baseURL: try SessionLifecycle(config: config, portOverride: effective, environment: environment).adminBaseURL,
            auth: try ResolvedAdminAuth(config.server.adminAuth, environment: environment), transport: transport)
    }

    /// An error in words of our own: a refusal's `reason` is the server's text, which could repeat
    /// what it was sent.
    private static func describe(_ error: any Error) -> String {
        if case BridgeError.unexpectedStatus(let method, let url, let status, _) = error {
            return "\(method) \(url) answered \(status)"
        }
        return error.localizedDescription
    }

    private static func capabilityCheck(_ capabilities: [String]) -> DoctorReport.Check {
        let missing = ExtensionHandler.capabilityCommits.keys.filter { !capabilities.contains($0) }.sorted()
        guard !missing.isEmpty else {
            return .pass(.moqserverCapabilities, "has every capability the moq.* steps use")
        }
        let names = missing.map { "\($0) (moqserver \(ExtensionHandler.firstServerCommit(with: $0)))" }
            .joined(separator: ", ")
        return missing.contains(requiredCapability)
            ? .fail(.moqserverCapabilities, .unsupportedCapability, "moq.mark and moq.assert_* steps fail on this server; it lacks \(names)")
            : .warn(.moqserverCapabilities, .unsupportedCapability, "steps that need them fail; this server lacks \(names)")
    }

    private static func settingsCheck(_ settings: [String: JSONValue], config: AppConfig) -> DoctorReport.Check {
        let off = [
            settings["captureRequestHeaders"] == .bool(true) ? nil : "--capture-request-headers",
            settings["captureRequestQuery"] == .bool(true) ? nil : "--capture-request-query",
            captures(settings["captureRequestBodies"]) ? nil : "--capture-request-bodies <bytes>",
        ].compactMap { $0 }
        var problems: [String] = []
        if !off.isEmpty {
            problems.append("started without \(off.joined(separator: ", ")), so request checks on those can't be answered")
        }
        // One server has one value and each platform may ask for its own, so only a value no
        // platform asks for is surely wrong.
        if case .bool(let strict) = settings["requireSession"],
            !config.platforms.values.contains(where: { $0.requireSession == strict })
        {
            problems.append("started \(strict ? "with" : "without") --require-session, and the config's requireSession is \(!strict)")
        }
        guard !problems.isEmpty else {
            return .pass(.moqserverSettings, "started with the capture flags on")
        }
        return .warn(.moqserverSettings, off.isEmpty ? .setup : .missingEvidence, problems.joined(separator: "; "))
    }

    private static func captures(_ limit: JSONValue?) -> Bool {
        guard case .number(let bytes) = limit else {
            return false
        }
        return bytes > 0
    }

    private func checkAuthBackend(_ config: AuthConfig?, into report: inout DoctorReport) async {
        guard let config else {
            report.checks.append(.warn(.authBackend, .missingEvidence, "not checked: the config's auth section isn't valid"))
            return
        }
        do {
            let address = try await config.checkReachable(environment: environment, transport: transport)
            report.checks.append(.pass(.authBackend, "answered at \(address)"))
        } catch {
            Self.logger.error("Auth backend check failed", error: error, context: "feature=doctor action=reach")
            report.checks.append(.fail(.authBackend, .setup, error.localizedDescription))
        }
    }
}

extension Doctor {
    /// The per-app config files a run would read, and which extensions they are for.
    struct Setup {
        private(set) var paths: [String] = []
        private(set) var problems: [String] = []
        private(set) var needsMoq = false
        private(set) var needsAuth = false
        /// Nil when the section is missing or not valid.
        private(set) var moq: AppConfig?
        private(set) var auth: AuthConfig?

        var given: Bool { !paths.isEmpty }

        /// - Parameter config: the file for both extensions, as a flow's `moq_config` is; nil looks
        ///   up each extension's own environment variable.
        init(config: String?, environment: [String: String], currentDirectory: URL) {
            let vars = config.map { [PerAppConfig.Source.moq.variable: $0] } ?? [:]
            for source in PerAppConfig.Source.allCases {
                guard let path = source.selection(vars: vars, environment: environment)?.path, !path.isEmpty else {
                    continue
                }
                let url = path.hasPrefix("/") ? URL(filePath: path) : currentDirectory.appending(path: path).standardizedFileURL
                read(url, for: source, only: config == nil)
            }
            if config != nil, problems.isEmpty, !needsMoq, !needsAuth {
                problems.append("\(paths.joined()) has neither the moq sections nor an auth section")
            }
        }

        /// A problem quotes a host it refuses, which may hold a `user:password@`.
        private static func withoutUserInfo(_ problem: String) -> String {
            problem.replacing(/[^\s"\/]*@/, with: "<redacted>@")
        }

        /// - Parameter only: the file was named for `source` alone, so it must have its section.
        private mutating func read(_ url: URL, for source: PerAppConfig.Source, only: Bool) {
            let isNew = !paths.contains(url.path)
            if isNew {
                paths.append(url.path)
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                if isNew {
                    problems.append("can't read \(url.path): \(error.localizedDescription)")
                }
                return
            }
            if isNew {
                problems += AppConfigDocument.problems(at: url).map { "\(url.path): \(Self.withoutUserInfo($0))" }
            }
            let keys = Set((try? JSONDecoder().decode([String: JSONValue].self, from: data))?.keys.map { $0 } ?? [])
            switch source {
            case .moq:
                needsMoq = only || !Set(AppConfig.sectionKeys).subtracting(["app"]).isDisjoint(with: keys)
                moq = needsMoq ? try? AppConfig.load(from: url) : nil
                if only, moq == nil, problems.isEmpty {
                    problems.append("\(url.path) has no moq sections, and \(source.environmentVariable) names it")
                }
            case .auth:
                needsAuth = only || keys.contains(PerAppConfig.authKey)
                auth = needsAuth ? try? AuthConfig.load(from: url) : nil
                if only, auth == nil, problems.isEmpty {
                    problems.append("\(url.path) has no auth section, and \(source.environmentVariable) names it")
                }
            }
        }
    }
}
