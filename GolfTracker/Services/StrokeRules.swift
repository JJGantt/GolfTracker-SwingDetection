import Foundation

/// Rules about strokes and holes that both devices apply, as plain functions of plain values so
/// `Tests/AppLogic` can run them (compiled into both targets).
enum StrokeRules {

    /// The highest hole number a round can reach. A course whose holes are hand-placed has no
    /// scorecard to say which hole is last, so without this limit walking off the 18th green added
    /// a hole 19 (and the next motion became its stroke).
    static let maxHoleNumber = 18

    /// Whether a hole after `holeNumber` may be added.
    static func mayAddHole(after holeNumber: Int) -> Bool {
        holeNumber < maxHoleNumber
    }

    /// The number a hole added now gets: after the last hole placed on the course or in the round
    /// being played, whichever is further on (one device's hole can be ahead of the other's course).
    static func nextHoleNumber(courseHoles: [Int], placedRoundHoles: [Int]) -> Int {
        ((courseHoles + placedRoundHoles).max() ?? 0) + 1
    }

    /// Whether a new auto-added swing replaces the previous auto-added stroke as a practice swing.
    ///
    /// Both must hold: the player has not moved (within `radiusYards`, fewer than `stepThreshold`
    /// steps since the previous detection). Neither stroke may be a putt: a putt is never the
    /// swing that replaces, and it is never the stroke that gets replaced either. A short motion
    /// the detector classed as a putt before a full swing (a waggle on the tee, or a chip) stays a
    /// stroke, and the stroke audit decides whether it was one (`docs/STROKE_AUDIT_PIPELINE.md`).
    static func replacesPreviousAsPractice(distanceYards: Double,
                                           stepsSincePrevious: Int,
                                           radiusYards: Double,
                                           stepThreshold: Int,
                                           newIsPutt: Bool,
                                           previousIsPutt: Bool) -> Bool {
        guard !newIsPutt, !previousIsPutt else { return false }
        return distanceYards <= radiusYards && stepsSincePrevious < stepThreshold
    }
}
