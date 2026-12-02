import ExtensionKit
import Testing

@testable import MoqBridge

@Suite("StepCatalog, moq")
struct MoqStepCatalogTests {
    @Test("The catalog lists exactly the moq steps the extension offers")
    func sameSteps() {
        #expect(Set(StepCatalog.moq.keys) == Set(ExtensionHandler.steps))
    }
}
