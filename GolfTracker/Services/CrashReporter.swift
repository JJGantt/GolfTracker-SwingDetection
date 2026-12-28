import Foundation
import Supabase

/// How the last run ended, as a `client_events` row at the next launch, with what `CrashReport` knew: the stacks, the
/// device, and the last things the app did before it.
///
/// - `app.crashed`: a crash. On the phone MetricKit hands it over with every thread, a while after the launch; on the
///   watch only an exception leaves its stack, read at the next launch, and any other crash is one of the endings below.
/// - `app.diedStarting`: it ended before it had finished starting, so it does not open. The next launch says so first.
/// - `app.endedMidRound`: it ended while recording a round, on screen or not (`RecordingVitals`).
/// - `app.endedInFront`: it ended on screen and left nothing: the system killed it, or the user closed it from the
///   switcher. The two look the same from here.
/// - `app.hung`, `app.overused`: a frozen screen, or too much processor or disk (phone only).
@MainActor
final class CrashReporter {
    static let shared = CrashReporter()

    private static let inFrontKey = "sessionLive"
    private static let sessionKey = "lastSessionId"
    let sessionId = UUID().uuidString
    private(set) var inFront = false

    /// What `CrashReport.start` says before it returns, which on the watch is everything it has to say.
    private final class AtLaunch: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [CrashReport]? = []
        func take(_ r: CrashReport) -> Bool { lock.lock(); defer { lock.unlock() }; reports?.append(r); return reports != nil }
        func close() -> [CrashReport] { lock.lock(); defer { lock.unlock() }; let r = reports ?? []; reports = nil; return r }
    }

    /// Call once, first thing at launch.
    func start() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: Self.sessionKey)
        let wasInFront = defaults.bool(forKey: Self.inFrontKey)
        let vitals = RecordingVitals.load()
        RecordingVitals.clear()
        defaults.set(sessionId, forKey: Self.sessionKey)
        defaults.set(false, forKey: Self.inFrontKey)

        let atLaunch = AtLaunch()
        CrashReport.startOnly { r in
            if atLaunch.take(r) { return }
            Self.log(r, previous: previous, vitals: r.kind == "ended" ? vitals : nil)
        }
        let reports = atLaunch.close()

        ClientEventLogger.log("app.didLaunch", detail: [
            "sessionId": .string(sessionId),
            "prevSessionId": previous.map { .string($0) } ?? .null,
            "prevSessionEndedGracefully": .bool(!wasInFront && reports.isEmpty)
        ])
        // The last run's own ending is the newest report; the round's readings go with it.
        for (i, r) in reports.enumerated() { Self.log(r, previous: previous, vitals: i == reports.count - 1 ? vitals : nil) }
        // Recording ends with the round, so readings left behind mean the round was still going. Nothing else said so:
        // it ended off screen, or on the phone, where what ended it is told later.
        if reports.isEmpty, let vitals { Self.endedMidRound(nil, previous: previous, vitals: vitals) }
        CrashReport.ready()
    }

    nonisolated private static func log(_ r: CrashReport, previous: String?, vitals: RecordingVitals?) {
        if r.kind == "ended", let vitals { return endedMidRound(r, previous: previous, vitals: vitals) }
        let event: String, error: String
        switch r.kind {
        case "crash": (event, error) = ("app.crashed", r.termination ?? "signal \(r.signal ?? 0), exception \(r.exception_type ?? 0)")
        case "ended" where r.front == false: (event, error) = ("app.diedStarting", "the app ended before it had finished starting")
        case "ended": (event, error) = ("app.endedInFront", "the app ended while it was on screen")
        case "hang": (event, error) = ("app.hung", "the screen froze")
        default: (event, error) = ("app.overused", "too much \(r.kind)")
        }
        ClientEventLogger.log(event, level: .error, detail: [
            "prevSessionId": previous.map { .string($0) } ?? .null,
            "error": .string(error),
            "crashedBuild": r.build.map { .string($0) } ?? .null
        ].merging(vitals.map(fields) ?? [:]) { a, _ in a }, diagnostic: r)
    }

    /// The app crashed, or the system killed it (too much memory or processor), or the user closed it.
    nonisolated private static func endedMidRound(_ r: CrashReport?, previous: String?, vitals: RecordingVitals) {
        ClientEventLogger.log("app.endedMidRound", level: .error, detail: [
            "prevSessionId": previous.map { .string($0) } ?? .null,
            "error": .string("the app ended in the middle of a round")
        ].merging(fields(vitals)) { a, _ in a }, diagnostic: r)
    }

    nonisolated private static func fields(_ vitals: RecordingVitals) -> [String: AnyJSON] {
        ["recordedForS": .integer(Int(vitals.at.timeIntervalSince(vitals.startedAt))),
         "silentForS": .integer(Int(Date().timeIntervalSince(vitals.at))),
         "memoryMB": .double(vitals.memoryMB),
         "memoryLeftMB": .double(vitals.memoryLeftMB),
         "cpuShare": .double(vitals.cpuShare),
         "inFront": .bool(vitals.inFront),
         "heat": .integer(vitals.heat)]
    }

    /// From the app's scene phase.
    func setInFront(_ inFront: Bool) {
        self.inFront = inFront
        UserDefaults.standard.set(inFront, forKey: Self.inFrontKey)
    }
}
