import ExtensionKit
import Foundation

/// One place accounts live: an identity provider's emulator, or the app backend's own test routes.
///
/// `AuthHandler` reads a step and checks it against `selectors` and `hasRunPool`; everything a
/// provider does differently stays behind this protocol. To add one: an `AuthConfig.Provider` case
/// with its config checks, a type conforming to this, and its entry in `AuthHandler`'s two
/// `provider(for:)`.
protocol AccountProvider: Sendable {
    /// The provider as the config names it.
    var name: AuthConfig.Provider { get }
    /// The selectors its steps can act on; any other fails with `missing_capability`.
    var selectors: Set<AccountSelector.Argument> { get }

    /// Checks the provider answers and prepares the run's accounts.
    func start(_ config: AuthConfig, configPath: String, run: AuthRequest.Run?) async throws -> AuthReply
    /// Whether the run has a user pool of its own, which no other run and no shared account is in.
    func hasRunPool(_ state: AuthState) -> Bool
    /// Applies a step to the accounts `selector` names. `AuthHandler` has checked all three.
    func perform(_ step: String, on selector: AccountSelector, state: AuthState) async throws -> AuthReply
    /// Puts back what the run changed in data other runs share.
    func end(_ state: AuthState) async -> AuthReply
}

/// What a provider needs from its surroundings; tests replace each.
struct ProviderContext: Sendable {
    var environment: [String: String]
    var transport: any HTTPTransport
    var now: @Sendable () -> Date
    var makeSessionID: @Sendable () -> String
    var accountSettleTimeout: Duration
}
