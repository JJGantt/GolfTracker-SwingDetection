import Foundation

/// The `client_events` name an SDK log line is written under
/// (`ForwardingSupabaseLogger`, both apps). Kept free of Supabase so the
/// AppLogic tests can cover it.
enum SDKLogEvent {
    /// The SDK reads the stored session from the keychain on every auth call,
    /// and logs an empty keychain as an error. Empty means signed out: a new
    /// install, a watch the iPhone has not yet handed a session, a sign-out.
    /// That state is not a failure, and what fails because of it reports on
    /// its own (`watchAuth.setSession.failed`, `testmode.bootstrap.bail.noAuth`).
    /// Any other keychain error stays `sdk.error`.
    static let noStoredSession = "auth.noStoredSession"

    static func name(level: String, message: String) -> String {
        if message.contains("Failed to retrieve session"), message.contains("errSecItemNotFound") {
            return noStoredSession
        }
        return "sdk.\(level)"
    }
}
