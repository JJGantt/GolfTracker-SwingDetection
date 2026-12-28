import Foundation
import Supabase
import SwiftData

/// Subscribes to Supabase Realtime postgres-change streams for the user's
/// rounds + active round's children (strokes, targets, round_holes), plus
/// the slower-moving relational state (courses, holes, club_types, clubs,
/// club_sets). When changes flow in, they're applied to the local SwiftData
/// container. The result: a stroke recorded on the watch shows up on the
/// phone within ~200ms (and vice versa), without WatchConnectivity touching
/// the round/stroke path.
///
/// Single channel per user (`user:<uid>`); within it, separate subscriptions
/// per table. Channel lifecycle is tied to sign-in/sign-out — we (re-)subscribe
/// when an auth session is present and tear down on sign-out.
///
/// `@MainActor` because everything here writes the platform DataStore's single
/// shared `ModelContext`, which was created on main and is not thread-safe.
/// The per-table stream loops used to call `apply` on whatever cooperative
/// thread they happened to run on, so a burst across two tables (a round plus
/// its round_holes, a stroke delete+insert) mutated the context from several
/// threads at once — the SwiftData crash in `applyRound` (2026-09-13) and the
/// `performAndWait` assertion on the phone (2026-09-07). Network fetches still
/// run off-main; only the context work is on main.
@MainActor
final class RealtimeSync {
    static let shared = RealtimeSync()

    private let supabase = SupabaseManager.shared

    private var modelContainer: ModelContainer?
    /// Critical: returns the SAME `ModelContext` instance used by the
    /// platform DataStore so mutations from Realtime echoes and from
    /// local user actions land in one coherent view of the store.
    /// Separate contexts produced a 21s stale-read bug we hit before this
    /// fix — see commit history.
    private var context: ModelContext? {
        #if os(watchOS)
        return WatchDataStore.shared.modelContext
        #else
        return DataStore.shared.modelContext
        #endif
    }

    private var subscriptions: [Task<Void, Never>] = []
    private var activeChannel: RealtimeChannelV2?
    private var activeUserId: String?
    /// Long-lived task that drives the channel's persistent subscribe loop
    /// (retry/backoff/reconnect via RealtimeReconnect). Cancelled on
    /// `teardown()` to stop the loop and unsubscribe the channel.
    private var subscribeLoopTask: Task<Void, Never>?
    /// The most recent start/stop. Each new one awaits it first, so restarts
    /// and teardowns run strictly in call order — see `start(forUserId:)`.
    private var lifecycle: Task<Void, Never>?

    private init() {}

    // MARK: - Lifecycle

    /// Wired at app startup after the ModelContainer is built. Realtime won't
    /// do anything until `start(forUserId:)` is called by the auth listener.
    func configure(container: ModelContainer) {
        self.modelContainer = container
    }

    /// Start (or restart) subscriptions for a signed-in user. Idempotent — if
    /// already running for this user, no-ops; if running for a different user,
    /// tears the old subscriptions down first.
    ///
    /// **Lifecycle model:** call from the active round view's `.onAppear` and
    /// `stop()` from `.onDisappear`. Keeping the WebSocket open 24/7 burns
    /// idle bandwidth (~8MB/month per device just heartbeats) and watch
    /// battery for no benefit when no round is in flight. Cross-device sync
    /// only matters during active play.
    ///
    /// Start and stop are serialized: each waits for the previous lifecycle
    /// step before touching the channel. They used to fire independent Tasks,
    /// so leaving the Play tab and coming back ran `teardown()` and `restart()`
    /// concurrently — the restart registered streams on the channel the
    /// teardown was releasing and crashed in `RealtimeChannelV2.status`
    /// (2026-09-13). The idempotency check runs inside the chain, against the
    /// state the previous step actually left.
    func start(forUserId userId: String) {
        let previous = lifecycle
        lifecycle = Task {
            await previous?.value
            if activeUserId == userId, activeChannel != nil { return }
            await restart(forUserId: userId)
        }
    }

    /// Tear down all subscriptions and remove the channel.
    func stop() {
        let previous = lifecycle
        lifecycle = Task {
            await previous?.value
            await teardown()
        }
    }

    /// Pull recent rounds + their `round_holes` and `strokes` from Supabase
    /// and upsert into the local SwiftData store via the same apply* paths
    /// Realtime uses. Required because postgres-changes are live-only —
    /// nothing replays events missed while the WebSocket was down or the app
    /// was backgrounded. Without this the iPhone keeps a stale partial view
    /// of any round the watch played while the iPhone wasn't actively
    /// listening.
    ///
    /// Idempotent. Safe to call repeatedly. Hook points:
    /// - sign-in (AuthManager)
    /// - app foreground (scenePhase == .active)
    /// - every successful Realtime re-subscribe (RealtimeReconnect)
    /// Same window the iOS DataStore uses for "current round" — keep these
    /// in sync. Hardcoded here (rather than referencing DataStore directly)
    /// because RealtimeSync compiles into both iOS and watchOS targets and
    /// WatchDataStore doesn't expose the same constant.
    private static let reconcileWindowSeconds: TimeInterval = 8 * 60 * 60

