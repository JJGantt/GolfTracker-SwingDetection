import XCTest
@testable import AppLogic

/// Which holes a round may add, and when a new swing replaces the previous stroke as a practice
/// swing.
final class StrokeRulesTests: XCTestCase {

    func testNoHoleAfterTheEighteenth() {
        XCTAssertTrue(StrokeRules.mayAddHole(after: 1))
        XCTAssertTrue(StrokeRules.mayAddHole(after: 17))
        XCTAssertFalse(StrokeRules.mayAddHole(after: 18))
        XCTAssertFalse(StrokeRules.mayAddHole(after: 19))
    }

    private func replaces(yards: Double = 2, steps: Int = 0, newPutt: Bool = false, prevPutt: Bool = false) -> Bool {
        StrokeRules.replacesPreviousAsPractice(distanceYards: yards, stepsSincePrevious: steps,
                                               radiusYards: 5, stepThreshold: 10,
                                               newIsPutt: newPutt, previousIsPutt: prevPutt)
    }

    func testRepeatedFullSwingInOnePlaceIsPractice() {
        XCTAssertTrue(replaces())
    }

    func testMovingOrWalkingKeepsBothStrokes() {
        XCTAssertFalse(replaces(yards: 6))
        XCTAssertFalse(replaces(steps: 10))
        XCTAssertTrue(replaces(yards: 5, steps: 9))
    }

    func testAPuttNeverReplaces() {
        XCTAssertFalse(replaces(newPutt: true))
    }

    func testAPuttIsNeverReplacedByTheNextFullSwing() {
        XCTAssertFalse(replaces(prevPutt: true))
        XCTAssertFalse(replaces(newPutt: true, prevPutt: true))
    }

    func testAnAddedHoleFollowsTheLastOnePlacedAnywhere() {
        XCTAssertEqual(StrokeRules.nextHoleNumber(courseHoles: [], placedRoundHoles: []), 1)
        XCTAssertEqual(StrokeRules.nextHoleNumber(courseHoles: [2, 1], placedRoundHoles: [1, 2]), 3)
        XCTAssertEqual(StrokeRules.nextHoleNumber(courseHoles: [1, 2, 4], placedRoundHoles: []), 5)
        XCTAssertEqual(StrokeRules.nextHoleNumber(courseHoles: [1], placedRoundHoles: [1, 2, 3]), 4)
    }
}
