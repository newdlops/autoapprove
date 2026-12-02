import Foundation
import CSQLite

/// Reserve before sending input. SQLite serializes reservations even if a
/// replacement listener opens the same store while the old listener drains.
actor RemoteReceipts {
    struct Receipt: Codable, Sendable {
        let id: String, fingerprint: String
        var response: Data?
        var status: Int?
    }
    private let directory: URL
    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var unavailable: RemoteHTTPError { RemoteHTTPError(503, "원격 요청 기록을 저장하거나 확인하지 못했습니다.") }

    init(directory: URL) { self.directory = directory }
    deinit { sqlite3_close(database) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw unavailable }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else { throw unavailable }
        defer { sqlite3_finalize(pointer) }
        return try body(pointer)
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func open() throws {
        guard database == nil else { return }
        let path = directory.appendingPathComponent("web-requests.sqlite").path
        do {
            guard sqlite3_open_v2(path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw unavailable }
            guard chmod(path, 0o600) == 0 else { throw unavailable }
            sqlite3_busy_timeout(database, 2000)
            try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON")
            try transaction {
                try execute("CREATE TABLE IF NOT EXISTS receipts(id TEXT UNIQUE NOT NULL, fingerprint TEXT NOT NULL, response BLOB, status INTEGER)")
                let migrated = try statement("PRAGMA user_version") { sqlite3_step($0) == SQLITE_ROW && sqlite3_column_int($0, 0) == 1 }
                if !migrated {
                    let legacy = directory.appendingPathComponent("web-requests.json")
                    if FileManager.default.fileExists(atPath: legacy.path) {
                        // Keep the original file for recovery, including malformed legacy data.
                        let entries = try? JSONDecoder().decode([Receipt].self, from: Data(contentsOf: legacy))
                        for entry in entries ?? [] {
                            try insert(entry, migrating: true)
                        }
                    }
                    try execute("PRAGMA user_version=1")
                }
            }
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    private func bind(_ body: Data?, to stmt: OpaquePointer, at index: Int32) throws {
        guard let body else { return }
        let result = body.isEmpty ? sqlite3_bind_zeroblob(stmt, index, 0) :
            body.withUnsafeBytes { sqlite3_bind_blob64(stmt, index, $0.baseAddress, UInt64($0.count), transient) }
        guard result == SQLITE_OK else { throw unavailable }
    }
    private func insert(_ entry: Receipt, migrating: Bool = false) throws {
        let insert = migrating ? "INSERT OR IGNORE" : "INSERT"
        try statement("\(insert) INTO receipts(id,fingerprint,response,status) VALUES(?,?,?,?)") { stmt in
            guard sqlite3_bind_text(stmt, 1, entry.id, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 2, entry.fingerprint, -1, transient) == SQLITE_OK else { throw unavailable }
            try bind(entry.response, to: stmt, at: 3)
            if let status = entry.status { sqlite3_bind_int(stmt, 4, Int32(status)) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw unavailable }
        }
    }
    func lookup(_ id: String) throws -> Receipt? {
        try open()
        return try statement("SELECT fingerprint,response,status FROM receipts WHERE id=?") { stmt in
            guard sqlite3_bind_text(stmt, 1, id, -1, transient) == SQLITE_OK else { throw unavailable }
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW, let fingerprint = sqlite3_column_text(stmt, 0) else { throw unavailable }
            let blob = sqlite3_column_blob(stmt, 1)
            let body = blob.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 1))) }
                ?? (sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : Data())
            let status = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 2))
            return Receipt(id: id, fingerprint: String(cString: fingerprint), response: body, status: status)
        }
    }
    func reserve(_ id: String, fingerprint: String) throws -> Receipt? {
        try open()
        return try transaction {
            if let prior = try lookup(id) { return prior }
            try insert(Receipt(id: id, fingerprint: fingerprint))
            // In-flight requests must survive eviction so retries cannot replay.
            try execute("DELETE FROM receipts WHERE rowid IN (SELECT rowid FROM receipts WHERE response IS NOT NULL ORDER BY rowid LIMIT MAX(0,(SELECT COUNT(*) FROM receipts)-1024))")
            return nil
        }
    }
    func finish(_ id: String, status: Int, body: Data) throws {
        try open()
        try statement("UPDATE receipts SET response=?,status=? WHERE id=?") { stmt in
            try bind(body, to: stmt, at: 1)
            guard sqlite3_bind_int(stmt, 2, Int32(status)) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 3, id, -1, transient) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw unavailable }
        }
    }
}
