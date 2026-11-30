import XCTest
@testable import AppLogic

/// How a write that did not land is paced and which failures end it.
final class WriteRetryTests: XCTestCase {

    func testBackoffStartsAtFiveSecondsDoublesAndStopsAtFiveMinutes() {
        var delay: TimeInterval = 0
        var waits: [TimeInterval] = []
        for _ in 0..<9 {
            delay = WriteRetry.nextDelay(after: delay)
            waits.append(delay)
        }
        XCTAssertEqual(waits, [5, 10, 20, 40, 80, 160, 300, 300, 300])
    }

    func testMalformedRequestsAndRefusedDataArePermanent() {
        for code in ["PGRST100", "PGRST204", "22P02", "23505", "42501", "42703"] {
            XCTAssertTrue(WriteRetry.isPermanent(code), code)
        }
    }

    func testAuthErrorsAndUncodedErrorsAreRetried() {
        for code in ["PGRST301", "PGRST303", "57014", "08006"] {
            XCTAssertFalse(WriteRetry.isPermanent(code), code)
        }
        XCTAssertFalse(WriteRetry.isPermanent(nil))
    }

    func testA4xxIsRefusedExceptTokenTimeoutAndRateLimit() {
        for status in [400, 403, 404, 409, 413, 422] {
            XCTAssertTrue(WriteRetry.isRefused(status: status), "\(status)")
        }
        for status in [401, 408, 429, 500, 502, 503, 520, 200] {
            XCTAssertFalse(WriteRetry.isRefused(status: status), "\(status)")
        }
    }

    func testAStuckWriteIsReportedAtTheCapThenEachTimeTheAttemptsDouble() {
        XCTAssertEqual(WriteRetry.firstAttemptAtCap, 7)
        let reported = (1...120).filter(WriteRetry.reportsStuck(attempt:))
        XCTAssertEqual(reported, [7, 14, 28, 56, 112])
    }
}
