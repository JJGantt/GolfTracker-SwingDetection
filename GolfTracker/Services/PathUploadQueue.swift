import Foundation

/// One `round_altitude_readings` row waiting to be uploaded.
struct PathUploadRow: Codable, Equatable, Sendable {
    let id: String
    let round_id: String
    let user_id: String
    let hole_number: Int
    let lat: Double
    let lon: Double
    let rel_alt_meters: Double
    /// How many barometer readings the altitude is the median of. Zero means
    /// the position is real and the altitude is not: the elevation code weighs
    /// a reading by this count, so the row draws the trail and nothing else.
    let sample_count: Int
    let h_acc: Double?
    let recorded_at: String

    // Nulls written out: every row in one insert must carry the same keys.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(round_id, forKey: .round_id)
        try c.encode(user_id, forKey: .user_id)
        try c.encode(hole_number, forKey: .hole_number)
        try c.encode(lat, forKey: .lat)
        try c.encode(lon, forKey: .lon)
        try c.encode(rel_alt_meters, forKey: .rel_alt_meters)
        try c.encode(sample_count, forKey: .sample_count)
        try c.encode(h_acc, forKey: .h_acc)
        try c.encode(recorded_at, forKey: .recorded_at)
    }
}

/// The path rows the server has not confirmed, oldest first, mirrored on disk.
///
/// A row stays in the queue, on disk included, until `remove` says the server
/// has it, so the app can be killed at any moment, an upload in flight
/// included, and lose nothing; the rows carry their own ids, so sending one
/// twice stores it once. The file holds one row per line and a new row is
/// appended to it: rewriting the whole file for every sample cost more the
/// longer the watch was offline.
final class PathUploadQueue {
    private(set) var rows: [PathUploadRow]
    private let url: URL
    /// Called with what went wrong with the file. The rows are still in memory.
    var onFileFailure: (String) -> Void = { _ in }
    /// What loading found wrong, for the owner to report once it is set up.
    private(set) var loadFailure: String?

    /// `legacyURL`: the file of builds that kept a JSON array, taken over once.
    init(url: URL, legacyURL: URL? = nil) {
        self.url = url
        rows = []
        if let data = try? Data(contentsOf: url) {
            let lines = data.split(separator: UInt8(ascii: "\n"))
            rows = lines.compactMap { try? JSONDecoder().decode(PathUploadRow.self, from: Data($0)) }
            // A kill in the middle of an append leaves one broken last line.
            if rows.count < lines.count { loadFailure = "\(lines.count - rows.count) of \(lines.count) rows unreadable" }
            // A broken last line has no newline, and the next row would join it.
            if data.last != UInt8(ascii: "\n") || rows.count < lines.count { rewrite() }
        } else if FileManager.default.fileExists(atPath: url.path) {
            // Set aside, since the next row would write over it.
            loadFailure = "the queue file is unreadable"
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable-\(UUID().uuidString)"))
        }
        if let legacyURL, let data = try? Data(contentsOf: legacyURL) {
            if let old = try? JSONDecoder().decode([PathUploadRow].self, from: data) {
                rows = old + rows
                if rewrite() { try? FileManager.default.removeItem(at: legacyURL) }
            } else {
                loadFailure = "the older queue file is unreadable (\(data.count) bytes)"
            }
        }
    }

    func append(_ row: PathUploadRow) {
        rows.append(row)
        do {
            var line = try JSONEncoder().encode(row)
            line.append(UInt8(ascii: "\n"))
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                rewrite()
            }
        } catch {
            onFileFailure("append: \(error)")
        }
    }

    /// The oldest rows, at most `limit`, all of one round, so a round the
    /// server refuses cannot hold up another's.
    func next(_ limit: Int) -> [PathUploadRow] {
        guard let first = rows.first else { return [] }
        return Array(rows.prefix(limit).prefix { $0.round_id == first.round_id })
    }

    /// The server has these, or will never take them.
    func remove(_ ids: Set<String>) {
        rows.removeAll { ids.contains($0.id) }
        rewrite()
    }

    /// Puts a round's rows behind the others': its turn failed for a reason of
    /// its own.
    func moveToBack(roundId: String) {
        let own = rows.filter { $0.round_id == roundId }
        guard own.count < rows.count else { return }
        rows.removeAll { $0.round_id == roundId }
        rows += own
    }

    func holds(roundId: String) -> Bool {
        rows.contains { $0.round_id.caseInsensitiveCompare(roundId) == .orderedSame }
    }

    @discardableResult
    private func rewrite() -> Bool {
        do {
            var data = Data()
            for row in rows {
                data.append(try JSONEncoder().encode(row))
                data.append(UInt8(ascii: "\n"))
            }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            onFileFailure("rewrite: \(error)")
            return false
        }
    }
}
