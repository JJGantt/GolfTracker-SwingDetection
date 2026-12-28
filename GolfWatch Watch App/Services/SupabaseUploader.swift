import Foundation
import Network
import os
import StrokeSaverAlgorithms
import Supabase

/// Uploads swing detection events to Supabase for ML analysis.
/// Manages the pending-event lifecycle: each detection is held until
/// explicitly accepted/rejected or flushed by the next detection.
///
/// Detections arrive on the motion and raw-accel queues; the popup, Swing Test
/// and monitoring stop act on main. The one piece of mutable state, the pending
/// event and the test session it belongs to, sits behind `state`. Every upload
/// is written out on `work`, in the order the calls came, and handed to
/// `outbox`, which keeps it on disk until the server has it.
final class SupabaseUploader: Sendable {
    static let shared = SupabaseUploader()

    // MARK: - Configuration

    private let storageBucket = "swing-motion"
    /// A round of detections is tens of MB; past this the watch has been
    /// offline for days, and new uploads are refused and reported.
    private static let maxQueuedBytes = 200_000_000
    private let work = DispatchQueue(label: "swing-uploads", qos: .utility)
    private let outbox: UploadOutbox
    private let monitor = NWPathMonitor()

    // MARK: - Pending Event

    struct PendingEvent {
        let id: UUID
        let metadata: SwingDetectionManager.DetectionMetadata
        let motionSlice: [SwingDetectionManager.RecordedDataPoint]
        let rawAccelSlice: [SwingDetectionManager.RawAccelDataPoint]
        let clubType: String?
        var label: String       // "positive" or "false_positive"
        var confidence: String  // "high" or "low"
        var testSessionId: UUID?
        /// Per-gate value/limit/margin/passed — see PostPairingGateResult.report
        var gateReport: [String: [String: Double]]?
        /// How the watch was worn when the motion was recorded.
        let wear: WearFrame
        /// Thresholds this detection was judged under.
        let detectorConfig = DetectorConfig.snapshot
    }

    private struct State {
        var pending: PendingEvent?
        var currentTestSessionId: UUID?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Non-nil while Swing Test Mode is running. Stamped onto every event
    /// constructed for its lifetime so test detections stay filterable from
    /// round play without a parallel schema. Set by `SwingTestSession.start`,
    /// cleared on stop — reading it here rather than threading it through
    /// `fireSmartDetection` keeps the detector unaware that test mode exists.
    var currentTestSessionId: UUID? {
        get { state.withLock { $0.currentTestSessionId } }
        set { state.withLock { $0.currentTestSessionId = newValue } }
    }

    // MARK: - Init

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swing_uploads", isDirectory: true)
        outbox = UploadOutbox(directory: dir, maxBytes: Self.maxQueuedBytes,
                              send: { await Self.send($0, $1) }, report: { Self.report($0) })
        monitor.pathUpdateHandler = { [outbox] path in
            if path.status == .satisfied { outbox.flush() }
        }
        monitor.start(queue: work)
    }

    /// Try what is queued now: a session arrived or the app came to the front.
    func flush() { outbox.flush() }

    /// Whose upload this is. Signed out, it is still theirs and waits.
    private func owner(_ event: String, _ detail: [String: AnyJSON] = [:]) -> String? {
        if let id = SupabaseManager.lastUserId { return id }
        ClientEventLogger.log(event, level: .error, detail: detail)
        return nil
    }

    // MARK: - Sending

    private static func send(_ item: UploadItem, _ body: Data) async -> UploadOutcome {
        let supabase = SupabaseManager.shared
        do { try await supabase.requireSession() } catch { return .retryLater(reason: "session: \(error)") }
        // Its transport failures are this queue's to report, not `sdk.error`s.
        return await SupabaseSync.$sendingQueuedWrite.withValue(true) {
            do {
                switch item.action {
                case .file:
                    _ = try await supabase.storage.from(item.target).upload(
                        item.key, data: body,
                        options: FileOptions(contentType: "text/csv", upsert: item.overwrite))
                case .insert:
                    try await supabase.from(item.target).insert(JSONDecoder().decode(AnyJSON.self, from: body)).execute()
                case .update:
                    try await supabase.from(item.target).update(JSONDecoder().decode(AnyJSON.self, from: body))
                        .eq("id", value: item.key).execute()
                }
                return .sent
            } catch {
                let code = (error as? PostgrestError)?.code
                // It names a round or stroke that is still on its way up.
                if code == "23503", SupabaseSync.shared.hasPendingWrites { return .retryLater(reason: "\(error)") }
                return UploadRefusal.outcome(
                    databaseCode: code,
                    status: (error as? StorageError)?.statusCode.flatMap { Int($0) }
                        ?? (error as? HTTPError)?.response.statusCode,
                    reason: "\(error)")
            }
        }
    }

