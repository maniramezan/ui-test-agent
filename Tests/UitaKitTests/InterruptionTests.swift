import Darwin
import Foundation
import Testing

@testable import UitaKit

private final class BundleMarker {}

/// A real `uita` process, with a shell script for its amoo.
private struct RunningUita {
    let process = Process()
    let scratch: Scratch

    /// - Parameter amoo: the script's body, run in the scratch folder.
    init(_ arguments: [String], amoo body: String, in scratch: Scratch) throws {
        self.scratch = scratch
        try Self.write("#!/bin/sh\ncd '\(scratch.url.path)'\n\(body)\n", to: scratch.url.appending(path: "amoo"))
        process.executableURL = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "uita")
        process.arguments = arguments
        process.currentDirectoryURL = scratch.url
        process.environment = ProcessInfo.processInfo.environment.merging(["UITA_TELEMETRY": "0"]) { $1 }
        for (name, stream) in [("stdout", \Process.standardOutput), ("stderr", \Process.standardError)] {
            let url = scratch.url.appending(path: name)
            try Data().write(to: url)
            process[keyPath: stream] = try FileHandle(forWritingTo: url)
        }
        try process.run()
    }

    static func write(_ script: String, to url: URL) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func text(_ name: String) throws -> String {
        try String(contentsOf: scratch.url.appending(path: name), encoding: .utf8)
    }

    /// Sends `signal` to uita alone and waits for uita's end.
    func interrupt(_ signal: Int32) async throws {
        kill(process.processIdentifier, signal)
        let start = ContinuousClock.now
        while process.isRunning {
            guard start.duration(to: .now) < .seconds(30) else {
                process.terminate()
                kill(process.processIdentifier, SIGKILL)
                Issue.record("uita outlived signal \(signal)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@Suite("Interrupting uita")
struct InterruptionTests {
    /// Starts what a run starts, a child and a grandchild, and never ends.
    private static let hang = "sleep 300 & echo $! > grandchild; echo $$ > child; wait"

    /// Interrupts uita once its command and the command's own child run, and checks that all three are
    /// gone, uita by the signal and with nothing printed.
    private func check(_ arguments: [String], amoo: String = hang, signal: Int32 = SIGTERM, in scratch: Scratch) async throws {
        let uita = try RunningUita(arguments, amoo: amoo, in: scratch)
        let pids = try await scratch.pids("child", "grandchild")
        #expect(pids.allSatisfy(exists))
        try await uita.interrupt(signal)
        #expect(uita.process.terminationReason == .uncaughtSignal)
        #expect(uita.process.terminationStatus == signal)
        for pid in pids {
            #expect(try await isGone(pid))
        }
        #expect(try uita.text("stdout") == "")
        #expect(try uita.text("stderr") == "")
    }

    @Test("A signal to repeat ends amoo and what amoo started, starts no further run and prints no summary",
          arguments: [SIGINT, SIGTERM, SIGHUP])
    func repeatFlow(signal: Int32) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try await check(
            ["repeat", "flow.amoo.json", "--runs", "3", "--output-dir", "out", "--amoo", "./amoo", "--json"],
            signal: signal, in: scratch)
        let runs = try FileManager.default.contentsOfDirectory(atPath: scratch.url.appending(path: "out").path)
        #expect(runs == ["run-001"])
    }

    @Test("A signal to faults during the baseline starts no fault run")
    func faults() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let flow = #"{"vars": {"app_fault": ""}, "steps": [{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "APP_FAULT=${app_fault}"}}]}"#
        try Data(flow.utf8).write(to: scratch.url.appending(path: "flow.amoo.json"))
        try await check(
            ["faults", "flow.amoo.json", "--fault", "a", "--output-dir", "out", "--amoo", "./amoo"], in: scratch)
        let written = try FileManager.default.contentsOfDirectory(atPath: scratch.url.appending(path: "out").path)
        #expect(written == ["baseline"])
    }

    @Test("A signal ends the commands lint, coverage and doctor started", arguments: ["lint", "coverage", "doctor"])
    func deviceFree(command: String) async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let flow = #"{"steps": [{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}]}"#
        try Data(flow.utf8).write(to: scratch.url.appending(path: "flow.amoo.json"))
        let arguments = switch command {
        case "coverage": ["coverage", "flow.amoo.json", "--bundle", "x.moqproj", "--moq-author", "./amoo"]
        case "lint": ["lint", "flow.amoo.json", "--amoo", "./amoo"]
        default: ["doctor", "--amoo", "./amoo"]
        }
        try await check(arguments, in: scratch)
    }

    @Test("A command that fails without a signal keeps its own exit status and summary")
    func noSignal() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let uita = try RunningUita(
            ["repeat", "flow.amoo.json", "--runs", "1", "--output-dir", "out", "--amoo", "./amoo"], amoo: "exit 1",
            in: scratch)
        while uita.process.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(uita.process.terminationReason == .exit)
        #expect(uita.process.terminationStatus == 1)
        #expect(try !uita.text("stdout").isEmpty)
    }

    @Test("A cancelled pool takes no further job")
    func pool() async {
        let run = Task {
            await WorkPool.run(Array(1...5), runtimes: []) { job, _ in
                if job == 2 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return job
            }
        }
        #expect(await run.value == [1, 2])
    }

    @Test("A cancelled repeat throws instead of summarizing")
    func cancelledRepeat() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let amoo = scratch.url.appending(path: "amoo")
        try RunningUita.write("#!/bin/sh\ncd '\(scratch.url.path)'\n\(Self.hang)\n", to: amoo)
        let run = Task {
            try await RepeatRunner(amoo: amoo.path).run(
                flow: "flow.amoo.json", runs: 3, runtimes: [], outputDirectory: scratch.url.appending(path: "out"))
        }
        let pids = try await scratch.pids("child", "grandchild")
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        for pid in pids {
            #expect(try await isGone(pid))
        }
    }

    @Test("A command reads an empty stdin, not this process's")
    func emptyInput() async throws {
        let result = try await ProcessRunner().run("/bin/sh", ["-c", "cat; echo done"], output: nil)
        #expect(result == CommandResult(status: 0, output: Data("done\n".utf8)))
    }

    @Test("doctor's describe script still pipes its request to the extension")
    func describeScript() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let tool = scratch.url.appending(path: "amoo-ext-moq")
        try RunningUita.write("#!/bin/sh\necho \"$1:$(cat)\"\n", to: tool)
        let result = try await ProcessRunner().run(
            "/bin/sh", ["-c", Doctor.describeScript, "sh", "{}", tool.path], output: nil)
        #expect(String(decoding: result.output, as: UTF8.self) == "describe:{}\n")
    }
}
