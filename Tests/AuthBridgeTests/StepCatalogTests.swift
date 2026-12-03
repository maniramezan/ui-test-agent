import ExtensionKit
import Testing

@testable import AuthBridge

@Suite("StepCatalog, auth")
struct AuthStepCatalogTests {
    @Test("The catalog lists exactly the auth steps the extension offers")
    func sameSteps() {
        #expect(Set(StepCatalog.auth.keys) == Set(AuthHandler.steps))
    }

    @Test("The auth argument check names a missing or empty email, and ignores other tools")
    func argumentCheck() {
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: ["email": .string("a@example.com")]) == nil)
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: [:])?.name == "email")
        #expect(AuthArgumentCheck.problem(tool: "disable_user", arguments: ["email": .string("")])?.name == "email")
        #expect(AuthArgumentCheck.problem(tool: "no_such_step", arguments: [:]) == nil)
    }
}