    /// Prefer activeUserId (set when Realtime is running); fall back to the
    /// platform auth source so reconcile can fire from app-foreground / sign-in
    /// hooks even if start() hasn't been called yet on this launch.
    private func resolvedUserId() -> String? {
        if let uid = activeUserId { return uid }
        #if os(watchOS)
        return WatchAuthSession.shared.currentUserId
        #else
        return AuthManager.shared.currentUserId
        #endif
    }

    func reconcileRoundsWithSupabase() async {
        guard let userId = resolvedUserId() else { return }
        let cutoff = Date().addingTimeInterval(-Self.reconcileWindowSeconds)
        let cutoffISO = Self.isoFormatter.string(from: cutoff)
        let start = Date()
        do {
            // Pull rounds first so child upserts can link via parent.
            let roundRows: [AnyJSON] = try await supabase
                .from("rounds")
                .select()
                .eq("user_id", value: userId)
                .gte("date", value: cutoffISO)
                .execute()
                .value

            let roundIds: [String] = roundRows.compactMap { $0.objectValue?["id"]?.stringValue }
            let courseIds: [String] = Array(Set(
                roundRows.compactMap { $0.objectValue?["course_id"]?.stringValue }
            ))

            // Pull child rows BEFORE touching the context; the awaits suspend
            // off-main, and the context work below runs on main (class-level
            // @MainActor).
            // Courses (and their holes) are included: a round recovered via
            // reconcile is unrenderable without its course row — the live
            // courses INSERT is easy to miss since it fires once, at
            // resolve time, often while this device is backgrounded.
            // Holes, strokes and targets must succeed or throw: the local copy
            // is then trimmed to exactly these, and a failed fetch read as
            // "none" would remove everything.
            let holeRows: [AnyJSON]
            let strokeRows: [AnyJSON]
            let targetRows: [AnyJSON]
            let courseRows: [AnyJSON]
            let courseHoleRows: [AnyJSON]
            if roundIds.isEmpty {
                holeRows = []; strokeRows = []; targetRows = []; courseRows = []; courseHoleRows = []
            } else {
                holeRows = try await pagedSelect("round_holes") { $0.in("round_id", values: roundIds) }
                strokeRows = try await pagedSelect("strokes") { $0.in("round_id", values: roundIds) }
                targetRows = try await pagedSelect("targets") { $0.in("round_id", values: roundIds) }
                courseRows = try await pagedSelect("courses") { $0.in("id", values: courseIds) }
                courseHoleRows = try await pagedSelect("holes") { $0.in("course_id", values: courseIds) }
            }

            applyFetched(courses: courseRows, courseHoles: courseHoleRows, rounds: roundRows,
                         roundHoles: holeRows, strokes: strokeRows, targets: targetRows, asOf: start)
            removeLocalRowsMissingFromServer(asOf: start, roundIds: roundIds, roundHoles: holeRows,
                                             strokes: strokeRows, targets: targetRows)
            ClientEventLogger.log("realtime.reconcile.ok", detail: [
                "rounds": .integer(roundRows.count)
            ])
        } catch {
            ClientEventLogger.log("realtime.reconcile.failed", detail: [
                "error": .string("\(error)")
            ], cause: error)
        }
    }

    /// Download every one of this user's rounds that is not on this device,
    /// with its holes, strokes and course — so a reinstall, a new phone, or a
    /// round played on the watch while this app sat closed past the 8-hour
    /// catch-up window all arrive. Nothing else downloads history: reconcile
    /// only looks back 8 hours and live events only cover what happens while
    /// subscribed, so a fresh install used to see an empty History and Stats.
    ///
    /// Adds only. A local round the server lacks is left alone — its upload
    /// may still be queued. Cheap when nothing is missing: one query for ids.
    func syncMissingRoundsWithSupabase() async {
        // Sign-in and app foreground both fire this at launch; without
        // coalescing, both diffed before either applied and the whole history
        // downloaded twice.
        if let running = historySync {
            await running.value
            return
        }
        let task = Task { await performHistorySync() }
        historySync = task
        await task.value
        historySync = nil
    }

    private var historySync: Task<Void, Never>?

    private func performHistorySync() async {
        guard let userId = resolvedUserId() else { return }
        let start = Date()
        do {
            let serverIds = try await pagedSelect("rounds", columns: "id") {
                $0.eq("user_id", value: userId)
            }.compactMap { $0.objectValue?["id"]?.stringValue?.lowercased() }
            guard let context = context else { return }
            let localIds = Set(((try? context.fetch(FetchDescriptor<Round>())) ?? [])
                .map { $0.id.uuidString.lowercased() })
            let missing = serverIds.filter { !localIds.contains($0) }
            guard !missing.isEmpty else { return }

            // Short `in (...)` lists per batch; pagedSelect pages each result,
            // since PostgREST caps a response at 1000 rows and a single round
            // carries ~90 strokes.
            for first in stride(from: 0, to: missing.count, by: 50) {
                let ids = Array(missing[first..<min(first + 50, missing.count)])
                let rounds = try await pagedSelect("rounds") { $0.in("id", values: ids) }
                let roundHoles = try await pagedSelect("round_holes") { $0.in("round_id", values: ids) }
                let strokes = try await pagedSelect("strokes") { $0.in("round_id", values: ids) }
                let targets = try await pagedSelect("targets") { $0.in("round_id", values: ids) }
                let courseIds = Array(Set(rounds.compactMap { $0.objectValue?["course_id"]?.stringValue }))
                var courses: [AnyJSON] = []
                var courseHoles: [AnyJSON] = []
                if !courseIds.isEmpty {
                    courses = try await pagedSelect("courses") { $0.in("id", values: courseIds) }
                    courseHoles = try await pagedSelect("holes") { $0.in("course_id", values: courseIds) }
                }
                applyFetched(courses: courses, courseHoles: courseHoles, rounds: rounds,
                             roundHoles: roundHoles, strokes: strokes, targets: targets, asOf: start)
            }
            #if os(iOS)
            // Stats are cached and only rebuilt on a round-count change at
            // launch; rebuild now so the downloaded rounds show immediately.
            DataStore.shared.rebuildPlayerStats()
            #endif
            ClientEventLogger.log("realtime.history.synced", detail: [
                "rounds": .integer(missing.count)
            ])
        } catch {
            ClientEventLogger.log("realtime.history.failed", detail: [
                "error": .string("\(error)")
            ], cause: error)
        }
    }

