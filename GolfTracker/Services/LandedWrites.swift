import Foundation

/// When this device's writes to each row last reached the server.
///
/// A catch-up reads the server and applies the answer some time later. A write
/// that lands in between is newer than the answer, though by then it is no
/// longer waiting in the queue: applying the answer would undo it, and
/// trimming to the answer would delete a stroke that was just recorded.
struct LandedWrites {
    private struct Row: Hashable { let table: String; let id: UUID }
    private var landed: [Row: Date] = [:]
    /// Longer than any catch-up takes.
    static let kept: TimeInterval = 600

    mutating func record(table: String, id: UUID, at now: Date = Date()) {
        landed = landed.filter { now.timeIntervalSince($0.value) < Self.kept }
        landed[Row(table: table, id: id)] = now
    }

    func landed(table: String, id: UUID, since start: Date) -> Bool {
        landed[Row(table: table, id: id)].map { $0 >= start } ?? false
    }
}