    private static func report(_ event: UploadOutbox.Event) {
        func detail(_ item: UploadItem, _ more: [String: AnyJSON] = [:]) -> [String: AnyJSON] {
            item.detail.mapValues { .string($0) }.merging(more) { _, new in new }
        }
        switch event {
        case let .finished(item, .sent):
            ClientEventLogger.log("\(item.name).ok", detail: detail(item))
        case let .finished(item, .alreadyThere):
            // A resend after a lost answer, or the longer late 800Hz copy
            // landing before the first one.
            ClientEventLogger.log("\(item.name).alreadyStored", detail: detail(item))
        case let .finished(item, .rejected(reason)), let .finished(item, .retryLater(reason)):
            ClientEventLogger.log("\(item.name).failed", detail: detail(item, ["error": .string(reason)]))
        case let .stuck(item, attempts, queued, reason):
            ClientEventLogger.log("swing.upload.stuck", level: .error, detail: detail(item, [
                "upload": .string(item.name), "attempts": .integer(attempts),
                "queued": .integer(queued), "error": .string(reason)
            ]))
        case let .dropped(item, reason):
            ClientEventLogger.log("swing.upload.dropped", level: .error, detail: detail(item, [
                "upload": .string(item.name), "error": .string(reason)
            ]))
        case let .damaged(files):
            ClientEventLogger.log("swing.upload.queue.damaged", level: .error, detail: ["files": .integer(files)])
        }
    }

    // MARK: - Queueing (on `work`)

