import Foundation
#if os(iOS)
import MetricKit
#endif

/// Turns a session that ended in a crash into an `app.crashed` row at the next
/// launch. An uncaught exception leaves a record behind; a Swift trap or a bad
/// memory access runs no code of ours, so it is told by the "in front" flag
/// still being set (nothing cleared it), and on the phone by MetricKit, which
/// also brings the reason.
///
/// No signal handlers: a Swift handler cannot safely allocate, and one that
/// crashes takes the next launch with it.
@MainActor
final class CrashReporter: NSObject {
    static let shared = CrashReporter()

    private static let recordKey = "pendingCrashRecord"
    private static let inFrontKey = "sessionLive"
    private static let sessionKey = "lastSessionId"
    let sessionId = UUID().uuidString
    private(set) var inFront = false

    /// Call once, first thing at launch.
    func start() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: Self.sessionKey)
        let wasInFront = defaults.bool(forKey: Self.inFrontKey)
        let record = defaults.dictionary(forKey: Self.recordKey)
        let vitals = RecordingVitals.load()
        RecordingVitals.clear()
        defaults.set(sessionId, forKey: Self.sessionKey)
        defaults.set(false, forKey: Self.inFrontKey)
        defaults.removeObject(forKey: Self.recordKey)

        ClientEventLogger.log("app.didLaunch", detail: [
            "sessionId": .string(sessionId),
            "prevSessionId": previous.map { .string($0) } ?? .null,
            "prevSessionEndedGracefully": .bool(!wasInFront && record == nil)
        ])
        if let record {
            func text(_ key: String) -> String { record[key] as? String ?? "" }
            ClientEventLogger.log("app.crashed", detail: [
                "prevSessionId": previous.map { .string($0) } ?? .null,
                "kind": .string("exception"),
                "error": .string("\(text("name")): \(text("reason"))"),
                "callStack": .string(text("callStack"))
            ])
        } else if wasInFront, vitals == nil {
            // A crash, or the system or the user ended the app while it was on
            // screen; from here the two look the same.
            ClientEventLogger.log("app.endedInFront", level: .error, detail: [
                "prevSessionId": previous.map { .string($0) } ?? .null,
                "error": .string("the app ended while it was on screen")
            ])
        }

        // Recording ends with the round, so readings left behind mean the round
        // was still going: the app crashed, or the system killed it (too much
        // memory or processor), or the user closed it.
        if let vitals {
            ClientEventLogger.log("app.endedMidRound", level: .error, detail: [
                "prevSessionId": previous.map { .string($0) } ?? .null,
                "error": .string("the app ended in the middle of a round"),
                "recordedForS": .integer(Int(vitals.at.timeIntervalSince(vitals.startedAt))),
                "silentForS": .integer(Int(Date().timeIntervalSince(vitals.at))),
                "memoryMB": .double(vitals.memoryMB),
                "memoryLeftMB": .double(vitals.memoryLeftMB),
                "cpuShare": .double(vitals.cpuShare),
                "inFront": .bool(vitals.inFront),
                "heat": .integer(vitals.heat)
            ])
        }

        NSSetUncaughtExceptionHandler { exception in
            UserDefaults.standard.set([
                "name": exception.name.rawValue,
                "reason": exception.reason ?? "",
                "callStack": exception.callStackSymbols.prefix(30).joined(separator: "\n")
            ], forKey: "pendingCrashRecord")
            UserDefaults.standard.synchronize()
        }
        #if os(iOS)
        MXMetricManager.shared.add(self)
        #endif
    }

    /// From the app's scene phase.
    func setInFront(_ inFront: Bool) {
        self.inFront = inFront
        UserDefaults.standard.set(inFront, forKey: Self.inFrontKey)
    }
}

#if os(iOS)
extension CrashReporter: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for crash in payloads.flatMap({ $0.crashDiagnostics ?? [] }) {
            ClientEventLogger.log("app.crashed", detail: [
                "kind": .string("metrickit"),
                "error": .string(crash.terminationReason ?? "signal \(crash.signal ?? 0), exception \(crash.exceptionType ?? 0)"),
                "crashedBuild": .string(crash.metaData.applicationBuildVersion),
                "callStack": .string(String(decoding: crash.callStackTree.jsonRepresentation().prefix(4000), as: UTF8.self))
            ])
        }
        for hang in payloads.flatMap({ $0.hangDiagnostics ?? [] }) {
            ClientEventLogger.log("app.hung", level: .error, detail: [
                "error": .string("the screen froze"),
                "seconds": .double(hang.hangDuration.converted(to: .seconds).value),
                "callStack": .string(String(decoding: hang.callStackTree.jsonRepresentation().prefix(4000), as: UTF8.self))
            ])
        }
    }
}
#endif
