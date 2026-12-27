import XCTest
@testable import AppLogic

final class RecordingRuleTests: XCTestCase {
    func testARoundBeingRecordedCarriesOn() {
        XCTAssertEqual(RecordingRule.action(running: true, roundIsOpen: true), .none)
    }
    func testAnOpenRoundResumesAfterARelaunch() {
        XCTAssertEqual(RecordingRule.action(running: false, roundIsOpen: true), .resume)
    }
    func testARoundEndedElsewhereStopsWhetherOrNotTheAppWasRunning() {
        XCTAssertEqual(RecordingRule.action(running: true, roundIsOpen: false), .end)
        XCTAssertEqual(RecordingRule.action(running: false, roundIsOpen: false), .end)
    }

    func testGPSIsOffInTheBackgroundWithNoRound() {
        XCTAssertFalse(GPSRule.runs(inFront: false, roundIsOpen: false))
    }
    func testGPSStaysOnThroughARoundWithTheScreenOff() {
        XCTAssertTrue(GPSRule.runs(inFront: false, roundIsOpen: true))
    }
    func testGPSRunsOnScreenSoARoundCanStart() {
        XCTAssertTrue(GPSRule.runs(inFront: true, roundIsOpen: false))
    }

    func testARoundWithAnythingInItIsNeverDiscarded() {
        XCTAssertTrue(EmptyRoundRule.mayDiscard(roundHoles: 0, strokes: 0, courseHoles: 0))
        XCTAssertFalse(EmptyRoundRule.mayDiscard(roundHoles: 1, strokes: 0, courseHoles: 0))
        XCTAssertFalse(EmptyRoundRule.mayDiscard(roundHoles: 0, strokes: 1, courseHoles: 0))
    }

    func testAnOldFixIsNotWhereTheUserIs() {
        XCTAssertTrue(GPSRule.isFresh(age: 5))
        XCTAssertFalse(GPSRule.isFresh(age: 3600))
    }

    func testBeingFarAwayDoesNotEndARoundStillBeingPlayed() {
        XCTAssertFalse(LeftCourseRule.mayEnd(secondsSinceActivity: 5 * 60))
        XCTAssertTrue(LeftCourseRule.mayEnd(secondsSinceActivity: 25 * 60))
        XCTAssertTrue(LeftCourseRule.mayEnd(secondsSinceActivity: nil))
    }
}
