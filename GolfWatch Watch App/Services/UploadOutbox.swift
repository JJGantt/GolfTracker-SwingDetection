import Foundation

/// One upload waiting for the server: a file for storage, or a row.
struct UploadItem: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        /// `body` goes to the bucket `target` at `key`.
        case file
        /// `body` is a JSON row for the table `target`.
        case insert
        /// `body` is the JSON columns to set on the row of `target` whose id is `key`.
        case update
    }
    let action: Action
    let target: String
    var key: String = ""
    /// For a file: replace one already at the path.
    var overwrite: Bool = false
    /// The event name its outcome is logged under: `<name>.ok`, `<name>.failed`.
    let name: String
    /// Ids for the log rows.
    var detail: [String: String] = [:]
}

enum UploadOutcome: Sendable, Equatable {
    case sent
    /// The server already had it.
    case alreadyThere
    /// Did not land; try again.
    case retryLater(reason: String)
    /// Refused: resending can never succeed.
    case rejected(reason: String)
}

/// What the server's answer to a failed upload means for it.
enum UploadRefusal {
    static func outcome(databaseCode: String?, status: Int?, reason: String) -> UploadOutcome {
        // Every row and file is named by an id made here, so a duplicate is
        // this same upload having landed.
        if databaseCode == "23505" || (databaseCode == nil && status == 409) { return .alreadyThere }
        let refused = WriteRetry.isPermanent(databaseCode)
            || (databaseCode == nil && status.map(WriteRetry.isRefused(status:)) ?? false)
        return refused ? .rejected(reason: reason) : .retryLater(reason: reason)
    }
}

/// Uploads kept on disk until the server has them, sent one at a time in the
/// order they were added.
///
/// The order is what makes the rows consistent: a detection's row goes after
/// its recording, a candidate after its group, and "that was not a swing"
/// after the row it changes. An upload that does not land holds the ones
/// behind it and is retried with `WriteRetry`'s backoff, and at once on
/// `flush`; one the server refuses is dropped and reported.
///
/// Each item is two files, `<n>.body` and then `<n>.json`; the second is what
/// makes it exist, so a kill between them leaves nothing half-queued. Mutable
/// state is only touched under `lock`.
final class UploadOutbox: @unchecked Sendable {
    enum Event: Sendable {
        case finished(UploadItem, UploadOutcome)
        /// Still held, but failing for so long that someone should know.
        case stuck(UploadItem, attempts: Int, queued: Int, reason: String)
        /// Not queued: the outbox is at its size limit, or the disk refused it.
        case dropped(UploadItem, reason: String)
        case damaged(files: Int)
    }

    private struct Entry { let number: Int; let item: UploadItem; let bytes: Int }

    private let directory: URL
    private let maxBytes: Int
    private let send: @Sendable (UploadItem, Data) async -> UploadOutcome
    private let report: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextNumber = 1
    private var sending = false
    private var failedAttempts = 0
    private var backoff: TimeInterval = 0
    private var nextAttempt = Date.distantPast
    private var retryTask: Task<Void, Never>?

    init(directory: URL, maxBytes: Int,
         send: @escaping @Sendable (UploadItem, Data) async -> UploadOutcome,
         report: @escaping @Sendable (Event) -> Void) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.send = send
        self.report = report
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let damaged = load()
        if damaged > 0 { report(.damaged(files: damaged)) }
    }

    var count: Int { lock.withLock { entries.count } }

    func add(_ item: UploadItem, body: Data) {
        let failure: String? = lock.withLock {
            guard entries.reduce(0, { $0 + $1.bytes }) + body.count <= maxBytes else { return "outbox full" }
            let number = nextNumber
            do {
                try body.write(to: file(number, "body"), options: .atomic)
                try JSONEncoder().encode(item).write(to: file(number, "json"), options: .atomic)
            } catch {
                removeFiles(number)
                return "\(error)"
            }
            nextNumber += 1
            entries.append(Entry(number: number, item: item, bytes: body.count))
            return nil
        }
        if let failure { report(.dropped(item, reason: failure)) }
        pump()
    }

    /// Try now, whatever the backoff says: the network came back, a session
    /// arrived, or the app came to the front.
    func flush() {
        lock.withLock { nextAttempt = .distantPast }
        pump()
    }

    private func pump() {
        let head: Entry? = lock.withLock {
            guard !sending, Date() >= nextAttempt, let head = entries.first else { return nil }
            sending = true
            return head
        }
        guard let head else { return }
        Task {
            let outcome: UploadOutcome
            if let body = try? Data(contentsOf: file(head.number, "body")) {
                outcome = await send(head.item, body)
            } else {
                outcome = .rejected(reason: "its file is gone")
            }
            finish(head, outcome)
        }
    }

    private func finish(_ head: Entry, _ outcome: UploadOutcome) {
        let event: Event? = lock.withLock {
            sending = false
            if case .retryLater(let reason) = outcome {
                failedAttempts += 1
                backoff = WriteRetry.nextDelay(after: backoff)
                nextAttempt = Date().addingTimeInterval(backoff)
                scheduleRetry(after: backoff)
                return WriteRetry.reportsStuck(attempt: failedAttempts)
                    ? .stuck(head.item, attempts: failedAttempts, queued: entries.count, reason: reason) : nil
            }
            failedAttempts = 0
            backoff = 0
            nextAttempt = .distantPast
            retryTask?.cancel()
            entries.removeAll { $0.number == head.number }
            removeFiles(head.number)
            return .finished(head.item, outcome)
        }
        if let event { report(event) }
        pump()
    }

    /// The one moment the backoff ends; nothing is scheduled while uploads land.
    private func scheduleRetry(after delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            // Not `pump`, which reads the wall clock: set back during the
            // sleep, it would refuse, and nothing else would try again.
            self?.flush()
        }
    }

    // MARK: - Files

    private func file(_ number: Int, _ ext: String) -> URL {
        directory.appendingPathComponent(String(format: "%010d", number)).appendingPathExtension(ext)
    }

    /// The description first: without it the body is a leftover, not an item.
    private func removeFiles(_ number: Int) {
        try? FileManager.default.removeItem(at: file(number, "json"))
        try? FileManager.default.removeItem(at: file(number, "body"))
    }

    /// Takes up what an earlier launch left; returns how many items could not be read.
    private func load() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var damaged = 0
        for number in Set(files.compactMap { Int($0.deletingPathExtension().lastPathComponent) }).sorted() {
            nextNumber = max(nextNumber, number + 1)
            let body = (try? FileManager.default.attributesOfItem(atPath: file(number, "body").path))?[.size] as? Int
            let description = file(number, "json")
            guard let data = try? Data(contentsOf: description) else {
                if FileManager.default.fileExists(atPath: description.path) {
                    // There but unreadable, as files are before the first
                    // unlock after a restart: left for the next launch.
                    damaged += 1
                    continue
                }
                // Killed between the two writes: never queued.
                removeFiles(number)
                continue
            }
            guard let item = try? JSONDecoder().decode(UploadItem.self, from: data), let body else {
                damaged += 1
                removeFiles(number)
                continue
            }
            entries.append(Entry(number: number, item: item, bytes: body))
        }
        return damaged
    }
}
