import ExtensionKit
import Foundation
import Testing

@testable import UitaKit

@Suite("FlowLinter")
struct FlowLinterTests {
    static let endpoints: Set<String> = ["GET /v1/tasks", "DELETE /v1/tasks", "DELETE /v1/tasks/{id}"]

    private func flow(_ json: String) throws -> Flow {
        try JSONDecoder().decode(Flow.self, from: Data(json.utf8))
    }

    private func lint(_ json: String, endpoints: Set<String>? = FlowLinterTests.endpoints) throws -> [Finding] {
        FlowLinter(
            endpoints: endpoints, workingDirectory: URL(filePath: "/work"),
            fileExists: { $0 == "/work/moq.json" }
        ).lint(try flow(json))
    }

    static let good = """
        {
          "platform": "ios",
          "terminate_app_at_end": true,
          "vars": {"moq_config": "moq.json", "app_id": "com.example.app"},
          "steps": [
            {"tool": "device_launch_app", "arguments": {"app_id": "${app_id}"}},
            {"tool": "tap_element", "arguments": {"id": "signIn.submit", "expect_id": "tasks.count"}},
            {"tool": "moq.assert_session_reached", "arguments": {"timeout_ms": 5000}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks/", "times": 1}},
            {"tool": "moq.mark", "arguments": {"name": "before-delete"}},
            {"tool": "tap_element", "arguments": {"label": "Delete"}},
            {"tool": "assert_visible", "arguments": {"id": "tasks.count"}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "delete /v1/tasks/{id}", "since": "before-delete"}}
          ]
        }
        """

    static let caller = """
        {
          "platform": "ios",
          "vars": {"moq_config": "moq.json"},
          "steps": [
            {"tool": "call", "arguments": {"flow": "lib/sign-in.amoo.json"}},
            {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "since": "signed-in"}}
          ]
        }
        """

    @Test("A flow with a call step amoo didn't expand gets one warning instead of rules that can't see the called steps")
    func unexpandedCall() async throws {
        let findings = await FlowLinter(endpoints: Self.endpoints, workingDirectory: URL(filePath: "/work"))
            .findings(for: try flow(Self.caller), at: "/work/caller.amoo.json", amoo: .init(findings: []))
        #expect(findings.map(\.rule) == ["call-not-expanded"])
        #expect(findings.first?.severity == .warning)
        #expect(findings.first?.step == 1)
    }

    @Test("uita's rules run on the steps amoo expanded, numbered as amoo numbers them")
    func expandedCall() async throws {
        let expanded: [Flow.Step] = [
            .init(tool: "device_launch_app", arguments: ["app_id": .string("com.example.app")]),
            .init(tool: "moq.assert_session_reached", arguments: [:]),
            .init(tool: "moq.mark", arguments: ["name": .string("signed-in")]),
            .init(tool: "moq.assert_request", arguments: ["endpoint": .string("GET /v1/tasks"), "since": .string("signed-in")]),
            .init(tool: "moq.assert_request", arguments: ["endpoint": .string("GET /v1/nowhere")]),
        ]
        let linter = FlowLinter(
            endpoints: Self.endpoints, workingDirectory: URL(filePath: "/work"), fileExists: { $0 == "/work/moq.json" })
        let findings = await linter.findings(
            for: try flow(Self.caller), at: "/work/caller.amoo.json",
            amoo: .init(findings: [Finding(rule: "amoo-check", severity: .warning, step: 2, message: "m")], expandedSteps: expanded))
        #expect(findings.map(\.rule).sorted() == ["amoo-check", "terminate-app-at-end", "unknown-endpoint"])
        #expect(findings.first { $0.rule == "unknown-endpoint" }?.step == 5)
    }

    @Test("amoo's expanded steps are read from flow check")
    func readsExpanded() async throws {
        let result = try await AmooFlowCheck(runner: FlowCheckStub()).check(flowAt: "caller.amoo.json")
        #expect(result.expandedSteps?.map(\.tool) == ["device_launch_app", "moq.assert_session_reached"])
        #expect(result.expandedSteps?.last?.name == "Signed in")
        #expect(try await AmooFlowCheck(runner: FlowCheckStub()).check(flowAt: "good.amoo.json").expandedSteps == nil)
    }

