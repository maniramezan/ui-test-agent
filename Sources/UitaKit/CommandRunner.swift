import ExtensionKit
import Foundation
import OSLog
import SwiftCommons
import Synchronization

/// What a finished command left behind.
public struct CommandResult: Sendable, Equatable {
    public var status: Int32
    public var output: Data

    public init(status: Int32, output: Data) {
        self.status = status
        self.output = output
    }
}

/// Runs one command to its end. Swapped for a stub in tests.
public protocol CommandRunner: Sendable {
    /// - Parameter output: where stdout and stderr go; nil collects stdout into the result.
    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult
}

/// Runs commands found on `PATH`. Cancelling a call stops the command and everything it started, and
/// the call then returns the command's own exit status and the output read so far.
public struct ProcessRunner: CommandRunner {
    private static let logger = Logger.forType(subsystem: "UITestAgent", ProcessRunner.self)

    /// How long a cancelled command gets after SIGTERM to clean up and exit before what it started is
    /// signalled too. An interrupted `amoo flow` ends its extensions, writes its report and exits within 9 s.
    private let childGrace: Duration
    /// How long whatever then still runs gets between SIGTERM and SIGKILL.
    private let grace: Duration

    public init() {
        self.init(childGrace: .seconds(10), grace: .seconds(5))
    }

    init(childGrace: Duration, grace: Duration) {
        self.childGrace = childGrace
        self.grace = grace
    }

    public func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        // The command's process group isn't the terminal's foreground one, so reading the terminal would
        // stop it (SIGTTIN).
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        if let output {
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
        }
        Self.logger.debugPublic("Starting \(executable) arguments=\(arguments.count)")
        let reader = PipeReader()
        let cancellation = ProcessCancellation(childGrace: childGrace, grace: grace, reader: reader)
        return try await withTaskCancellationHandler {
            let status: Int32 = try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    Self.logger.error("Could not start a command", error: error, context: "executable=\(executable)")
                    process.terminationHandler = nil
                    continuation.resume(
                        throwing: UitaError.toolFailed(tool: executable, reason: error.localizedDescription))
                    return
                }
                if output == nil {
                    reader.start(reading: pipe.fileHandleForReading)
                }
                cancellation.started(process.processIdentifier)
            }
            let data = output == nil ? await reader.collected() : Data()
            await cancellation.finish()
            Self.logger.debugPublic("\(executable) exited status=\(status) bytes=\(data.count)")
            return CommandResult(status: status, output: data)
        } onCancel: {
            cancellation.cancel()
        }
    }
}

/// Ends one command's processes when its call is cancelled, whichever comes first: the command's
/// start or the cancellation.
private final class ProcessCancellation: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", ProcessCancellation.self)

    private struct State {
        var tree: ProcessTree?
        var started = false
        var cancelled = false
        var termination: Task<Void, Never>?
    }

    private let state = Mutex(State())
    private let childGrace: Duration
    private let grace: Duration
    private let reader: PipeReader

    init(childGrace: Duration, grace: Duration, reader: PipeReader) {
        self.childGrace = childGrace
        self.grace = grace
        self.reader = reader
    }

    func started(_ pid: pid_t) {
        let tree = ProcessTree(child: pid)
        state.withLock {
            $0.tree = tree
            $0.started = true
            terminateIfNeeded(&$0)
        }
    }

    func cancel() {
        state.withLock {
            $0.cancelled = true
            terminateIfNeeded(&$0)
        }
    }

    /// Waits for a termination under way: a descendant can outlive the command itself.
    func finish() async {
        await state.withLock { $0.termination }?.value
    }

    private func terminateIfNeeded(_ state: inout State) {
        guard state.started, state.cancelled, state.termination == nil else {
            return
        }
        state.termination = Task { [tree = state.tree, childGrace, grace, reader] in
            Self.logger.infoPublic("Stopping a cancelled command")
            await tree?.terminate(childGrace: childGrace, grace: grace)
            // A process that detached itself from the command isn't stopped, and can hold the pipe open.
            reader.stopSoon()
            Self.logger.infoPublic("Stopped a cancelled command")
        }
    }
}

/// Reads a pipe to its end while the command runs. A command whose output outgrows the pipe's buffer
/// blocks until someone reads, so reading only after it exits would wait forever.
private final class PipeReader: Sendable {
    private struct State {
        var data = Data()
        var channel: DispatchIO?
    }

    private let group = DispatchGroup()
    private let queue = DispatchQueue(label: "UITestAgent.PipeReader")
    private let state = Mutex(State())

