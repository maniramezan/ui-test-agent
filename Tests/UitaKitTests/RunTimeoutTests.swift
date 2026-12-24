import Darwin
import ExtensionKit
import Foundation
import Testing

@testable import UitaKit

/// A folder for one test's scripts and the process ids they write.
struct Scratch {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    /// The ids in the files `names`, once each script has written its own.
    func pids(_ names: String...) async throws -> [pid_t] {
        let start = ContinuousClock.now
        while true {
            let found = names.compactMap { name in
                (try? String(contentsOf: url.appending(path: name), encoding: .utf8)).flatMap { text in
                    text.hasSuffix("\n") ? pid_t(text.trimmingCharacters(in: .newlines)) : nil
                }
            }
            if found.count == names.count {
                return found
            }
            try #require(start.duration(to: .now) < .seconds(30), "the scripts never wrote \(names)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

func exists(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}

/// Whether the process goes away. One whose parent died first is reaped by launchd, a moment later.
func isGone(_ pid: pid_t) async throws -> Bool {
    let start = ContinuousClock.now
    while exists(pid) {
        guard start.duration(to: .now) < .seconds(5) else {
            return false
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@Suite("Stopping a command")
struct ProcessCancellationTests {
    /// Starts `script`, waits for the ids in `names`, cancels the call and returns once it ends.
    private func cancel(
        _ script: String, waitingFor names: [String] = ["child", "grandchild"], in scratch: Scratch,
        output: URL? = nil, childGrace: Duration = .seconds(30), grace: Duration = .seconds(30)
    ) async throws -> (pids: [pid_t], took: Duration, result: CommandResult) {
        let run = Task {
            try await ProcessRunner(childGrace: childGrace, grace: grace).run(
                "/bin/sh", ["-c", "cd '\(scratch.url.path)'; \(script)"], output: output)
        }
        defer { run.cancel() }
        var pids: [pid_t] = []
        for name in names {
            pids += try await scratch.pids(name)
        }
        #expect(pids.allSatisfy(exists))
        let start = ContinuousClock.now
        run.cancel()
        let result = try await run.value
        return (pids, start.duration(to: .now), result)
    }

    @Test("SIGTERM ends the child and its grandchild, with output to a file or to a pipe", arguments: [true, false])
    func childAndGrandchild(toFile: Bool) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            "echo started; sleep 300 & echo $! > grandchild; echo $$ > child; wait", in: scratch,
            output: toFile ? scratch.url.appending(path: "amoo.log") : nil)
        #expect(!exists(stopped.pids[0]), "the child is reaped before the call returns")
        #expect(try await isGone(stopped.pids[1]))
        #expect(stopped.took < .seconds(20), "SIGTERM was enough")
        #expect(stopped.result.status == SIGTERM)
        #expect(stopped.result.output == Data((toFile ? "" : "started\n").utf8))
    }

    @Test("SIGKILL ends a child and grandchild that ignore SIGTERM, once both grace periods are over")
    func ignoresTerm() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            "trap '' TERM; sleep 300 & echo $! > grandchild; echo $$ > child; wait", in: scratch,
            childGrace: .milliseconds(300), grace: .milliseconds(300))
        #expect(!exists(stopped.pids[0]))
        #expect(try await isGone(stopped.pids[1]))
        #expect(stopped.took >= .milliseconds(600))
        #expect(stopped.result.status == SIGKILL)
    }

    @Test("A child that cleans up on SIGTERM keeps what it runs, and the cleanup it starts then completes")
    func cleansUp() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // Job control gives each background job a process group of its own, as amoo's extensions have.
        // The one already running notes any SIGTERM it gets while the child is alive.
        let stopped = try await cancel(
            """
            set -m
            (trap 'echo hit > signalled; exit' TERM; echo ready > ready; while :; do sleep 0.05; done) &
            helper=$!
            trap '(trap "echo hit > signalled; exit" TERM; sleep 1; echo done > cleaned) & wait $!; \
            cp signalled early 2> /dev/null; kill -KILL $helper; exit 143' TERM
            while [ ! -f ready ]; do sleep 0.01; done
            echo $helper > grandchild; echo $$ > child
            while :; do sleep 0.05; done
            """, in: scratch)
        #expect(FileManager.default.fileExists(atPath: scratch.url.appending(path: "cleaned").path))
        #expect(!FileManager.default.fileExists(atPath: scratch.url.appending(path: "early").path))
        #expect(stopped.result.status == 143)
        #expect(stopped.took >= .seconds(1))
        #expect(stopped.took < .seconds(20))
        #expect(try await isGone(stopped.pids[1]))
    }

    @Test("A child that dies at once leaves a grandchild in a group of its own, which is ended without waiting")
    func diesAtOnce() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            "set -m; sleep 300 & echo $! > grandchild; echo $$ > child; exec sleep 300", in: scratch)
        #expect(!exists(stopped.pids[0]))
        #expect(try await isGone(stopped.pids[1]))
        #expect(stopped.took < .seconds(20), "neither grace period was waited out")
        #expect(stopped.result.status == SIGTERM)
    }

    @Test("What a child's cleanup leaves behind is ended once the child exits")
    func cleanupLeftover() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            """
            set -m
            trap 'sleep 300 & echo $! > leftover; sleep 0.5; exit 143' TERM
            echo $$ > child
            while :; do sleep 0.05; done
            """, waitingFor: ["child"], in: scratch)
        let leftover = try await scratch.pids("leftover")[0]
        #expect(try await isGone(leftover))
        #expect(stopped.took < .seconds(20))
        #expect(stopped.result.status == 143)
    }

    @Test("A grandchild that ignores SIGTERM is killed though the child is already gone")
    func grandchildOutlivesChild() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            "(trap '' TERM; exec sleep 300) & echo $! > grandchild; sleep 0.2; echo $$ > child; wait",
            in: scratch, grace: .milliseconds(300))
        #expect(!exists(stopped.pids[0]))
        #expect(try await isGone(stopped.pids[1]))
        #expect(stopped.result.status == SIGTERM)
    }

    @Test("A descendant whose own parent exited before the cancel is ended too")
    func orphan() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let stopped = try await cancel(
            "(sleep 300 & echo $! > grandchild); echo $$ > child; exec sleep 300", in: scratch)
        #expect(!exists(stopped.pids[0]))
        #expect(try await isGone(stopped.pids[1]))
    }

    @Test("A process in a group of its own, orphaned and holding the pipe, is neither signalled nor waited for")
    func detached() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // Job control gives the background job a process group of its own, and the subshell's exit an
        // adoptive parent: the way a daemon leaves the command that started it.
        let stopped = try await cancel(
            "(set -m; sleep 60 & echo $! > grandchild); echo $$ > child; exec sleep 300", in: scratch)
        let detached = stopped.pids[1]
        #expect(!exists(stopped.pids[0]))
        #expect(exists(detached))
        #expect(stopped.took < .seconds(20))
        kill(detached, SIGKILL)
    }

    @Test("Another child of this process isn't signalled")
    func sibling() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let sibling = Process()
        sibling.executableURL = URL(filePath: "/bin/sleep")
        sibling.arguments = ["60"]
        try sibling.run()
        defer { sibling.terminate() }
        _ = try await cancel("sleep 300 & echo $! > grandchild; echo $$ > child; wait", in: scratch)
        #expect(sibling.isRunning)
    }

    @Test("A call cancelled before it starts runs nothing")
    func cancelledFirst() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let marker = scratch.url.appending(path: "ran")
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner().run("/usr/bin/touch", [marker.path], output: nil)
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("Cancelling at any moment of a short command never hangs")
    func racesTheExit() async throws {
        for delay in 0..<30 {
            let run = Task { try await ProcessRunner().run("/bin/sh", ["-c", "head -c 100000 /dev/zero"], output: nil) }
            try await Task.sleep(for: .microseconds(delay * 400))
            run.cancel()
            _ = await run.result
        }
    }

    @Test("Only a running child of this process has a tree")
    func onlyChildren() {
        #expect(ProcessTree(child: getpid()) == nil)
        #expect(ProcessTree(child: 1) == nil)
        #expect(ProcessTree(child: getppid()) == nil)
    }
}

