import ExtensionKit
import Testing

@testable import AuthBridge

@Suite("StepCatalog, auth")
struct AuthStepCatalogTests {
    @Test("The catalog lists exactly the auth steps the extension offers")
    func sameSteps() {
        #expect(Set(StepCatalog.auth.keys) == Set(AuthHandler.steps))
    }

    @Test("The auth argument check takes exactly one selector, names what is wrong, and ignores other tools")
    func argumentCheck() {
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: ["email": .string("a@example.com")]) == nil)
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: [:])?.name == "email, uid, kind")
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: ["email": .string("")])?.name == "email")
        #expect(AuthArgumentCheck.problem(tool: "no_such_step", arguments: [:]) == nil)
        for tool in AuthHandler.steps {
            #expect(AuthArgumentCheck.problem(tool: tool, arguments: ["uid": .string("u-1")]) == nil)
            #expect(AuthArgumentCheck.problem(tool: tool, arguments: ["kind": .string("anonymous")]) == nil)
            #expect(AuthArgumentCheck.problem(tool: tool, arguments: ["kind": .string("guest")])?.reason == "must be anonymous")
            #expect(AuthArgumentCheck.problem(tool: tool, arguments: ["uid": .string("")])?.name == "uid")
            for pair in [["email", "uid"], ["email", "kind"], ["uid", "kind"], ["email", "uid", "kind"]] {
                let arguments = Dictionary(uniqueKeysWithValues: pair.map { ($0, JSONValue.string("anonymous")) })
                #expect(AuthArgumentCheck.problem(tool: tool, arguments: arguments)?.reason == "give exactly one of them")
            }
        }
    }
}