    func start(reading handle: FileHandle) {
        // The cleanup handler keeps the handle, and so its descriptor, open until the channel is done.
        let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in
            try? handle.close()
        }
        // Hands over each chunk as it arrives: stopping the channel drops what it still holds back.
        channel.setLimit(lowWater: 1)
        state.withLock { $0.channel = channel }
        group.enter()
        channel.read(offset: 0, length: .max, queue: queue) { done, chunk, _ in
            if let chunk {
                self.state.withLock { $0.data.append(contentsOf: chunk) }
            }
            if done {
                channel.close()
                self.group.leave()
            }
        }
    }

    /// Gives up on whatever hasn't been read a second from now, even with a writer still holding the
    /// pipe. What the ended processes left in it is read well before that.
    func stopSoon() {
        guard let channel = state.withLock({ $0.channel }) else {
            return
        }
        queue.asyncAfter(deadline: .now() + 1) { channel.close(flags: .stop) }
    }

    /// Everything read, once the writers have closed their end or reading was stopped; empty if
    /// reading never started.
    func collected() async -> Data {
        await withCheckedContinuation { continuation in
            group.notify(queue: queue) {
                continuation.resume(returning: self.state.withLock { $0.data })
            }
        }
    }
}

/// Reads a mock bundle's endpoint keys through `moq-author`, the bundle's own tool.
public struct BundleEndpoints: Sendable {
    private let runner: any CommandRunner
    private let moqAuthor: String

    public init(runner: any CommandRunner = ProcessRunner(), moqAuthor: String = "moq-author") {
        self.runner = runner
        self.moqAuthor = moqAuthor
    }

    private struct Listing: Decodable {
        struct Endpoint: Decodable {
            let method: String
            let path: String
        }

        let endpoints: [Endpoint]
    }

    /// `METHOD /path` for every endpoint of the bundle at `path`.
    public func keys(ofBundleAt path: String) async throws -> Set<String> {
        let result = try await runner.run(moqAuthor, ["endpoint", "list", "--project", path], output: nil)
        guard result.status == 0 else {
            throw UitaError.notFound(moqAuthor, status: result.status, option: "--moq-author")
                ?? .toolFailed(tool: moqAuthor, reason: "endpoint list exited \(result.status) for \(path)")
        }
        do {
            let listing = try JSONDecoder().decode(Listing.self, from: result.output)
            return Set(listing.endpoints.map { "\($0.method.uppercased()) \($0.path)" })
        } catch {
            throw UitaError.unexpectedOutput(tool: moqAuthor, command: "endpoint list")
        }
    }
}

/// Runs `amoo flow check`, amoo's device-free check of a flow against its own rules: keys, tools,
/// tool arguments and their values, variables, and the steps its extensions offer.
public struct AmooFlowCheck: Sendable {
    private static let logger = Logger.forType(subsystem: "UITestAgent", AmooFlowCheck.self)
    static let rule = "amoo-check"

    private let runner: any CommandRunner
    private let amoo: String

    public init(runner: any CommandRunner = ProcessRunner(), amoo: String = "amoo") {
        self.runner = runner
        self.amoo = amoo
    }

    private struct Report: Decodable {
        struct Item: Decodable {
            let severity: String
            let code: String
            let step: Int?
            let message: String
            /// The extension an `extension_unavailable` finding is about.
            let key: String?
        }

        /// The flow as a run sees it, every `call` replaced by the called flow's steps (amoo
        /// `4a86f2f`). A called flow's own variables are already filled in, so its steps resolve
        /// in the top-level flow's scope. Missing from an older amoo, and when a call can't be expanded.
        struct Expanded: Decodable {
            struct Group: Decodable {
                /// The called flow, relative to the top-level flow's directory.
                let flow: String
            }

            /// A step as amoo prints it; `group` is set on a step a called flow brought in.
            struct Step: Decodable {
                let step: Flow.Step
                let group: String?

                init(from decoder: any Decoder) throws {
                    step = try Flow.Step(from: decoder)
                    enum Keys: String, CodingKey { case group }
                    group = try decoder.container(keyedBy: Keys.self).decodeIfPresent(String.self, forKey: .group)
                }
            }

            let steps: [Step]
            let groups: [Group]?
            /// Every extension the run starts (amoo `28e54ad`): declared by the flow or a called
            /// flow, or used by a step.
            let extensions: [String]?
        }

        let findings: [Item]
        let expanded: Expanded?
    }

    /// What `amoo flow check` said about a flow.
    public struct Result: Sendable, Equatable {
        /// amoo's findings, as lint findings of the rule `amoo-check`.
        public var findings: [Finding]
        /// The flow's steps with every `call` expanded, numbered as `findings` number them; nil
        /// when amoo gave none.
        public var expandedSteps: [Flow.Step]?
        /// The called flows, relative to the top-level flow's directory, in amoo's group order.
        public var calledFlows: [String]
        /// The extensions the run starts, as amoo lists them; nil from an amoo before `28e54ad`.
        public var expandedExtensions: [String]?
        /// For each of `expandedSteps`, whether a called flow brought it in.
        public var fromCall: [Bool]
        /// The extensions amoo couldn't find (`moq`, `auth`), from its `extension_unavailable` findings.
        public var unavailableExtensions: [String]

