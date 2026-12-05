import Foundation
import TelemetryKit

public enum AuthError: Error, Equatable, LocalizedError {
    case configNotGiven
    case configUnreadable(path: String, reason: String)
    case configInvalid(path: String, problem: String)
    case hostNotGiven
    case notAnEmulator(host: String)
    case emulatorNotReachable(url: String, projectId: String)
    case emulatorRefused(action: String, status: Int, reason: String?)
    case malformedResponse(action: String)
    case noAccount(email: String)
    case noRunState
    case backendNotReachable(url: String)
    case noRoute(step: String)
    case backendRefused(step: String, status: Int)
    case accountMismatch(email: String, fields: [String])
    case accountNotCreated(email: String, reason: String)
    case accountHeld(email: String, holds: String)
    case holdNotTaken(reason: String)

    /// How to get the Firebase CLI, which contains the Auth emulator. It needs Node.js.
    public static let installCommand = "brew install firebase-cli (or: npm install -g firebase-tools)"

    public var errorDescription: String? {
        switch self {
        case .configNotGiven:
            "No per-app config: set the flow variable \(AuthHandler.configVariable) (or \(AuthHandler.moqConfigVariable)) or the environment variable \(AuthHandler.configEnvironmentVariable)"
        case .configUnreadable(let path, let reason):
            "Can't read config \(path): \(reason)"
        case .configInvalid(let path, let problem):
            "Config \(path) is invalid: \(problem)"
        case .hostNotGiven:
            "No emulator host: set auth.host in the config or \(AuthConfig.hostEnvironmentVariable)"
        case .notAnEmulator(let host):
            "\(host) is a Google host; auth.* steps only act on a local emulator"
        case .emulatorNotReachable(let url, let projectId):
            "The Firebase Auth emulator did not answer \(url). Start it with: firebase emulators:start --only auth --project \(projectId). If the firebase command is missing, install the Firebase CLI first: \(AuthError.installCommand)"
        case .emulatorRefused(let action, let status, let reason):
            "The auth emulator refused \(action) (\(status))" + (reason.map { ": \($0)" } ?? "")
        case .malformedResponse(let action):
            "Unexpected response from the auth emulator to \(action)"
        case .noAccount(let email):
            "The auth emulator has no account with email \(email)"
        case .noRunState:
            "No auth state for this run; flow_start did not succeed"
        case .backendNotReachable(let url):
            "The backend did not answer \(url). Start it before running the flow"
        case .noRoute(let step):
            "The config's auth.routes has no \(step) route, so this backend can't do auth.\(step)"
        case .backendRefused(let step, let status):
            status == 404
                ? "The backend's \(step) route answered 404: no such account, or no such route"
                : "The backend's \(step) route answered \(status)"
        case .accountMismatch(let email, let fields):
            "The auth emulator's account \(email) differs from its auth.accounts entry in \(fields.joined(separator: ", ")). Delete the account in the emulator, or restart the emulator, and the next run creates it as declared"
        case .accountNotCreated(let email, let reason):
            "Could not create the declared account \(email): \(reason)"
        case .accountHeld(let email, let holds):
            "Another run on this Mac changed \(email) and hasn't put it back yet. Give each flow that deletes or disables an account an account of its own, or run those flows one at a time. Holds are files in \(holds); one whose amoo run has ended is cleared on its own"
        case .holdNotTaken(let reason):
            "Could not record that this run changes the account: \(reason)"
        }
    }
}

extension AuthError: TelemetryClassified {
    public var telemetryName: Name {
        switch self {
        case .configNotGiven: Name("AuthError.configNotGiven")
        case .configUnreadable: Name("AuthError.configUnreadable")
        case .configInvalid: Name("AuthError.configInvalid")
        case .hostNotGiven: Name("AuthError.hostNotGiven")
        case .notAnEmulator: Name("AuthError.notAnEmulator")
        case .emulatorNotReachable: Name("AuthError.emulatorNotReachable")
        case .emulatorRefused: Name("AuthError.emulatorRefused")
        case .malformedResponse: Name("AuthError.malformedResponse")
        case .noAccount: Name("AuthError.noAccount")
        case .noRunState: Name("AuthError.noRunState")
        case .backendNotReachable: Name("AuthError.backendNotReachable")
        case .noRoute: Name("AuthError.noRoute")
        case .backendRefused: Name("AuthError.backendRefused")
        case .accountMismatch: Name("AuthError.accountMismatch")
        case .accountNotCreated: Name("AuthError.accountNotCreated")
        case .accountHeld: Name("AuthError.accountHeld")
        case .holdNotTaken: Name("AuthError.holdNotTaken")
        }
    }

    public var failureClass: FailureClass {
        switch self {
        case .configNotGiven, .configUnreadable, .configInvalid, .hostNotGiven, .notAnEmulator, .noAccount, .noRoute,
            .accountHeld:
            .usage
        case .emulatorNotReachable, .emulatorRefused, .noRunState, .backendNotReachable, .backendRefused,
            .accountMismatch, .accountNotCreated, .holdNotTaken:
            .environment
        case .malformedResponse:
            .tool
        }
    }
}
