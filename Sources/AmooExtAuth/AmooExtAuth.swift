import ArgumentParser
import AuthBridge
import TelemetryKit
import Foundation

@main
struct AmooExtAuth: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "amoo-ext-auth",
        abstract: "Account fixtures for amoo flows, on an identity-provider emulator or a backend's test routes.",
        discussion: """
            amoo runs describe, flow_start, step and flow_end for auth.* flow steps, with one JSON \
            request on stdin and one JSON reply on stdout (amoo's flow-extension protocol 1). \
            Steps: \(AuthHandler.steps.map { "auth.\($0)" }.joined(separator: ", ")), each taking \
            exactly one of email, uid (the provider's id) or kind ("anonymous": all of them in the run's own pool). \
            flow_end puts back every shared account a step changed. Providers: the Firebase Auth \
            emulator, whose declared auth.accounts flow_start creates when missing and whose \
            auth.runAccounts it creates afresh for each run (as the flow variables <name>_email and \
            <name>_password; nothing deletes them), in a tenant of the run's own with auth.tenantPerRun, or the app backend's own test \
            routes (test-routes), which can also give each run a session of its own on the backend. \
            emit writes XCUITest, Espresso and Compose code for test-routes, and a step's call to the \
            app's own helper wherever auth.generatedTests has a template for it; there a test \
            harness can also own the test's tenant or session. Anonymous \
            telemetry is off unless turned on with `uita telemetry on`.
            """,
        version: ToolInfo.version
    )

    /// amoo passes the verb as the first argument; the request body names it too.
    @Argument(help: "describe, flow_start, step, flow_end or emit.")
    var verb: String

    func run() async throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let response = await AuthCall().respond(verb: verb, input: input)
        if let output = response.output {
            FileHandle.standardOutput.write(output + Data("\n".utf8))
        }
        if let feedback = response.feedback, response.error != nil {
            FileHandle.standardError.write(Data((feedback + "\n").utf8))
        }
        let telemetry = Telemetry()
        telemetry.record(response.span)
        if verb == "flow_end" {
            await telemetry.export()
        }
        if let error = response.error {
            throw error
        }
    }
}
