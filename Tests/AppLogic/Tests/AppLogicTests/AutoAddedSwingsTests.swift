import XCTest
@testable import AppLogic

final class AutoAddedSwingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "AutoAddedSwingsTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    private func entry() -> AutoAddedSwings.Entry {
        .init(strokeId: UUID(), eventId: UUID(), swingType: "swing", latitude: 1, longitude: 2)
    }

    func testAPairingSurvivesARelaunch() {
        let first = entry()
        var swings = AutoAddedSwings(defaults: defaults)
        swings.add(first)
        XCTAssertEqual(AutoAddedSwings(defaults: defaults).entry(forStroke: first.strokeId), first)
    }

    func testAnUndoneStrokeIsForgottenAndTheOthersStay() {
        let first = entry(), second = entry()
        var swings = AutoAddedSwings(defaults: defaults)
        swings.add(first); swings.add(second)
        swings.remove(strokeId: second.strokeId)
        XCTAssertNil(swings.entry(forStroke: second.strokeId))
        XCTAssertEqual(AutoAddedSwings(defaults: defaults).entries, [first])
    }

    func testAManualStrokeHasNone() {
        XCTAssertNil(AutoAddedSwings(defaults: defaults).entry(forStroke: UUID()))
    }

    func testItStopsGrowing() {
        var swings = AutoAddedSwings(defaults: defaults)
        for _ in 0..<(AutoAddedSwings.kept + 5) { swings.add(entry()) }
        XCTAssertEqual(swings.entries.count, AutoAddedSwings.kept)
    }
}