        public init(
            findings: [Finding], expandedSteps: [Flow.Step]? = nil, calledFlows: [String] = [],
            expandedExtensions: [String]? = nil, fromCall: [Bool]? = nil, unavailableExtensions: [String] = []
        ) {
            self.findings = findings
            self.expandedSteps = expandedSteps
            self.calledFlows = calledFlows
            self.expandedExtensions = expandedExtensions
            self.fromCall = fromCall ?? Array(repeating: false, count: expandedSteps?.count ?? 0)
            self.unavailableExtensions = unavailableExtensions
        }

        /// These findings with `other`'s expansion, e.g. one amoo printed without `--var`.
        public func withExpansion(of other: Result) -> Result {
            Result(
                findings: findings, expandedSteps: other.expandedSteps, calledFlows: other.calledFlows,
                expandedExtensions: other.expandedExtensions, fromCall: other.fromCall,
                unavailableExtensions: unavailableExtensions)
        }

        /// `flow` as a run sees it: amoo's expanded steps and the extensions the run starts. An
        /// amoo before `28e54ad` doesn't list them, so then each called flow's declared
        /// `extensions` are read from its file and added to the flow's own, as amoo adds them.
        /// Nil when amoo gave no expansion.
        /// - Parameter path: the top-level flow's file, which called flows are relative to.
        public func expanding(_ flow: Flow, at path: String) -> Flow? {
            guard let expandedSteps else {
                return nil
            }
            var expanded = flow.replacingSteps(with: Self.merged(expandedSteps, fromCall: fromCall, into: flow))
            if let expandedExtensions {
                expanded.extensions = expandedExtensions.isEmpty ? flow.extensions : expandedExtensions
                return expanded
            }
            let directory = URL(filePath: path).standardizedFileURL.deletingLastPathComponent()
            var extensions = flow.extensions ?? []
            for called in calledFlows {
                let url = called.hasPrefix("/") ? URL(filePath: called) : directory.appending(path: called)
                for name in (try? Flow.load(from: url))?.extensions ?? [] where !extensions.contains(name) {
                    extensions.append(name)
                }
            }
            expanded.extensions = extensions.isEmpty ? flow.extensions : extensions
            return expanded
        }

        /// amoo masks values in what it prints (amoo `6f53d77`): a `--var` value or a secret-named
        /// variable's value becomes `<redacted>` wherever its text appears. The flow's own steps are
        /// taken as written, so only the steps a call brought in come from amoo; amoo keeps the
        /// order, so the flow's steps line up with the expanded ones a call didn't bring in.
        static func merged(_ expanded: [Flow.Step], fromCall: [Bool], into flow: Flow) -> [Flow.Step] {
            let own = flow.steps.filter { $0.tool != "call" }
            guard fromCall.count == expanded.count, fromCall.filter({ !$0 }).count == own.count else {
                return expanded
            }
            var next = own.makeIterator()
            return zip(expanded, fromCall).map { step, called in
                called ? step : next.next() ?? step
            }
        }

        /// amoo's reason a call couldn't be expanded, when it gave one.
        var expansionProblem: String? {
            findings.first { $0.severity == .error && $0.message.hasSuffix("(invalid_call)") }?.message
        }
    }

    /// amoo's findings for the flow at `path`, as lint findings of the rule `amoo-check`.
    public func findings(forFlowAt path: String, extraArguments: [String] = []) async throws -> [Finding] {
        try await check(flowAt: path, extraArguments: extraArguments).findings
    }

    /// The flow at `path` as a run sees it: its own top-level settings and `vars`, with the steps
    /// of every called flow in place of its `call` steps. A flow without a `call` step is read
    /// without asking amoo.
    /// - Parameter extraArguments: amoo arguments whose `--var` pairs are laid over the flow's
    ///   `vars`. They never go to amoo, which would mask their values in the steps it prints.
    /// - Throws: when the flow has a `call` step and amoo gives no expanded flow.
    public func load(flowAt path: String, extraArguments: [String] = []) async throws -> Flow {
        let flow = try Flow.load(from: URL(filePath: path)).overriding(with: extraArguments)
        guard !flow.callSteps.isEmpty else {
            return flow
        }
        let result = try await check(flowAt: path)
        guard let expanded = result.expanding(flow, at: path) else {
            let reason = Self.notExpanded(path) + (result.expansionProblem.map { ": \($0)" } ?? "")
            let error = UitaError.toolFailed(tool: amoo, reason: reason)
            Self.logger.error("amoo gave no expanded flow", error: error, context: "action=load")
            throw error
        }
        return expanded
    }

