import XCTest
@testable import AppLogic

/// Order, retry, refusal and survival of the watch's swing uploads.
final class UploadOutboxTests: XCTestCase {
    /// A stand-in server: answers in turn, then `.sent`, and records what it was sent.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [UploadOutcome]
        private var got: [String] = []
        private var events: [String] = []
        init(_ answers: [UploadOutcome] = []) { self.answers = answers }
        var sent: [String] { lock.withLock { got } }
        var reported: [String] { lock.withLock { events } }
        func receive(_ item: UploadItem, _ body: Data) -> UploadOutcome {
            lock.withLock {
                got.append("\(item.key)=\(String(decoding: body, as: UTF8.self))")
                return answers.isEmpty ? .sent : answers.removeFirst()
            }
        }
        func report(_ event: UploadOutbox.Event) {
            lock.withLock {
                switch event {
                case .finished(let item, .sent): events.append("\(item.key) ok")
                case .finished(let item, _): events.append("\(item.key) refused")
                case .stuck(let item, let attempts, _, _): events.append("\(item.key) stuck \(attempts)")
                case .dropped(let item, _): events.append("\(item.key) dropped")
                case .damaged(let files): events.append("damaged \(files)")
                }
            }
        }
    }

    private var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func outbox(_ server: Server, maxBytes: Int = 1000) -> UploadOutbox {
        UploadOutbox(directory: dir, maxBytes: maxBytes,
                     send: { item, body in server.receive(item, body) }, report: { server.report($0) })
    }
    private func item(_ key: String) -> UploadItem { UploadItem(action: .insert, target: "t", key: key, name: "n") }
    private func until(_ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { usleep(2000) }
        XCTAssertTrue(condition(), line: line)
    }

    func testUploadsGoInTheOrderTheyWereAdded() {
        let server = Server(), box = outbox(server)
        (1...20).forEach { box.add(item("\($0)"), body: Data("b".utf8)) }
        until { server.reported.count == 20 }
        XCTAssertEqual(server.sent, (1...20).map { "\($0)=b" })
        XCTAssertEqual(box.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testAnUploadThatDoesNotLandHoldsTheOnesBehindIt() {
        let server = Server([.retryLater(reason: "offline")]), box = outbox(server)
        box.add(item("recording"), body: Data("1".utf8))
        until { server.sent.count == 1 }
        box.add(item("row"), body: Data("2".utf8))
        usleep(50_000)
        XCTAssertEqual(server.sent, ["recording=1"])
        until { box.flush(); return box.count == 0 }
        XCTAssertEqual(server.sent, ["recording=1", "recording=1", "row=2"])
    }

    func testWhatWasWaitingAtAKillIsSentByTheNextLaunch() {
        let offline = Server([.retryLater(reason: "offline")]), first = outbox(offline)
        first.add(item("a"), body: Data("1".utf8))
        until { offline.sent.count == 1 }
        first.add(item("b"), body: Data("2".utf8))
        let server = Server(), second = outbox(server)
        XCTAssertEqual(second.count, 2)
        second.flush()
        until { second.count == 0 }
        XCTAssertEqual(server.sent, ["a=1", "b=2"])
        // A new item never reuses a number an earlier one had.
        second.add(item("c"), body: Data("3".utf8))
        until { server.sent.last == "c=3" }
    }

    func testARefusedUploadIsReportedAndTheRestGoOn() {
        let server = Server([.rejected(reason: "403")]), box = outbox(server)
        box.add(item("a"), body: Data())
        box.add(item("b"), body: Data())
        until { box.count == 0 }
        until { server.reported.count == 2 }
        XCTAssertEqual(server.reported, ["a refused", "b ok"])
    }

    func testAFullOutboxReportsWhatItCouldNotTake() {
        let server = Server([.retryLater(reason: "offline")]), box = outbox(server, maxBytes: 10)
        box.add(item("a"), body: Data(count: 8))
        box.add(item("b"), body: Data(count: 8))
        until { server.reported.contains("b dropped") }
        XCTAssertEqual(box.count, 1)
    }

    func testAnUploadFailingForLongIsReported() {
        let server = Server(Array(repeating: .retryLater(reason: "x"), count: 7)), box = outbox(server)
        box.add(item("a"), body: Data())
        until { box.flush(); return server.reported.contains("a stuck 7") }
    }

    func testAnItemHalfWrittenAtAKillIsNotOne() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("0000000004.body"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("0000000005.json"))
        let server = Server(), box = outbox(server)
        XCTAssertEqual(box.count, 0)
        XCTAssertEqual(server.reported, ["damaged 1"])
    }

    func testAnItemThatCannotBeReadYetIsKeptForTheNextLaunch() throws {
        let offline = Server([.retryLater(reason: "offline")]), first = outbox(offline)
        first.add(item("a"), body: Data("1".utf8))
        until { offline.sent.count == 1 }
        let description = dir.appendingPathComponent("0000000001.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: description)
        let locked = Server()
        XCTAssertEqual(outbox(locked).count, 0)
        XCTAssertEqual(locked.reported, ["damaged 1"])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: description)
        XCTAssertEqual(outbox(Server()).count, 1)
    }

    // MARK: What an answer means

    func testADuplicateMeansItIsAlreadyThere() {
        XCTAssertEqual(UploadRefusal.outcome(databaseCode: "23505", status: 409, reason: ""), .alreadyThere)
        XCTAssertEqual(UploadRefusal.outcome(databaseCode: nil, status: 409, reason: ""), .alreadyThere)
    }

    func testARefusalIsFinal() {
        XCTAssertEqual(UploadRefusal.outcome(databaseCode: "23503", status: 409, reason: "x"), .rejected(reason: "x"))
        XCTAssertEqual(UploadRefusal.outcome(databaseCode: nil, status: 403, reason: "x"), .rejected(reason: "x"))
    }

    func testEverythingElseIsTriedAgain() {
        for status in [nil, 401, 408, 429, 500, 503] {
            XCTAssertEqual(UploadRefusal.outcome(databaseCode: nil, status: status, reason: "x"), .retryLater(reason: "x"))
        }
    }
}
