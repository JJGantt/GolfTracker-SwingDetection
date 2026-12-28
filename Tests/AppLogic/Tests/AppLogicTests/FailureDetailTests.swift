import XCTest
@testable import AppLogic

final class FailureDetailTests: XCTestCase {
    func testAFailureIsMarkedOrNamedOne() {
        XCTAssertTrue(FailureDetail.isFailure("detectorConfig.rejected", marked: true))
        for name in ["swing.upload.raw.failed", "blob.serverCache.fetchError", "app.crashed", "x.BROKEN"] {
            XCTAssertTrue(FailureDetail.isFailure(name, marked: false), name)
        }
        for name in ["supabaseSync.write.retrying", "failed.then.recovered", "round.start"] {
            XCTAssertFalse(FailureDetail.isFailure(name, marked: false), name)
        }
    }

    /// Shapes the responder accepts (health `responder/lib/diagnostic.js`): a step it would drop is a step lost.
    func testEveryStepIsInTheShapeTheResponderTakes() throws {
        let shape = try NSRegularExpression(pattern: "^[a-z][a-z0-9]*(-[a-z0-9]+){0,4}$")
        for name in ["swing.upload.raw.failed", "supabaseSync.write.retrying", "a.b.c.d.e.f.g", "..odd..name", "round_start"] {
            let step = try XCTUnwrap(FailureDetail.step(name))
            XCTAssertEqual(shape.numberOfMatches(in: step, range: NSRange(step.startIndex..., in: step)), 1, step)
        }
        XCTAssertEqual(FailureDetail.step("rawAccel.stream.restart.failed"), "rawaccel-stream-restart-failed")
        XCTAssertNil(FailureDetail.step("800hz"))
        XCTAssertNil(FailureDetail.step(""))
    }

    func testTheFirstOfARunCarriesTheAccount() {
        let t = Date()
        XCTAssertTrue(FailureDetail.isFirst("run.failed", now: t))
        XCTAssertFalse(FailureDetail.isFirst("run.failed", now: t.addingTimeInterval(29)))
        XCTAssertTrue(FailureDetail.isFirst("other.failed", now: t.addingTimeInterval(29)))
        XCTAssertTrue(FailureDetail.isFirst("run.failed", now: t.addingTimeInterval(31)))
        XCTAssertTrue(FailureDetail.isFirst("run.failed", now: t.addingTimeInterval(-3600)), "the clock was set back")
    }
}
