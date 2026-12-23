import Foundation
import Testing

@testable import MoqBridge

@Suite("EmitExpressions")
struct EmitExpressionsTests {
    private func request(
        _ framework: String = "xcuitest", tool: String, arguments: String, expressions: [String: String],
        protocols: [Int]? = [1, 2], varExpressions: [String: String] = ["account_email": "account.email"]
    ) throws -> EmitRequest {
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(arguments.utf8))
        return EmitRequest(
            framework: framework, platform: framework == "xcuitest" ? "ios" : "android", phase: "step",
            step: .init(tool: tool, arguments: decoded, expressions: expressions), protocols: protocols,
            varExpressions: varExpressions)
    }

    static let check = #"""
        {"endpoint": "POST /v1/session", "times": 1,
         "headers": [{"name": "Authorization", "equals": "${session_token}"}],
         "body": [{"path": "$.email", "equals": "${account_email}"}, {"path": "$.note", "contains": "${note}"}]}
        """#

    @Test("Swift: code goes where the value was, wrapped as a JSON value where the client takes one")
    func swift() throws {
        let reply = try TestEmitter(environment: [:]).handle(
            request(
                tool: "assert_request", arguments: Self.check,
                expressions: [
                    "/headers/0/equals": #""Bearer \(session.token)""#, "/body/0/equals": "account.email",
                    "/body/1/contains": "note.text",
                ]))
        #expect(reply.ok != false)
        #expect(reply.protocol == 2)
        let line = try #require(reply.lines?.first)
        #expect(line.contains(#".equals("Authorization", "Bearer \(session.token)")"#))
        #expect(line.contains(#".equals("$.email", .string(account.email))"#))
        #expect(line.contains(#".contains("$.note", note.text)"#))
        #expect(!line.contains("AMOOEXPR"))
    }

    @Test("Kotlin: code goes where the value was, in the client's typed overloads")
    func kotlin() throws {
        let reply = try TestEmitter(environment: [:]).handle(
            request(
                "compose", tool: "assert_request", arguments: Self.check,
                expressions: [
                    "/headers/0/equals": #""Bearer ${session.token}""#, "/body/0/equals": "account.email",
                    "/body/1/contains": "note.text",
                ]))
        #expect(reply.ok != false)
        let code = (reply.lines ?? []).joined(separator: "\n")
        #expect(code.contains(#"MoqBodyExpectation.equalTo("\$.email", account.email)"#))
        #expect(code.contains(#""Bearer ${session.token}""#))
        #expect(!code.contains("AMOOEXPR"))
    }

    @Test("A value written as anything but a whole string literal, or read as a number, is refused by name")
    func refusals() throws {
        let emitter = TestEmitter(environment: [:])
        let mark = try emitter.handle(
            request(tool: "mark", arguments: #"{"name": "${account_email}"}"#, expressions: ["/name": "account.email"]))
        #expect(mark.ok == false)
        #expect(mark.message?.contains("/name") == true)
        let times = try emitter.handle(
            request(
                tool: "select_variant", arguments: #"{"endpoint": "GET /v1/tasks", "variant": "ok", "times": "${n}"}"#,
                expressions: ["/times": "count"]))
        #expect(times.ok == false)
        #expect(times.message?.contains("/times comes from code") == true, "\(times.message ?? "")")
        #expect(times.message?.contains("AMOOEXPR") == false)
        let missing = try emitter.handle(
            request(tool: "mark", arguments: #"{"name": "a"}"#, expressions: ["/nowhere": "x"]))
        #expect(missing.ok == false)
    }

    @Test("Nested JSON values, a fingerprint and two values on one line each take their code")
    func nested() throws {
        let arguments = #"""
            {"endpoint": "POST /v1/session",
             "body": [{"path": "$.user", "equals": {"email": "${e}", "tags": ["${t}", 1]}},
                      {"path": "$.password", "fingerprint_of": "${p}"}]}
            """#
        let expressions = ["/body/0/equals/email": "account.email", "/body/0/equals/tags/0": "tag", "/body/1/fingerprint_of": "secret"]
        let swift = try TestEmitter(environment: [:]).handle(request(tool: "assert_request", arguments: arguments, expressions: expressions))
        let line = try #require(swift.lines?.first)
        #expect(line.contains(#"["email": .string(account.email), "tags": [.string(tag), 1]]"#))
        #expect(line.contains(#".fingerprint("$.password", of: secret)"#))
        let kotlin = try TestEmitter(environment: [:]).handle(
            request("compose", tool: "assert_request", arguments: arguments, expressions: expressions))
        let code = (kotlin.lines ?? []).joined(separator: "\n")
        #expect(code.contains("JsonPrimitive(account.email)"))
        #expect(code.contains("JsonPrimitive(tag)"))
        #expect(code.contains(#"MoqBodyExpectation.fingerprint("\$.password", secret)"#))
        #expect(!code.contains("AMOOEXPR"))
        let refused = try TestEmitter(environment: [:]).handle(
            request("compose", tool: "mark", arguments: #"{"name": "${n}"}"#, expressions: ["/name": "name"]))
        #expect(refused.ok == false)
    }

    @Test("A literal that looks like a placeholder stays a literal", arguments: ["xcuitest", "compose", "espresso"])
    func literalLikePlaceholder(framework: String) throws {
        func code(_ literal: String, token: String, expressions: [String: String], protocols: [Int]?) throws -> String {
            let arguments = """
                {"endpoint": "POST /v1/session",
                 "headers": [{"name": "Authorization", "equals": "\(token)"}, {"name": "X-Trace", "equals": "\(literal)"}],
                 "body": [{"path": "$.note", "equals": "\(literal)"}]}
                """
            let reply = try TestEmitter(environment: [:]).handle(
                request(
                    framework, tool: "assert_request", arguments: arguments, expressions: expressions,
                    protocols: protocols))
            #expect(reply.ok != false, "\(reply.message ?? "")")
            return (reply.lines ?? []).joined(separator: "\n")
        }
        let lookalike = "AMOOEXPR0X7Q3"
        let mapped = ["/headers/0/equals": "session.token"]
        let written = try code(lookalike, token: "${token}", expressions: mapped, protocols: [1, 2])
        #expect(written.components(separatedBy: "session.token").count == 2)
        #expect(written.components(separatedBy: "\"\(lookalike)\"").count == 3)
        // Protocol 1 carries no code, so every value is a literal.
        let literals = try code(lookalike, token: "fixed", expressions: [:], protocols: nil)
        #expect(literals.components(separatedBy: "\"\(lookalike)\"").count == 3)
        // An ordinary literal gives the same code around it.
        let control = try code("ordinary", token: "${token}", expressions: mapped, protocols: [1, 2])
        #expect(control == written.replacingOccurrences(of: lookalike, with: "ordinary"))
    }

    @Test("A mapped config variable is refused, since the extension reads it while the test is written")
    func mappedConfig() throws {
        let reply = try TestEmitter(environment: [:]).handle(
            EmitRequest(framework: "xcuitest", phase: "setup", protocols: [1, 2], varExpressions: ["moq_config": "path"]))
        #expect(reply.ok == false)
        #expect(reply.message?.contains("moq_config") == true)
    }

    @Test("The reply speaks 2 only when amoo reads it")
    func version() throws {
        let emitter = TestEmitter(environment: [:])
        let old = try emitter.handle(
            request(tool: "mark", arguments: #"{"name": "a"}"#, expressions: [:], protocols: nil))
        #expect(old.protocol == 1)
        let new = try emitter.handle(request(tool: "mark", arguments: #"{"name": "a"}"#, expressions: [:]))
        #expect(new.protocol == 2)
        #expect(new.lines == old.lines)
    }

    @Test("Pointers are read as RFC 6901 says")
    func pointers() {
        #expect(EmitExpressions.tokens(of: "/a~1b/~0c/0") == ["a/b", "~c", "0"])
        #expect(EmitExpressions.tokens(of: "") == nil)
        #expect(EmitExpressions.tokens(of: "/") == [""])
    }
}