/// Stands in for amoo: a run whose output directory `hangs` names never ends on its own; the others
/// go to `next`.
private struct HangingAmoo: CommandRunner {
    let next: any CommandRunner
    let hangs: @Sendable (_ directory: String) -> Bool

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        if let index = arguments.firstIndex(of: "--output-dir"), hangs(arguments[index + 1]) {
            try await Task.sleep(for: .seconds(3600))
        }
        return try await next.run(executable, arguments, output: output)
    }
}

@Suite("Run timeout")
struct RunTimeoutTests {
    private static let timedOut = RunOutcome.Failure(reason: .timeout)

    @Test("A hung run is stopped and reported as a timeout while the other worker goes on")
    func hungRun() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let amoo = HangingAmoo(next: StubAmoo()) { $0.hasSuffix("run-001") }
        let summary = try await RepeatRunner(runner: amoo).run(
            flow: "flow.amoo.json", runs: 5, runtimes: ["runtime-a", "runtime-b"], outputDirectory: scratch.url,
            runTimeout: .milliseconds(500))
        #expect(summary.passed == 4)
        let hung = try #require(summary.outcomes.first)
        #expect(!hung.passed)
        #expect(hung.exitStatus == 124)
        #expect(hung.failure == Self.timedOut)
        #expect(summary.failures == [FailureGroup(failure: Self.timedOut, runs: [1])])
        #expect(summary.text.contains("1× stopped at --run-timeout [timeout]: runs 1"))
        let json = String(decoding: try JSONEncoder().encode(hung.failure), as: UTF8.self)
        #expect(json == #"{"reason":"timeout"}"#)
    }

    @Test("Zero sets no deadline, and a negative one is refused before any run")
    func limits() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(try RunTimeout.validated(.zero) == nil)
        #expect(try RunTimeout.validated(.seconds(600)) == .seconds(600))
        let amoo = StubAmoo()
        for timeout in [Duration.zero, .seconds(Int.max)] {
            let summary = try await RepeatRunner(runner: amoo).run(
                flow: "flow.amoo.json", runs: 1, runtimes: [], outputDirectory: scratch.url, runTimeout: timeout)
            #expect(summary.passed == 1)
        }
        let refused = UitaError.invalidOption(name: "run-timeout", reason: "must be 0 (no limit) or more seconds")
        await #expect(throws: refused) {
            try await RepeatRunner(runner: amoo).run(
                flow: "flow.amoo.json", runs: 1, runtimes: [], outputDirectory: scratch.url, runTimeout: .seconds(-1))
        }
        await #expect(throws: refused) {
            try await FaultRunner(runner: amoo).run(
                flows: ["flow.amoo.json"], faults: ["a"], runtimes: [], outputDirectory: scratch.url,
                runTimeout: .seconds(-1))
        }
        #expect(await amoo.calls.count == 2)
    }

    @Test("A real command past its deadline is ended with what it started; amoo.log stays, a passing report doesn't count")
    func realCommand() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let script = scratch.url.appending(path: "amoo")
        let text = """
            #!/bin/sh
            cd '\(scratch.url.path)'
            echo working
            echo '{"verdict": "pass", "steps": [{"number": 1, "status": "passed"}]}' > "$4/report.json"
            sleep 300 &
            echo $! > grandchild
            echo $$ > child
            wait

            """
        try Data(text.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let directory = scratch.url.appending(path: "run")
        let result = await FlowInvocation(runner: ProcessRunner(), amoo: script.path, timeout: .seconds(3)).run(
            flow: "flow.amoo.json", runtime: nil, directory: directory, extraArguments: [])
        #expect(result == FlowRunResult(status: 124, failure: Self.timedOut))
        #expect(try String(contentsOf: directory.appending(path: "amoo.log"), encoding: .utf8) == "working\n")
        for pid in try await scratch.pids("child", "grandchild") {
            #expect(try await isGone(pid))
        }
    }

    @Test("A run whose amoo writes its report and exits when stopped is still a timeout", arguments: ["pass", "unknown"])
    func reportWhileStopped(verdict: String) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let script = scratch.url.appending(path: "amoo")
        let text = """
            #!/bin/sh
            report() {
              echo '{"verdict": "\(verdict)", "verdict_reason": "interrupted", "steps": [{"number": 1, "status": "passed"}]}' > "$1"
            }
            trap 'report "$4/report.json"; exit \(verdict == "pass" ? 0 : 143)' TERM
            while :; do sleep 0.05; done

            """
        try Data(text.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let directory = scratch.url.appending(path: "run")
        let result = await FlowInvocation(runner: ProcessRunner(), amoo: script.path, timeout: .seconds(3)).run(
            flow: "flow.amoo.json", runtime: nil, directory: directory, extraArguments: [])
        #expect(result == FlowRunResult(status: 124, failure: Self.timedOut))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "report.json").path))
    }

    @Test("A timed-out run catches no fault, unless another flow does, and a timed-out baseline leaves its flow out")
    func faults() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let flow = #"{"platform": "ios", "vars": {"app_fault": ""}, "steps": [{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "APP_FAULT=${app_fault}"}}]}"#
        let paths = try ["checks", "hangs", "broken"].map { name in
            let url = scratch.url.appending(path: "\(name).amoo.json")
            try Data(flow.utf8).write(to: url)
            return url.path
        }
        let amoo = HangingAmoo(next: FaultStubAmoo(catches: [paths[0]: ["caught"]])) {
            $0.contains("/baseline/") ? $0.hasSuffix("-broken") : $0.hasSuffix("-hangs")
        }
        let summary = try await FaultRunner(runner: amoo).run(
            flows: paths, faults: ["caught", "missed"], runtimes: [],
            outputDirectory: scratch.url.appending(path: "out"), runTimeout: .milliseconds(500))
        #expect(summary.baseline.map(\.passed) == [true, true, false])
        #expect(summary.baseline[2].exitStatus == 124)
        #expect(summary.baseline[2].failure == Self.timedOut)
        #expect(summary.results.map(\.verdict) == [.caught, .inconclusive])
        #expect(summary.results.map { $0.checks.map(\.flow) } == [Array(paths[0...1]), Array(paths[0...1])])
        #expect(summary.results[0].caughtBy.map(\.flow) == [paths[0]])
        #expect(summary.killRate == 0.5)
        #expect(!summary.allCaught)
        #expect(summary.text.contains("\(paths[1]): stopped at --run-timeout [timeout], exit 124, see "))
    }
}
