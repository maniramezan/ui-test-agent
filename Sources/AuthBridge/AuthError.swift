import ExtensionKit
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
    /// `inTenant`: the run has a tenant of its own, and only that was searched.
    case noAccount(AccountSelector, inTenant: Bool)
    /// A step names a kind of account, and the run has no user pool of its own.
    case noRunPool(AuthConfig.Provider)
    case unsupportedSelector(AccountSelector.Argument, provider: AuthConfig.Provider)
    case noRunState
    case backendNotReachable(url: String)
    /// `auth.routes` has no entry for the step with this selector.
    case noRoute(step: String, by: AccountSelector.Argument)
    case backendRefused(step: String, status: Int)
    case accountMismatch(email: String, fields: [String])
    case accountNotCreated(email: String, reason: String)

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
        case .noAccount(.kind(let kind), _):
            "0 \(kind.rawValue) accounts in this run's tenant: the app hasn't signed in yet, an earlier step deleted them, or the app didn't join the tenant that auth.launchEnvironment gives it"
        case .noAccount(let selector, let inTenant):
            "The auth emulator has no account with \(selector.description)" + (inTenant ? " in this run's tenant" : "")
        case .noRunPool(let provider):
            "kind selects every account of that kind, and without a user pool of its own this run would change other runs' accounts too. "
                + (provider == .firebaseEmulator ? "Set auth.tenantPerRun to true" : "Set auth.sessionHeader")
        case .unsupportedSelector(let argument, let provider):
            "The \(provider.rawValue) provider can't select an account by \(argument.rawValue)"
        case .noRunState:
            "No auth state for this run; flow_start did not succeed"
        case .backendNotReachable(let url):
            "The backend did not answer \(url). Start it before running the flow"
        case .noRoute(let step, let argument):
            "The config's auth.routes has no \(argument.configKey(for: step)) route, so this backend can't do auth.\(step) by \(argument.rawValue)"
        case .backendRefused(let step, let status):
            status == 404
                ? "The backend's \(step) route answered 404: no such account, or no such route"
                : "The backend's \(step) route answered \(status)"
        case .accountMismatch(let email, let fields):
            "The auth emulator's account \(email) differs from its auth.accounts entry in \(fields.joined(separator: ", ")). Delete the account in the emulator, or restart the emulator, and the next run creates it as declared"
        case .accountNotCreated(let email, let reason):
            "Could not create the account \(email): \(reason)"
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
        case .noRunPool: Name("AuthError.noRunPool")
        case .unsupportedSelector: Name("AuthError.unsupportedSelector")
        case .noRunState: Name("AuthError.noRunState")
        case .backendNotReachable: Name("AuthError.backendNotReachable")
        case .noRoute: Name("AuthError.noRoute")
        case .backendRefused: Name("AuthError.backendRefused")
        case .accountMismatch: Name("AuthError.accountMismatch")
        case .accountNotCreated: Name("AuthError.accountNotCreated")
        }
    }

    public var failureClass: FailureClass {
        switch self {
        case .configNotGiven, .configUnreadable, .configInvalid, .hostNotGiven, .notAnEmulator, .noAccount, .noRunPool,
            .unsupportedSelector, .noRoute:
            .usage
        case .emulatorNotReachable, .emulatorRefused, .noRunState, .backendNotReachable, .backendRefused,
            .accountMismatch, .accountNotCreated:
            .environment
        case .malformedResponse:
            .tool
        }
    }

    /// The `failure_kind` a step or `flow_end` that met this error replies with.
    var failureKind: ExtensionFailureKind {
        switch self {
        case .noRoute, .unsupportedSelector:
            .missingCapability
        case .configNotGiven, .configUnreadable, .configInvalid, .hostNotGiven, .notAnEmulator, .emulatorNotReachable,
            .emulatorRefused, .malformedResponse, .noAccount, .noRunPool, .noRunState, .backendNotReachable, .backendRefused,
            .accountMismatch, .accountNotCreated:
            ExtensionFailureKind(failureClass)
        }
    }
}

extension ExtensionFailureKind {
    /// The kind of any error an `auth.*` call met.
    init(thrown error: any Error) {
        self = (error as? AuthError)?.failureKind ?? ExtensionFailureKind(ErrorClassification.of(error).failureClass)
    }
}
