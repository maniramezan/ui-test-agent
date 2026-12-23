import AuthBridge
import ExtensionKit
import Foundation
import MoqBridge
import Testing

@testable import UitaKit

@Suite("AppConfigDocument")
struct AppConfigDocumentTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func write(_ json: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "config-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        return url
    }

    @Test("The checked-in schema is what `uita config schema` prints")
    func pinned() throws {
        let file = try String(contentsOf: Self.root.appending(path: AppConfigDocument.schemaPath), encoding: .utf8)
        #expect(file == AppConfigDocument.jsonSchema, "Regenerate it with: uita config schema > \(AppConfigDocument.schemaPath)")
    }

    @Test("The top-level keys both extensions accept are the moq keys, auth, lint and $schema")
    func topLevelKeys() {
        #expect(
            PerAppConfig.topLevelKeys
                == Set(AppConfig.sectionKeys + [PerAppConfig.authKey, PerAppConfig.lintKey, PerAppConfig.schemaKey]))
    }

    @Test("Both extensions accept a lint section, and uita checks its keys and values")
    func lintSection() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        func with(_ lint: String) throws -> URL {
            try write(example.replacingOccurrences(of: #""app": "sample","#, with: #""app": "sample", "lint": \#(lint),"#))
        }
        let on = try with(#"{"warningsAsErrors": true}"#)
        let misspelt = try with(#"{"warningsAsError": true}"#)
        let wrongType = try with(#"{"warningsAsErrors": "yes"}"#)
        let notObject = try with("true")
        defer {
            for url in [on, misspelt, wrongType, notObject] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        #expect(AppConfigDocument.problems(at: on) == [])
        _ = try AppConfig.load(from: on)
        _ = try AuthConfig.load(from: on)
        #expect(try LintConfig.load(from: on) == LintConfig(warningsAsErrors: true))
        #expect(try LintConfig.load(from: Self.root.appending(path: "examples/moq.json")) == nil)

        let problems = AppConfigDocument.problems(at: misspelt)
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("unknown key lint.warningsAsError; expected one of warningsAsErrors") == true)
        #expect(AppConfigDocument.problems(at: wrongType) == ["lint.warningsAsErrors must be true or false"])
        #expect(AppConfigDocument.problems(at: notObject).contains("lint must be an object"))
    }

    @Test("The example's config has no problems")
    func example() {
        #expect(AppConfigDocument.problems(at: Self.root.appending(path: "examples/moq.json")) == [])
    }

    @Test("A misspelt key anywhere is refused, naming the keys that place takes")
    func unknownKeys() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        let misspelt = example
            .replacingOccurrences(of: #""requireSession": true"#, with: #""requireSesion": true"#)
            .replacingOccurrences(of: #""sessionHeader""#, with: #""sessionHeadr""#)
            .replacingOccurrences(of: #""app": "sample","#, with: #""app": "sample", "generatedTest": {},"#)
        let url = try write(misspelt)
        defer { try? FileManager.default.removeItem(at: url) }
        let problems = AppConfigDocument.problems(at: url)
        #expect(problems.count == 3)
        #expect(problems.contains { $0.hasPrefix("unknown key generatedTest; expected one of $schema, app, auth") })
        #expect(problems.contains { $0.hasPrefix("unknown key platforms.ios.requireSesion; expected one of appHost, launchEnvironment, requireSession") })
        #expect(problems.contains { $0.hasPrefix("unknown key auth.sessionHeadr;") })

        #expect(throws: BridgeError.self) { try AppConfig.load(from: url) }
        #expect(throws: AuthError.self) { try AuthConfig.load(from: url) }
    }

    @Test("Each extension refuses an unknown key in its own section and at the top, and leaves the other's section alone")
    func ownSections() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        let authTypo = try write(example.replacingOccurrences(of: #""sessionHeader""#, with: #""sessionHeadr""#))
        let moqTypo = try write(example.replacingOccurrences(of: #""requireSession": true"#, with: #""requireSesion": true"#))
        let topTypo = try write(example.replacingOccurrences(of: #""app": "sample","#, with: #""app": "sample", "x": 1,"#))
        defer {
            for url in [authTypo, moqTypo, topTypo] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        _ = try AppConfig.load(from: authTypo)
        _ = try AuthConfig.load(from: moqTypo)
        #expect(throws: AuthError.self) { try AuthConfig.load(from: authTypo) }
        #expect(throws: BridgeError.self) { try AppConfig.load(from: moqTypo) }
        #expect(throws: BridgeError.self) { try AppConfig.load(from: topTypo) }
        #expect(throws: AuthError.self) { try AuthConfig.load(from: topTypo) }
    }

    @Test("Known keys with a wrong value report the extension's own problem; an adminAuth kind picks its keys")
    func extensionProblems() throws {
        let url = try write(
            #"""
            {"app": "", "server": {"port": 8080, "adminHost": "127.0.0.1", "readinessPath": "/r",
              "readinessTimeoutSeconds": 5, "adminAuth": {"kind": "bearer", "tokenEnv": "T", "header": "X"}},
             "platforms": {}, "auth": {"provider": "firebase-emulator", "projectId": "p",
              "generatedTests": {"ios": {"delete_user": "deleteTestAccount()"}}}}
            """#)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(AppConfigDocument.problems(at: url) == ["unknown key server.adminAuth.header; expected one of kind, tokenEnv"])
        let fixed = try write(
            String(decoding: try Data(contentsOf: url), as: UTF8.self).replacingOccurrences(of: #", "header": "X""#, with: ""))
        defer { try? FileManager.default.removeItem(at: fixed) }
        let problems = AppConfigDocument.problems(at: fixed)
        #expect(problems.contains("app is empty"))
        #expect(problems.contains { $0.contains("auth.generatedTests.ios.delete_user") })
    }

    @Test("An auth-only file with an app name is not checked as a moq config")
    func authOnly() throws {
        let url = try write(#"{"app": "sample", "auth": {"provider": "firebase-emulator", "projectId": "p"}}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(AppConfigDocument.problems(at: url) == [])
    }

    @Test("A step that changes a shared emulator account is an error; one on the run's own account passes")
    func sharedAccountChanged() throws {
        let url = try write(
            #"{"auth": {"provider": "firebase-emulator", "projectId": "p", "runAccounts": [{"name": "deleted", "password": "secret123"}]}}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let flow = try JSONDecoder().decode(
            Flow.self,
            from: Data(
                #"""
                {"vars": {"auth_config": "\#(url.path)"}, "steps": [
                  {"tool": "auth.delete_user", "arguments": {"email": "${deleted_email}"}},
                  {"tool": "auth.disable_user", "arguments": {"email": "user@example.com"}}]}
                """#.utf8))
        let findings = FlowLinter().lint(flow).filter { $0.rule == "shared-account-changed" }
        #expect(findings.map(\.step) == [2])
        #expect(findings.first?.message.contains("${deleted_email}") == true)
    }

    @Test("A uid or a kind is shared unless each run has a user pool of its own")
    func sharedSelectors() throws {
        let emulator = #""provider": "firebase-emulator", "projectId": "p", "runAccounts": [{"name": "own", "password": "secret123"}]"#
        let routes = #""provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "routes": {"disable_user": {"method": "PUT", "path": "/a/{email}"}}"#
        let session = #""launchEnvironment": {"APP_SESSION": "{{sessionId}}"}"#
        for (auth, expected) in [
            (emulator, [2, 3, 4, 5]),
            (#"\#(emulator), "tenantPerRun": true, \#(session)"#, []),
            (routes, [1, 2, 3, 4, 5]),
            (#"\#(routes), "sessionHeader": "X-Test-Session", \#(session)"#, []),
        ] {
            let url = try write(#"{"auth": {\#(auth)}}"#)
            defer { try? FileManager.default.removeItem(at: url) }
            let flow = try JSONDecoder().decode(
                Flow.self,
                from: Data(
                    #"""
                    {"vars": {"auth_config": "\#(url.path)"}, "steps": [
                      {"tool": "auth.disable_user", "arguments": {"email": "${own_email}"}},
                      {"tool": "auth.disable_user", "arguments": {"email": "user@example.com"}},
                      {"tool": "auth.disable_user", "arguments": {"uid": "u-1"}},
                      {"tool": "auth.disable_user", "arguments": {"kind": "anonymous"}},
                      {"tool": "auth.disable_user", "arguments": {"email": "${own_email}", "kind": "${kind}"}}]}
                    """#.utf8))
            let findings = FlowLinter().lint(flow).filter { $0.rule == "shared-account-changed" }
            #expect(findings.map(\.step) == expected, "\(auth)")
            #expect(findings.allSatisfy { $0.severity == .error })
        }
    }

    @Test("A launch key of the emulator's tenant is the auth extension's, as a backend session's is")
    func tenantLaunchKey() throws {
        let url = try write(
            #"{"auth": {"provider": "firebase-emulator", "projectId": "p", "tenantPerRun": true, "launchEnvironment": {"APP_AUTH_TENANT": "{{sessionId}}"}}}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let flow = Flow(extensions: ["auth"], vars: ["auth_config": url.path], steps: [
            .init(tool: "device_launch_app", arguments: ["environment": .string("APP_AUTH_TENANT=fixed")])
        ])
        let findings = FlowLinter().lint(flow).filter { $0.rule == "launch-key-conflict" }
        #expect(findings.map(\.severity) == [.error])
    }

    @Test("Lint reads the same auth config as a run, with explicit variables first")
    func authEnvironment() throws {
        let shared = try write(
            #"{"auth":{"provider":"test-routes","baseURL":"http://127.0.0.1:8081","routes":{"disable_user":{"method":"PUT","path":"/a/{email}"}}}}"#)
        defer { try? FileManager.default.removeItem(at: shared) }
        let linter = FlowLinter(
            workingDirectory: shared.deletingLastPathComponent(),
            environment: ["AMOO_EXT_AUTH_CONFIG": shared.lastPathComponent, "AMOO_EXT_MOQ_CONFIG": "unused.json"])
        var flow = Flow(steps: [.init(tool: "auth.disable_user", arguments: ["email": .string("user@example.com")])])
        #expect(linter.lint(flow).map(\.rule) == ["shared-account-changed"])
        flow.vars = ["moq_config": Self.root.appending(path: "examples/moq.json").path]
        #expect(linter.lint(flow).isEmpty)
        flow.vars?["auth_config"] = shared.path
        #expect(linter.lint(flow).map(\.rule) == ["shared-account-changed"])
    }

    @Test("Only an active extension reads its fallback config, including launch keys")
    func environmentConfigValidation() {
        let linter = FlowLinter(
            workingDirectory: Self.root,
            environment: ["AMOO_EXT_AUTH_CONFIG": "missing.json", "AMOO_EXT_MOQ_CONFIG": "examples/moq.json"])
        var flow = Flow(platform: "ios", terminateAppAtEnd: true, steps: [
            .init(tool: "device_launch_app", arguments: ["environment": .string("APP_MOCK_SESSION=fixed")]),
            .init(tool: "moq.assert_session_reached"),
        ])
        #expect(linter.lint(flow).map(\.rule) == ["launch-key-conflict"])
        flow.extensions = ["auth"]
        #expect(linter.lint(flow).map(\.rule) == ["config-missing", "launch-key-conflict"])
    }

    @Test("On a backend, only a config without a sessionHeader makes account changes shared")
    func sharedBackend() throws {
        let routes = #""provider": "test-routes", "baseURL": "http://127.0.0.1:8081", "routes": {"disable_user": {"method": "PUT", "path": "/a/{email}"}}"#
        let withSessions = try write(#"{"auth": {\#(routes), "sessionHeader": "X-Test-Session"}}"#)
        let shared = try write(#"{"auth": {\#(routes)}}"#)
        defer {
            try? FileManager.default.removeItem(at: withSessions)
            try? FileManager.default.removeItem(at: shared)
        }
        for (url, expected) in [(withSessions, 0), (shared, 1)] {
            let flow = try JSONDecoder().decode(
                Flow.self,
                from: Data(
                    #"{"vars": {"auth_config": "\#(url.path)"}, "steps": [{"tool": "auth.disable_user", "arguments": {"email": "a@example.com"}}]}"#
                        .utf8))
            #expect(FlowLinter().lint(flow).filter { $0.rule == "shared-account-changed" }.count == expected)
        }
    }

    @Test("A launch key the flow sets that a started extension also sets is an error, on either line format")
    func launchKeyConflict() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        let url = try write(example)
        defer { try? FileManager.default.removeItem(at: url) }
        func findings(_ environment: String, extensions: String = #""moq""#) throws -> [Finding] {
            let flow = try JSONDecoder().decode(
                Flow.self,
                from: Data(
                    #"""
                    {"platform": "android", "extensions": [\#(extensions)], "vars": {"moq_config": "\#(url.path)"}, "steps": [
                      {"tool": "device_launch_app", "arguments": {"app_id": "com.example.app", "environment": "\#(environment)"}}]}
                    """#.utf8))
            return FlowLinter().lint(flow).filter { $0.rule == "launch-key-conflict" }
        }
        let lines = try findings(#"APP_FAULT=x\nAPP_MOCK_BASE_URL=http://10.0.2.2:8097"#)
        #expect(lines.map(\.step) == [1])
        #expect(lines.first?.message.contains("APP_MOCK_BASE_URL") == true)
        #expect(lines.first?.message.contains("platforms.android.launchEnvironment") == true)
        #expect(try findings("APP_FAULT=x,APP_MOCK_SESSION=s").count == 1)
        #expect(try findings("APP_FAULT=x").isEmpty)
        // The auth extension's keys count only when the flow starts it.
        #expect(try findings("APP_TEST_SESSION=s").isEmpty)
        #expect(try findings("APP_TEST_SESSION=s", extensions: #""moq", "auth""#).count == 1)
    }

    @Test("A key both extensions set conflicts only in a flow that starts both; a static key is a warning; ${} is filled")
    func launchKeyOverlap() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        let url = try write(example.replacingOccurrences(of: #""APP_TEST_SESSION""#, with: #""APP_MOCK_SESSION""#))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(AppConfigDocument.problems(at: url) == [])
        func findings(_ extensions: String, _ steps: String = "", vars: String = "") throws -> [Finding] {
            let flow = try JSONDecoder().decode(
                Flow.self,
                from: Data(
                    #"{"platform": "iOS", "extensions": [\#(extensions)], "vars": {"moq_config": "\#(url.path)"\#(vars)}, "steps": [\#(steps)]}"#
                        .utf8))
            return FlowLinter().lint(flow).filter { $0.rule == "launch-key-conflict" }
        }
        #expect(try findings(#""moq""#).isEmpty)
        let both = try findings(#""moq", "auth""#)
        #expect(both.count == 1)
        #expect(both.first?.step == nil && both.first?.message.contains("APP_MOCK_SESSION") == true)

        let session = #"{"tool": "start_session", "arguments": {"app_id": "a", "environment": "${launch}"}}"#
        let filled = try findings(#""moq""#, session, vars: #", "launch": "APP_MOCK_BASE_URL=http://x""#)
        #expect(filled.map(\.severity) == [.error])
        let fixed = try findings(#""moq""#, session, vars: #", "launch": "APP_AUTH_EMULATOR_HOST=10.0.0.1:9099""#)
        #expect(fixed.map(\.severity) == [.warning])
        #expect(try findings(#""moq""#, session, vars: #", "launch": "=APP_MOCK_SESSION""#).isEmpty)
    }

    @Test("lint reports config-invalid once for a file both variables name")
    func lintRule() throws {
        let example = try String(contentsOf: Self.root.appending(path: "examples/moq.json"), encoding: .utf8)
        let url = try write(example.replacingOccurrences(of: #""requireSession": true"#, with: #""requireSesion": true"#))
        defer { try? FileManager.default.removeItem(at: url) }
        let flow = try JSONDecoder().decode(
            Flow.self,
            from: Data(
                #"{"extensions": ["moq", "auth"], "vars": {"moq_config": "\#(url.path)", "auth_config": "\#(url.path)"}, "steps": []}"#
                    .utf8))
        let findings = FlowLinter().lint(flow).filter { $0.rule == "config-invalid" }
        #expect(findings.count == 1)
        #expect(findings.first?.message.contains("unknown key platforms.ios.requireSesion") == true)
    }
}
