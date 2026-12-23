import ExtensionKit
import Foundation

extension AuthConfig {
    /// Asks the emulator or the backend for one answer (a GET of its root), as a run does before
    /// its first step, and changes nothing there.
    /// - Returns: the address that answered.
    /// - Throws: when no emulator host is given, the host isn't an emulator's, or nothing answers.
    public func checkReachable(environment: [String: String], transport: any HTTPTransport) async throws -> String {
        switch provider {
        case .firebaseEmulator:
            let host = try resolvedHost(environment: environment)
            try await EmulatorClient(host: host, projectId: projectId ?? "", tenant: nil, transport: transport).checkReachable()
            return host
        case .testRoutes:
            let address = baseURL ?? ""
            try await TestRoutesClient(state: BackendState(baseURL: address, routes: [:]), transport: transport)
                .checkReachable()
            return address
        }
    }
}
