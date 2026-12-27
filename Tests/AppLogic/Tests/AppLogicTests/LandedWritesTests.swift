import XCTest
@testable import AppLogic

final class LandedWritesTests: XCTestCase {
    private let id = UUID(), start = Date(timeIntervalSince1970: 1000)

    func testAWriteThatLandsDuringACatchUpIsNewerThanItsAnswer() {
        var writes = LandedWrites()
        writes.record(table: "strokes", id: id, at: start + 1)
        XCTAssertTrue(writes.landed(table: "strokes", id: id, since: start))
    }

    func testAnEarlierWriteAnotherRowAndAnotherTableAreNot() {
        var writes = LandedWrites()
        writes.record(table: "strokes", id: id, at: start - 1)
        XCTAssertFalse(writes.landed(table: "strokes", id: id, since: start))
        XCTAssertFalse(writes.landed(table: "strokes", id: UUID(), since: start - 5))
        XCTAssertFalse(writes.landed(table: "targets", id: id, since: start - 5))
    }

    func testOldEntriesAreForgotten() {
        var writes = LandedWrites()
        writes.record(table: "strokes", id: id, at: start)
        writes.record(table: "strokes", id: UUID(), at: start + LandedWrites.kept + 1)
        XCTAssertFalse(writes.landed(table: "strokes", id: id, since: start - 1))
    }
}