    /// Every row matching `filter`, a page at a time — PostgREST silently
    /// truncates an unpaged response at 1000 rows.
    private func pagedSelect(_ table: String, columns: String = "*",
                             _ filter: (PostgrestFilterBuilder) -> PostgrestFilterBuilder) async throws -> [AnyJSON] {
        let page = 1000
        var out: [AnyJSON] = []
        while true {
            let rows: [AnyJSON] = try await filter(supabase.from(table).select(columns))
                .order("id")
                .range(from: out.count, to: out.count + page - 1)
                .execute()
                .value
            out += rows
            if rows.count < page { return out }
        }
    }

    /// Upsert fetched rows in dependency order (courses before the rounds and
    /// holes that link to them), save once, and refresh the platform store's
    /// published arrays. Shared by the 8-hour catch-up and the history download.
    private func applyFetched(courses: [AnyJSON], courseHoles: [AnyJSON], rounds: [AnyJSON],
                              roundHoles: [AnyJSON], strokes: [AnyJSON], targets: [AnyJSON], asOf start: Date) {
        guard let context = context else { return }
        // Rows this device has written since the answer was read are skipped.
        func each(_ table: String, _ rows: [AnyJSON], _ body: (UUID, [String: AnyJSON]) -> Void) {
            for row in rows {
                guard let dict = row.objectValue,
                      let idStr = dict["id"]?.stringValue,
                      let id = UUID(uuidString: idStr),
                      !SupabaseSync.shared.hasWritten(table: table, id: id, since: start) else { continue }
                body(id, dict)
            }
        }
        each("courses", courses) { applyCourse(context: context, kind: .update, id: $0, record: $1) }
        each("holes", courseHoles) { applyHole(context: context, kind: .update, id: $0, record: $1, fromRoundHoles: false) }
        each("rounds", rounds) { applyRound(context: context, kind: .update, id: $0, record: $1) }
        each("round_holes", roundHoles) { applyHole(context: context, kind: .update, id: $0, record: $1, fromRoundHoles: true) }
        each("strokes", strokes) { applyStroke(context: context, kind: .update, id: $0, record: $1) }
        each("targets", targets) { applyTarget(context: context, kind: .update, id: $0, record: $1) }
        context.saveOrReport()
        #if os(watchOS)
        WatchDataStore.shared.refreshCurrentRound()
        WatchDataStore.shared.objectWillChange.send()
        #else
        DataStore.shared.loadRounds()
        DataStore.shared.loadCourses()
        rebuildStatsIfStale()
        DataStore.shared.objectWillChange.send()
        #endif
    }

