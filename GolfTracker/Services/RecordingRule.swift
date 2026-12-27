/// What to do with the recording of a round when the rounds on this device change.
enum RecordingRule {
    enum Action: Equatable { case none, resume, end }

    static func action(running: Bool, roundIsOpen: Bool) -> Action {
        guard roundIsOpen else { return .end }
        return running ? .none : .resume
    }
}

/// When GPS runs. A round in progress needs it with the screen off; anything
/// else needs it only while the app is on screen.
enum GPSRule {
    static func runs(inFront: Bool, roundIsOpen: Bool) -> Bool { inFront || roundIsOpen }

    /// Whether a fix this many seconds old still says where the user is.
    static func isFresh(age: Double) -> Bool { age < 120 }
}

/// When a round is ended because this device is far from the course. The other
/// device may be the one playing it (a phone left at home), so it also has to
/// have been quiet for a while everywhere.
enum LeftCourseRule {
    static let quietSeconds: Double = 20 * 60

    static func mayEnd(secondsSinceActivity: Double?) -> Bool {
        (secondsSinceActivity ?? .infinity) >= quietSeconds
    }
}

/// Backing out of adding the first hole discards the round, but only one with
/// nothing in it: the course's holes can still be on their way from the watch.
enum EmptyRoundRule {
    static func mayDiscard(roundHoles: Int, strokes: Int, courseHoles: Int) -> Bool {
        roundHoles == 0 && strokes == 0 && courseHoles == 0
    }
}