    private static let rowEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var c = encoder.singleValueContainer()
            try c.encode(f.string(from: date))
        }
        return e
    }()

    private func queue(_ action: UploadItem.Action, table: String, id: String = "", row: some Encodable,
                       name: String, detail: [String: String]) {
        do {
            outbox.add(UploadItem(action: action, target: table, key: id, name: name, detail: detail),
                       body: try Self.rowEncoder.encode(row))
        } catch {
            ClientEventLogger.log("\(name).encodeFailed", detail: ["error": .string("\(error)")], cause: error)
        }
    }

    private func queueFile(_ path: String, _ csv: String, name: String, overwrite: Bool = false,
                           detail: [String: String]) {
        outbox.add(UploadItem(action: .file, target: storageBucket, key: path, overwrite: overwrite,
                              name: name, detail: detail), body: Data(csv.utf8))
    }

    private static func motionCSV(_ samples: [SwingDetectionManager.RecordedDataPoint]) -> String {
        var csv = "SensorTime,UserAccelX,UserAccelY,UserAccelZ,UserAccelMag,RotationX,RotationY,RotationZ,RotationMag,GravityX,GravityY,GravityZ,Pitch,Roll,Yaw,MagAccuracy\n"
        let f = { (v: Double) -> String in String(format: "%.4f", v) }
        for dp in samples {
            csv += "\(f(dp.sensorTime)),\(f(dp.userAccelX)),\(f(dp.userAccelY)),\(f(dp.userAccelZ)),\(f(dp.userAccelMag)),\(f(dp.rotationX)),\(f(dp.rotationY)),\(f(dp.rotationZ)),\(f(dp.rotationMag)),\(f(dp.gravityX)),\(f(dp.gravityY)),\(f(dp.gravityZ)),\(f(dp.pitch)),\(f(dp.roll)),\(f(dp.yaw)),\(dp.magAccuracy)\n"
        }
        return csv
    }

    private static func rawCSV(_ samples: [SwingDetectionManager.RawAccelDataPoint]) -> String {
        var csv = "SensorTime,RawAccelX,RawAccelY,RawAccelZ,RawAccelMag\n"
        let f = { (v: Double) -> String in String(format: "%.4f", v) }
        for dp in samples {
            csv += "\(f(dp.sensorTime)),\(f(dp.rawAccelX)),\(f(dp.rawAccelY)),\(f(dp.rawAccelZ)),\(f(dp.rawAccelMag))\n"
        }
        return csv
    }

    private func motionStoragePath(eventId: UUID, userId: String) -> String {
        "\(userId)/\(eventId.uuidString).csv"
    }

    private func rawAccelStoragePath(eventId: UUID, userId: String) -> String {
        "\(userId)/\(eventId.uuidString)_raw.csv"
    }

    // MARK: - Wear

    /// The wear the detector is normalising for, set from the watch's
    /// orientation setting when monitoring starts. Uploaded motion stays in
    /// the hardware frame, so every row carries this to say which frame that
    /// was. Read when the motion is captured, never later: the setting can
    /// change before an upload runs.
    private var recordedWear: WearFrame {
        SwingDetectionManager.shared.withDetector { $0.wear }
    }

    /// `swing_events` / `false_negative_groups` `wrist` and `crown` (migration 00059).
    private static func column(_ side: WearFrame.Side) -> String {
        side == .left ? "left" : "right"
    }

    // MARK: - Event Lifecycle

    /// Called from `fireSmartDetection` on every detection.
    /// In auto-add mode: immediately uploads as positive/low and returns the
    /// event id so the UI can mark it false_positive later via `markFalsePositive`
    /// if the user undoes the auto-added stroke.
    /// In manual mode: flushes any previous pending and holds this one as
    /// pending, awaiting an `onSwingAccepted`/`onSwingRejected` from the popup.
    @discardableResult
    func onSwingDetected(
        metadata: SwingDetectionManager.DetectionMetadata,
        motionSlice: [SwingDetectionManager.RecordedDataPoint],
        rawAccelSlice: [SwingDetectionManager.RawAccelDataPoint] = [],
        clubType: String?,
        autoAdd: Bool,
        gateReport: [String: [String: Double]]? = nil
    ) -> UUID? {
        let wear = recordedWear
        // Decide under the lock, upload outside it.
        let (toUpload, returned): ([PendingEvent], UUID?) = state.withLock { s in
            let prev = s.pending
            s.pending = nil
            if autoAdd {
                // Auto-add: no popup, no pending — upload immediately as
                // positive/low. Undo path edits the row to false_positive/high.
                // Flush any stale manual pending first (shouldn't happen but
                // defensive).
                let event = PendingEvent(
                    id: UUID(), metadata: metadata, motionSlice: motionSlice,
                    rawAccelSlice: rawAccelSlice, clubType: clubType,
                    label: "positive", confidence: "low",
                    testSessionId: s.currentTestSessionId, gateReport: gateReport,
                    wear: wear)
                return ([prev, event].compactMap { $0 }, event.id)
            }
            // Manual mode: flush previous pending (implicit — user didn't act),
            // hold this one for the popup to accept/reject.
            s.pending = PendingEvent(
                id: UUID(), metadata: metadata, motionSlice: motionSlice,
                rawAccelSlice: rawAccelSlice, clubType: clubType,
                label: "false_positive", confidence: "low",
                testSessionId: s.currentTestSessionId, gateReport: gateReport,
                    wear: wear)
            return ([prev].compactMap { $0 }, nil)
        }
        toUpload.forEach { upload(event: $0) }
        return returned
    }

    /// Called when user taps to add the stroke (manual-add mode).
    /// Flips the pending label to positive with high confidence.
    func onSwingAccepted() {
        state.withLock { s in
            s.pending?.label = "positive"
            s.pending?.confidence = "high"
        }
    }

    /// Called when user explicitly rejects the manual-add popup with X.
    /// Immediately flushes as false_positive with high confidence.
    func onSwingRejected() {
        let taken: PendingEvent? = state.withLock { s in
            defer { s.pending = nil }
            return s.pending
        }
        guard var event = taken else { return }
        event.label = "false_positive"
        event.confidence = "high"
        upload(event: event)
    }

    /// Flush whatever's pending (e.g., on round end or monitoring stop).
    func flushPending() {
        let taken: PendingEvent? = state.withLock { s in
            defer { s.pending = nil }
            return s.pending
        }
        if let event = taken { upload(event: event) }
    }

    /// Edit a previously uploaded swing_event row to label=false_positive,
    /// confidence=high. Used by the main-screen undo button when the user
    /// undoes an auto-added stroke (the row was uploaded as positive/low at
    /// detection time; undo flips it to high-confidence false_positive).
    func markFalsePositive(eventId: UUID) {
        struct UpdateRow: Encodable {
            let label: String
            let confidence: String
        }
        work.async {
            self.queue(.update, table: "swing_events", id: eventId.uuidString,
                       row: UpdateRow(label: "false_positive", confidence: "high"),
                       name: "swing.update.falsePositive", detail: ["eventId": eventId.uuidString])
        }
    }

    /// Mark a correctly-detected swing that did not become a counted stroke.
    ///
    /// Used by the practice-swing replacement path, which drops the previous
    /// auto-added stroke when the user swings twice in the same spot without
    /// walking. That used to call `markFalsePositive`, which was backwards:
    /// `label` states whether the DETECTOR was right, and on a practice swing
    /// it was — real swing motion, correctly identified. It just wasn't a shot.
    ///
    /// The distinction is not cosmetic. The replacement heuristic fires only on
    /// an unambiguous, attended, repeated swing, which makes it the strongest
    /// true-positive evidence the app generates; labeling it `false_positive`
    /// took the best positive samples available and trained against them.
    /// `label=positive/high` records the detection was right, and
    /// `not_a_stroke_reason` records why it wasn't counted.
    func markPracticeSwing(eventId: UUID) {
        struct UpdateRow: Encodable {
            let label: String
            let confidence: String
            let not_a_stroke_reason: String
        }
        work.async {
            self.queue(.update, table: "swing_events", id: eventId.uuidString,
                       row: UpdateRow(label: "positive", confidence: "high", not_a_stroke_reason: "practice"),
                       name: "swing.update.practice", detail: ["eventId": eventId.uuidString])
        }
    }

    /// Upload a rejected shape as a false-negative training sample. Called
    /// when the user manually adds a stroke and there's a recently-rejected
    /// shape in the buffer (claimed via
    /// `SwingDetectionManager.claimMostRecentRejection`). Captures the
    /// detector's view of the swing PLUS which gate(s) rejected it (in
    /// `event.metadata`), so the labeled sample tells us not just "this was
    /// a real swing the detector missed" but "this was a real swing that
    /// gate X rejected."
    /// Upload an entire group of rejected shapes captured between the
    /// previous successful stroke and a manual stroke add. NOT swing_events
    /// — these are CANDIDATES for a single missed swing; only ONE of the N
    /// rejections corresponds to the real false-negative, the rest are
    /// noise. They go to `false_negative_groups` + `false_negative_candidates`
    /// for later manual sifting.
    func uploadFalseNegativeGroup(
        rejections: [SwingDetectionManager.RejectedShape],
        roundId: UUID?,
        strokeId: UUID?,
        holeNumber: Int?,
        clubType: String?
    ) {
        guard !rejections.isEmpty else { return }
        guard let userId = owner("falseNeg.upload.bail.noAuth", ["candidateCount": .integer(rejections.count)]) else { return }
        let groupId = UUID()
        let wear = recordedWear, config = DetectorConfig.snapshot
        ClientEventLogger.log("falseNeg.upload.start", detail: [
            "groupId": .string(groupId.uuidString),
            "candidateCount": .integer(rejections.count),
            "strokeId": strokeId.map { .string($0.uuidString) } ?? .null
        ])
        work.async {
            self.queueFalseNegativeGroup(groupId: groupId, userId: userId, roundId: roundId, strokeId: strokeId,
                                         holeNumber: holeNumber, candidateCount: rejections.count, wear: wear)
            self.queueCandidates(rejections, groupId: groupId, userId: userId, clubType: clubType, config: config)
        }
    }

    private struct FalseNegativeGroupRow: Encodable {
        let id: String
        let user_id: String
        let round_id: String?
        let stroke_id: String?
        let hole_number: Int?
        let candidate_count: Int
        let capture_reason: String
        let storage_path: String?
        let test_session_id: String?
        let window_seconds: Double?
        let wrist: String
        let crown: String
    }

    private func queueFalseNegativeGroup(
        groupId: UUID, userId: String,
        roundId: UUID?, strokeId: UUID?,
        holeNumber: Int?, candidateCount: Int,
        wear: WearFrame,
        captureReason: String = "rejected_shapes",
        storagePath: String? = nil,
        testSessionId: UUID? = nil,
        windowSeconds: Double? = nil
    ) {
        let row = FalseNegativeGroupRow(
            id: groupId.uuidString,
            user_id: userId,
            round_id: roundId?.uuidString,
            stroke_id: strokeId?.uuidString,
            hole_number: holeNumber,
            candidate_count: candidateCount,
            capture_reason: captureReason,
            storage_path: storagePath,
            test_session_id: testSessionId?.uuidString,
            window_seconds: windowSeconds,
            wrist: Self.column(wear.wrist),
            crown: Self.column(wear.crown)
        )
        queue(.insert, table: "false_negative_groups", row: row, name: "falseNeg.group",
              detail: ["groupId": groupId.uuidString])
    }

    // MARK: - Lookback Capture ("Missed It")

    /// Upload a raw motion window for a swing the detector gave no sign of.
    ///
    /// `uploadFalseNegativeGroup` can only describe a miss the detector ALMOST
    /// caught, because `recordRejection` is reachable only from the
    /// post-pairing gates — setup, backswing top and follow-through peak all
    /// paired, then a contact gate killed it. A swing that fails earlier (no
    /// setup event, no valley or peak clearing prominence, pairing blocked by
    /// an intervening event) produces no rejection at all, so the manual-add
    /// path finds an empty buffer and uploads nothing. The miss that is
    /// hardest to reconstruct afterwards was the one generating no data.
    ///
    /// This is the escape hatch: dump the raw rolling buffer for the window
    /// the user just swung in. Any rejections that fall INSIDE that window ride
    /// along as candidates — the buffer is maintained regardless, so attaching
    /// them costs nothing and answers "which gate killed it" alongside the raw
    /// "what did my arm actually do". A candidate count of zero is not a failed
    /// capture; it is the finding, and it means nothing paired.
    func uploadLookbackCapture(
        motionSlice: [SwingDetectionManager.RecordedDataPoint],
        rawAccelSlice: [SwingDetectionManager.RawAccelDataPoint],
        rejections: [SwingDetectionManager.RejectedShape],
        windowSeconds: Double,
        roundId: UUID?,
        holeNumber: Int?,
        clubType: String?,
        testSessionId: UUID?,
        groupId: UUID = UUID()
    ) {
        guard !motionSlice.isEmpty else {
            ClientEventLogger.log("lookback.upload.bail.noMotion")
            return
        }
        guard let userId = owner("lookback.upload.bail.noAuth", ["sampleCount": .integer(motionSlice.count)]) else { return }
        let storagePath = "\(userId)/lookback/\(groupId.uuidString)/window.csv"
        let wear = recordedWear, config = DetectorConfig.snapshot
        ClientEventLogger.log("lookback.upload.start", detail: [
            "groupId": .string(groupId.uuidString),
            "sampleCount": .integer(motionSlice.count),
            "rawAccelCount": .integer(rawAccelSlice.count),
            "candidateCount": .integer(rejections.count),
            "windowSeconds": .double(windowSeconds)
        ])
        work.async {
            self.queueFalseNegativeGroup(groupId: groupId, userId: userId, roundId: roundId, strokeId: nil,
                                         holeNumber: holeNumber, candidateCount: rejections.count,
                                         wear: wear, captureReason: "lookback", storagePath: storagePath,
                                         testSessionId: testSessionId, windowSeconds: windowSeconds)
            let ids = ["groupId": groupId.uuidString]
            self.queueFile(storagePath, Self.motionCSV(motionSlice), name: "lookback.csv", detail: ids)
            if !rawAccelSlice.isEmpty {
                self.queueFile("\(userId)/lookback/\(groupId.uuidString)/window_raw.csv", Self.rawCSV(rawAccelSlice),
                               name: "lookback.rawCsv", detail: ids)
            }
            // Rejections inside the window, as ordinary candidates — same
            // schema and same downstream tooling as a manual-add group.
            self.queueCandidates(rejections, groupId: groupId, userId: userId, clubType: clubType, config: config)
        }
    }

    // MARK: - Test Notes

    private struct TestNoteRow: Encodable {
        let id: String
        let user_id: String
        let test_session_id: String?
        let text: String
    }
    private struct TestNoteLinkRow: Encodable {
        let note_id: String
        let event_kind: String
        let event_id: String
        let user_id: String
    }

    /// Insert a session note. Session-scoped and persistent: every event saved
    /// while it is active is linked to it via `linkNote`. Kept off the swing
    /// tables because round swings never carry one.
    func createTestNote(id: UUID, sessionId: UUID?, text: String) {
        guard let userId = owner("swingTest.note.bail.noAuth") else { return }
        let row = TestNoteRow(id: id.uuidString, user_id: userId, test_session_id: sessionId?.uuidString, text: text)
        work.async {
            self.queue(.insert, table: "swing_test_notes", row: row, name: "swingTest.note",
                       detail: ["noteId": id.uuidString])
        }
    }

    /// Link an event to the active note. `kind` is "swing_event" (a detection —
    /// a later false-positive mark flips the same row) or "miss" (a lookback
    /// group).
    func linkNote(noteId: UUID, kind: String, eventId: UUID) {
        guard let userId = owner("swingTest.note.bail.noAuth") else { return }
        let row = TestNoteLinkRow(note_id: noteId.uuidString, event_kind: kind, event_id: eventId.uuidString, user_id: userId)
        work.async {
            self.queue(.insert, table: "swing_test_note_events", row: row, name: "swingTest.note.link",
                       detail: ["kind": kind, "eventId": eventId.uuidString])
        }
    }

    // MARK: - Test Sessions

    private struct TestSessionRow: Encodable {
        let id: String
        let user_id: String
        let detection_mode: String
    }

    private struct TestSessionEndRow: Encodable {
        let ended_at: String
        let detected_count: Int
        let false_positive_count: Int
        let lookback_count: Int
    }

    func createTestSession(id: UUID) {
        guard let userId = owner("swingTest.session.bail.noAuth") else { return }
        let row = TestSessionRow(id: id.uuidString, user_id: userId, detection_mode: "unifDetect")
        work.async {
            self.queue(.insert, table: "swing_test_sessions", row: row, name: "swingTest.session",
                       detail: ["sessionId": id.uuidString])
        }
    }

    /// Close the session and store the counters the watch actually displayed,
    /// so a session can be checked against its rows without assuming every
    /// upload landed.
    func endTestSession(id: UUID, detected: Int, falsePositives: Int, lookbacks: Int) {
        let row = TestSessionEndRow(ended_at: ISO8601DateFormatter().string(from: Date()), detected_count: detected,
                                    false_positive_count: falsePositives, lookback_count: lookbacks)
        work.async {
            self.queue(.update, table: "swing_test_sessions", id: id.uuidString, row: row, name: "swingTest.session.end",
                       detail: ["sessionId": id.uuidString])
        }
    }

    private struct FalseNegativeCandidateRow: Encodable {
        let id: String
        let group_id: String
        let user_id: String
        let position_in_group: Int
        let rejected_at: Date
        let stage: String
        let gate_fails: String
        let classification: String?
        let swing_type: String?
        let fs_peak_rot_mag: Double?
        let bs_peak_rot_mag: Double?
        let fs_bs_ratio: Double?
        let contact_tv: Double?
        let contact_n: Int?
        let extrema_spread: Double?
        let baseline_tv: Double?
        let setup_duration: Double?
        let bs_to_fs_gap: Double?
        let club_type: String?
        let detection_mode: String?
        let storage_path: String?
        let detector_config: [String: Double]?
    }

    /// Each candidate's row, then its motion.
    private func queueCandidates(_ rejections: [SwingDetectionManager.RejectedShape], groupId: UUID, userId: String,
                                 clubType: String?, config: [String: Double]) {
        for (position, rejected) in rejections.enumerated() {
            let path = "\(userId)/false_negatives/\(groupId.uuidString)/\(position).csv"
            let ids = ["groupId": groupId.uuidString, "position": "\(position)"]
            queue(.insert, table: "false_negative_candidates",
                  row: candidateRow(groupId: groupId, userId: userId, position: position, rejected: rejected,
                                    clubType: clubType, storagePath: path, config: config),
                  name: "falseNeg.candidate", detail: ids)
            if !rejected.motionSlice.isEmpty {
                queueFile(path, Self.motionCSV(rejected.motionSlice), name: "falseNeg.csv", detail: ids)
            }
        }
    }

    private func candidateRow(
        groupId: UUID, userId: String, position: Int,
        rejected: SwingDetectionManager.RejectedShape, clubType: String?,
        storagePath: String, config: [String: Double]
    ) -> FalseNegativeCandidateRow {
        let shape = rejected.shape
        let gate = rejected.gate
        let bsRotMag = sqrt(
            shape.bsPeakRotX * shape.bsPeakRotX +
            shape.bsPeakRotY * shape.bsPeakRotY +
            shape.bsPeakRotZ * shape.bsPeakRotZ
        )
        let fsBsRatio = bsRotMag > 0.0001 ? shape.fsPeakRotMag / bsRotMag : nil
        return FalseNegativeCandidateRow(
            id: UUID().uuidString,
            group_id: groupId.uuidString,
            user_id: userId,
            position_in_group: position,
            rejected_at: rejected.rejectedAt,
            stage: rejected.stage,
            gate_fails: gate.fails.joined(separator: ","),
            classification: shape.classification.rawValue,
            swing_type: shape.classification.rawValue,
            fs_peak_rot_mag: shape.fsPeakRotMag,
            bs_peak_rot_mag: bsRotMag,
            fs_bs_ratio: fsBsRatio,
            contact_tv: gate.contactTV,
            contact_n: gate.contactN,
            extrema_spread: gate.extremaSpread,
            baseline_tv: gate.baselineTV,
            setup_duration: shape.setupEndT - shape.setupStartT,
            bs_to_fs_gap: shape.fsPeakT - shape.bsTopT,
            club_type: clubType,
            detection_mode: "unifDetect",
            storage_path: storagePath,
            detector_config: config
        )
    }

    // MARK: - Upload

    /// The recording, then the row that names it, then the 800Hz slice.
    private func upload(event: PendingEvent) {
        let ids = ["eventId": event.id.uuidString]
        guard let userId = owner("swing.upload.bail.noAuth", ids.mapValues { .string($0) }) else { return }
        ClientEventLogger.log("swing.upload.start", detail: [
            "eventId": .string(event.id.uuidString),
            "label": .string(event.label),
            "confidence": .string(event.confidence),
            "motionSampleCount": .integer(event.motionSlice.count),
            "rawAccelSampleCount": .integer(event.rawAccelSlice.count)
        ])
        work.async {
            let storagePath = event.motionSlice.isEmpty ? nil : self.motionStoragePath(eventId: event.id, userId: userId)
            if let storagePath {
                self.queueFile(storagePath, Self.motionCSV(event.motionSlice), name: "swing.upload.motion",
                               detail: ids.merging(["sampleCount": "\(event.motionSlice.count)"]) { $1 })
            } else {
                ClientEventLogger.log("swing.upload.bail.noMotion", detail: ids.mapValues { .string($0) })
            }
            self.queue(.insert, table: "swing_events", row: self.swingEventRow(event, storagePath: storagePath),
                       name: "swing.upload.metadata", detail: ids.merging(["label": event.label]) { $1 })
            if !event.rawAccelSlice.isEmpty {
                self.queueFile(self.rawAccelStoragePath(eventId: event.id, userId: userId), Self.rawCSV(event.rawAccelSlice),
                               name: "swing.upload.raw",
                               detail: ids.merging(["sampleCount": "\(event.rawAccelSlice.count)"]) { $1 })
            }
        }
    }

    /// SDK SwingEvent payload — intentionally a separate Codable shape so we
    /// don't accidentally couple it to anything else.
    private struct SwingEventRow: Encodable {
        let id: String
        let classification: String
        let swing_type: String
        let label: String?
        let confidence: String?
        let fs_peak_rot_mag: Double?
        let bs_peak_rot_mag: Double?
        let fs_bs_ratio: Double?
        let peak_acceleration: Double?
        let contact_tv: Double?
        let contact_n: Int?
        let extrema_spread: Double?
        let baseline_tv: Double?
        let setup_duration: Double?
        let bs_to_fs_gap: Double
        let club_type: String?
        let detection_mode: String
        let storage_path: String?
        let test_session_id: String?
        /// Thresholds this detection was judged under — see DetectorConfig.
        let detector_config: [String: Double]?
        /// Per-gate verdict with limit and margin, on passes as well as fails.
        let gate_report: [String: [String: Double]]?
        let wrist: String
        let crown: String
    }

    private func swingEventRow(_ event: PendingEvent, storagePath: String?) -> SwingEventRow {
        let meta = event.metadata
        let rowLabel = storagePath != nil ? event.label : nil
        let rowConfidence = storagePath != nil ? event.confidence : nil
        return SwingEventRow(
            id: event.id.uuidString,
            // The detector's own verdict, not the club. These both carried
            // `clubType` since the table was created, so no row on file records
            // whether a detection was classified putt or swing — the one field
            // that says what the detector thought it saw.
            classification: meta.classification.rawValue,
            swing_type: meta.swingType.rawValue,
            label: rowLabel,
            confidence: rowConfidence,
            fs_peak_rot_mag: meta.fsPeakRotMag,
            bs_peak_rot_mag: meta.bsRotMag,
            fs_bs_ratio: meta.fsBsRatio,
            peak_acceleration: meta.peakAcceleration,
            contact_tv: meta.contactTV,
            contact_n: meta.contactN,
            extrema_spread: meta.extremaSpread,
            baseline_tv: meta.baselineTV,
            setup_duration: meta.setupDuration,
            bs_to_fs_gap: meta.fsPeakT - meta.bsTopT,
            club_type: event.clubType,
            detection_mode: "unifDetect",
            storage_path: storagePath,
            test_session_id: event.testSessionId?.uuidString,
            detector_config: event.detectorConfig,
            gate_report: event.gateReport,
            wrist: Self.column(event.wear.wrist),
            crown: Self.column(event.wear.crown)
        )
    }

    /// Upload (or replace) an event's 800Hz CSV after the fact.
    ///
    /// `CMBatchedSensorManager` delivers in ~0.5s batches, and `fireSmartDetection`
    /// snapshots the raw ring the instant a shape is confirmed — roughly
    /// `fsPeak + 0.3s`. The batch carrying the impact has usually not arrived
    /// yet, so the slice that goes up stops 0.1-2.5s BEFORE the forward-swing
    /// peak: measured on nine detections, seven ended before impact. The stored
    /// copy was therefore missing the one part of the stroke the contact gate
    /// exists to measure, which reads downstream as a putt with no contact
    /// signal rather than as a truncated recording.
    ///
    /// Re-slicing once the batches have landed fixes the stored copy without
    /// touching detection, which keeps its own timing. `upsert: true` because
    /// the first (short) upload may already occupy the path.
    func uploadRawAccelLate(eventId: UUID, slice: [SwingDetectionManager.RawAccelDataPoint]) {
        guard !slice.isEmpty else { return }
        guard let userId = owner("swing.upload.bail.noAuth", ["eventId": .string(eventId.uuidString)]) else { return }
        work.async {
            self.queueFile(self.rawAccelStoragePath(eventId: eventId, userId: userId), Self.rawCSV(slice),
                           name: "swing.upload.rawLate", overwrite: true,
                           detail: ["eventId": eventId.uuidString, "sampleCount": "\(slice.count)"])
        }
    }
}