    @Test("A run account's variables, declared empty in vars, are known only at run time")
    func runAccountVariables() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(
            #"{"auth": {"provider": "firebase-emulator", "projectId": "demo-example", "runAccounts": [{"name": "own", "password": "secret123"}]}}"#
                .utf8
        ).write(to: folder.appending(path: "auth.json"))
        let flow = try flow(
            """
            {
              "platform": "ios",
              "vars": {"auth_config": "auth.json", "own_email": "", "own_password": "", "blank": ""},
              "steps": [
                {"tool": "auth.delete_user", "arguments": {"email": "${own_email}"}},
                {"tool": "auth.disable_user", "arguments": {"email": "${blank}"}}
              ]
            }
            """)
        let linter = FlowLinter(workingDirectory: folder)
        #expect(linter.runTimeVariables(flow) == ["own_email", "own_password"])
        let findings = await linter.findings(for: flow, at: folder.appending(path: "f.amoo.json").path, amoo: .init(findings: []))
        #expect(findings.filter { $0.rule == "invalid-argument" }.map(\.step) == [2])
    }

    @Test("load reads a flow without calls itself, expands one with calls, and stops when amoo can't expand it")
    func load() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "lib"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ json: String) throws -> String {
            let url = folder.appending(path: name)
            try Data(json.utf8).write(to: url)
            return url.path
        }
        _ = try write("lib/sign-in.amoo.json", #"{"platform": "ios", "extensions": ["moq"], "steps": []}"#)
        let plain = try write("plain.amoo.json", #"{"platform": "ios", "steps": [{"tool": "wait_for", "arguments": {"id": "a"}}]}"#)
        let caller = try write(
            "caller.amoo.json",
            #"{"platform": "ios", "extensions": ["auth"], "steps": [{"tool": "call", "arguments": {"flow": "lib/sign-in.amoo.json"}}]}"#)
        let broken = try write(
            "broken.amoo.json", #"{"platform": "ios", "steps": [{"tool": "call", "arguments": {"flow": "lib/missing.amoo.json"}}]}"#)
        let check = AmooFlowCheck(runner: FlowCheckStub())
        #expect(try await check.load(flowAt: plain).steps.map(\.tool) == ["wait_for"])
        let expanded = try await check.load(flowAt: caller)
        #expect(expanded.steps.map(\.tool) == ["device_launch_app", "moq.assert_session_reached"])
        #expect(expanded.extensions == ["auth", "moq"])
        let listed = AmooFlowCheck.Result(
            findings: [], expandedSteps: [], calledFlows: ["lib/sign-in.amoo.json"], expandedExtensions: ["auth", "moq"])
        #expect(listed.expanding(try Flow.load(from: URL(filePath: plain)), at: plain)?.extensions == ["auth", "moq"])
        do {
            _ = try await check.load(flowAt: broken)
            Issue.record("expected a call amoo can't expand to stop the command")
        } catch UitaError.toolFailed(_, let reason) {
            #expect(reason.contains("no expanded flow"))
            #expect(reason.contains("(invalid_call)"))
        }
    }

    @Test("The flow's own steps are taken as written, and a value amoo masked counts as known only at run time")
    func masked() async throws {
        let own = try flow(
            """
            {
              "platform": "ios",
              "steps": [
                {"tool": "wait_for", "arguments": {"label": "ios 1 Done"}},
                {"tool": "call", "arguments": {"flow": "lib/child.amoo.json"}},
                {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "ok", "times": "1"}}
              ]
            }
            """)
        let expanded: [Flow.Step] = [
            .init(tool: "wait_for", arguments: ["label": .string("ios <redacted> Done")]),
            .init(tool: "moq.select_variant", arguments: ["endpoint": .string("GET /v1/tasks"), "variant": .string("ok"), "times": .string("<redacted>")]),
            .init(tool: "moq.select_variant", arguments: ["endpoint": .string("GET /v1/tasks"), "variant": .string("ok"), "times": .string("<redacted>")]),
        ]
        let result = AmooFlowCheck.Result(findings: [], expandedSteps: expanded, fromCall: [false, true, false])
        let read = try #require(result.expanding(own, at: "/work/top.amoo.json"))
        #expect(read.steps[0].arguments?["label"] == .string("ios 1 Done"))
        #expect(read.steps[1].arguments?["times"] == .string("<redacted>"))
        #expect(read.steps[2].arguments?["times"] == .string("1"))
        #expect(read.resolved("ios <redacted> Done") == nil)
        #expect(await ArgumentValueCheck.findings(read).isEmpty)
        let misaligned = AmooFlowCheck.Result(findings: [], expandedSteps: expanded, fromCall: [true, true, true])
        #expect(misaligned.expanding(own, at: "/work/top.amoo.json")?.steps == expanded)
    }

    @Test("A flow that follows the rules has no findings")
    func clean() throws {
        #expect(try lint(Self.good) == [])
    }

    @Test("A launched app that isn't ended is an error with a mock session, a warning without")
    func appLifetime() throws {
        let mocked = try lint(Self.good.replacingOccurrences(of: #""terminate_app_at_end": true,"#, with: ""))
        #expect(mocked.map(\.rule) == ["terminate-app-at-end"])
        #expect(mocked.first?.severity == .error)
        let plain = try lint(#"{"steps": [{"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}}]}"#)
        #expect(plain.map(\.severity) == [.warning])
        let noLaunch = try lint(#"{"steps": [{"tool": "moq.mark", "arguments": {"name": "a"}}]}"#)
        #expect(noLaunch == [])
    }

    @Test("A mocked flow that launches an app must check the session was reached, before other request checks")
    func sessionReached() throws {
        let missing = try lint(
            Self.good.replacingOccurrences(
                of: #"{"tool": "moq.assert_session_reached", "arguments": {"timeout_ms": 5000}},"#, with: ""))
        #expect(missing.map(\.rule) == ["session-reached"])
        #expect(missing.first?.severity == .error)

        let late = try lint(
            """
            {"terminate_app_at_end": true, "steps": [
              {"tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}},
              {"tool": "moq.assert_no_rejected_requests"},
              {"tool": "moq.assert_session_reached"}
            ]}
            """)
        #expect(late == [
            Finding(
                rule: "session-reached", severity: .warning, step: 2,
                message: "moq.assert_no_rejected_requests runs before moq.assert_session_reached (step 3). Check the session was reached first, so this step can't pass on an empty history.")
        ])
    }

    @Test("An optional session assertion cannot prove the app reached the mock session")
    func optionalSessionCheck() throws {
        let optional = Self.good.replacingOccurrences(
            of: #""tool": "moq.assert_session_reached""#, with: #""tool": "moq.assert_session_reached", "optional": true"#)
        let findings = try lint(optional)
        #expect(findings.map(\.rule) == ["session-reached"])
        #expect(findings.first?.severity == .error)
        var required = try flow(optional)
        required.steps.insert(.init(tool: "moq.assert_session_reached", optional: false), at: 3)
        #expect(FlowLinter(fileExists: { _ in true }).lint(required).isEmpty)
    }

    @Test("An amoo without codegen.pre_launch_steps moves steps past the first launch, so only generation is refused")
    func preLaunchSteps() throws {
        let relaunch = try flow(
            """
            {"terminate_app_at_end": true, "steps": [
              {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "empty"}},
              {"tool": "device_launch_app"},
              {"tool": "moq.assert_session_reached"},
              {"tool": "moq.mark", "arguments": {"name": "before-relaunch"}},
              {"tool": "device_launch_app"}
            ]}
            """)
        #expect(FlowLinter(fileExists: { _ in true }).lint(relaunch).isEmpty)
        let result = FlowLinter(forGeneration: true, fileExists: { _ in true }).lint(relaunch)
        #expect(result.map(\.rule) == ["pre-launch-step"])
        #expect(result.first?.severity == .error)
        #expect(result.first?.step == 1)
        let current = FlowLinter(forGeneration: true, preLaunchStepsSupported: true, fileExists: { _ in true })
        #expect(current.lint(relaunch).isEmpty, "an amoo that keeps the order needs no guard")
        var marked = relaunch
        marked.steps.insert(.init(tool: "moq.mark", arguments: ["name": .string("start")]), at: 0)
        #expect(current.lint(marked).isEmpty, "a mark's property set before the launch is read after it")
    }

    @Test("For generation, marks that share a property, or one a property can't spell, are refused; a name set twice only without member_dedupe")
    func markLocals() {
        let launch = Flow.Step(tool: "device_launch_app")
        let reached = Flow.Step(tool: "moq.assert_session_reached")
        func mark(_ name: String) -> Flow.Step { .init(tool: "moq.mark", arguments: ["name": .string(name)]) }
        var flow = Flow(steps: [launch, reached, mark("sign-in"), mark("sign_in"), mark("before"), mark("before"), mark("é")])
        flow.terminateAppAtEnd = true
        let strict = FlowLinter(forGeneration: true, preLaunchStepsSupported: true, environment: [:])
        let findings = strict.lint(flow)
        #expect(findings.map(\.rule) == ["mark-local", "mark-local", "mark-local"])
        #expect(findings.map(\.step) == [4, 6, 7])
        #expect(findings.first?.message.contains("\"sign-in\" (step 3) both become moqMarkSignIn") == true)
        #expect(findings.dropFirst().first?.message.contains("is set again (first at step 5)") == true)
        #expect(findings.dropFirst().first?.message.contains("codegen.member_dedupe, which amoo 752e412 added") == true)
        #expect(findings.dropFirst().first?.message.contains("pass the name through a variable of the call") == true)
        #expect(FlowLinter(environment: [:]).lint(flow).isEmpty, "a flow run keeps marks by name")

        let deduping = FlowLinter(forGeneration: true, preLaunchStepsSupported: true, memberDedupe: true, environment: [:])
        let relaxed = deduping.lint(flow)
        #expect(relaxed.map(\.step) == [4, 7], "an amoo that declares a member once takes a name set twice, not a clash")
        #expect(relaxed.first?.message.contains("both become moqMarkSignIn") == true)
    }

    @Test("For an Android generation, a positive request check counting from a mark before a relaunch is a warning")
    func sinceAcrossRelaunch() throws {
        let app: [String: JSONValue] = ["app_id": .string("${app_id}")]
        let launch = Flow.Step(tool: "device_launch_app", arguments: app)
        let terminate = Flow.Step(tool: "device_terminate_app", arguments: app)
        let reached = Flow.Step(tool: "moq.assert_session_reached")
        func mark(_ name: String) -> Flow.Step { .init(tool: "moq.mark", arguments: ["name": .string(name)]) }
        func check(_ tool: String = "moq.assert_request", since: JSONValue = .string("before"), times: JSONValue? = nil) -> Flow.Step {
            var arguments: [String: JSONValue] = ["endpoint": .string("GET /v1/tasks"), "since": since]
            arguments["times"] = times
            return .init(tool: tool, arguments: arguments)
        }
        func findings(_ steps: [Flow.Step], platform: String = "android", forGeneration: Bool = true) -> [Finding] {
            let flow = Flow(platform: platform, terminateAppAtEnd: true, vars: ["app_id": "com.example.app"], steps: steps)
            return FlowLinter(forGeneration: forGeneration, preLaunchStepsSupported: true, memberDedupe: true, environment: [:])
                .lint(flow)
                .filter { $0.rule == "since-across-relaunch" }
        }

        let across = findings([launch, reached, mark("before"), terminate, launch, check()])
        #expect(across.map(\.step) == [6])
        #expect(across.first?.severity == .warning)
        #expect(across.first?.message.hasPrefix("since \"before\" (step 3) spans the relaunch at step 5.") == true)
        #expect(across.first?.message.contains("move this check before step 4") == true)
        #expect(across.first?.message.contains("move the mark after step 5") == true)
        #expect(findings([launch, reached, mark("before"), terminate, launch, check()], platform: "ios").isEmpty)
        #expect(findings([launch, reached, mark("before"), terminate, launch, check()], forGeneration: false).isEmpty)

        let between = findings([launch, reached, terminate, mark("before"), launch, check()])
        #expect(between.map(\.step) == [6], "the cold start comes after a mark set between terminate and launch")
        #expect(between.first?.message.contains("move this check before") == false)

        let twice = findings([launch, reached, terminate, launch, mark("before"), terminate, launch, check()])
        #expect(twice.first?.message.contains("spans the relaunch at step 7.") == true)
        let both = findings([launch, reached, mark("before"), terminate, launch, terminate, launch, check()])
        #expect(both.first?.message.contains("spans the relaunches at steps 5, 7.") == true)
        #expect(both.first?.message.contains("move the mark after step 7") == true)
        #expect(both.first?.message.contains("Sent before the first relaunch: move this check before step 4.") == true)
        #expect(findings([launch, reached, mark("before"), check(), terminate, launch]).isEmpty, "a check before the relaunch")

        #expect(findings([terminate, mark("before"), launch, reached, check()]).isEmpty, "a terminate before the first launch is no relaunch")
        #expect(findings([launch, reached, mark("before"), terminate, launch, mark("before"), check()]).isEmpty, "the latest mark counts")
        #expect(findings([launch, reached, mark("before"), launch, check()]).isEmpty, "an Android launch alone resumes the process")
        let session = Flow.Step(tool: "start_session", arguments: app)
        #expect(findings([launch, reached, mark("before"), terminate, session, check()]).map(\.step) == [6])
        let other = Flow.Step(tool: "device_terminate_app", arguments: ["app_id": .string("com.example.other")])
        #expect(findings([launch, reached, mark("before"), other, launch, check()]).isEmpty, "another app's terminate")
        let runTime = Flow.Step(tool: "device_terminate_app", arguments: ["app_id": .string("${elsewhere}")])
        #expect(findings([launch, reached, mark("before"), runTime, launch, check()]).count == 1, "an app id known only at run time")
        let otherLaunch = Flow.Step(tool: "device_launch_app", arguments: ["app_id": .string("com.example.other")])
        let pastOther = findings([launch, reached, mark("before"), terminate, otherLaunch, launch, check()])
        #expect(pastOther.first?.message.contains("spans the relaunch at step 6.") == true, "another app's launch neither ends nor clears it")
        let unknownFirst = Flow.Step(tool: "device_launch_app", arguments: ["app_id": .string("${elsewhere}")])
        #expect(findings([unknownFirst, reached, mark("before"), other, launch, check()]).count == 1, "a first launch's app known only at run time")
        #expect(findings([launch, reached, mark("before"), terminate, launch, check()], platform: "Android").count == 1)
        let unnamed = Flow(terminateAppAtEnd: true, steps: [launch, reached, mark("before"), terminate, launch, check()])
        #expect(FlowLinter(forGeneration: true, preLaunchStepsSupported: true, environment: [:]).lint(unnamed)
            .allSatisfy { $0.rule != "since-across-relaunch" }, "no platform, no rule")
        var switching = launch
        switching.arguments?["environment"] = .string("MODE=offline")
        #expect(findings([launch, reached, mark("before"), terminate, switching, check()]).count == 1, "a relaunch that switches config")

        let negative = [check(times: .number(0)), check(times: .string("0")), check("moq.assert_no_rejected_requests"),
            check("moq.assert_all_requests_carry_session"), check(since: .string("1700000000")), check(since: .number(1_700_000_000))]
        for step in negative {
            #expect(findings([launch, reached, mark("before"), terminate, launch, step]).isEmpty, "\(step.tool) \(step.arguments ?? [:])")
        }
        for times in [JSONValue.number(2), .string("1"), .string("${count}"), .null] {
            #expect(findings([launch, reached, mark("before"), terminate, launch, check(times: times)]).count == 1, "times \(times)")
        }
    }

    @Test("A relaunch and a mark that called flows bring in count, at amoo's step numbers, on the caller's platform")
    func sinceAcrossRelaunchInCalls() async throws {
        let app: [String: JSONValue] = ["app_id": .string("com.example.app")]
        let expanded: [Flow.Step] = [
            .init(tool: "device_launch_app", arguments: app),
            .init(tool: "moq.assert_session_reached", arguments: [:]),
            .init(tool: "moq.mark", arguments: ["name": .string("signed-in")]),
            .init(tool: "device_terminate_app", arguments: app),
            .init(tool: "device_launch_app", arguments: app),
            .init(tool: "moq.assert_request", arguments: ["endpoint": .string("GET /v1/tasks"), "since": .string("signed-in")]),
        ]
        let caller = Self.caller.replacingOccurrences(of: #""platform": "ios""#, with: #""platform": "android""#)
        let linter = FlowLinter(
            endpoints: Self.endpoints, workingDirectory: URL(filePath: "/work"), forGeneration: true,
            preLaunchStepsSupported: true, memberDedupe: true, fileExists: { $0 == "/work/moq.json" })
        let findings = await linter.findings(
            for: try flow(caller), at: "/work/caller.amoo.json", amoo: .init(findings: [], expandedSteps: expanded))
        #expect(findings.filter { $0.rule == "since-across-relaunch" }.map(\.step) == [6])
    }

    @Test("Warnings, uita's and amoo's, become errors with --warnings-as-errors or when a config the flow uses asks")
    func warningsAsErrors() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "uita-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"lint": {"warningsAsErrors": true}}"#.utf8).write(to: directory.appending(path: "strict.json"))
        try Data(#"{"lint": {"warningsAsErrors": false}}"#.utf8).write(to: directory.appending(path: "lenient.json"))
        func flow(config: String?, auth: String? = nil) -> Flow {
            var vars: [String: String] = [:]
            vars["moq_config"] = config
            vars["auth_config"] = auth
            return Flow(
                platform: "ios", terminateAppAtEnd: true, extensions: ["moq"],
                vars: vars,
                steps: [
                    .init(tool: "device_launch_app", arguments: ["app_id": .string("com.example.app")]),
                    .init(tool: "moq.assert_session_reached"),
                    .init(tool: "tap_element", arguments: ["id": .string("save")]),
                ])
        }
        let amoo = AmooFlowCheck.Result(findings: [Finding(rule: "amoo-check", severity: .warning, step: 3, message: "m")])
        func severities(_ flow: Flow, flag: Bool = false, environment: [String: String] = [:]) async -> [String: Finding.Severity] {
            let linter = FlowLinter(workingDirectory: directory, warningsAsErrors: flag, environment: environment)
            let findings = await linter.findings(for: flow, at: directory.appending(path: "flow.amoo.json").path, amoo: amoo)
            let compared = findings.filter { ["tap-outcome", "amoo-check"].contains($0.rule) }
            return Dictionary(compared.map { ($0.rule, $0.severity) }, uniquingKeysWith: { first, _ in first })
        }
        #expect(await severities(flow(config: nil)) == ["tap-outcome": .warning, "amoo-check": .warning])
        #expect(await severities(flow(config: "lenient.json")) == ["tap-outcome": .warning, "amoo-check": .warning])
        #expect(await severities(flow(config: nil), flag: true) == ["tap-outcome": .error, "amoo-check": .error])
        #expect(await severities(flow(config: "strict.json")) == ["tap-outcome": .error, "amoo-check": .error])
        #expect(await severities(flow(config: "lenient.json"), flag: true) == ["tap-outcome": .error, "amoo-check": .error])
        #expect(
            await severities(flow(config: "lenient.json", auth: "strict.json")) == ["tap-outcome": .error, "amoo-check": .error],
            "any config file the flow uses can ask")
        let fallback = ["AMOO_EXT_MOQ_CONFIG": directory.appending(path: "strict.json").path]
        #expect(await severities(flow(config: nil), environment: fallback) == ["tap-outcome": .error, "amoo-check": .error])
    }

    @Test("Codegen capabilities are read from amoo capabilities, and are off when amoo can't say")
    func codegenCapabilities() async {
        typealias Codegen = AmooCapabilities.Codegen
        let both = #"{"codegen": {"pre_launch_steps": true, "member_dedupe": true}}"#
        let replies: [(CommandResult, Codegen)] = [
            (CommandResult(status: 0, output: Data(both.utf8)), Codegen(preLaunchSteps: true, memberDedupe: true)),
            (CommandResult(status: 0, output: Data(#"{"codegen": {"pre_launch_steps": true}}"#.utf8)), Codegen(preLaunchSteps: true)),
            (CommandResult(status: 0, output: Data(#"{"codegen": {"member_dedupe": true}}"#.utf8)), Codegen(memberDedupe: true)),
            (CommandResult(status: 0, output: Data(#"{"codegen": {"pre_launch_steps": false}}"#.utf8)), Codegen()),
            (CommandResult(status: 0, output: Data(#"{"version": "0.6.0"}"#.utf8)), Codegen()),
            (CommandResult(status: 0, output: Data("not json".utf8)), Codegen()),
            (CommandResult(status: 64, output: Data(both.utf8)), Codegen()),
        ]
        for (reply, expected) in replies {
            let capabilities = AmooCapabilities(runner: CapabilitiesStub(reply: reply), amoo: "/opt/amoo/bin/amoo")
            #expect(await capabilities.codegen() == expected)
        }
        #expect(await AmooCapabilities(runner: CapabilitiesStub(reply: nil)).codegen() == Codegen())
    }

    @Test("The linter reads the process environment only when it is given")
    func environmentIsExplicit() throws {
        let flow = try flow(#"{"extensions": ["moq"], "steps": [{"tool": "screenshot"}]}"#)
        #expect(FlowLinter().lint(flow).isEmpty)
        let given = FlowLinter(environment: ["AMOO_EXT_MOQ_CONFIG": "/nonexistent/moq.json"], fileExists: { _ in false })
        let findings = given.lint(flow)
        #expect(findings.map(\.rule) == ["config-missing"])
        #expect(findings.first?.message == "AMOO_EXT_MOQ_CONFIG is /nonexistent/moq.json, which doesn't exist.")
    }

    @Test("Both launch tools need cleanup and a required session check after launch")
    func launchBoundaries() {
        let linter = FlowLinter(environment: [:])
        for tool in ["device_launch_app", "start_session"] {
            let check = Flow.Step(tool: "moq.assert_session_reached")
            var flow = Flow(steps: [check, .init(tool: tool)])
            let findings = linter.lint(flow)
            #expect(findings.filter { $0.severity == .error }.map(\.rule) == ["session-reached", "terminate-app-at-end"])
            flow.terminateAppAtEnd = true
            flow.steps = [.init(tool: tool), check]
            #expect(linter.lint(flow).isEmpty)
        }
    }

    @Test("Generation refuses reordered steps, unexpanded calls and implicit launches")
    func generationChecks() async throws {
        let strict = FlowLinter(forGeneration: true, environment: [:], fileExists: { _ in true })
        let caller = try flow(Self.caller)
        let skipped = strict.lint(caller)
        #expect(skipped.map(\.rule) == ["call-not-expanded"])
        #expect(skipped.first?.severity == .error)
        let mark = Flow.Step(tool: "moq.mark", arguments: ["name": .string("start")])
        let missing = strict.lint(Flow(steps: [mark]))
        #expect(missing.map(\.rule) == ["missing-launch"])
        #expect(missing.first?.severity == .error)
        for tool in ["start_session", "device_launch_app"] {
            var root = caller
            root.terminateAppAtEnd = true
            let launch = Flow.Step(tool: tool)
            let reached = Flow.Step(tool: "moq.assert_session_reached")
            let findings = await strict.findings(
                for: root, at: "caller.amoo.json",
                amoo: .init(findings: [], expandedSteps: [mark, launch, reached]))
            #expect(findings.map(\.rule) == ["pre-launch-step"])
            #expect(findings.first?.severity == .error)
            #expect(findings.first?.step == 1)
            #expect(strict.lint(root.replacingSteps(with: [launch, mark, reached])).isEmpty)
        }
    }

    @Test("Variables alone don't start an extension")
    func extensionNotStarted() throws {
        let moq = try lint(#"{"vars": {"moq_port": "8095"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(moq.map(\.rule) == ["extension-not-started"])
        let declared = try lint(#"{"extensions": ["moq"], "vars": {"moq_port": "8095"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(declared == [])
        let auth = try lint(#"{"vars": {"auth_config": "moq.json"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(auth.map(\.rule) == ["extension-not-started"])
        let authStep = try lint(
            #"{"vars": {"auth_config": "moq.json"}, "steps": [{"tool": "auth.disable_user", "arguments": {"email": "user@example.com"}}]}"#
        )
        #expect(authStep == [])
    }

    @Test("A config path that doesn't exist where amoo runs is an error")
    func configMissing() throws {
        let findings = try lint(
            #"{"extensions": ["moq"], "vars": {"moq_config": "configs/moq.json"}, "steps": [{"tool": "screenshot"}]}"#)
        #expect(findings.map(\.rule) == ["config-missing"])
        #expect(findings.first?.message.contains("configs/moq.json") == true)
    }

    @Test("since must name an earlier mark; a number or a run-time variable is left alone")
    func undefinedMark() throws {
        let findings = try lint(
            """
            {"steps": [
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "start"}},
              {"tool": "moq.mark", "arguments": {"name": "start"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "start"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "1800000000"}},
              {"tool": "moq.assert_no_rejected_requests", "arguments": {"since": "${from_outside}"}}
            ]}
            """)
        #expect(findings.map(\.rule) == ["undefined-mark"])
        #expect(findings.first?.step == 1)
    }

    @Test("An endpoint key the bundle doesn't have is an error with the closest key; no bundle, no check")
    func unknownEndpoint() throws {
        let json = #"{"steps": [{"tool": "moq.select_variant", "arguments": {"endpoint": "DELETE /v1/task/{id}", "variant": "notFound"}}]}"#
        let findings = try lint(json)
        #expect(findings.map(\.rule) == ["unknown-endpoint"])
        #expect(findings.first?.message.contains(#"Closest: "DELETE /v1/tasks/{id}""#) == true)
        #expect(try lint(json, endpoints: nil) == [])
    }

    @Test("A tap needs an outcome on itself or an observing step right after it")
    func tapOutcome() throws {
        let findings = try lint(
            """
            {"steps": [
              {"tool": "tap_element", "arguments": {"id": "a"}},
              {"tool": "tap_element", "arguments": {"id": "b", "expect_label": "Done"}},
              {"tool": "tap_element", "arguments": {"id": "c"}},
              {"tool": "wait_for", "arguments": {"id": "d"}},
              {"tool": "tap_element", "arguments": {"id": "e"}}
            ]}
            """)
        #expect(findings.map(\.rule) == ["tap-outcome", "tap-outcome"])
        #expect(findings.map(\.step) == [1, 5])
        #expect(findings.allSatisfy { $0.severity == .warning })
    }

    @Test(
        "An assertion after a tap observes its outcome, unless it passes when the tap was dropped; a step that only acts doesn't",
        arguments: [
            ("wait_for", true), ("assert_absent", true), ("assert_selected_count", true), ("assert_visible", true),
            ("moq.assert_request", true), ("moq.assert_no_rejected_requests", false),
            ("moq.assert_no_unmatched_requests", false), ("moq.assert_all_requests_carry_session", false),
            ("moq.assert_session_reached", false),
            ("screenshot", false), ("moq.mark", false), ("moq.select_variant", false), ("auth.disable_user", false),
        ])
    func tapObserver(tool: String, observes: Bool) throws {
        let findings = try lint(
            #"{"steps": [{"tool": "tap_element", "arguments": {"id": "a"}}, {"tool": "\#(tool)"}]}"#)
        #expect(findings.contains { $0.rule == "tap-outcome" } == !observes)
    }

    @Test("The example's flows are clean")
    func exampleFlows() throws {
        let examples = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "examples")
        let directory = examples.appending(path: "flows/ios")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".amoo.json") }
        #expect(!files.isEmpty)
        let linter = FlowLinter(workingDirectory: examples)
        for file in files {
            #expect(linter.lint(try Flow.load(from: file)) == [], "\(file.lastPathComponent)")
        }
    }

    @Test("An argument an extension step doesn't take is an error; amoo's own tools are left to amoo")
    func unknownArguments() throws {
        let json = """
            {
              "steps": [
                {"tool": "fill_field", "arguments": {"id": "signIn.email", "text": "a"}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "time": 1}},
                {"tool": "moq.assert_no_unmatched_requests", "arguments": {"since": "x"}},
                {"tool": "auth.disable_user", "arguments": {"email": "a@example.com", "id": "u1"}},
                {"tool": "other.step", "arguments": {"anything": 1}}
              ]
            }
            """
        let findings = FlowLinter().lint(try flow(json)).filter { $0.rule == "unknown-argument" }
        try #require(findings.count == 3)
        #expect(findings.map(\.step) == [2, 3, 4])
        #expect(findings.allSatisfy { $0.severity == .error })
        #expect(findings[0].message.contains("Did you mean times?"))
        #expect(findings[1].message.contains("It takes no arguments."))
        #expect(findings[2].message.contains("Did you mean uid?"))
    }

    @Test("Extension argument values are parsed as a run parses them; run-time values and unknown marks are left alone")
    func invalidArguments() async throws {
        let json = """
            {
              "vars": {"n": "2"},
              "steps": [
                {"tool": "moq.mark", "arguments": {"name": "m"}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "headers": {"name": "Authorization"}}},
                {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "ok", "times": "${n}"}},
                {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "ok", "times": "${later}"}},
                {"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "ok", "times": 0}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "since": "nope"}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "since": "m", "bogus": 1}},
                {"tool": "auth.disable_user", "arguments": {"email": ""}},
                {"tool": "fill_field", "arguments": {"id": "a", "value": 3}}
              ]
            }
            """
        let findings = await ArgumentValueCheck.findings(try flow(json))
        #expect(findings.map(\.step) == [2, 5, 8])
        #expect(findings.allSatisfy { $0.rule == "invalid-argument" && $0.severity == .error })
        #expect(findings.first?.message.contains("argument headers: must be an array") == true)
    }

    @Test("A --var given to lint replaces the vars default before values are checked")
    func overriddenVars() async throws {
        let json = #"{"vars": {"n": "", "who": ""}, "steps": [{"tool": "moq.select_variant", "arguments": {"endpoint": "GET /v1/tasks", "variant": "ok", "times": "${n}"}}, {"tool": "auth.disable_user", "arguments": {"email": "${who}"}}]}"#
        #expect(await ArgumentValueCheck.findings(try flow(json)).count == 2)
        let overridden = try flow(json).overriding(with: ["--var", "n=2", "--var=who=user@example.com"])
        #expect(await ArgumentValueCheck.findings(overridden) == [])
    }

    @Test("Variables resolve as amoo resolves them: through other variables, the same every time")
    func nestedVars() throws {
        let nested = try flow(#"{"vars": {"a": "${b}-${c}", "b": "x", "c": "${b}y", "self": "${self}"}, "steps": []}"#)
        for _ in 0..<20 {
            #expect(nested.resolved("${a}!") == "x-xy!")
        }
        #expect(nested.resolved("${self}") == nil)
        #expect(nested.resolved("${missing}") == nil)
        #expect(nested.resolved("open ${a") == "open ${a")
    }

    @Test("Values inside arrays and objects are filled from vars, as strings; a left-over name skips only that step")
    func varsInsideValues() async throws {
        let json = """
            {
              "vars": {"scheme": "Bearer", "flag": true},
              "steps": [
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "headers": [{"name": "Authorization", "scheme": "${scheme}"}, {"name": "X", "present": "${flag}"}]}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "headers": [{"name": "A", "present": "${later}"}], "query": {}}},
                {"tool": "moq.assert_request", "arguments": {"endpoint": "GET /v1/tasks", "bogus": "${later}", "query": {}}}
              ]
            }
            """
        let found = await ArgumentValueCheck.findings(try flow(json))
        #expect(found.map(\.step) == [1, 3], "\(found.map(\.message))")
        #expect(found.first?.message.contains("headers[1].present") == true)
    }

    @Test("amoo flow check's findings become amoo-check findings, warnings kept as warnings")
    func amooCheck() async throws {
        let findings = try await AmooFlowCheck(runner: FlowCheckStub()).findings(forFlowAt: "bad.amoo.json")
        #expect(
            findings == [
                Finding(
                    rule: "amoo-check", severity: .error, step: 3,
                    message: "Unknown argument for fill_field: text. Accepted: id, value. (unknown_argument)"),
                Finding(
                    rule: "amoo-check", severity: .warning, step: 5,
                    message: "${moq_port} is not defined. (undefined_variable)"),
            ])
    }

    @Test("Arguments after -- go to amoo flow check, after the flow")
    func amooCheckExtraArguments() async throws {
        let findings = try await AmooFlowCheck(runner: FlowCheckStub())
            .findings(forFlowAt: "needs-var.amoo.json", extraArguments: ["--var", "base_url=http://127.0.0.1:8081"])
        #expect(findings == [])
    }

    @Test("A clean flow has no amoo-check findings")
    func amooCheckClean() async throws {
        #expect(try await AmooFlowCheck(runner: FlowCheckStub()).findings(forFlowAt: "good.amoo.json") == [])
    }

    @Test("An amoo without flow check fails lint instead of skipping the check")
    func amooCheckMissing() async throws {
        await #expect(throws: UitaError.self) {
            _ = try await AmooFlowCheck(runner: FlowCheckStub()).findings(forFlowAt: "old-amoo")
        }
        await #expect(throws: UitaError.unexpectedOutput(tool: "amoo", command: "flow check")) {
            _ = try await AmooFlowCheck(runner: FlowCheckStub()).findings(forFlowAt: "garbled")
        }
        await #expect(throws: UitaError.toolFailed(tool: "/nonexistent/amoo", reason: "not found (exit 127). Put it on PATH, or give its path with --amoo <path>")) {
            _ = try await AmooFlowCheck(runner: FlowCheckStub(), amoo: "/nonexistent/amoo").findings(forFlowAt: "missing-amoo")
        }
    }

    @Test("Merged findings go by step, then rule, and keep amoo's order within both")
    func mergedOrder() {
        let own = [Finding(rule: "tap-outcome", severity: .warning, step: 2, message: "t")]
        let amoo = [
            Finding(rule: "amoo-check", severity: .error, step: 2, message: "second key"),
            Finding(rule: "amoo-check", severity: .error, step: nil, message: "flow"),
            Finding(rule: "amoo-check", severity: .error, step: 2, message: "first key"),
        ]
        #expect(FlowLinter.merged(own, with: amoo).map(\.message) == ["flow", "second key", "first key", "t"])
    }

    @Test("A command's output larger than a pipe's buffer is read whole")
    func largeOutput() async throws {
        let result = try await ProcessRunner().run("/bin/sh", ["-c", "head -c 200000 /dev/zero"], output: nil)
        #expect(result.status == 0)
        #expect(result.output.count == 200_000)
    }
}

/// Answers `amoo flow check <absolute path> --json` as amoo does; the file name picks the answer.
private struct FlowCheckStub: CommandRunner {
    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        guard arguments.count >= 4, arguments[0] == "flow", arguments[1] == "check", arguments[2].hasPrefix("/"),
            arguments[3] == "--json"
        else {
            return CommandResult(status: 2, output: Data())
        }
        switch URL(filePath: arguments[2]).lastPathComponent {
        case "needs-var.amoo.json" where arguments.dropFirst(4) == ["--var", "base_url=http://127.0.0.1:8081"]:
            return CommandResult(status: 0, output: Data(#"{"ok": true, "flow": "needs-var.amoo.json", "findings": []}"#.utf8))
        case "bad.amoo.json":
            let report = #"{"ok": false, "flow": "bad.amoo.json", "findings": [{"severity": "error", "code": "unknown_argument", "step": 3, "tool": "fill_field", "key": "text", "message": "Unknown argument for fill_field: text. Accepted: id, value."}, {"severity": "warning", "code": "undefined_variable", "step": 5, "key": "moq_port", "message": "${moq_port} is not defined."}]}"#
            return CommandResult(status: 1, output: Data(report.utf8))
        case "good.amoo.json":
            return CommandResult(status: 0, output: Data(#"{"ok": true, "flow": "good.amoo.json", "findings": []}"#.utf8))
        case "broken.amoo.json":
            let report = #"{"ok": false, "flow": "broken.amoo.json", "findings": [{"severity": "error", "code": "invalid_call", "step": 1, "message": "Called flow not found."}]}"#
            return CommandResult(status: 1, output: Data(report.utf8))
        case "caller.amoo.json":
            let report = #"{"ok": true, "flow": "caller.amoo.json", "findings": [], "expanded": {"platform": "ios", "vars": {}, "groups": [{"index": 0, "name": "sign-in", "path": "sign-in", "flow": "lib/sign-in.amoo.json", "with": {}, "defaults": {}}], "steps": [{"step": 1, "tool": "device_launch_app", "arguments": {"app_id": "com.example.app"}, "group": "sign-in", "groups": [0]}, {"step": 2, "name": "Signed in", "tool": "moq.assert_session_reached", "arguments": {"timeout_ms": 5000}}]}}"#
            return CommandResult(status: 0, output: Data(report.utf8))
        case "garbled":
            return CommandResult(status: 0, output: Data("not json".utf8))
        case "missing-amoo":
            return CommandResult(status: 127, output: Data())
        default:
            return CommandResult(status: 64, output: Data("Unexpected argument(s): --json.".utf8))
        }
    }
}

/// Answers `amoo capabilities`; with no reply, the command can't start.
private struct CapabilitiesStub: CommandRunner {
    let reply: CommandResult?

    func run(_ executable: String, _ arguments: [String], output: URL?) async throws -> CommandResult {
        #expect(arguments == ["capabilities"])
        guard let reply else {
            throw UitaError.toolFailed(tool: executable, reason: "not found")
        }
        #expect(executable == "/opt/amoo/bin/amoo")
        return reply
    }
}
