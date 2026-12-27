import Foundation

/// Which detected swing each auto-added stroke came from, so undoing the
/// stroke can say the detection was wrong. Kept across hole changes and
/// launches: an undo that found no pairing used to leave a wrong detection
/// recorded as a right one.
struct AutoAddedSwings {
    struct Entry: Codable, Equatable {
        let strokeId: UUID
        let eventId: UUID
        let swingType: String
        let latitude: Double
        let longitude: Double
    }

    private static let key = "autoAddedSwings"
    /// Several rounds' worth.
    static let kept = 300
    private let defaults: UserDefaults
    private(set) var entries: [Entry] {
        didSet { defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    mutating func add(_ entry: Entry) { entries = Array((entries + [entry]).suffix(Self.kept)) }

    func entry(forStroke id: UUID) -> Entry? { entries.last { $0.strokeId == id } }

    mutating func remove(strokeId: UUID) { entries.removeAll { $0.strokeId == strokeId } }
}
