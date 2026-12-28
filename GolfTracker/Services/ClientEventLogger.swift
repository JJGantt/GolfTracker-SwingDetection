import Foundation
import Network
import Supabase
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// The app's account of itself: rows in the `client_events` table in
/// Supabase. Call sites never wait on it — `log` hands the row to an outbox
/// and returns.
///
/// **Failures reach the ops responder.** A row marked `.error`, or whose event
/// name ends in `failed` / `error` / `crashed` / `broken`, is forwarded by a
/// database trigger the moment it lands (migration 00060,
/// docs/FAILURE_REPORTING.md). So a failure is reported by writing it here
/// with `level: .error` or a name that says so; a `dprint` alone is gone in a
/// release build.
///
/// **Held until Supabase has it.** A failure is most often the network failing,
/// which is exactly when a fire-and-forget insert is lost with it, so rows wait
/// in `ClientEventOutbox` and are resent (see there).
enum ClientEventLogger {
    /// What a call site costs. The two tiers exist because the volumes differ
    /// by more than two orders of magnitude, measured on the 2026-05-08 round —
    /// the only day the logger ran through a full round:
    ///
    /// | tier | rows per round | examples |
    /// |---|---|---|
    /// | `.lifecycle` | ~2,800 | round start/end, elevation cache, uploads, errors |
    /// | `.diagnostic` | ~112,000 | `unif.bsTop` 51k, `unif.fsPeak` 42k, ticks |
    ///
    /// `.diagnostic` sits in the 100 Hz detector loop and on periodic timers, so
    /// it is an investigation tool and cannot be on by default — 112k
    /// inserts across a round is a battery and egress problem.
    /// `.lifecycle` is roughly 23 rows a minute and is the tier that answers
    /// "what did the app actually do on that round", which is exactly what was
    /// missing when the 08-21 elevation failure had to be reconstructed from
    /// raw altitude rows instead of read off `elevation.field.loaded`.
    ///
    /// `.error` records like `.lifecycle` and marks the row `level = 'error'`,
    /// which is what sends it to the ops responder. Use it for every way
    /// something did not happen whose event name does not already end in
    /// `failed` / `error`.
    enum Level {
        case lifecycle
        case diagnostic
        case error
    }

    /// Runtime toggle backed by UserDefaults, governing `.diagnostic` only.
    /// Default OFF — turn on via the iOS Settings → Developer section
    /// (long-press the Settings title to reveal). Toggling on iPhone syncs to
    /// the watch via WatchConnectivity. Off-mode is cheap: a UserDefaults read
    /// + guard return; no Task spawn, no detail-dict evaluation.
    ///
    /// `.lifecycle` and `.error` ignore this and always record.
    static let userDefaultsKey = "clientEventLoggerEnabled"

    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: userDefaultsKey)
    }

    /// Set the toggle locally and persist it to UserDefaults. iOS callers
    /// also forward to the watch via WatchConnectivity (handled at the
    /// settings UI layer, not here).
    static func setEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: userDefaultsKey)
    }

    /// Single device label set at compile time per target so we don't have
    /// to think about it at every call site.
    fileprivate static var deviceLabel: String {
        #if os(watchOS)
        return "watch"
        #else
        return "phone"
        #endif
    }

    fileprivate static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

    /// Battery level at a hole transition. One row per hole change gives
    /// per-hole burn rate over a round — the data for deciding GPS
    /// fidelity policy empirically instead of by estimate.
    @MainActor
    static func logBattery(hole: Int) {
        #if os(watchOS)
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        #else
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        #endif
        // Bypasses the logger toggle: one row per hole change is negligible
        // volume, and the 2026-07-05 dead-watch round had zero battery data
        // to audit because the toggle had been off since May. Burn-rate
        // telemetry needs to exist even when diagnostics are off.
        log("battery.holeChange", detail: [
            "hole": .integer(hole),
            "level": .double(Double(level))
        ], force: true)
    }

    /// Log an event with optional small JSON-encodable detail dict. Don't
    /// pass huge payloads — every row goes over the network.
    ///
    /// Defaults to `.lifecycle`, which always records. Pass
    /// `level: .diagnostic` from anything on the 100 Hz detector path or on a
    /// periodic timer; those stay behind the toggle. Pass `level: .error` for
    /// a failure. `force` is retained for callers that must record regardless
    /// of any future gating decision (battery burn rate).
    /// A failure row also carries what the app knew (`CrashReport`: the errors
    /// under `cause`, this file and line, the last steps, the device), so pass
    /// the caught error as `cause`. Every row that is not `.diagnostic` is
    /// itself one of those steps.
    /// `level` precedes `detail` so a call site can name either, both, or
    /// neither — Swift only requires declaration order be preserved, and every
    /// existing `log("x", detail: …)` call stays valid untouched.
    static func log(_ event: String,
                    level: Level = .lifecycle,
                    detail: [String: AnyJSON]? = nil,
                    cause: Error? = nil,
                    diagnostic: CrashReport? = nil,
                    force: Bool = false,
                    file: String = #fileID,
                    line: Int = #line) {
        guard level != .diagnostic || enabled || force else { return }
        var detail = detail
        let ended = diagnostic != nil || event.hasPrefix("app.ended")
        if let account = diagnostic ?? (!ended && FailureDetail.isFailure(event, marked: level == .error) && FailureDetail.isFirst(event)
            ? .failure(cause, file: file, line: line) : nil), let json = json(account) {
            detail = (detail ?? [:]).merging(["diagnostic": json]) { a, _ in a }
        }
        if level != .diagnostic, let step = FailureDetail.step(event) { Trail.shared.add(step, nil) }
        let row = ClientEventOutbox.row(event, detail: detail.map { AnyJSON.object($0) },
                                        level: level == .error ? "error" : nil)
        Task.detached(priority: .background) { await ClientEventOutbox.shared.add(row) }
    }

    private static func json(_ r: CrashReport) -> AnyJSON? {
        (try? JSONEncoder().encode(r)).flatMap { try? JSONDecoder().decode(AnyJSON.self, from: $0) }
    }

    /// `error` as a short string for a row's detail.
    static func describe(_ error: Error) -> AnyJSON {
        .string(String(String(describing: error).prefix(300)))
    }

    /// Send what is held. Called when the app comes to the front.
    static func flush() {
        Task.detached(priority: .background) { await ClientEventOutbox.shared.flush() }
    }
}

