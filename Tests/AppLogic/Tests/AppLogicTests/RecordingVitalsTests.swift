import XCTest
@testable import AppLogic

/// A round the system killed can be told from one that ended, and says what the
/// app weighed.
final class RecordingVitalsTests: XCTestCase {
    private let suite = "RecordingVitalsTests"
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testAReadingSurvivesTheAppAndCarriesRealNumbers() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        RecordingVitals.save(inFront: true, in: defaults, now: start)
        RecordingVitals.save(inFront: false, in: defaults, now: start.addingTimeInterval(30))
        let left = try XCTUnwrap(RecordingVitals.load(from: defaults))
        XCTAssertEqual(left.startedAt, start)
        XCTAssertEqual(left.at, start.addingTimeInterval(30))
        XCTAssertFalse(left.inFront)
        XCTAssertGreaterThan(left.memoryMB, 1)
        XCTAssertGreaterThan(left.cpuSeconds, 0)
    }

    func testARoundThatEndedLeavesNothing() {
        RecordingVitals.save(inFront: true, in: defaults)
        RecordingVitals.clear(in: defaults)
        XCTAssertNil(RecordingVitals.load(from: defaults))
    }

    func testProcessorShareIsMeasuredBetweenReadings() {
        let t = Date(timeIntervalSince1970: 0)
        let first = RecordingVitals(at: t, startedAt: t, memoryMB: 0, memoryLeftMB: 0, cpuSeconds: 10,
                                    cpuShare: 0, inFront: true, heat: 0)
        let later = t.addingTimeInterval(30)
        XCTAssertEqual(RecordingVitals.cpuShare(seconds: 25, at: later, after: first), 0.5, accuracy: 0.001)
        XCTAssertEqual(RecordingVitals.cpuShare(seconds: 25, at: later, after: nil), 0)
        // A new launch starts counting from zero.
        XCTAssertEqual(RecordingVitals.cpuShare(seconds: 2, at: later, after: first), 0)
        XCTAssertEqual(RecordingVitals.cpuShare(seconds: 25, at: t, after: first), 0)
    }
}
