import XCTest
@testable import AppLogic

final class UserIDTests: XCTestCase {
    private struct Member: Codable, Hashable { @UserID var userId: String }

    func testAServerIdEqualsTheSessionsOwn() throws {
        let session = UUID().uuidString
        let row = try JSONDecoder().decode(Member.self, from: Data(#"{"userId":"\#(session.lowercased())"}"#.utf8))
        XCTAssertEqual(row.userId, session)
        XCTAssertEqual(row, Member(userId: session))
    }

    func testItIsWrittenAsPlainText() throws {
        let data = try JSONEncoder().encode(Member(userId: "ab"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"userId":"AB"}"#)
    }
}