    /// Makes each caught-up round's holes, strokes and targets exactly the
    /// server's by removing local ones it no longer has: undone or deleted on
    /// the other device while this one wasn't listening (a delete isn't always
    /// delivered live, and catch-up used to only add). Kept: rows with an
    /// local write the answer does not have yet (`hasWritten`), and the holes of a
    /// round whose `round_holes` rewrite hasn't landed (the server doesn't
    /// have their ids yet).
    private func removeLocalRowsMissingFromServer(asOf start: Date, roundIds: [String], roundHoles: [AnyJSON],
                                                  strokes: [AnyJSON], targets: [AnyJSON]) {
        guard let context = context else { return }
        func ids(_ rows: [AnyJSON]) -> Set<UUID> {
            Set(rows.compactMap { $0.objectValue?["id"]?.stringValue.flatMap(UUID.init(uuidString:)) })
        }
        let serverHoles = ids(roundHoles), serverStrokes = ids(strokes), serverTargets = ids(targets)
        let sync = SupabaseSync.shared
        var removed = 0
        for idString in roundIds {
            guard let roundId = UUID(uuidString: idString),
                  let round = (try? context.fetch(FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })))?.first else { continue }
            let goneStrokes = round.strokes.filter {
                !serverStrokes.contains($0.id) && !sync.hasWritten(table: "strokes", id: $0.id, since: start)
            }
            let goneTargets = round.targets.filter {
                !serverTargets.contains($0.id) && !sync.hasWritten(table: "targets", id: $0.id, since: start)
            }
            let goneHoles = sync.isRoundHoleRewritePending(roundId) ? [] : round.holes.filter {
                $0.course == nil && !serverHoles.contains($0.id) && !sync.hasWritten(table: "round_holes", id: $0.id, since: start)
            }
            goneStrokes.forEach { context.delete($0) }
            goneTargets.forEach { context.delete($0) }
            goneHoles.forEach { context.delete($0) }
            removed += goneStrokes.count + goneTargets.count + goneHoles.count
        }
        guard removed > 0 else { return }
        context.saveOrReport()
        ClientEventLogger.log("realtime.reconcile.removedLocal", detail: ["rows": .integer(removed)])
    }

    private func restart(forUserId userId: String) async {
        await teardown()
        activeUserId = userId

        let channel = supabase.realtime.channel("user:\(userId)")
        activeChannel = channel

        // user-keyed tables: filter server-side
        wireUserKeyedTable(channel, "rounds", userId: userId)
        // courses is shared across all users (migration 00026); RLS enforces
        // read-all-authenticated. No user filter — every client sees every
        // INSERT/UPDATE/DELETE so newly-registered shared courses stream in
        // live to every device.
        wireUnfilteredTable(channel, "courses")
        wireUserKeyedTable(channel, "club_types", userId: userId)
        wireUserKeyedTable(channel, "clubs", userId: userId)
        wireUserKeyedTable(channel, "club_sets", userId: userId)

        // round-keyed children: no user_id column on these, but RLS already
        // restricts visible rows to the signed-in user's rounds. Subscribe
        // unfiltered and apply locally.
        wireUnfilteredTable(channel, "strokes")
        wireUnfilteredTable(channel, "targets")
        wireUnfilteredTable(channel, "round_holes")
        wireUnfilteredTable(channel, "holes")

        // Persistent subscribe with retry/backoff via RealtimeReconnect.
        // Cancelled by teardown(); loops internally on socket loss / OS
        // backgrounding / network changes until then. The `onSubscribed`
        // callback runs after every successful (re-)subscribe — catches up
        // events missed during gaps, since postgres-changes are live-only.
        subscribeLoopTask = Task {
            await channel.subscribePersistently(label: "realtimeSync") { [weak self] in
                await self?.reconcileRoundsWithSupabase()
            }
        }
    }

    private func teardown() async {
        for task in subscriptions { task.cancel() }
        subscriptions.removeAll()
        subscribeLoopTask?.cancel()
        subscribeLoopTask = nil
        if let channel = activeChannel {
            // removeChannel, not unsubscribe: the client caches channels by
            // topic, so an unsubscribed-but-registered channel came straight
            // back from `channel("user:…")` on the next restart — the same
            // object this teardown was releasing.
            await supabase.realtime.removeChannel(channel)
        }
        activeChannel = nil
        activeUserId = nil
    }

    // MARK: - Subscription wiring

    private func wireUserKeyedTable(_ channel: RealtimeChannelV2, _ table: String, userId: String) {
        let pgFilter: RealtimePostgresFilter = .eq("user_id", value: userId)
        let inserts = channel.postgresChange(InsertAction.self, table: table, filter: pgFilter)
        let updates = channel.postgresChange(UpdateAction.self, table: table, filter: pgFilter)
        let deletes = channel.postgresChange(DeleteAction.self, table: table, filter: pgFilter)
        subscriptions.append(Task { [weak self] in
            for await action in inserts { self?.apply(table: table, kind: .insert, record: action.record) }
        })
        subscriptions.append(Task { [weak self] in
            for await action in updates { self?.apply(table: table, kind: .update, record: action.record) }
        })
        subscriptions.append(Task { [weak self] in
            for await action in deletes { self?.apply(table: table, kind: .delete, record: action.oldRecord) }
        })
    }

    private func wireUnfilteredTable(_ channel: RealtimeChannelV2, _ table: String) {
        let inserts = channel.postgresChange(InsertAction.self, table: table)
        let updates = channel.postgresChange(UpdateAction.self, table: table)
        let deletes = channel.postgresChange(DeleteAction.self, table: table)
        subscriptions.append(Task { [weak self] in
            for await action in inserts { self?.apply(table: table, kind: .insert, record: action.record) }
        })
        subscriptions.append(Task { [weak self] in
            for await action in updates { self?.apply(table: table, kind: .update, record: action.record) }
        })
        subscriptions.append(Task { [weak self] in
            for await action in deletes { self?.apply(table: table, kind: .delete, record: action.oldRecord) }
        })
    }

    // MARK: - Apply changes to SwiftData

    private enum ChangeKind { case insert, update, delete }

    private func apply(table: String, kind: ChangeKind, record: [String: AnyJSON]) {
        guard let context = context else { return }
        guard let idString = record["id"]?.stringValue, let id = UUID(uuidString: idString) else { return }
        // In a shared round the server also sends the others' shots, which
        // `PlaygroupChannel` shows; this store holds the user's own rounds.
        if let roundId = record["round_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
           PlaygroupChannel.shared.isAnotherPlayersRound(roundId) { return }
        #if os(iOS)
        // Forward every server row to the watch, including one held below for
        // a pending write here: the watch has no such write, and the echo of
        // the phone's own write is the only way that write reaches it (the echo
        // often lands before the write's response, i.e. while it's pending).
        if Self.relayedTables.contains(table), let json = try? JSONEncoder().encode(record) {
            WatchConnectivityManager.shared.relayRow(table: table, kind: "\(kind)", recordJSON: json)
        }
        #endif
        // This device's own unconfirmed write to the row wins until the server
        // has it; the echo of that write then brings the row as it ends up.
        if SupabaseSync.shared.hasPendingWrite(table: table, id: id) {
            ClientEventLogger.log("realtime.apply.heldForPendingWrite", detail: ["table": .string(table)])
            return
        }

        switch table {
        case "rounds":   applyRound(context: context, kind: kind, id: id, record: record)
        case "courses":  applyCourse(context: context, kind: kind, id: id, record: record)
        case "holes":    applyHole(context: context, kind: kind, id: id, record: record, fromRoundHoles: false)
        case "round_holes": applyHole(context: context, kind: kind, id: id, record: record, fromRoundHoles: true)
        case "strokes":  applyStroke(context: context, kind: kind, id: id, record: record)
        case "targets":  applyTarget(context: context, kind: kind, id: id, record: record)
        case "club_types":  applyClubType(context: context, kind: kind, id: id, record: record)
        case "clubs":       applyClub(context: context, kind: kind, id: id, record: record)
        case "club_sets":   applyClubSet(context: context, kind: kind, id: id, record: record)
        default: break
        }
        context.saveOrReport()
        ClientEventLogger.log("realtime.apply", detail: [
            "table": .string(table),
            "kind": .string("\(kind)")
        ])
        // Notify the platform store so views observing it (which use computed
        // properties like currentRound that re-fetch on each access) actually
        // re-render when these mutations land. Without this, the iPhone can
        // change holes / record strokes and the watch's view won't update
        // until the user navigates the watch UI manually.
        let isClubsRelated = (table == "clubs" || table == "club_types" || table == "club_sets")
        let isRoundsRelated = (table == "rounds" || table == "round_holes" || table == "holes")
        #if os(watchOS)
        if isClubsRelated { WatchDataStore.shared.refreshClubsCache() }
        // Re-evaluate "current round" when an inbound Round / Hole event
        // lands. Without this, a phone-started round wouldn't show as
        // current on the watch even though its row IS in our SwiftData.
        if isRoundsRelated { WatchDataStore.shared.refreshCurrentRound() }
        WatchDataStore.shared.objectWillChange.send()
        #else
        // iPhone: refresh the @Published `rounds`/`courses` arrays when
        // those tables change. The arrays are loaded once via SwiftData
        // fetch at launch and are NOT live-bound to the store, so
        // applyRound's SwiftData writes are invisible to view code
        // (RoundsHistoryView reads `store.rounds`) without an explicit
        // refresh. Same gap caused watch-started rounds to not appear in
        // the iPhone rounds list.
        if isRoundsRelated { DataStore.shared.loadRounds() }
        if table == "courses" { DataStore.shared.loadCourses() }
        rebuildStatsIfStale()
        DataStore.shared.objectWillChange.send()
        #endif
    }

    /// Round data the phone forwards to the watch as it arrives, because a solo
    /// watch round has no live connection of its own: watchOS opens Realtime
    /// only for multiplayer, and a watch without cellular can't hold one.
    private static let relayedTables: Set<String> = ["rounds", "round_holes", "strokes", "targets", "holes"]

    /// A row the phone forwarded (`WatchConnectivityManager.relayRow`), applied
    /// exactly like a live event.
    func applyRelayed(table: String, kind: String, recordJSON: Data) {
        let record: [String: AnyJSON]
        do {
            record = try JSONDecoder().decode([String: AnyJSON].self, from: recordJSON)
        } catch {
            ClientEventLogger.log("realtime.relayed.decode.failed", detail: [
                "table": .string(table), "error": ClientEventLogger.describe(error)
            ], cause: error)
            return
        }
        let change: ChangeKind = kind == "insert" ? .insert : kind == "delete" ? .delete : .update
        apply(table: table, kind: change, record: record)
    }

    #if os(iOS)
    /// A round ended on another device: its strokes count from now, and the
    /// saved stats are otherwise rebuilt only when this phone ends or deletes one.
    private var statsAreStale = false

    private func rebuildStatsIfStale() {
        guard statsAreStale else { return }
        statsAreStale = false
        DataStore.shared.rebuildPlayerStats()
    }
    #endif

    private func applyRound(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<Round>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first

        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        if isStale(record, applied: existing?.serverVersion, table: "rounds") { return }
        let version = Self.version(of: record)
        let courseId = record["course_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
        let courseName = record["course_name"]?.stringValue ?? ""
        let date = record["date"]?.stringValue.flatMap(Self.parseISODate) ?? Date()
        // The server trigger (migration 00051) fills current_hole_number from
        // an older build's index write; the fallback covers a row from before it.
        let currentHoleNumber = record["current_hole_number"]?.intValue
            ?? (record["current_hole_index"]?.intValue ?? 0) + 1
        let completed = (record["completed_holes"]?.arrayValue?.compactMap { $0.intValue }) ?? []

        let selectedTeeId = record["selected_tee_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let endedAt = record["ended_at"]?.stringValue.flatMap(Self.parseISODate)
        let lastActivityAt = record["last_activity_at"]?.stringValue.flatMap(Self.parseISODate)
        #if os(iOS)
        if endedAt != nil, existing?.endedAt == nil { statsAreStale = true }
        #endif
        if let existing = existing {
            existing.courseId = courseId
            existing.courseName = courseName
            existing.date = date
            existing.currentHoleNumber = currentHoleNumber
            existing.completedHolesArray = completed
            existing.holeDetectionEnabled = record["hole_detection_enabled"]?.boolValue
            existing.locationTestModeEnabled = record["location_test_mode_enabled"]?.boolValue
            existing.selectedTeeId = selectedTeeId
            existing.endedAt = endedAt
            existing.lastActivityAt = lastActivityAt
            existing.serverVersion = version ?? existing.serverVersion
        } else {
            let r = Round(
                id: id,
                courseId: courseId,
                courseName: courseName,
                holes: [],
                date: date,
                selectedTeeId: selectedTeeId
            )
            r.currentHoleNumber = currentHoleNumber
            r.completedHolesArray = completed
            r.holeDetectionEnabled = record["hole_detection_enabled"]?.boolValue
            r.locationTestModeEnabled = record["location_test_mode_enabled"]?.boolValue
            r.endedAt = endedAt
            r.lastActivityAt = lastActivityAt
            r.serverVersion = version
            context.insert(r)
            adoptOrphans(context: context, round: r)
        }
    }

    /// Re-attach any Hole / Stroke rows that arrived before this Round and got
    /// inserted with `round == nil`. They carry `roundIdRef` so we can find
    /// them after the parent finally lands. Without this, out-of-order
    /// Realtime delivery silently drops children from the round's
    /// relationships and never repairs.
    private func adoptOrphans(context: ModelContext, round: Round) {
        let id = round.id
        let holeDescriptor = FetchDescriptor<Hole>(predicate: #Predicate { $0.round == nil && $0.roundIdRef == id })
        if let orphans = try? context.fetch(holeDescriptor) {
            for h in orphans { round.holes.append(h) }
        }
        let strokeDescriptor = FetchDescriptor<Stroke>(predicate: #Predicate { $0.round == nil && $0.roundIdRef == id })
        if let orphans = try? context.fetch(strokeDescriptor) {
            for s in orphans { round.strokes.append(s) }
        }
    }

    private func applyCourse(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<Course>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        let name = record["name"]?.stringValue ?? ""
        let rating = record["rating"]?.doubleValue
        let slope = record["slope"]?.intValue
        let city = record["city"]?.stringValue
        let externalCourseId = record["external_course_id"]?.stringValue
        let centerLat = record["center_lat"]?.doubleValue
        let centerLon = record["center_lon"]?.doubleValue
        let osmId = record["osm_id"]?.intValue.map(Int64.init)
        if let existing = existing {
            existing.name = name
            existing.rating = rating
            existing.slope = slope
            existing.city = city
            existing.externalCourseId = externalCourseId
            existing.centerLat = centerLat
            existing.centerLon = centerLon
            existing.osmId = osmId
        } else {
            context.insert(Course(
                id: id,
                name: name,
                holes: [],
                rating: rating,
                slope: slope,
                city: city,
                centerLat: centerLat,
                centerLon: centerLon,
                osmId: osmId,
                externalCourseId: externalCourseId
            ))
        }
    }

    private func applyHole(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON], fromRoundHoles: Bool) {
        let descriptor = FetchDescriptor<Hole>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            guard let existing else { return }
            if fromRoundHoles, existing.course != nil {
                // A `round_holes` row carrying a course hole's id is left
                // from when rounds shared the course's holes. Deleting it
                // must never delete the course's hole.
                existing.round = nil
                existing.roundIdRef = nil
            } else {
                context.delete(existing)
            }
            return
        }
        if isStale(record, applied: existing?.serverVersion, table: fromRoundHoles ? "round_holes" : "holes") { return }
        let version = Self.version(of: record)
        let number = record["number"]?.intValue ?? 0
        let lat = record["latitude"]?.doubleValue
        let lon = record["longitude"]?.doubleValue
        let par = record["par"]?.intValue
        let teeId = record["tee_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let roundId = record["round_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        // Round holes and course holes are separate objects with separate ids
        // (see `Round.holes`). A row whose id belongs to the other kind is a
        // leftover from when they were shared; applying it would attach a
        // course's hole to a round again.
        if let existing, fromRoundHoles ? existing.course != nil : (existing.round != nil && existing.course == nil) {
            return
        }
        // A course can have a shared row and the user's own row for one
        // number; the course keeps one hole per number, and the user's wins.
        let ownerId = fromRoundHoles ? nil : record["owner_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        if !fromRoundHoles, ownerId == nil,
           let courseId = existing?.course?.id ?? record["course_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
           ownHoleExists(courseId: courseId, number: number, excluding: id, context: context) {
            if let existing {
                existing.course?.holes.removeAll { $0.id == existing.id }
                context.delete(existing)
            }
            return
        }
        if let existing = existing {
            existing.number = number; existing.latitude = lat; existing.longitude = lon; existing.par = par
            existing.teeId = teeId
            existing.serverVersion = version ?? existing.serverVersion
            if !fromRoundHoles { existing.ownerId = ownerId }
            if !fromRoundHoles, let course = existing.course {
                dropOtherCourseHoles(in: course, number: number, keeping: existing.id, context: context)
            }
            // Update parent ref + repair link if the row landed orphaned earlier.
            if let roundId = roundId {
                existing.roundIdRef = roundId
                if existing.round == nil {
                    let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                    if let round = (try? context.fetch(rd))?.first {
                        round.holes.append(existing)
                    }
                }
            }
        } else {
            let h = Hole(id: id, number: number)
            h.latitude = lat; h.longitude = lon; h.par = par; h.teeId = teeId
            h.roundIdRef = roundId
            h.ownerId = ownerId
            h.serverVersion = version
            context.insert(h)
            // Best-effort link to its round via round_id, if present.
            if let roundId = roundId {
                let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                if let round = (try? context.fetch(rd))?.first {
                    round.holes.append(h)
                }
                // Else: orphan — `roundIdRef` set above; `applyRound`'s
                // `adoptOrphans` will re-attach when the parent lands.
            } else if let courseId = record["course_id"]?.stringValue.flatMap(UUID.init(uuidString:)) {
                let cd = FetchDescriptor<Course>(predicate: #Predicate { $0.id == courseId })
                if let course = (try? context.fetch(cd))?.first {
                    course.holes.append(h)
                    dropOtherCourseHoles(in: course, number: number, keeping: h.id, context: context)
                }
            }
        }
    }

    /// Whether `record` is older than the copy of its row already applied
    /// (`RowVersion`), in which case it is dropped.
    private func isStale(_ record: [String: AnyJSON], applied: Int64?, table: String) -> Bool {
        guard RowVersion.isStale(incoming: Self.version(of: record), applied: applied) else { return false }
        ClientEventLogger.log("realtime.apply.staleDropped", detail: ["table": .string(table)])
        return true
    }

    private static func version(of record: [String: AnyJSON]) -> Int64? {
        record["updated_at"]?.stringValue.flatMap(RowVersion.parse)
    }

    /// Whether the course already holds the user's own hole for `number`
    /// (other than `id`), which a shared row for that number must not replace.
    private func ownHoleExists(courseId: UUID, number: Int, excluding id: UUID, context: ModelContext) -> Bool {
        let cd = FetchDescriptor<Course>(predicate: #Predicate { $0.id == courseId })
        guard let course = (try? context.fetch(cd))?.first else { return false }
        return course.holes.contains { $0.number == number && $0.id != id && $0.ownerId != nil }
    }

    /// The course keeps one hole per number, so the row applied for a number
    /// replaces any other local course hole with that number (`applyHole` has
    /// already refused a shared row where the user has their own). Course
    /// holes never belong to a round, so nothing else references it.
    private func dropOtherCourseHoles(in course: Course, number: Int, keeping id: UUID, context: ModelContext) {
        for other in course.holes.filter({ $0.number == number && $0.id != id }) {
            course.holes.removeAll { $0.id == other.id }
            context.delete(other)
        }
    }

    /// Brings every local course's holes in line with the server's at launch:
    /// ownership (`Hole.ownerId`, which holes stored before it existed lack),
    /// and one hole per number — a course the phone once doubled by building
    /// its own copy of a course the server already had keeps the server's.
    /// Applies through `applyHole`, so the user's own hole beats a shared one.
    func reconcileCourseHoles() async {
        guard let context = context else { return }
        let courseIds = ((try? context.fetch(FetchDescriptor<Course>())) ?? [])
            .filter { !$0.holes.isEmpty }
            .map(\.id.uuidString)
        var applied = 0
        for first in stride(from: 0, to: courseIds.count, by: 50) {
            let batch = Array(courseIds[first..<min(first + 50, courseIds.count)])
            let start = Date()
            let rows: [AnyJSON]
            do {
                rows = try await pagedSelect("holes") { $0.in("course_id", values: batch) }
            } catch {
                ClientEventLogger.log("courseHoles.reconcile.failed", detail: ["error": ClientEventLogger.describe(error)], cause: error)
                continue
            }
            for row in rows {
                guard let dict = row.objectValue,
                      let id = dict["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                      !SupabaseSync.shared.hasWritten(table: "holes", id: id, since: start) else { continue }
                applyHole(context: context, kind: .update, id: id, record: dict, fromRoundHoles: false)
                applied += 1
            }
        }
        context.saveOrReport()
        ClientEventLogger.log("courseHoles.reconciled", detail: [
            "courses": .integer(courseIds.count), "rows": .integer(applied)
        ])
        #if os(iOS)
        DataStore.shared.loadCourses()
        #endif
    }

    private func applyStroke(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<Stroke>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        if isStale(record, applied: existing?.serverVersion, table: "strokes") { return }
        let version = Self.version(of: record)
        let holeNumber = record["hole_number"]?.intValue ?? 0
        let strokeNumber = record["stroke_number"]?.intValue ?? 0
        let lat = record["latitude"]?.doubleValue ?? 0
        let lon = record["longitude"]?.doubleValue ?? 0
        let clubId = record["club_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
        let timestamp = record["timestamp"]?.stringValue.flatMap(Self.parseISODate) ?? Date()
        let isPenalty = record["is_penalty"]?.boolValue ?? false
        let traj = record["trajectory_heading"]?.doubleValue
        let relAlt = record["rel_alt_meters"]?.doubleValue
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        let roundId = record["round_id"]?.stringValue.flatMap(UUID.init(uuidString:))

        if let existing = existing {
            existing.holeNumber = holeNumber
            existing.strokeNumber = strokeNumber
            existing.latitude = lat
            existing.longitude = lon
            existing.clubId = clubId
            existing.timestamp = timestamp
            existing.isPenalty = isPenalty
            existing.trajectoryHeading = traj
            existing.relAltMeters = relAlt
            existing.serverVersion = version ?? existing.serverVersion
            if let roundId = roundId {
                existing.roundIdRef = roundId
                if existing.round == nil {
                    let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                    if let round = (try? context.fetch(rd))?.first {
                        round.strokes.append(existing)
                    }
                }
            }
        } else {
            let s = Stroke(id: id, holeNumber: holeNumber, strokeNumber: strokeNumber,
                           coordinate: coord, clubId: clubId, isPenalty: isPenalty,
                           trajectoryHeading: traj, relAltMeters: relAlt, timestamp: timestamp)
            s.roundIdRef = roundId
            s.serverVersion = version
            context.insert(s)
            if let roundId = roundId {
                let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                if let round = (try? context.fetch(rd))?.first {
                    round.strokes.append(s)
                }
                // Else: orphan — `applyRound` will adopt when parent lands.
            }
        }
    }

    private func applyTarget(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<Target>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        if isStale(record, applied: existing?.serverVersion, table: "targets") { return }
        let version = Self.version(of: record)
        let holeNumber = record["hole_number"]?.intValue ?? 0
        let lat = record["latitude"]?.doubleValue ?? 0
        let lon = record["longitude"]?.doubleValue ?? 0
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        if let existing = existing {
            existing.holeNumber = holeNumber; existing.latitude = lat; existing.longitude = lon
            existing.serverVersion = version ?? existing.serverVersion
            // It arrived before its round did.
            if existing.round == nil, let roundId = record["round_id"]?.stringValue.flatMap(UUID.init(uuidString:)) {
                let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                if let round = (try? context.fetch(rd))?.first { round.targets.append(existing) }
            }
        } else {
            let t = Target(id: id, holeNumber: holeNumber, coordinate: coord)
            t.serverVersion = version
            context.insert(t)
            if let roundId = record["round_id"]?.stringValue.flatMap(UUID.init(uuidString:)) {
                let rd = FetchDescriptor<Round>(predicate: #Predicate { $0.id == roundId })
                if let round = (try? context.fetch(rd))?.first {
                    round.targets.append(t)
                }
            }
        }
    }

    private func applyClubType(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<ClubTypeData>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        let name = record["name"]?.stringValue ?? ""
        let isDefault = record["is_default"]?.boolValue ?? false
        let avg = record["average_distance"]?.intValue
        let sortOrder = record["sort_order"]?.intValue
        if let existing = existing {
            existing.name = name; existing.isDefault = isDefault; existing.averageDistance = avg
            existing.sortOrder = sortOrder
        } else {
            context.insert(ClubTypeData(id: id, name: name, isDefault: isDefault, averageDistance: avg, sortOrder: sortOrder))
        }
    }

    private func applyClub(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<ClubData>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        let name = record["name"]?.stringValue ?? ""
        let clubTypeId = record["club_type_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
        let isDefault = record["is_default"]?.boolValue ?? false
        if let existing = existing {
            existing.name = name; existing.clubTypeId = clubTypeId; existing.isDefault = isDefault
        } else {
            context.insert(ClubData(id: id, name: name, clubTypeId: clubTypeId, isDefault: isDefault))
        }
    }

    private func applyClubSet(context: ModelContext, kind: ChangeKind, id: UUID, record: [String: AnyJSON]) {
        let descriptor = FetchDescriptor<ClubSet>(predicate: #Predicate { $0.id == id })
        let existing = (try? context.fetch(descriptor))?.first
        if kind == .delete {
            if let existing = existing { context.delete(existing) }
            return
        }
        let name = record["name"]?.stringValue ?? ""
        let isActive = record["is_active"]?.boolValue ?? false
        let dc = record["date_created"]?.stringValue.flatMap(Self.parseISODate) ?? Date()
        let dm = record["date_modified"]?.stringValue.flatMap(Self.parseISODate) ?? Date()
        if let existing = existing {
            existing.name = name; existing.isActive = isActive
            existing.dateCreated = dc; existing.dateModified = dm
        } else {
            context.insert(ClubSet(id: id, name: name, typeSelections: [], isActive: isActive, dateCreated: dc, dateModified: dm))
        }
    }

    // MARK: - Helpers

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func parseISODate(_ s: String) -> Date? {
        if let d = isoFormatter.date(from: s) { return d }
        let alt = ISO8601DateFormatter()
        alt.formatOptions = [.withInternetDateTime]
        return alt.date(from: s)
    }
}

// MARK: - AnyJSON convenience accessors

private extension AnyJSON {
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
    var intValue: Int? {
        if case .integer(let i) = self { return i }
        if case .double(let d) = self { return Int(d) }
        return nil
    }
    var doubleValue: Double? {
        if case .double(let d) = self { return d }
        if case .integer(let i) = self { return Double(i) }
        return nil
    }
    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
    var arrayValue: [AnyJSON]? {
        if case .array(let a) = self { return a }
        return nil
    }
}

import CoreLocation
