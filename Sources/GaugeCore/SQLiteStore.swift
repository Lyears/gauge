import CryptoKit
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteStoreError: Error, LocalizedError, Sendable {
    case closed, openFailed(String), executeFailed(String), prepareFailed(String), stepFailed(String)

    public var errorDescription: String? {
        switch self {
        case .closed: "database is closed"
        case .openFailed(let m): "sqlite open failed: \(m)"
        case .executeFailed(let m): "sqlite execute failed: \(m)"
        case .prepareFailed(let m): "sqlite prepare failed: \(m)"
        case .stepFailed(let m): "sqlite step failed: \(m)"
        }
    }
}

public protocol QuotaStore: Sendable {
    func snapshots() async throws -> [QuotaSnapshot]
    func putSnapshots(provider: String, snapshots: [QuotaSnapshot]) async throws
    func deleteSnapshots(provider: String) async throws
    func markProviderStatus(provider: String, status: QuotaStatus) async throws
    func runs() async throws -> [ProviderRunState]
    func putRun(_ run: ProviderRunState) async throws
    func events(limit: Int) async throws -> [ActivityEvent]
    func addEvent(provider: String, level: String, message: String) async throws
    func get(_ key: String) async throws -> String?
    func set(_ key: String, value: String) async throws
    func delete(_ key: String) async throws
    func keys() async throws -> [String]
    func getInt(_ key: String, defaultValue: Int64) async -> Int64
    func allSettingsSnapshot() async -> [String: String]
    func close() async
}

private final class SQLiteHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer?
    init(_ pointer: OpaquePointer?) { self.pointer = pointer }
    deinit { if let pointer { sqlite3_close_v2(pointer) } }
}

private struct SQLiteStmt {
    let db, handle: OpaquePointer

    func reset() {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }

    func bind(_ i: Int32, _ v: String) { sqlite3_bind_text(handle, i, v, -1, sqliteTransient) }
    func bind(_ i: Int32, _ v: Double) { sqlite3_bind_double(handle, i, v) }
    func bind(_ i: Int32, _ v: Int64) { sqlite3_bind_int64(handle, i, v) }
    func bind(_ i: Int32, _ date: Date?) {
        if let date { sqlite3_bind_int64(handle, i, Int64(date.timeIntervalSince1970)) }
        else { sqlite3_bind_null(handle, i) }
    }

    func stepDone() throws {
        guard sqlite3_step(handle) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(String(cString: sqlite3_errmsg(db))) }
    }

    func stepRow() -> Bool { sqlite3_step(handle) == SQLITE_ROW }
    func double(_ i: Int32) -> Double { sqlite3_column_double(handle, i) }
    func int64(_ i: Int32) -> Int64 { sqlite3_column_int64(handle, i) }

    func string(_ i: Int32) -> String {
        guard sqlite3_column_type(handle, i) != SQLITE_NULL, let p = sqlite3_column_text(handle, i) else { return "" }
        return String(cString: p)
    }

    func date(_ i: Int32) -> Date? {
        sqlite3_column_type(handle, i) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: TimeInterval(int64(i)))
    }
}