/// The rows not yet in `client_events`.
///
/// One batch in flight at a time; a batch leaves the outbox only once Supabase
/// has accepted it. Each row carries its own id and is sent with
/// ignore-duplicates, so a batch resent after its answer was lost is not
/// stored, or reported, twice.
///
/// - **Retried**: a failed send backs off (`WriteRetry`: 5 s doubling to
///   5 min) and tries again at that time, when the network comes back (`NWPathMonitor`), and
///   when the app comes to the front.
/// - **Kept across launches**: while anything is waiting the outbox is
///   written to disk (a few seconds after it changes), and read back at launch.
/// - **Rows wait for a session**: without a signed-in user nothing is sent
///   (the table takes only the user's own rows), and rows are stamped with the
///   user when they go.
/// - **Its own failures are rows too.** A batch the server refuses outright
///   (`WriteRetry.isPermanent`, or a 4xx `WriteRetry.isRefused`) is dropped and `clientEvents.write.rejected`
///   is logged in its place; rows dropped because the outbox was full are
///   counted into `clientEvents.outbox.dropped`; an outbox that cannot be saved
///   logs `clientEvents.outbox.saveFailed`. All are errors, so they reach the
///   responder.
actor ClientEventOutbox {
    static let shared = ClientEventOutbox()

    struct Row: Codable, Sendable {
        let id: String
        let device: String
        let event: String
        let detail: AnyJSON?
        let occurred_at: String
        let level: String?
        let build: String?
    }

    private struct Wire: Encodable {
        let id: String
        let user_id: String
        let device: String
        let event: String
        let detail: AnyJSON?
        let occurred_at: String
        let level: String?
        let build: String?
    }

    private struct Saved: Codable {
        var rows: [Row]
        var dropped: Int
    }

    // Formatting from several threads is safe; the formatter is never mutated after this.
    nonisolated(unsafe) private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func row(_ event: String, detail: AnyJSON?, level: String?) -> Row {
        Row(id: UUID().uuidString.lowercased(), device: ClientEventLogger.deviceLabel, event: event,
            detail: detail, occurred_at: stamp.string(from: Date()), level: level, build: ClientEventLogger.build)
    }

    private static let cap = 2000
    private static let batchMax = 500

    private var rows: [Row]
    private var dropped: Int
    private var sending = false
    private var backoff: TimeInterval = 0
    private var nextAttempt = Date.distantPast
    private var retryTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var saveFailureLogged = false
    private let monitor = NWPathMonitor()

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("client_events_outbox.json")
    }

    private init() {
        let saved = (try? Data(contentsOf: Self.fileURL)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        rows = saved?.rows ?? []
        dropped = saved?.dropped ?? 0
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { await ClientEventOutbox.shared.flush() }
        }
        monitor.start(queue: DispatchQueue(label: "ClientEventOutbox.path"))
    }

    func add(_ row: Row) {
        rows.append(row)
        if rows.count > Self.cap {
            dropped += rows.count - Self.cap
            rows.removeFirst(rows.count - Self.cap)
        }
        if backoff > 0 { saveSoon() }
        send()
    }

    /// Try now, whatever the backoff says.
    func flush() {
        nextAttempt = .distantPast
        send()
    }

    private func send() {
        guard !sending, Date() >= nextAttempt else { return }
        if dropped > 0 {
            rows.append(Self.row("clientEvents.outbox.dropped", detail: .object(["count": .integer(dropped)]), level: "error"))
            dropped = 0
        }
        guard !rows.isEmpty, let uid = Self.currentUserId() else { return }
        let batch = Array(rows.prefix(Self.batchMax))
        sending = true
        Task { await self.deliver(batch, uid: uid) }
    }

    private func deliver(_ batch: [Row], uid: String) async {
        let wire = batch.map { Wire(id: $0.id, user_id: uid, device: $0.device, event: $0.event, detail: $0.detail,
                                    occurred_at: $0.occurred_at, level: $0.level, build: $0.build) }
        do {
            try await SupabaseManager.shared.requireSession()
            try await SupabaseManager.shared.from("client_events")
                .upsert(wire, onConflict: "id", returning: .minimal, ignoreDuplicates: true)
                .execute()
            settled(batch)
            backoff = 0
            nextAttempt = .distantPast
        } catch let error as PostgrestError where WriteRetry.isPermanent(error.code) {
            rejected(batch, code: error.code ?? "", error: error.message)
        } catch let error as HTTPError where WriteRetry.isRefused(status: error.response.statusCode) {
            rejected(batch, code: "HTTP \(error.response.statusCode)",
                     error: String(decoding: error.data.prefix(300), as: UTF8.self))
        } catch {
            backoff = WriteRetry.nextDelay(after: backoff)
            nextAttempt = Date().addingTimeInterval(backoff)
            scheduleRetry(after: backoff)
        }
        sending = false
        saveSoon()
        send()
    }

    private func rejected(_ batch: [Row], code: String, error: String) {
        settled(batch)
        // Never for a batch of nothing but these: that would refuse itself forever.
        guard batch.contains(where: { $0.event != "clientEvents.write.rejected" }) else { return }
        rows.append(Self.row("clientEvents.write.rejected", detail: .object([
            "rows": .integer(batch.count),
            "code": .string(code),
            "error": .string(String(error.prefix(300))),
            "events": .string(Set(batch.map(\.event)).sorted().prefix(10).joined(separator: ","))
        ]), level: "error"))
    }

    private func settled(_ batch: [Row]) {
        let sent = Set(batch.map(\.id))
        rows.removeAll { sent.contains($0.id) }
    }

    /// A clock arrival, not a poll: the one moment the backoff ends.
    private func scheduleRetry(after delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self.send()
        }
    }

    /// The outbox on disk, written a moment after it changes rather than on
    /// every row (the diagnostic tier runs at detector rate).
    private func saveSoon() {
        guard saveTask == nil else { return }
        saveTask = Task {
            try? await Task.sleep(for: .seconds(3))
            self.save()
        }
    }

    private func save() {
        saveTask = nil
        if rows.isEmpty && dropped == 0 {
            try? FileManager.default.removeItem(at: Self.fileURL)
            return
        }
        do {
            try JSONEncoder().encode(Saved(rows: rows, dropped: dropped)).write(to: Self.fileURL, options: .atomic)
        } catch {
            // Once a launch: the row itself makes the outbox change, which saves again.
            guard !saveFailureLogged else { return }
            saveFailureLogged = true
            rows.append(Self.row("clientEvents.outbox.saveFailed",
                                 detail: .object(["error": ClientEventLogger.describe(error)]), level: "error"))
            send()
        }
    }

    private static func currentUserId() -> String? {
        #if os(watchOS)
        return WatchAuthSession.shared.currentUserId
        #else
        return AuthManager.shared.currentUserId
        #endif
    }
}
