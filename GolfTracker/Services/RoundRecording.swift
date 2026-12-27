import Foundation

/// What a device records while it plays a round: the walked path with its
/// altitudes, and the elevation readout fed by them. One place for both
/// platforms, because every way a round can end has to end it: here, on the
/// other device, or with the app killed in between.
@MainActor
final class RoundRecording {
    static let shared = RoundRecording()

    /// The round this device is recording, kept across launches. Only the
    /// device that started the round records it.
    private static let key = "recordingRound"
    private struct Mark: Codable { let roundId: UUID; let courseId: UUID }
    private var mark: Mark? {
        didSet { UserDefaults.standard.set(mark.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key) }
    }
    /// Whether this process is recording it. False right after a launch.
    private var running = false

    private init() {
        mark = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Mark.self, from: $0) }
    }

    /// `holeNumber`: the hole the round is on, nil once it is not the round
    /// being played.
    func start(roundId: UUID, courseId: UUID, holeNumber: @escaping @MainActor () -> Int?) {
        begin(Mark(roundId: roundId, courseId: courseId), resumed: false, holeNumber: holeNumber)
    }

    /// Ends the round's recording, uploads what is left of it and folds it into
    /// the course's height map. Safe for a round this device did not record.
    func end(roundId: UUID, courseId: UUID, foldIn: Bool) {
        if mark?.roundId == roundId {
            mark = nil
            running = false
            LocationManager.shared.stopPathRecording()
            ElevationReadout.shared.stop()
            HoleHeightCellCache.shared.clear()
            HistoricalFirstStrokeCache.shared.clear()
        }
        Task {
            await LocationManager.shared.drainPathUploads()
            if foldIn { await ElevationFoldIn.run(courseId: courseId, roundId: roundId) }
        }
    }

    /// Brings the recording in line with the round it belongs to. Called
    /// whenever this device's rounds change and at launch: a round ended or
    /// deleted on the other device stops here too, and one still open after
    /// the app was killed picks up again.
    func reconcile(roundIsOpen: (UUID) -> Bool, holeNumber: @escaping @MainActor (UUID) -> Int?) {
        guard let mark else { return }
        switch RecordingRule.action(running: running, roundIsOpen: roundIsOpen(mark.roundId)) {
        case .none: break
        case .end: end(roundId: mark.roundId, courseId: mark.courseId, foldIn: true)
        case .resume: begin(mark, resumed: true) { holeNumber(mark.roundId) }
        }
    }

    private func begin(_ mark: Mark, resumed: Bool, holeNumber: @escaping @MainActor () -> Int?) {
        // Signed out mid-round the id is still known, and the rows wait for the
        // session like every other write.
        guard let uid = SupabaseManager.lastUserId else {
            ClientEventLogger.log("altitude.recording.skipped.noUid", detail: ["roundId": .string(mark.roundId.uuidString)])
            return
        }
        self.mark = mark
        running = true
        LocationManager.shared.startPathRecording(roundId: mark.roundId, userId: uid, resumed: resumed,
                                                  holeNumberProvider: holeNumber)
        // The readout starts once the course's height map is in, so its first
        // sample has something to compare with.
        Task {
            await HoleHeightCellCache.shared.loadForCourse(courseId: mark.courseId)
            guard self.mark?.roundId == mark.roundId else { return }
            ElevationReadout.shared.start(courseId: mark.courseId)
            await HistoricalFirstStrokeCache.shared.loadForCourse(courseId: mark.courseId)
        }
    }
}
