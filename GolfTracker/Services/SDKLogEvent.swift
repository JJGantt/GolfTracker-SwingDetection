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

/// The `client_events` name the watch's first 800Hz upload
/// (`SupabaseUploader.uploadRawAccelCSV`) writes when Storage refuses it.
/// `uploadRawAccelLate` writes the same path with `upsert: true` and a longer
/// slice, and it can land first; the first upload then gets 409 Duplicate.
/// The longer copy is the one meant to be kept, so that is not a failure, and
/// the first upload must not overwrite it.
enum RawAccelUploadEvent {
    static let alreadyStored = "swing.upload.raw.alreadyStored"
    static let failed = "swing.upload.raw.failed"

    static func name(storageStatusCode: String?) -> String {
        storageStatusCode == "409" ? alreadyStored : failed
    }
}
