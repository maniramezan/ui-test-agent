import AuthBridge
import ExtensionKit
import Foundation
import MoqBridge
import OSLog
import SwiftCommons

/// One thing `uita lint` found in a flow.
public struct Finding: Codable, Sendable, Equatable {
    public enum Severity: String, Codable, Sendable {
        /// The run can pass while checking nothing, or disturb other runs.
        case error
        /// Likely to make the run flaky or harder to read.
        case warning
    }

    public var rule: String
    public var severity: Severity
    /// 1-based, as amoo numbers steps; nil for a finding about the whole flow.
    public var step: Int?
    public var message: String

    public init(rule: String, severity: Severity, step: Int? = nil, message: String) {
        self.rule = rule
        self.severity = severity
        self.step = step
        self.message = message
    }
}

/// Checks a flow, without a device, for mistakes that have made runs pass wrongly or flake.
public struct FlowLinter: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", FlowLinter.self)

    /// Whether a step states an outcome itself, so a tap before it needs no expectation: `wait_for`, or an
    /// assertion of amoo's or an extension's (`assert_visible`, `moq.assert_request`) that a dropped tap can fail.
    static func observes(_ step: Flow.Step) -> Bool {
        guard step.tool != "wait_for" else {
            return true
        }
        return step.localTool.hasPrefix("assert_") && !passesWithoutTap.contains(step.tool)
    }
    /// The `moq.*` checks that pass even when the tap before them was dropped: the ones that nothing went
    /// wrong, and the one that the app reached the session, which its first request settled.
    private static let passesWithoutTap: Set<String> = {
        let absences = StepCatalog.moqExtension.steps.filter {
            if case .absence = $0.check { true } else { false }
        }
        return Set((absences.map(\.name) + ["assert_session_reached"]).map { "moq.\($0)" })
    }()
    static let tapExpectations = ["expect_id", "expect_label", "expect_contains_text"]
    /// `moq.*` steps that read the session's request history.
    static let requestChecks: Set<String> = [
        "assert_request", "assert_no_rejected_requests", "assert_no_unmatched_requests",
        "assert_all_requests_carry_session",
    ]
    static let endpointSteps: Set<String> = ["select_variant", "reset_variant", "assert_request"]

    /// `METHOD /path` keys of the mock bundle, when one was given.
    private let endpoints: Set<String>?
    /// Where relative paths in the flow's variables resolve: amoo's working directory.
    private let workingDirectory: URL
    private let forGeneration: Bool
    private let preLaunchStepsSupported: Bool
    private let memberDedupe: Bool
    private let warningsAsErrors: Bool
    private let environment: [String: String]
    private let fileExists: @Sendable (String) -> Bool

    public init(
        endpoints: Set<String>? = nil,
        workingDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath),
        forGeneration: Bool = false,
        preLaunchStepsSupported: Bool = false,
        memberDedupe: Bool = false,
        warningsAsErrors: Bool = false,
        environment: [String: String] = [:],
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.endpoints = endpoints.map { Set($0.map(Self.normalized)) }
        self.workingDirectory = workingDirectory
        self.forGeneration = forGeneration
        self.preLaunchStepsSupported = preLaunchStepsSupported
        self.memberDedupe = memberDedupe
        self.warningsAsErrors = warningsAsErrors
        self.environment = environment
        self.fileExists = fileExists
    }

    /// Every finding for one flow file: uita's rules, run on the steps a run takes (with each
    /// `call` expanded by amoo), and amoo's own check. Each warning is an error when lint was asked
    /// for that, or when a config file the flow uses sets `lint.warningsAsErrors`.
    /// - Parameters:
    ///   - amoo: `amoo flow check`'s answer for the same file and `--var` arguments.
    ///   - path: the flow's file, which called flows are relative to.
    public func findings(for flow: Flow, at path: String, amoo: AmooFlowCheck.Result) async -> [Finding] {
        let found = await checked(flow, at: path, amoo: amoo)
        guard warningsAsErrors || configAsksWarningsAsErrors(flow) else {
            return found
        }
        return found.map { finding in
            var finding = finding
            finding.severity = .error
            return finding
        }
    }

    private func checked(_ flow: Flow, at path: String, amoo: AmooFlowCheck.Result) async -> [Finding] {
        var target = flow
        if !flow.callSteps.isEmpty {
            guard let expanded = amoo.expanding(flow, at: path) else {
                return Self.merged(lint(flow), with: amoo.findings)
            }
            target = expanded
        }
        let values = await ArgumentValueCheck.findings(target.withoutVariables(runTimeVariables(target)))
        return Self.merged(Self.merged(lint(target), with: values), with: amoo.findings)
    }

    /// Variables that get their value only when the run starts: the email and password the auth
    /// extension returns for each of the config's `runAccounts`. A flow declares them empty in
    /// `vars` to keep amoo's flow check quiet, so that empty value says nothing about the run.
    public func runTimeVariables(_ flow: Flow) -> Set<String> {
        guard let config = authConfig(flow) else {
            return []
        }
        return Set((config.runAccounts ?? []).flatMap { [$0.emailVariable, $0.passwordVariable] })
    }

    public func lint(_ flow: Flow) -> [Finding] {
        // The rules below need every step the run takes; on a caller's steps alone they would be
        // wrong both ways.
        if let first = flow.callSteps.first {
            Self.logger.infoPublic("Skipped a flow with call steps amoo didn't expand")
            return [
                Finding(
                    rule: "call-not-expanded", severity: forGeneration ? .error : .warning, step: first,
                    message: "uita's own rules didn't check this flow: " + AmooFlowCheck.notExpanded("it"))
            ]
        }
        var findings: [Finding] = []
        if let launch = flow.steps.firstIndex(where: \.launchesApp) {
            findings += appLifetime(flow)
            findings += sessionReached(flow, after: launch)
            if forGeneration {
                findings += preLaunchSteps(flow, before: launch)
            }
        } else if forGeneration {
            findings.append(Finding(
                rule: "missing-launch", severity: .error,
                message: "Generated tests launch the app. Use a flow with an explicit app launch so the test runs the same steps."))
        }
        findings += extensionsStarted(flow)
        findings += configFiles(flow)
        findings += sharedAccounts(flow)
        findings += launchKeyConflicts(flow)
        findings += marks(flow)
        if forGeneration {
            findings += markLocals(flow)
            findings += sinceAcrossRelaunch(flow)
        }
        findings += endpointKeys(flow)
        findings += unknownArguments(flow)
        findings += tapOutcomes(flow)
        Self.logger.infoPublic("Linted a flow steps=\(flow.steps.count) findings=\(findings.count)")
        return Self.ordered(findings)
    }

    /// `own` and `others` (amoo's, in amoo's order) together, by step, then rule, then the order
    /// they came in.
    public static func merged(_ own: [Finding], with others: [Finding]) -> [Finding] {
        ordered(own + others)
    }

    static func ordered(_ findings: [Finding]) -> [Finding] {
        findings.enumerated()
            .sorted { ($0.element.step ?? 0, $0.element.rule, $0.offset) < ($1.element.step ?? 0, $1.element.rule, $1.offset) }
            .map(\.element)
    }

    /// An app left running keeps sending its released session id, and other runs' session checks
    /// on a shared server see it.
    private func appLifetime(_ flow: Flow) -> [Finding] {
        guard flow.terminateAppAtEnd != true else {
            return []
        }
        let mocked = flow.uses(extension: "moq")
        return [
            Finding(
                rule: "terminate-app-at-end", severity: mocked ? .error : .warning,
                message: mocked
                    ? "Set \"terminate_app_at_end\": true. The app outlives the run's session and keeps sending its id, which other runs' session checks on the same server then see."
                    : "Set \"terminate_app_at_end\": true so the next run starts from a fresh launch.")
        ]
    }

    /// A launch that never joined the session leaves an empty history, on which every request
    /// check passes.
    private func sessionReached(_ flow: Flow, after launch: Int) -> [Finding] {
        guard flow.uses(extension: "moq") else {
            return []
        }
        let moqSteps = flow.steps.enumerated().filter { $0.element.extensionPrefix == "moq" }
        guard let reached = moqSteps.first(where: {
            $0.offset > launch && $0.element.localTool == "assert_session_reached" && $0.element.optional != true
        }) else {
            return [
                Finding(
                    rule: "session-reached", severity: .error,
                    message: "Add a required moq.assert_session_reached after the app's first request. Without it, a launch that never joined the session leaves an empty history, and every other request check passes on it.")
            ]
        }
        guard
            let early = moqSteps.first(where: { Self.requestChecks.contains($0.element.localTool) }),
            early.offset < reached.offset
        else {
            return []
        }
        return [
            Finding(
                rule: "session-reached", severity: .warning, step: early.offset + 1,
                message: "moq.\(early.element.localTool) runs before moq.assert_session_reached (step \(reached.offset + 1)). Check the session was reached first, so this step can't pass on an empty history.")
        ]
    }

    /// An amoo without `codegen.pre_launch_steps` writes these steps after the launch in a generated test.
    private func preLaunchSteps(_ flow: Flow, before launch: Int) -> [Finding] {
        guard !preLaunchStepsSupported else {
            return []
        }
        return flow.steps[..<launch].enumerated().compactMap { index, step in
            guard step.extensionPrefix == "moq" || step.extensionPrefix == "auth" else { return nil }
            return Finding(
                rule: "pre-launch-step", severity: .error, step: index + 1,
                message: "This amoo's generated test would run \(step.tool) after the first app launch: amoo capabilities reports no codegen.pre_launch_steps, which amoo \(AmooCapabilities.preLaunchStepsCommit) added. Upgrade amoo, or move the step after the launch if startup doesn't depend on it.")
        }
    }

    /// Variables alone don't start an extension: it needs a step of its own or a declaration.
    private func extensionsStarted(_ flow: Flow) -> [Finding] {
        let vars = flow.vars ?? [:]
        var findings: [Finding] = []
        if vars["moq_config"] != nil || vars["moq_port"] != nil, !flow.uses(extension: "moq"), !flow.uses(extension: "auth") {
            findings.append(
                Finding(
                    rule: "extension-not-started", severity: .error,
                    message: "The flow sets moq_config or moq_port but has no moq.* step and doesn't declare \"extensions\": [\"moq\"], so no session is opened and the app launches without one."))
        }
        if vars["auth_config"] != nil, !flow.uses(extension: "auth") {
            findings.append(
                Finding(
                    rule: "extension-not-started", severity: .error,
                    message: "The flow sets auth_config but has no auth.* step and doesn't declare \"extensions\": [\"auth\"], so the auth extension never starts."))
        }
        return findings
    }

    private func configFiles(_ flow: Flow) -> [Finding] {
        var findings: [Finding] = []
        var checked: Set<String> = []
        for source in PerAppConfig.Source.allCases {
            guard let (name, path, url) = configFile(source, flow: flow) else { continue }
            let full = url.path
            guard checked.insert(full).inserted else { continue }
            if path.isEmpty || !fileExists(full) {
                let place = path.hasPrefix("/")
                    ? "which doesn't exist"
                    : "which doesn't exist under \(workingDirectory.path). Relative paths resolve against the directory amoo runs in"
                findings.append(
                    Finding(rule: "config-missing", severity: .error, message: "\(name) is \(path), \(place)."))
                continue
            }
            // Both sections at once: each extension checks only its own when it starts.
            findings += AppConfigDocument.problems(at: url).map {
                Finding(rule: "config-invalid", severity: .error, message: "\(name) \(path): \($0)")
            }
        }
        return findings
    }

    /// A step that changes an account another run can also use makes parallel runs of the flow,
    /// `uita repeat` on several runtimes included, fail or undo each other. On the emulator each
    /// run creates its own (`runAccounts`) or has a tenant of its own (`tenantPerRun`); a backend
    /// keeps runs apart with a `sessionHeader`. Without either, a `uid` is always refused: nothing
    /// tells whether it is a declared account's, and no variable holds one of the run's own.
    private func sharedAccounts(_ flow: Flow) -> [Finding] {
        let changing = flow.steps.enumerated().filter { $0.element.extensionPrefix == "auth" }
        guard !changing.isEmpty, let config = authConfig(flow), !config.hasRunPool else {
            return []
        }
        switch config.provider {
        case .testRoutes:
            return changing.map {
                Finding(
                    rule: "shared-account-changed", severity: .error, step: $0.offset + 1,
                    message: "auth.\($0.element.localTool) changes an account in data every run shares: the config's auth section has no sessionHeader, so parallel runs of this flow collide. Give the backend one data set per run.")
            }
        case .firebaseEmulator:
            let own = Set((config.runAccounts ?? []).map { "${\($0.emailVariable)}" })
            return changing.compactMap { item in
                if let selected = Self.selectorOutsideRunPool(item.element) {
                    return Finding(
                        rule: "shared-account-changed", severity: .error, step: item.offset + 1,
                        message: "auth.\(item.element.localTool) changes \(selected), so parallel runs of this flow collide. Give each run a user pool of its own with auth.tenantPerRun.")
                }
                guard case .string(let email) = item.element.arguments?["email"], !own.contains(email) else {
                    return nil
                }
                let names = own.sorted().joined(separator: ", ")
                return Finding(
                    rule: "shared-account-changed", severity: .error, step: item.offset + 1,
                    message: "auth.\(item.element.localTool) changes \(email), which other runs can use too, so parallel runs of this flow collide. Act on an account the run creates for itself: add it to auth.runAccounts and pass its email variable"
                        + (names.isEmpty ? "." : " (\(names))."))
            }
        }
    }

    /// What a `uid` or `kind` step selects in a project every run shares; nil for a step with neither.
    private static func selectorOutsideRunPool(_ step: Flow.Step) -> String? {
        func isGiven(_ name: String) -> Bool {
            step.arguments?[name].map { $0 != .null } ?? false
        }
        if isGiven("kind") {
            return "every account of a kind in the project all runs share, and a run refuses the step"
        }
        if isGiven("uid") {
            return "an account by its uid in the project all runs share, which can be a declared one or another run's"
        }
        return nil
    }

    /// A launch key set twice: by the flow and an extension it starts, where the flow's value
    /// wins at run time and in a generated test, or by both extensions, where one silently wins
    /// (Swift) or amoo refuses to generate the test (Kotlin, protocol 2).
    private func launchKeyConflicts(_ flow: Flow) -> [Finding] {
        struct Owner {
            var name: String
            // A value made per run ({{sessionId}}, {{baseURL}}): overriding it loses the session or port.
            var perRun: Bool
        }
        var moq: [String: Owner] = [:]
        var auth: [String: Owner] = [:]
        if flow.uses(extension: "auth"), let config = authConfig(flow) {
            for (key, value) in config.launchEnvironment ?? [:] {
                auth[key] = Owner(name: "the auth extension (auth.launchEnvironment)", perRun: value.contains("{{"))
            }
        }
        if flow.uses(extension: "moq"), let platform = flow.platform.flatMap({ Platform(rawValue: $0.lowercased()) }),
            let config = moqConfig(flow), let keys = try? config.platformConfig(for: platform).launchEnvironment
        {
            for (key, value) in keys {
                moq[key] = Owner(
                    name: "the moq extension (platforms.\(platform.rawValue).launchEnvironment)", perRun: value.contains("{{"))
            }
        }
        var findings = Set(moq.keys).intersection(auth.keys).sorted().map { key in
            Finding(
                rule: "launch-key-conflict", severity: .error,
                message: "Both the moq extension (platforms.<platform>.launchEnvironment) and the auth extension (auth.launchEnvironment) set \(key), and this flow starts both: one value silently wins, or amoo refuses to generate the test. Give \(key) to one of them.")
        }
        let owners = moq.merging(auth) { first, _ in first }
        guard !owners.isEmpty else {
            return findings
        }
        for (offset, step) in flow.steps.enumerated() {
            for key in flow.launchEnvironmentKeys(of: step) {
                guard let owner = owners[key] else {
                    continue
                }
                findings.append(
                    owner.perRun
                        ? Finding(
                            rule: "launch-key-conflict", severity: .error, step: offset + 1,
                            message: "\(step.tool) sets \(key), which \(owner.name) also sets for each run. The flow's value wins, at run time and in a generated test, so the app launches without this run's session or port. Leave \(key) to the extension.")
                        : Finding(
                            rule: "launch-key-conflict", severity: .warning, step: offset + 1,
                            message: "\(step.tool) sets \(key), which \(owner.name) also sets. The flow's value wins, at run time and in a generated test; drop one if the override isn't on purpose."))
            }
        }
        return findings
    }

    private func configFile(
        _ source: PerAppConfig.Source, flow: Flow
    ) -> (name: String, path: String, url: URL)? {
        let activeEnvironment = flow.uses(extension: source.rawValue) ? environment : [:]
        guard let (name, raw) = source.selection(vars: flow.vars ?? [:], environment: activeEnvironment),
            let path = name == source.environmentVariable ? raw : flow.resolved(raw)
        else {
            return nil
        }
        let url = path.hasPrefix("/") ? URL(filePath: path) : workingDirectory.appending(path: path).standardizedFileURL
        return (name, path, url)
    }

    private func moqConfig(_ flow: Flow) -> AppConfig? {
        guard let url = configFile(.moq, flow: flow)?.url else { return nil }
        return try? AppConfig.load(from: url)
    }

    /// Whether a config file the flow uses, through moq's lookup or auth's, sets
    /// `lint.warningsAsErrors`.
    private func configAsksWarningsAsErrors(_ flow: Flow) -> Bool {
        PerAppConfig.Source.allCases.contains { source in
            guard let url = configFile(source, flow: flow)?.url, let lint = try? LintConfig.load(from: url) else {
                return false
            }
            return lint.warningsAsErrors == true
        }
    }

    private func authConfig(_ flow: Flow) -> AuthConfig? {
        guard let url = configFile(.auth, flow: flow)?.url else { return nil }
        return try? AuthConfig.load(from: url)
    }

    /// A `since` that names no earlier mark fails at run time, after the device work is done.
    private func marks(_ flow: Flow) -> [Finding] {
        var defined: Set<String> = []
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() where step.extensionPrefix == "moq" {
            if step.localTool == "mark", let name = flow.string("name", of: step) {
                defined.insert(name)
            }
            guard let since = flow.string("since", of: step), Double(since) == nil, !defined.contains(since) else {
                continue
            }
            findings.append(
                Finding(
                    rule: "undefined-mark", severity: .error, step: index + 1,
                    message: "since is \"\(since)\", but no earlier moq.mark step has that name."))
        }
        return findings
    }

    /// A generated test declares one property per `moq.mark`, named from the mark's words alone, and
    /// the extension sees one step at a time: two marks that share a property can only be caught here.
    /// A name set twice is refused unless amoo reports `codegen.member_dedupe`: an amoo without it may
    /// declare the property each time a step's reply carries it.
    private func markLocals(_ flow: Flow) -> [Finding] {
        var seen: [String: (name: String, step: Int)] = [:]
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() where step.extensionPrefix == "moq" && step.localTool == "mark" {
            guard let name = flow.string("name", of: step) else {
                continue
            }
            let member: String
            do {
                member = try TestEmitter.markVariable(name)
            } catch {
                findings.append(
                    Finding(
                        rule: "mark-local", severity: .error, step: index + 1,
                        message: "The mark \"\(name)\" can't name a property in a generated test. Use ASCII letters and digits, at least one letter, with - or _ between words."))
                continue
            }
            if let earlier = seen[member] {
                if earlier.name == name {
                    guard !memberDedupe else {
                        continue
                    }
                    findings.append(
                        Finding(
                            rule: "mark-local", severity: .error, step: index + 1,
                            message: "The mark \"\(name)\" is set again (first at step \(earlier.step)), and amoo capabilities reports no codegen.member_dedupe, which amoo \(AmooCapabilities.memberDedupeCommit) added: this amoo may declare its property twice in a generated test. Upgrade amoo, or give each mark its own name (for a flow called twice, pass the name through a variable of the call)."))
                } else {
                    findings.append(
                        Finding(
                            rule: "mark-local", severity: .error, step: index + 1,
                            message: "The marks \"\(name)\" and \"\(earlier.name)\" (step \(earlier.step)) both become \(member), one property in a generated test, so the later would overwrite the earlier. Give each mark different words."))
                }
            } else {
                seen[member] = (name, index + 1)
            }
        }
        return findings
    }

    /// A generated Android test runs inside the app's process, so its relaunch keeps that process,
    /// while `amoo flow` starts a new one. A request the app sends once per process isn't sent again,
    /// and a check counting from a mark set before the relaunch can find fewer requests in the test
    /// than in the run. Whether a request comes once per process is in the app's code, which lint
    /// doesn't read, so this is a warning, on positive `assert_request` checks only; the rest are left
    /// to the warning `amoo generate test` gives at every Android relaunch.
    ///
    /// A relaunch is a `device_terminate_app` after the first launch, then a launch, both of the first
    /// launch's app, with any steps between. A step whose `app_id` is known only at run time counts as
    /// that app. No other argument of either step is read, so nothing that quiets amoo's warning
    /// quiets this one.
    private func sinceAcrossRelaunch(_ flow: Flow) -> [Finding] {
        guard flow.platform.flatMap({ Platform(rawValue: $0.lowercased()) }) == .android,
            let first = flow.steps.firstIndex(where: \.launchesApp)
        else {
            return []
        }
        let app = flow.string("app_id", of: flow.steps[first])
        func ofApp(_ step: Flow.Step) -> Bool {
            guard let app, let id = flow.string("app_id", of: step) else {
                return true
            }
            return id == app
        }
        var marks: [String: Int] = [:]
        var terminate: Int?
        var relaunches: [(terminate: Int, launch: Int)] = []
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() {
            if index > first, ofApp(step) {
                if step.tool == "device_terminate_app" {
                    terminate = terminate ?? index
                } else if step.launchesApp, let stopped = terminate {
                    relaunches.append((stopped, index))
                    terminate = nil
                }
            }
            guard step.extensionPrefix == "moq" else {
                continue
            }
            if step.localTool == "mark", let name = flow.string("name", of: step) {
                marks[name] = index
            }
            guard step.localTool == "assert_request", Self.expectsRequests(step, in: flow),
                let since = flow.string("since", of: step), Double(since) == nil, let mark = marks[since]
            else {
                continue
            }
            let spanned = relaunches.filter { $0.launch > mark }
            guard let earliest = spanned.first, let latest = spanned.last else {
                continue
            }
            let launches = spanned.map { "\($0.launch + 1)" }
            let at = launches.count == 1 ? "the relaunch at step \(launches[0])" : "the relaunches at steps \(launches.joined(separator: ", "))"
            let which = spanned.count == 1 ? "the relaunch" : "the first relaunch"
            let before = mark < earliest.terminate
                ? " Sent before \(which): move this check before step \(earliest.terminate + 1)."
                : ""
            findings.append(
                Finding(
                    rule: "since-across-relaunch", severity: .warning, step: index + 1,
                    message: "since \"\(since)\" (step \(mark + 1)) spans \(at). A generated Android test relaunches inside the app's process, so a request the app sends once per process isn't sent again, and this check can find fewer requests than amoo flow did.\(before) Sent by a later action: move the mark after step \(latest.launch + 1). Sent by the relaunch itself: confirm in the app's code that every Activity start sends it; if it is once per process, don't generate this flow for Android."))
        }
        return findings
    }

    /// Whether an `assert_request` expects at least one request: no `times`, a `times` of 1 or more,
    /// or one known only at run time.
    static func expectsRequests(_ step: Flow.Step, in flow: Flow) -> Bool {
        switch step.arguments?["times"] {
        case nil:
            true
        case .number(let times):
            times != 0
        case .string:
            flow.string("times", of: step).flatMap { Double($0) } != 0
        default:
            true
        }
    }

    /// An unknown endpoint key matches nothing: a `times: 0` check passes on a typo.
    private func endpointKeys(_ flow: Flow) -> [Finding] {
        guard let endpoints else {
            return []
        }
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated()
        where step.extensionPrefix == "moq" && Self.endpointSteps.contains(step.localTool) {
            guard let endpoint = flow.string("endpoint", of: step), !endpoints.contains(Self.normalized(endpoint))
            else {
                continue
            }
            let closest = Self.closest(to: Self.normalized(endpoint), in: endpoints)
            findings.append(
                Finding(
                    rule: "unknown-endpoint", severity: .error, step: index + 1,
                    message: "\"\(endpoint)\" is not an endpoint of the bundle."
                        + (closest.map { " Closest: \"\($0)\"." } ?? "")))
        }
        return findings
    }

    /// An extension fails a step on an argument it doesn't take, but only when the step runs, after
    /// the device work before it. amoo checks its own tools (`amoo-check`); it can't see these.
    private func unknownArguments(_ flow: Flow) -> [Finding] {
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() {
            guard let prefix = step.extensionPrefix, let accepted = StepCatalog.arguments(of: step.localTool, in: prefix)
            else {
                continue
            }
            for name in (step.arguments ?? [:]).keys.sorted() where !accepted.contains(name) {
                findings.append(
                    Finding(
                        rule: "unknown-argument", severity: .error, step: index + 1,
                        message: "\(step.tool) takes no argument \"\(name)\", so amoo-ext-\(prefix) fails this step when it runs. "
                            + Self.argumentHint(for: name, accepted: accepted)))
            }
        }
        return findings
    }

    /// A near miss by name, else the arguments the step takes.
    static func argumentHint(for name: String, accepted: Set<String>) -> String {
        if let closest = accepted.min(by: { (distance($0, name), $0) < (distance($1, name), $1) }),
            distance(closest, name) <= 2, distance(closest, name) < min(closest.count, name.count)
        {
            return "Did you mean \(closest)?"
        }
        return accepted.isEmpty ? "It takes no arguments." : "It takes \(accepted.sorted().joined(separator: ", "))."
    }

    /// amoo knows where it tapped, not what was meant: a tap states its outcome, or the next
    /// step observes it.
    private func tapOutcomes(_ flow: Flow) -> [Finding] {
        var findings: [Finding] = []
        for (index, step) in flow.steps.enumerated() where step.tool == "tap_element" {
            let arguments = step.arguments ?? [:]
            guard !Self.tapExpectations.contains(where: { arguments[$0] != nil }) else {
                continue
            }
            let next = index + 1 < flow.steps.count ? flow.steps[index + 1] : nil
            if let next, Self.observes(next) {
                continue
            }
            findings.append(
                Finding(
                    rule: "tap-outcome", severity: .warning, step: index + 1,
                    message: "This tap states no outcome (expect_id, expect_label or expect_contains_text; expect_absent=true for something that should close) and the next step doesn't observe one, so a dropped tap goes unnoticed until a later step fails."))
        }
        return findings
    }

    /// `METHOD /path`, upper-cased method, no trailing slash.
    static func normalized(_ key: String) -> String {
        let parts = key.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return key
        }
        var path = parts[1].trimmingCharacters(in: .whitespaces)
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return "\(parts[0].uppercased()) \(path)"
    }

    /// The key of the same method fewest edits away from `key`.
    static func closest(to key: String, in keys: Set<String>) -> String? {
        let method = key.split(separator: " ").first.map(String.init) ?? ""
        return keys.filter { $0.hasPrefix(method + " ") }
            .min { (distance($0, key), $0) < (distance($1, key), $1) }
    }

    /// Levenshtein distance.
    static func distance(_ first: String, _ second: String) -> Int {
        let a = Array(first)
        let b = Array(second)
        var previous = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var current = [i + 1]
            for (j, right) in b.enumerated() {
                current.append(min(previous[j] + (left == right ? 0 : 1), previous[j + 1] + 1, current[j] + 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