    static func notExpanded(_ path: String) -> String {
        "\(path) calls another flow, and amoo's flow check gave no expanded flow: an amoo before 4a86f2f, or a call it can't expand (run amoo flow check on the flow)"
    }

    /// amoo's findings for the flow at `path` and the flow's expanded steps.
    /// - Parameter extraArguments: passed on after the flow, e.g. `--var name=value` for a variable
    ///   the run gives only on its command line.
    public func check(flowAt path: String, extraArguments: [String] = []) async throws -> Result {
        Self.logger.debugPublic("Checking a flow with amoo extraArguments=\(extraArguments.count)")
        let result = try await runner.run(
            amoo, ["flow", "check", URL(filePath: path).standardizedFileURL.path, "--json"] + extraArguments,
            output: nil)
        guard result.status == 0 || result.status == 1 else {
            let reason = result.status == 64
                ? "flow check refused its arguments (exit 64): an amoo without `flow check` (it needs 7978ba4 or later), or an argument after -- that flow check doesn't take"
                : "flow check exited \(result.status) without a report"
            let error = UitaError.notFound(amoo, status: result.status, option: "--amoo") ?? .toolFailed(tool: amoo, reason: reason)
            Self.logger.error("amoo flow check could not run", error: error, context: "status=\(result.status)")
            throw error
        }
        guard let report = try? JSONDecoder().decode(Report.self, from: result.output) else {
            let error = UitaError.unexpectedOutput(tool: amoo, command: "flow check")
            Self.logger.error("amoo flow check printed no report", error: error, context: "status=\(result.status)")
            throw error
        }
        Self.logger.infoPublic(
            "amoo flow check findings=\(report.findings.count) expanded=\(report.expanded != nil)")
        let findings = report.findings.map { item in
            Finding(
                rule: Self.rule, severity: item.severity == "warning" ? .warning : .error, step: item.step,
                message: "\(item.message) (\(item.code))")
        }
        return Result(
            findings: findings, expandedSteps: report.expanded?.steps.map(\.step),
            calledFlows: report.expanded?.groups?.map(\.flow) ?? [],
            expandedExtensions: report.expanded?.extensions,
            fromCall: report.expanded?.steps.map { $0.group != nil },
            unavailableExtensions: report.findings.compactMap { $0.code == "extension_unavailable" ? $0.key : nil })
    }

    /// This repo's extensions, the only ones the hint can say where to find.
    static let ownExtensions: Set<String> = ["moq", "auth"]

    /// One line for a lint run in which amoo couldn't start one of this repo's extensions, however
    /// many flows it hit, or nil. amoo reports `extension_unavailable` for an extension it can't
    /// find and for one whose `describe` fails, so an extension uita finds itself, in
    /// `AMOO_EXTENSION_PATH` or on `PATH`, gets no hint: amoo's own message says what went wrong.
    /// - Parameters:
    ///   - missing: for each flow, the extensions amoo couldn't start.
    ///   - uitaDirectories: where the running uita is, as called and with links resolved; the first
    ///     that holds every missing extension, as a build or an install of this repo does, is named.
    public static func extensionHint(
        missing: [[String]], uitaDirectories: [URL], environment: [String: String],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        // amoo expands a leading ~ in each entry, so the lookup does too.
        let searched = ["AMOO_EXTENSION_PATH", "PATH"].flatMap { (environment[$0] ?? "").split(separator: ":") }
            .map { (String($0) as NSString).expandingTildeInPath }
        let absent = Set(missing.joined()).intersection(ownExtensions).filter { key in
            !searched.contains { isExecutable(URL(filePath: $0).appending(path: "amoo-ext-\(key)").path) }
        }
        guard !absent.isEmpty else {
            return nil
        }
        let names = absent.sorted().map { "amoo-ext-\($0)" }
        let flows = missing.count { !absent.isDisjoint(with: $0) }
        let (subject, object) = names.count == 1 ? ("It is", "it") : ("They are", "them")
        let found = "hint: amoo couldn't find \(names.joined(separator: " or ")) for \(flows) flow\(flows == 1 ? "" : "s"): "
            + "\(subject.lowercased()) in no AMOO_EXTENSION_PATH or PATH directory."
        let beside = uitaDirectories.first { directory in
            names.allSatisfy { isExecutable(directory.appending(path: $0).path) }
        }
        if let beside {
            return found + " \(subject) next to uita: set AMOO_EXTENSION_PATH=\(Self.shellQuoted(beside.path)), as for a run."
        }
        return found + " Set AMOO_EXTENSION_PATH to the directory that holds \(object) (ui-test-agent's .build/debug for a build from source), as for a run, or put \(object) on PATH."
    }

    /// `text` as a shell reads it back: as it is when it has nothing a shell treats specially, else
    /// in single quotes.
    static func shellQuoted(_ text: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._+-")
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ plain.contains($0) }) else {
            return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }
        return text
    }
}
