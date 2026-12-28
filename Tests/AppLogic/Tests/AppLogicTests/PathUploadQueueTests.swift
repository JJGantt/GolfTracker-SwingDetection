import XCTest
@testable import AppLogic

/// What the path queue keeps through kills, broken files and refusals.
final class PathUploadQueueTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("queue.jsonl") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func row(_ id: String, round: String = "R1") -> PathUploadRow {
        PathUploadRow(id: id, round_id: round, user_id: "U", hole_number: 1, lat: 30.1, lon: -81.2,
                      rel_alt_meters: 1.5, sample_count: 3, h_acc: nil, recorded_at: "2026-01-01T00:00:00.000Z")
    }

    func testRowsSurviveAKillWhileTheirUploadIsInFlight() {
        let queue = PathUploadQueue(url: file)
        ["a", "b", "c"].forEach { queue.append(row($0)) }
        XCTAssertEqual(queue.next(2).map(\.id), ["a", "b"])
        // Killed here: nothing confirmed.
        XCTAssertEqual(PathUploadQueue(url: file).rows, [row("a"), row("b"), row("c")])
    }

    func testOnlyConfirmedRowsLeave() {
        let queue = PathUploadQueue(url: file)
        ["a", "b", "c"].forEach { queue.append(row($0)) }
        queue.remove(["a", "b"])
        queue.append(row("d"))
        XCTAssertEqual(PathUploadQueue(url: file).rows.map(\.id), ["c", "d"])
    }

    func testAHalfWrittenLastRowCostsOnlyItself() throws {
        let queue = PathUploadQueue(url: file)
        queue.append(row("a"))
        var data = try Data(contentsOf: file)
        data.append(Data("{\"id\":\"b\",\"rou".utf8))
        try data.write(to: file)
        let reopened = PathUploadQueue(url: file)
        XCTAssertNotNil(reopened.loadFailure)
        reopened.append(row("c"))
        let again = PathUploadQueue(url: file)
        XCTAssertEqual(again.rows.map(\.id), ["a", "c"])
        XCTAssertNil(again.loadFailure)
    }

    func testAFileThatCannotBeReadIsSetAsideNotWrittenOver() throws {
        PathUploadQueue(url: file).append(row("a"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let queue = PathUploadQueue(url: file)
        XCTAssertNotNil(queue.loadFailure)
        queue.append(row("b"))
        XCTAssertEqual(PathUploadQueue(url: file).rows, [row("b")])
        let aside = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.contains("unreadable") })
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
        XCTAssertEqual(PathUploadQueue(url: aside).rows, [row("a")])
    }

    func testTheOlderFileIsTakenOverOnce() throws {
        let legacy = dir.appendingPathComponent("old.json")
        // As older builds wrote it: an array, with the ids and nulls of the time.
        try Data("""
        [{"id":"a","round_id":"R1","user_id":"U","hole_number":1,"lat":30.1,"lon":-81.2,"rel_alt_meters":1.5,
          "sample_count":3,"h_acc":null,"recorded_at":"2026-01-01T00:00:00.000Z"}]
        """.utf8).write(to: legacy)
        XCTAssertEqual(PathUploadQueue(url: file, legacyURL: legacy).rows, [row("a")])
        XCTAssertEqual(PathUploadQueue(url: file, legacyURL: legacy).rows, [row("a")])
    }

    func testABatchIsOneRoundsRowsAndAFailingRoundStepsAside() {
        let queue = PathUploadQueue(url: file)
        [row("a"), row("b"), row("c", round: "R2")].forEach(queue.append)
        XCTAssertEqual(queue.next(10).map(\.id), ["a", "b"])
        queue.moveToBack(roundId: "R1")
        XCTAssertEqual(queue.next(10).map(\.id), ["c"])
        XCTAssertTrue(queue.holds(roundId: "r1"))
        queue.remove(["a", "b"])
        XCTAssertFalse(queue.holds(roundId: "R1"))
    }

    func testEveryRowCarriesTheSameKeys() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row("a"))) as? [String: Any]
        XCTAssertTrue(object?["h_acc"] is NSNull)
    }
}
