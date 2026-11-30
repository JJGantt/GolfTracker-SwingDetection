import Foundation

/// When a write to Supabase that did not land is tried again, and which
/// failures are never tried again. Shared by `SupabaseSync` (the app's data
/// writes) and `ClientEventOutbox` (its `client_events` rows).
///
/// A failed send backs off, 5 s doubling to 5 min, and the backoff starts over
/// once a send lands. Both queues also try again at once when the network
/// path returns and when the app comes to the front, so the backoff only
/// paces retries against a server or network that is still failing.
enum WriteRetry {
    static let firstDelay: TimeInterval = 5
    static let maxDelay: TimeInterval = 300

    /// The wait before the next attempt, given the wait before this one
    /// (0 after a success).
    static func nextDelay(after previous: TimeInterval) -> TimeInterval {
        min(max(previous * 2, firstDelay), maxDelay)
    }

    /// The attempt whose failure first brings the wait to `maxDelay` (the 7th).
    static let firstAttemptAtCap: Int = {
        var delay: TimeInterval = 0, attempt = 0
        repeat { delay = nextDelay(after: delay); attempt += 1 } while delay < maxDelay
        return attempt
    }()

    /// Whether the failure of attempt number `attempt` (1-based, counted since
    /// the last write that landed) reports the queue as stuck: the attempt
    /// that reaches the cap, then each time the count doubles after it.
    static func reportsStuck(attempt: Int) -> Bool {
        guard attempt >= firstAttemptAtCap, attempt % firstAttemptAtCap == 0 else { return false }
        let ratio = attempt / firstAttemptAtCap
        return ratio & (ratio - 1) == 0
    }

    /// PostgREST error codes that resending can't fix: a malformed request
    /// (PGRST1xx/2xx) or the database refusing the data (SQLSTATE class 22
    /// data exception, 23 constraint violation, 42 undefined column/table or
    /// privilege). Auth errors (PGRST3xx) and anything without a code are
    /// retried.
    static func isPermanent(_ code: String?) -> Bool {
        guard let code else { return false }
        if code.hasPrefix("PGRST") { return code.hasPrefix("PGRST1") || code.hasPrefix("PGRST2") }
        return ["22", "23", "42"].contains(String(code.prefix(2)))
    }

    /// An HTTP status, for an answer without a PostgREST error body, that
    /// resending can't fix: a 4xx, except 401 (an expired token, which
    /// refreshes), 408 (a timeout) and 429 (rate limiting).
    static func isRefused(status: Int) -> Bool {
        (400..<500).contains(status) && ![401, 408, 429].contains(status)
    }
}
