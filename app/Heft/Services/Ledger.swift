import Foundation
import SQLite3

enum LedgerState: String, Codable, Sendable {
    case moving, trashed, returning, returned, restoring, restored, emptying, emptied, failed

    var label: String {
        switch self {
        case .moving, .returning, .restoring, .emptying: "Needs inspection"
        case .trashed: "In Trash"
        case .returned: "Returned to original location"
        case .restored: "Restored"
        case .emptied: "Emptied"
        case .failed: "Failed"
        }
    }
}

struct LedgerItem: Codable, Identifiable, Sendable {
    var id = UUID()
    let batch: UUID
    let date: Date
    let originalPath: String
    let allocatedBytes: UInt64
    let ruleID: String
    let originalIdentity: PathIdentity
    var trashPath: String?
    var trashedIdentity: PathIdentity?
    var restoredPath: String?
    var reclaimEstimate: UInt64?
    var moveTrashDirectory: String?
    var moveTrashIdentity: PathIdentity?
    var moveSourceParentIdentity: PathIdentity?
    var requiresMoveRecovery: Bool?
    var actionSnapshot: TrashSnapshot?
    var state: LedgerState = .moving

    var canEmpty: Bool { state == .trashed && requiresMoveRecovery != true }
}

struct DirectorySample: Codable, Sendable {
    let path: String
    let allocatedBytes: UInt64
    let fileCount: UInt64
}

struct DirectoryGrowth: Identifiable, Sendable, Equatable {
    var id: String { path }
    let path: String
    let added: UInt64
}

struct HistoryData: Sendable {
    var volumes: [VolumeReading] = []
    var growth: [DirectoryGrowth] = []
    var newlySampled: [DirectorySample] = []
    var hasComparableScans = false
}

final class Ledger {
    private let database: OpaquePointer
    private static let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
                == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw OperationError("Heft could not open its local history database.")
        }
        database = handle
        sqlite3_busy_timeout(database, 2000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        try execute("""
            CREATE TABLE IF NOT EXISTS ledger (
                id TEXT PRIMARY KEY, ts REAL NOT NULL, payload BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS ledger_by_date ON ledger(ts DESC);
            CREATE TABLE IF NOT EXISTS volume_samples (
                ts REAL PRIMARY KEY, payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS dir_snapshots (
                ts REAL PRIMARY KEY, roots BLOB NOT NULL, payload BLOB NOT NULL
            );
            """)
    }

    deinit { sqlite3_close(database) }

    func save(_ item: LedgerItem) throws {
        try statement("""
            INSERT INTO ledger (id, ts, payload) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
            """) { stmt in
            try check(sqlite3_bind_text(stmt, 1, item.id.uuidString, -1, Self.copy))
            try check(sqlite3_bind_double(stmt, 2, item.date.timeIntervalSince1970))
            try bind(JSONEncoder().encode(item), to: stmt, at: 3)
            try finish(stmt)
        }
    }

    func item(id: UUID) throws -> LedgerItem? {
        try statement("SELECT payload FROM ledger WHERE id = ?") { stmt in
            try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.copy))
            return try rows(LedgerItem.self, in: stmt).first
        }
    }

    func entries(before: Date? = nil, limit: Int = 300) throws -> [LedgerItem] {
        try statement("SELECT payload FROM ledger WHERE ts < ? ORDER BY ts DESC, rowid DESC LIMIT ?") { stmt in
            try check(sqlite3_bind_double(stmt, 1, before?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude))
            try check(sqlite3_bind_int(stmt, 2, Int32(clamping: limit)))
            return try rows(LedgerItem.self, in: stmt)
        }
    }

    func save(_ sample: VolumeReading) throws {
        try statement("INSERT OR IGNORE INTO volume_samples (ts, payload) VALUES (?, ?)") { stmt in
            try check(sqlite3_bind_double(stmt, 1, sample.date.timeIntervalSince1970))
            try bind(JSONEncoder().encode(sample), to: stmt, at: 2)
            try finish(stmt)
        }
        try execute("DELETE FROM volume_samples WHERE ts < unixepoch() - 30 * 86400")
    }

    func save(directories: [DirectorySample], roots: [String]) throws {
        try statement("INSERT INTO dir_snapshots (ts, roots, payload) VALUES (?, ?, ?)") { stmt in
            try check(sqlite3_bind_double(stmt, 1, Date.now.timeIntervalSince1970))
            try bind(JSONEncoder().encode(roots.sorted()), to: stmt, at: 2)
            try bind(JSONEncoder().encode(Array(directories.prefix(100))), to: stmt, at: 3)
            try finish(stmt)
        }
        try execute("""
            DELETE FROM dir_snapshots WHERE ts IN
            (SELECT ts FROM dir_snapshots ORDER BY ts DESC LIMIT -1 OFFSET 120)
            """)
    }

    func history(roots: [String]) throws -> HistoryData {
        let volumes = try statement("""
            SELECT payload FROM volume_samples ORDER BY ts DESC LIMIT 44640
            """) { try rows(VolumeReading.self, in: $0) }
        let scans = try statement("""
            SELECT payload FROM dir_snapshots WHERE roots = ? ORDER BY ts DESC LIMIT 2
            """) { stmt in
            try bind(JSONEncoder().encode(roots.sorted()), to: stmt, at: 1)
            return try rows([DirectorySample].self, in: stmt)
        }
        guard scans.count == 2 else { return .init(volumes: volumes.reversed()) }
        let previous = Dictionary(scans[1].map { ($0.path, $0.allocatedBytes) }, uniquingKeysWith: max)
        let growth = scans[0].compactMap { sample -> DirectoryGrowth? in
            guard let prior = previous[sample.path], sample.allocatedBytes > prior else { return nil }
            return .init(path: sample.path, added: sample.allocatedBytes - prior)
        }
        let newlySampled = scans[0].filter { previous[$0.path] == nil }
        return .init(volumes: volumes.reversed(), growth: growth.sorted { $0.added > $1.added },
                     newlySampled: newlySampled.sorted { $0.allocatedBytes > $1.allocatedBytes },
                     hasComparableScans: true)
    }

    private func rows<T: Decodable>(_ type: T.Type, in stmt: OpaquePointer) throws -> [T] {
        let decoder = JSONDecoder()
        var records: [T] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return records }
            guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { throw failure }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            records.append(try decoder.decode(type, from: data))
        }
    }

    private func statement<T>(_ sql: String, _ run: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &stmt, nil))
        guard let stmt else { throw failure }
        defer { sqlite3_finalize(stmt) }
        return try run(stmt)
    }

    private func bind(_ data: Data, to stmt: OpaquePointer, at index: Int32) throws {
        try data.withUnsafeBytes {
            try check(sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), Self.copy))
        }
    }

    private func finish(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw failure }
    }

    private var failure: OperationError {
        .init("Heft’s local history database returned “\(String(cString: sqlite3_errmsg(database)))”.")
    }
}