/// Embedded SQLite store with write-through in-memory caches and write deduplication.
/// Embedded SQLite store with WAL mode, write-through caching, and AES-256-GCM secret protection.
public actor SQLiteStore: QuotaStore {
    private static let retiredKeys = ["antigravity_tier", "antigravity_switch", "antigravity_switch_previous_token"]
    private static let retiredKeyPatterns = [#"antigravity\_switch\_token\_%"#]

    private let dbBox: SQLiteHandleBox
    private let box: SecretBox
    private var kvCache: [String: String] = [:]
    private var snapshotsByProvider: [String: [QuotaSnapshot]] = [:]
    private var runsByProvider: [String: ProviderRunState] = [:]
    private var eventsCache: [ActivityEvent] = []

    public init(path: String, key: SymmetricKey) throws {
        self.box = SecretBox(key: key)
        if path != ":memory:" && !path.hasPrefix("file:") {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw SQLiteStoreError.openFailed(msg)
        }
        self.dbBox = SQLiteHandleBox(handle)
        try Self.exec(handle, "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try Self.initSchema(handle)
        try Self.loadAllCaches(handle, box: box, kv: &kvCache, snapshots: &snapshotsByProvider, runs: &runsByProvider, events: &eventsCache)
    }

    public func close() {
        guard let handle = dbBox.pointer else { return }
        sqlite3_close_v2(handle)
        dbBox.pointer = nil
    }

    // MARK: - Snapshots, Runs, Events & KV

    public func snapshots() -> [QuotaSnapshot] {
        snapshotsByProvider.values.flatMap { $0 }.sorted { ($0.provider, $0.label, $0.metric) < ($1.provider, $1.label, $1.metric) }
    }

    public func putSnapshots(provider: String, snapshots: [QuotaSnapshot]) throws {
        guard !snapshots.isEmpty else { return }
        if let existing = snapshotsByProvider[provider], Self.snapshotsEqual(existing, snapshots) { return }
        let db = try requireDB()
        try Self.exec(db, "BEGIN IMMEDIATE;")
        do {
            let upsertSQL = """
                INSERT INTO quota_snapshots (provider, metric, label, remaining, total, unit, note, kind, account, series, reset_at, status, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(provider, metric) DO UPDATE SET
                    label=excluded.label, remaining=excluded.remaining, total=excluded.total,
                    unit=excluded.unit, note=excluded.note, kind=excluded.kind, account=excluded.account,
                    series=excluded.series, reset_at=excluded.reset_at, status=excluded.status, updated_at=excluded.updated_at;
                """
            try Self.withStmt(db, upsertSQL) { s in
                for sn in snapshots {
                    s.reset()
                    s.bind(1, sn.provider)
                    s.bind(2, sn.metric)
                    s.bind(3, sn.label)
                    s.bind(4, sn.remaining)
                    s.bind(5, sn.total)
                    s.bind(6, sn.unit)
                    s.bind(7, sn.note)
                    s.bind(8, sn.kind)
                    s.bind(9, sn.account)
                    s.bind(10, sn.series.isEmpty ? "" : ((try? JSONCoding.encodeString(sn.series)) ?? ""))
                    s.bind(11, sn.resetAt)
                    s.bind(12, sn.status.rawValue)
                    s.bind(13, Int64(sn.updatedAt.timeIntervalSince1970))
                    try s.stepDone()
                }
            }
            let placeholders = Array(repeating: "?", count: snapshots.count).joined(separator: ",")
            try Self.withStmt(db, "DELETE FROM quota_snapshots WHERE provider = ? AND metric NOT IN (\(placeholders));") { s in
                s.bind(1, provider)
                for (idx, sn) in snapshots.enumerated() { s.bind(Int32(idx + 2), sn.metric) }
                try s.stepDone()
            }
            try Self.exec(db, "COMMIT;")
            snapshotsByProvider[provider] = snapshots
        } catch {
            try? Self.exec(db, "ROLLBACK;")
            throw error
        }
    }

    public func deleteSnapshots(provider: String) throws {
        try Self.withStmt(try requireDB(), "DELETE FROM quota_snapshots WHERE provider = ?;") { s in
            s.bind(1, provider)
            try s.stepDone()
        }
        snapshotsByProvider.removeValue(forKey: provider)
    }

    public func markProviderStatus(provider: String, status: QuotaStatus) throws {
        guard var current = snapshotsByProvider[provider], !current.isEmpty, !current.allSatisfy({ $0.status == status }) else { return }
        try Self.withStmt(try requireDB(), "UPDATE quota_snapshots SET status = ? WHERE provider = ?;") { s in
            s.bind(1, status.rawValue)
            s.bind(2, provider)
            try s.stepDone()
        }
        for i in current.indices { current[i].status = status }
        snapshotsByProvider[provider] = current
    }

    public func runs() -> [ProviderRunState] { runsByProvider.values.sorted { $0.provider < $1.provider } }

    public func putRun(_ run: ProviderRunState) throws {
        if let existing = runsByProvider[run.provider], Self.runEqual(existing, run) { return }
        let sql = """
            INSERT INTO provider_runs (provider, status, error, last_run, next_run, duration_ms) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(provider) DO UPDATE SET status=excluded.status, error=excluded.error,
                last_run=excluded.last_run, next_run=excluded.next_run, duration_ms=excluded.duration_ms;
            """
        try Self.withStmt(try requireDB(), sql) { s in
            s.bind(1, run.provider)
            s.bind(2, run.status.rawValue)
            s.bind(3, run.error)
            s.bind(4, run.lastRun)
            s.bind(5, run.nextRun)
            s.bind(6, run.durationMS)
            try s.stepDone()
        }
        runsByProvider[run.provider] = run
    }

    public func events(limit: Int = 40) -> [ActivityEvent] {
        let effective = (1...200).contains(limit) ? limit : 40
        return eventsCache.count <= effective ? eventsCache : Array(eventsCache.prefix(effective))
    }

    public func addEvent(provider: String, level: String, message: String) throws {
        let db = try requireDB()
        let nowSec = Int64(Date().timeIntervalSince1970)
        try Self.withStmt(db, "INSERT INTO events (ts, provider, level, message) VALUES (?, ?, ?, ?);") { s in
            s.bind(1, nowSec)
            s.bind(2, provider)
            s.bind(3, level)
            s.bind(4, message)
            try s.stepDone()
        }
        let insertedID = sqlite3_last_insert_rowid(db)
        try Self.exec(db, "DELETE FROM events WHERE id <= (SELECT MAX(id) - 200 FROM events);")
        eventsCache.insert(ActivityEvent(id: insertedID, time: Date(timeIntervalSince1970: TimeInterval(nowSec)), provider: provider, level: level, message: message), at: 0)
        if eventsCache.count > 200 { eventsCache.removeLast(eventsCache.count - 200) }
    }

    public func get(_ key: String) -> String? { kvCache[key] }

    public func set(_ key: String, value: String) throws {
        if kvCache[key] == value { return }
        let payload = (isSensitiveKey(key) && !value.isEmpty) ? try box.seal(value) : value
        let sql = "INSERT INTO kv_store (key, value, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at;"
        try Self.withStmt(try requireDB(), sql) { s in
            s.bind(1, key)
            s.bind(2, payload)
            s.bind(3, Int64(Date().timeIntervalSince1970))
            try s.stepDone()
        }
        kvCache[key] = value
    }

    public func delete(_ key: String) throws {
        try Self.withStmt(try requireDB(), "DELETE FROM kv_store WHERE key = ?;") { s in
            s.bind(1, key)
            try s.stepDone()
        }
        kvCache.removeValue(forKey: key)
    }

    public func keys() -> [String] { kvCache.keys.sorted() }

    public func getInt(_ key: String, defaultValue: Int64) -> Int64 {
        kvCache[key].flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? defaultValue
    }

    public func allSettingsSnapshot() -> [String: String] { kvCache }

    // MARK: - Schema, Migrations & Cache Warmup

    private func requireDB() throws -> OpaquePointer {
        guard let db = dbBox.pointer else { throw SQLiteStoreError.closed }
        return db
    }

    private static func initSchema(_ db: OpaquePointer) throws {
        try exec(db, """
            CREATE TABLE IF NOT EXISTS quota_snapshots (
                provider TEXT NOT NULL, metric TEXT NOT NULL, label TEXT NOT NULL,
                remaining REAL NOT NULL DEFAULT 0, total REAL NOT NULL DEFAULT 0,
                unit TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '',
                kind TEXT NOT NULL DEFAULT '', account TEXT NOT NULL DEFAULT '',
                series TEXT NOT NULL DEFAULT '', reset_at INTEGER,
                status TEXT NOT NULL DEFAULT 'ok', updated_at INTEGER NOT NULL,
                PRIMARY KEY (provider, metric)
            );
            CREATE TABLE IF NOT EXISTS provider_runs (
                provider TEXT PRIMARY KEY, status TEXT NOT NULL DEFAULT 'idle',
                error TEXT NOT NULL DEFAULT '', last_run INTEGER, next_run INTEGER, duration_ms INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL,
                provider TEXT NOT NULL, level TEXT NOT NULL, message TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS kv_store (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts DESC);
            """)
        for col in ["note", "kind", "account", "series"] {
            _ = sqlite3_exec(db, "ALTER TABLE quota_snapshots ADD COLUMN \(col) TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        }
        dropRetiredKeys(db)
    }

    private static func dropRetiredKeys(_ db: OpaquePointer) {
        let placeholders = Array(repeating: "?", count: retiredKeys.count).joined(separator: ",")
        try? withStmt(db, "DELETE FROM kv_store WHERE key IN (\(placeholders));") { s in
            for (idx, k) in retiredKeys.enumerated() { s.bind(Int32(idx + 1), k) }
            try s.stepDone()
        }
        for pattern in retiredKeyPatterns {
            try? withStmt(db, #"DELETE FROM kv_store WHERE key LIKE ? ESCAPE '\';"#) { s in
                s.bind(1, pattern)
                try s.stepDone()
            }
        }
    }

    private static func loadAllCaches(
        _ db: OpaquePointer, box: SecretBox, kv: inout [String: String],
        snapshots: inout [String: [QuotaSnapshot]], runs: inout [String: ProviderRunState], events: inout [ActivityEvent]
    ) throws {
        try withStmt(db, "SELECT key, value FROM kv_store;") { s in
            while s.stepRow() { if let plain = try? box.open(s.string(1)) { kv[s.string(0)] = plain } }
        }
        try withStmt(db, "SELECT provider, metric, label, remaining, total, unit, note, kind, account, series, reset_at, status, updated_at FROM quota_snapshots ORDER BY provider, label, metric;") { s in
            while s.stepRow() {
                let provider = s.string(0), seriesRaw = s.string(9)
                let series = seriesRaw.isEmpty ? [] : ((try? JSONCoding.decode([QuotaSeries].self, from: seriesRaw)) ?? [])
                snapshots[provider, default: []].append(QuotaSnapshot(
                    provider: provider, metric: s.string(1), label: s.string(2), remaining: s.double(3), total: s.double(4),
                    unit: s.string(5), note: s.string(6), kind: s.string(7), account: s.string(8), series: series,
                    resetAt: s.date(10), status: QuotaStatus(rawValue: s.string(11)) ?? .ok,
                    updatedAt: Date(timeIntervalSince1970: TimeInterval(s.int64(12)))
                ))
            }
        }
        try withStmt(db, "SELECT provider, status, error, last_run, next_run, duration_ms FROM provider_runs ORDER BY provider;") { s in
            while s.stepRow() {
                let p = s.string(0)
                runs[p] = ProviderRunState(provider: p, status: QuotaStatus(rawValue: s.string(1)) ?? .idle, error: s.string(2), lastRun: s.date(3), nextRun: s.date(4), durationMS: s.int64(5))
            }
        }
        try withStmt(db, "SELECT id, ts, provider, level, message FROM events ORDER BY id DESC LIMIT 200;") { s in
            while s.stepRow() {
                events.append(ActivityEvent(id: s.int64(0), time: Date(timeIntervalSince1970: TimeInterval(s.int64(1))), provider: s.string(2), level: s.string(3), message: s.string(4)))
            }
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw SQLiteStoreError.executeFailed(msg)
        }
    }

    private static func withStmt<T>(_ db: OpaquePointer, _ sql: String, _ body: (SQLiteStmt) throws -> T) throws -> T {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &raw, nil) == SQLITE_OK, let raw else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(raw) }
        return try body(SQLiteStmt(db: db, handle: raw))
    }

    private static func unixSec(_ date: Date?) -> Int64? { date.map { Int64($0.timeIntervalSince1970) } }

    private static func runEqual(_ a: ProviderRunState, _ b: ProviderRunState) -> Bool {
        a.provider == b.provider && a.status == b.status && a.error == b.error
            && unixSec(a.lastRun) == unixSec(b.lastRun) && unixSec(a.nextRun) == unixSec(b.nextRun) && a.durationMS == b.durationMS
    }

    private static func snapshotsEqual(_ a: [QuotaSnapshot], _ b: [QuotaSnapshot]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a.sorted { $0.metric < $1.metric }, b.sorted { $0.metric < $1.metric }).allSatisfy { x, y in
            x.provider == y.provider && x.metric == y.metric && x.label == y.label
                && x.remaining == y.remaining && x.total == y.total && x.unit == y.unit
                && x.note == y.note && x.kind == y.kind && x.account == y.account && x.series == y.series && x.status == y.status
                && unixSec(x.resetAt) == unixSec(y.resetAt) && unixSec(x.updatedAt) == unixSec(y.updatedAt)
        }
    }
}
