import ExtensionKit
import Testing

@testable import AuthBridge

@Suite("StepCatalog, auth")
struct AuthStepCatalogTests {
    @Test("The catalog lists exactly the auth steps the extension offers")
    func sameSteps() {
        #expect(Set(StepCatalog.auth.keys) == Set(AuthHandler.steps))
    }
}
