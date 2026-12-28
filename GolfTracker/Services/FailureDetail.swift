import Foundation

/// Which client events are failures, what each is called as a step, and which failures carry the full account of the
/// app (`CrashReport.failure`).
enum FailureDetail {
    /// The rule of the database trigger that reports a row (migration 00060).
    static func isFailure(_ event: String, marked: Bool) -> Bool {
        marked || ["failed", "error", "crashed", "broken"].contains { event.lowercased().hasSuffix($0) }
    }

    /// `swing.upload.rawFailed` as `swing-upload-rawfailed`: the shape the responder takes a step's name in.
    static func step(_ event: String) -> String? {
        let words = event.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        guard let first = words.first?.first, first.isLetter else { return nil }
        return words.prefix(5).joined(separator: "-")
    }

    /// The account goes with the first of a run of the same failure: a round with no signal writes thousands of
    /// identical ones, which the database sends as one, and every row waits on disk.
    static let every: TimeInterval = 30
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: Date] = [:]
    static func isFirst(_ event: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let t = last[event], now.timeIntervalSince(t) < every, now >= t { return false }
        last[event] = now
        return true
    }
}
