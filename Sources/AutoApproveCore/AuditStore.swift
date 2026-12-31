import Foundation
import CSQLite

public final class AuditStore {
    private var db: OpaquePointer?
    private let connectionLock = NSRecursiveLock()
    private var statements: [String: OpaquePointer] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    let databasePath: String
    private(set) var engineOpenedFileIdentity: (dev: UInt64, ino: UInt64)?
    private(set) var engineOpenedNonWALConverted: Bool = false
    private(set) var engineDatabaseUsedFallback: Bool = false

    public init(path: String, readOnly: Bool = false) throws {
        self.databasePath = path
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.") }
        sqlite3_busy_timeout(db, readOnly ? 1000 : 250)
        if !readOnly {
            try execute("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, date REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS events_date ON events(date DESC, id DESC); CREATE TABLE IF NOT EXISTS claude_hooks (id TEXT PRIMARY KEY, logical_id TEXT, expires REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS claude_hooks_logical ON claude_hooks(logical_id);")
        }
    }

    private static let engineSchemaSQL = "CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, date REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS events_date ON events(date DESC, id DESC); CREATE TABLE IF NOT EXISTS claude_hooks (id TEXT PRIMARY KEY, logical_id TEXT, expires REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS claude_hooks_logical ON claude_hooks(logical_id);"

    private func isWALModeLocked() -> Bool {
        var modeStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &modeStmt, nil) == SQLITE_OK, let modeStmt else { return false }
        defer { sqlite3_finalize(modeStmt) }
        guard sqlite3_step(modeStmt) == SQLITE_ROW,
              let raw = sqlite3_column_text(modeStmt, 0) else { return false }
        return String(cString: raw).lowercased() == "wal"
    }

    private enum EngineSchemaClassification {
        case empty
        case complete
        case partialAutoApprove
        case foreign
    }

    private func tableColumnsLocked(_ table: String) -> [(name: String, type: String, notnull: Int32, pk: Int32)]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        var cols: [(name: String, type: String, notnull: Int32, pk: Int32)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let rawName = sqlite3_column_text(stmt, 1) else { return nil }
            let name = String(cString: rawName).lowercased()
            let type = sqlite3_column_text(stmt, 2).map { String(cString: $0).uppercased() } ?? ""
            let notnull = sqlite3_column_int(stmt, 3)
            let pk = sqlite3_column_int(stmt, 5)
            cols.append((name, type, notnull, pk))
        }
        return cols
    }

    private func classifyEngineSchemaLocked() -> EngineSchemaClassification {
        let coreTables: Set<String> = ["settings", "events", "claude_hooks"]
        let expectedColumns: [String: [(name: String, type: String, notnull: Int32, pk: Int32)]] = [
            "settings": [
                ("key", "TEXT", 0, 1),
                ("value", "TEXT", 1, 0)
            ],
            "events": [
                ("id", "TEXT", 0, 1),
                ("date", "REAL", 1, 0),
                ("json", "TEXT", 1, 0)
            ],
            "claude_hooks": [
                ("id", "TEXT", 0, 1),
                ("logical_id", "TEXT", 0, 0),
                ("expires", "REAL", 1, 0),
                ("json", "TEXT", 1, 0)
            ],
            "codex_migration_journals": [
                ("id", "TEXT", 1, 1),
                ("revision", "INTEGER", 1, 0),
                ("terminal", "INTEGER", 1, 0),
                ("json", "BLOB", 1, 0)
            ],
            "codex_migration_thread_owners": [
                ("thread_id", "TEXT", 1, 1),
                ("revision", "INTEGER", 1, 0),
                ("json", "BLOB", 1, 0)
            ]
        ]
        let expectedIndexes: [String: String] = [
            "events_date": "events",
            "claude_hooks_logical": "claude_hooks"
        ]
        var tblStmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            -1,
            &tblStmt,
            nil
        ) == SQLITE_OK, let tblStmt else { return .foreign }
        var tables: Set<String> = []
        while sqlite3_step(tblStmt) == SQLITE_ROW {
            guard let raw = sqlite3_column_text(tblStmt, 0) else { sqlite3_finalize(tblStmt); return .foreign }
            tables.insert(String(cString: raw))
        }
        sqlite3_finalize(tblStmt)
        if tables.isEmpty {
            var countStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sqlite_master", -1, &countStmt, nil) == SQLITE_OK, let countStmt else { return .foreign }
            let totalObjects = sqlite3_step(countStmt) == SQLITE_ROW ? sqlite3_column_int(countStmt, 0) : -1
            sqlite3_finalize(countStmt)
            var pageStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA page_count", -1, &pageStmt, nil) == SQLITE_OK, let pageStmt else { return .foreign }
            let pages = sqlite3_step(pageStmt) == SQLITE_ROW ? sqlite3_column_int(pageStmt, 0) : -1
            sqlite3_finalize(pageStmt)
            return (totalObjects == 0 && pages == 0) ? .empty : .foreign
        }
        for table in tables {
            guard let expected = expectedColumns[table],
                  let actual = tableColumnsLocked(table),
                  actual.count == expected.count,
                  zip(actual, expected).allSatisfy({ $0.0 == $0.1 }) else {
                return .foreign
            }
        }
        var idxStmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT name, tbl_name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_autoindex_%'",
            -1,
            &idxStmt,
            nil
        ) == SQLITE_OK, let idxStmt else { return .foreign }
        var indexes: [String: String] = [:]
        while sqlite3_step(idxStmt) == SQLITE_ROW {
            guard let rawName = sqlite3_column_text(idxStmt, 0),
                  let rawTbl = sqlite3_column_text(idxStmt, 1) else {
                sqlite3_finalize(idxStmt)
                return .foreign
            }
            let name = String(cString: rawName)
            let tbl = String(cString: rawTbl)
            guard expectedIndexes[name] == tbl else {
                sqlite3_finalize(idxStmt)
                return .foreign
            }
            indexes[name] = tbl
        }
        sqlite3_finalize(idxStmt)
        if coreTables.isSubset(of: tables) && indexes.count == expectedIndexes.count {
            return .complete
        }
        // Only classify a partial DB as an AutoApprove DB when an AutoApprove-specific table
        // (`claude_hooks` or `events`) is present with its exact column schema and zero foreign
        // objects exist. A third-party DB containing only a generic `settings` table stays `.foreign`.
        if tables.contains("claude_hooks") || tables.contains("events") {
            return .partialAutoApprove
        }
        return .foreign
    }

    private func openVerifiedExistingEngineDB(
        path: String,
        preIdentity: (dev: UInt64, ino: UInt64),
        allowWALTableRepair: Bool
    ) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db); db = nil }
            throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.")
        }
        sqlite3_busy_timeout(db, 250)
        guard let midIdentity = Self.agyTargetIdentity(at: path),
              midIdentity.dev == preIdentity.dev, midIdentity.ino == preIdentity.ino else {
            sqlite3_close(db); db = nil
            throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
        }
        let schema = classifyEngineSchemaLocked()
        let wal = isWALModeLocked()
        switch (wal, schema) {
        case (true, .complete):
            // Already-complete WAL AutoApprove DB: perform ZERO writes on open.
            break
        case (_, .empty):
            // 0-byte / completely empty SQLite file (e.g. interrupted initial creation): contains
            // zero foreign data; initialize WAL + AutoApprove schema cleanly so app startup never breaks.
            guard let beforeInit = Self.agyTargetIdentity(at: path),
                  beforeInit.dev == preIdentity.dev, beforeInit.ino == preIdentity.ino else {
                sqlite3_close(db); db = nil
                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
            }
            try execute("PRAGMA journal_mode=WAL; " + Self.engineSchemaSQL)
            guard isWALModeLocked() else {
                sqlite3_close(db); db = nil
                throw AppError.message("승인 기록 데이터베이스 형식이 올바르지 않습니다.")
            }
            engineOpenedNonWALConverted = true
        case (false, .complete):
            // Complete AutoApprove schema in a non-WAL journal mode: convert to WAL just like the
            // public initializer so non-agy startup never regresses, while recording conversion so
            // agy can isolate any unexpected non-WAL state without blocking Codex/Claude startup.
            guard let beforeWAL = Self.agyTargetIdentity(at: path),
                  beforeWAL.dev == preIdentity.dev, beforeWAL.ino == preIdentity.ino else {
                sqlite3_close(db); db = nil
                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
            }
            try execute("PRAGMA journal_mode=WAL;")
            guard isWALModeLocked() else {
                sqlite3_close(db); db = nil
                throw AppError.message("승인 기록 데이터베이스 형식이 올바르지 않습니다.")
            }
            engineOpenedNonWALConverted = true
        case (let isWAL, .partialAutoApprove) where allowWALTableRepair:
            // Repair missing tables on a verified partial AutoApprove DB (exact `claude_hooks` or `events`
            // column schema present, zero foreign tables/indexes). Convert non-WAL legacy DBs to WAL first,
            // then run DDL inside `BEGIN IMMEDIATE` checking path identity before DDL and before `COMMIT`.
            if !isWAL {
                guard let beforeWAL = Self.agyTargetIdentity(at: path),
                      beforeWAL.dev == preIdentity.dev, beforeWAL.ino == preIdentity.ino else {
                    sqlite3_close(db); db = nil
                    throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
                }
                try execute("PRAGMA journal_mode=WAL;")
                guard isWALModeLocked() else {
                    sqlite3_close(db); db = nil
                    throw AppError.message("승인 기록 데이터베이스 형식이 올바르지 않습니다.")
                }
                engineOpenedNonWALConverted = true
            }
            try execute("BEGIN IMMEDIATE;")
            var committed = false
            defer { if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }
            guard let beforeDDL = Self.agyTargetIdentity(at: path),
                  beforeDDL.dev == preIdentity.dev, beforeDDL.ino == preIdentity.ino else {
                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
            }
            try execute(Self.engineSchemaSQL)
            guard let beforeCommit = Self.agyTargetIdentity(at: path),
                  beforeCommit.dev == preIdentity.dev, beforeCommit.ino == preIdentity.ino else {
                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
            }
            try execute("COMMIT;")
            committed = true
        default:
            // Foreign DB (including third-party DBs with only a generic `settings` table):
            // reject with ZERO writes.
            sqlite3_close(db); db = nil
            throw AppError.message("승인 기록 데이터베이스 형식이 올바르지 않습니다.")
        }
        guard let postIdentity = Self.agyTargetIdentity(at: path),
              postIdentity.dev == preIdentity.dev, postIdentity.ino == preIdentity.ino else {
            sqlite3_close(db); db = nil
            throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
        }
        self.engineOpenedFileIdentity = postIdentity
    }

    /// Engine-only initializer that creates brand-new databases via a private staging file + atomic
    /// `link(2)` (verifying the published path matches the staging inode) and opens all complete
    /// existing WAL databases with ZERO writes on `path`. Falls back cleanly only when the filesystem
    /// does not support hard links (`ENOTSUP`/`EXDEV`/`EPERM`/`EMLINK`) so non-agy startup never regresses.
    /// Uses SQLite APIs + `stat(2)` + `link(2)` only (never raw POSIX `open`/`close`/`lstat`),
    /// leaving public `AuditStore.init(path:readOnly:)` untouched.
    package init(engineDatabasePath path: String) throws {
        self.databasePath = path
        if let preIdentity = Self.agyTargetIdentity(at: path) {
            try openVerifiedExistingEngineDB(path: path, preIdentity: preIdentity, allowWALTableRepair: true)
            return
        }
        // Brand-new path: initialize WAL + schema in a private unique staging file, then publish
        // atomically with `link(2)` (fails with `EEXIST` if any file raced into `path`).
        // IMPORTANT: unlink `stagingPath` BEFORE opening `path` so macOS libsqlite3's vnode guard
        // never observes a hard-link unlink while the shared inode is open!
        let stagingPath = path + ".init.\(UUID().uuidString)"
        var stagingCleaned = false
        let cleanupStaging = {
            guard !stagingCleaned else { return }
            _ = unlink(stagingPath)
            _ = unlink(stagingPath + "-wal")
            _ = unlink(stagingPath + "-shm")
            stagingCleaned = true
        }
        defer { cleanupStaging() }
        var stageDB: OpaquePointer?
        guard sqlite3_open_v2(stagingPath, &stageDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let stageDB else {
            if let stageDB { sqlite3_close(stageDB) }
            throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.")
        }
        let stageSQL = "PRAGMA journal_mode=WAL; " + Self.engineSchemaSQL
        let execRC = sqlite3_exec(stageDB, stageSQL, nil, nil, nil)
        let closeRC = sqlite3_close(stageDB)
        guard execRC == SQLITE_OK, closeRC == SQLITE_OK,
              let stagingIdentity = Self.agyTargetIdentity(at: stagingPath) else {
            throw AppError.message("승인 기록 데이터베이스를 초기화하지 못했습니다.")
        }
        let linkRC = Darwin.link(stagingPath, path)
        let linkErr = linkRC == 0 ? 0 : errno
        cleanupStaging()
        if linkRC == 0 {
            guard let createdIdentity = Self.agyTargetIdentity(at: path),
                  createdIdentity.dev == stagingIdentity.dev, createdIdentity.ino == stagingIdentity.ino else {
                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
            }
            try openVerifiedExistingEngineDB(path: path, preIdentity: stagingIdentity, allowWALTableRepair: false)
            return
        }
        if linkErr == EEXIST {
            guard let existingIdentity = Self.agyTargetIdentity(at: path) else {
                throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.")
            }
            try openVerifiedExistingEngineDB(path: path, preIdentity: existingIdentity, allowWALTableRepair: false)
            return
        }
        if linkErr == ENOTSUP || linkErr == EXDEV || linkErr == EPERM || linkErr == EMLINK {
            if let existingIdentity = Self.agyTargetIdentity(at: path) {
                try openVerifiedExistingEngineDB(path: path, preIdentity: existingIdentity, allowWALTableRepair: false)
                return
            }
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                if db != nil { sqlite3_close(db); db = nil }
                throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.")
            }
            sqlite3_busy_timeout(db, 250)
            try execute("PRAGMA journal_mode=WAL; " + Self.engineSchemaSQL)
            engineDatabaseUsedFallback = true
            engineOpenedFileIdentity = Self.agyTargetIdentity(at: path)
            return
        }
        throw AppError.message("승인 기록 데이터베이스를 초기화하지 못했습니다.")
    }

    /// Reads the target file's `(st_dev, st_ino)` via `stat(2)` (following symlinks, never calling
    /// POSIX `open`/`close`, and only invoked by `agy`-specific persistence paths — never by `AuditStore.init`).
    static func agyTargetIdentity(at path: String) -> (dev: UInt64, ino: UInt64)? {
        guard !path.isEmpty, path != ":memory:" else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (UInt64(bitPattern: Int64(info.st_dev)), UInt64(info.st_ino))
    }

    /// Opens an existing `agy` database file WITHOUT `SQLITE_OPEN_CREATE` and without running
    /// schema mutations, verifying `stat(2)` target identity before and after opening.
    private init(existingAgyPath path: String, expectedIdentity: (dev: UInt64, ino: UInt64)?) throws {
        self.databasePath = path
        guard let before = Self.agyTargetIdentity(at: path),
              expectedIdentity == nil || (before.dev == expectedIdentity?.dev && before.ino == expectedIdentity?.ino) else {
            throw StrictReadError.identityMismatch
        }
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK else {
            if db != nil { sqlite3_close(db); db = nil }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { throw StrictReadError.busy }
            throw StrictReadError.identityMismatch
        }
        sqlite3_busy_timeout(db, 250)
        guard let after = Self.agyTargetIdentity(at: path),
              after.dev == before.dev, after.ino == before.ino else {
            sqlite3_close(db)
            db = nil
            throw StrictReadError.identityMismatch
        }
    }

    static func openExistingForAgy(path: String, expectedIdentity: (dev: UInt64, ino: UInt64)?) throws -> AuditStore {
        try AuditStore(existingAgyPath: path, expectedIdentity: expectedIdentity)
    }
    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    // The caller holds connectionLock until the row has been copied or the write completes.
    private func prepared(_ sql: String) -> OpaquePointer? {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        statements[sql] = statement
        return statement
    }

    private func release(_ statement: OpaquePointer) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AppError.message("설정 또는 승인 기록 저장에 실패했습니다.") }
    }
    private func bind(_ text: String, to statement: OpaquePointer?, at index: Int32) {
        sqlite3_bind_text(statement, index, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    private func eventData(from statement: OpaquePointer?) -> Data? {
        guard let text = sqlite3_column_text(statement, 0) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0 else { return nil }
        return Data(bytes: text, count: count)
    }
    public func value(_ key: String) -> String? {
        connectionLock.lock(); defer { connectionLock.unlock() }
        guard let statement = prepared("SELECT value FROM settings WHERE key = ?") else { return nil }
        defer { release(statement) }
        bind(key, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }
    enum StrictReadError: Error, LocalizedError {
        case busy
        case identityMismatch
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .busy: return "승인 기록 데이터베이스가 사용 중입니다."
            case .identityMismatch: return "다른 인스턴스가 agy 영속 상태를 갱신했습니다."
            case .failed(let message): return message
            }
        }
    }
    enum AgyUnsealResult {
        case unsealed
        case conflict
        case unreadable(String)
        case failed(String)
    }
    enum AgyAtomicWriteOutcome {
        case updated(storeID: String, writeNonce: String, digest: String, fileDev: UInt64, fileIno: UInt64)
        case postCommitBusy(storeID: String, writeNonce: String, digest: String, fileDev: UInt64, fileIno: UInt64)
        case conflict
        case unsealUnreadable(String)
        case unsealFailed(String)
    }
    enum AgySealOutcome {
        case sealed
        case conflict
    }
    enum OnDiskAgyState {
        case empty
        case populated(initFlag: String?, storeID: String?, writeNonce: String?, completed: String?, unconfirmed: String?, guards: String?)
        case unavailable
    }
    enum OnDiskMatchResult {
        case matched
        case mismatch
    }
    private static func strictValue(on handle: OpaquePointer, key: String) throws -> String? {
        var statement: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(handle, "SELECT value FROM settings WHERE key = ?", -1, &statement, nil)
        guard prepareRC == SQLITE_OK, let statement else {
            if prepareRC == SQLITE_BUSY || prepareRC == SQLITE_LOCKED { throw StrictReadError.busy }
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        if result == SQLITE_BUSY || result == SQLITE_LOCKED { throw StrictReadError.busy }
        guard result == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT else {
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        let byteCount = Int(sqlite3_column_bytes(statement, 0))
        if byteCount == 0 { return "" }
        guard let raw = sqlite3_column_text(statement, 0) else {
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        let data = Data(bytes: raw, count: byteCount)
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw StrictReadError.failed("승인 영수증 설정 형식이 올바르지 않습니다.")
        }
        return text
    }
    /// Opens `databasePath` strictly `SQLITE_OPEN_READONLY` (never creating or mutating any file,
    /// and never calling raw POSIX `open`/`close`) to verify that the live database file currently
    /// residing at `databasePath` matches the expected cryptographic `agyStoreID` + `agyWriteNonce` + digest.
    func readOnDiskAgyState() throws -> OnDiskAgyState {
        guard !databasePath.isEmpty, databasePath != ":memory:" else { return .unavailable }
        var probe: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &probe, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let probe else {
            if let probe { sqlite3_close(probe) }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { throw StrictReadError.busy }
            return .unavailable
        }
        defer { sqlite3_close(probe) }
        sqlite3_busy_timeout(probe, 250)
        do {
            let initFlag = try Self.strictValue(on: probe, key: "agyHookGuardsInitialized")
            let storeID = try Self.strictValue(on: probe, key: "agyStoreID")
            let writeNonce = try Self.strictValue(on: probe, key: "agyWriteNonce")
            let completed = try Self.strictValue(on: probe, key: "agyApprovalReceipts")
            let unconfirmed = try Self.strictValue(on: probe, key: "agyUnconfirmedReceipts")
            let guards = try Self.strictValue(on: probe, key: "agyHookGuards")
            if initFlag == nil && storeID == nil && writeNonce == nil && completed == nil && unconfirmed == nil && guards == nil {
                return .empty
            }
            return .populated(
                initFlag: initFlag,
                storeID: storeID,
                writeNonce: writeNonce,
                completed: completed,
                unconfirmed: unconfirmed,
                guards: guards
            )
        } catch StrictReadError.busy {
            throw StrictReadError.busy
        } catch {
            return .unavailable
        }
    }
    func verifyOnDiskAgyMatches(
        expectedStoreID: String,
        expectedNonce: String,
        expectedDigest: String,
        digestBuilder: (String, String, String, String, String) -> String
    ) throws -> OnDiskMatchResult {
        switch try readOnDiskAgyState() {
        case .populated(let initFlag, let storeID, let writeNonce, let completed, let unconfirmed, let guards):
            guard initFlag == "true",
                  let storeID, storeID == expectedStoreID,
                  let writeNonce, writeNonce == expectedNonce,
                  let completed, let unconfirmed, let guards,
                  digestBuilder(storeID, writeNonce, completed, unconfirmed, guards) == expectedDigest else {
                return .mismatch
            }
            return .matched
        case .empty, .unavailable:
            return .mismatch
        }
    }
    func verifyOnDiskAgyBaselineIsEmpty() throws -> OnDiskMatchResult {
        switch try readOnDiskAgyState() {
        case .empty: return .matched
        case .populated, .unavailable: return .mismatch
        }
    }
    private func strictValueLocked(_ key: String) throws -> String? {
        guard let statement = prepared("SELECT value FROM settings WHERE key = ?") else {
            let code = sqlite3_errcode(db)
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { throw StrictReadError.busy }
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        defer { release(statement) }
        bind(key, to: statement, at: 1)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        if result == SQLITE_BUSY || result == SQLITE_LOCKED { throw StrictReadError.busy }
        guard result == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT else {
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        let byteCount = Int(sqlite3_column_bytes(statement, 0))
        if byteCount == 0 { return "" }
        guard let raw = sqlite3_column_text(statement, 0) else {
            throw StrictReadError.failed("승인 영수증 설정을 읽지 못했습니다.")
        }
        let data = Data(bytes: raw, count: byteCount)
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw StrictReadError.failed("승인 영수증 설정 형식이 올바르지 않습니다.")
        }
        return text
    }
    /// Strict settings lookup that reads the full `sqlite3_column_bytes` byte range (rejecting embedded NULs
    /// and invalid UTF-8) and distinguishes an absent row (`nil`), transient busy/locked contention
    /// (`StrictReadError.busy`), and other SQLite read errors (`StrictReadError.failed`).
    func strictValue(_ key: String) throws -> String? {
        connectionLock.lock(); defer { connectionLock.unlock() }
        return try strictValueLocked(key)
    }
    private func strictExecuteLocked(_ sql: String, failureMessage: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        if rc == SQLITE_OK { return }
        if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { throw StrictReadError.busy }
        throw StrictReadError.failed(failureMessage)
    }
    private func strictSetLocked(_ key: String, _ value: String) throws {
        guard let statement = prepared("INSERT OR REPLACE INTO settings VALUES (?, ?)") else {
            let code = sqlite3_errcode(db)
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { throw StrictReadError.busy }
            throw StrictReadError.failed("설정을 저장하지 못했습니다.")
        }
        defer { release(statement) }
        bind(key, to: statement, at: 1); bind(value, to: statement, at: 2)
        let rc = sqlite3_step(statement)
        if rc == SQLITE_DONE { return }
        if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { throw StrictReadError.busy }
        throw StrictReadError.failed("설정을 저장하지 못했습니다.")
    }
    /// Atomically verifies the persisted 6-key `agy` state (`agyStoreID`, `agyWriteNonce`, receipts, guards)
    /// inside a `BEGIN IMMEDIATE` transaction and against a `SQLITE_OPEN_READONLY` probe of `databasePath`
    /// before unlinking the clean seal and committing new values with a fresh random `agyWriteNonce`.
    /// Post-commit `SQLITE_OPEN_READONLY` verification cryptographically proves `self` wrote to the
    /// live file currently at `databasePath` (without `lstat` TOCTOU or POSIX `open`/`close`).
    func compareAndSetAgyValues(
        completed: String,
        unconfirmed: String,
        guards: String,
        requireEmptyBaseline: Bool,
        expectedStoreID: String?,
        expectedNonce: String?,
        expectedDigest: String?,
        expectedFileIdentity: (dev: UInt64, ino: UInt64)? = nil,
        digestBuilder: (String, String, String, String, String) -> String,
        unsealBeforeWrite: () -> AgyUnsealResult
    ) throws -> AgyAtomicWriteOutcome {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try strictExecuteLocked("BEGIN IMMEDIATE", failureMessage: "설정 또는 승인 기록 저장을 시작하지 못했습니다.")
        var committed = false
        defer { if !committed { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        guard let preFileID = Self.agyTargetIdentity(at: databasePath),
              expectedFileIdentity == nil || (preFileID.dev == expectedFileIdentity?.dev && preFileID.ino == expectedFileIdentity?.ino) else {
            return .conflict
        }
        let existingInit = try strictValueLocked("agyHookGuardsInitialized")
        let existingStoreID = try strictValueLocked("agyStoreID")
        let existingNonce = try strictValueLocked("agyWriteNonce")
        let existingCompleted = try strictValueLocked("agyApprovalReceipts")
        let existingUnconfirmed = try strictValueLocked("agyUnconfirmedReceipts")
        let existingGuards = try strictValueLocked("agyHookGuards")
        let nextStoreID: String
        if requireEmptyBaseline {
            if existingInit != nil || existingStoreID != nil || existingNonce != nil ||
                existingCompleted != nil || existingUnconfirmed != nil || existingGuards != nil {
                return .conflict
            }
            guard try verifyOnDiskAgyBaselineIsEmpty() == .matched else {
                return .conflict
            }
            nextStoreID = UUID().uuidString
        } else {
            guard existingInit == "true",
                  let existingStoreID, !existingStoreID.isEmpty,
                  let existingNonce, !existingNonce.isEmpty,
                  let existingCompleted, let existingUnconfirmed, let existingGuards,
                  let expectedStoreID, existingStoreID == expectedStoreID,
                  let expectedNonce, existingNonce == expectedNonce,
                  let expectedDigest,
                  digestBuilder(existingStoreID, existingNonce, existingCompleted, existingUnconfirmed, existingGuards) == expectedDigest else {
                return .conflict
            }
            guard try verifyOnDiskAgyMatches(
                expectedStoreID: expectedStoreID,
                expectedNonce: expectedNonce,
                expectedDigest: expectedDigest,
                digestBuilder: digestBuilder
            ) == .matched else {
                return .conflict
            }
            nextStoreID = existingStoreID
        }
        let nextNonce = UUID().uuidString
        switch unsealBeforeWrite() {
        case .unsealed:
            break
        case .conflict:
            return .conflict
        case .unreadable(let message):
            return .unsealUnreadable(message)
        case .failed(let message):
            try strictSetLocked("agyStoreID", nextStoreID)
            try strictSetLocked("agyWriteNonce", nextNonce)
            try strictSetLocked("agyApprovalReceipts", completed)
            try strictSetLocked("agyUnconfirmedReceipts", unconfirmed)
            try strictSetLocked("agyHookGuards", guards)
            try strictSetLocked("agyHookGuardsInitialized", "seal_unremovable")
            try strictExecuteLocked("COMMIT", failureMessage: "agy 상태 무효화를 저장하지 못했습니다.")
            committed = true
            return .unsealFailed(message)
        }
        try strictSetLocked("agyStoreID", nextStoreID)
        try strictSetLocked("agyWriteNonce", nextNonce)
        try strictSetLocked("agyApprovalReceipts", completed)
        try strictSetLocked("agyUnconfirmedReceipts", unconfirmed)
        try strictSetLocked("agyHookGuards", guards)
        try strictSetLocked("agyHookGuardsInitialized", "true")
        try strictExecuteLocked("COMMIT", failureMessage: "설정 또는 승인 기록 저장에 실패했습니다.")
        committed = true
        guard let postFileID = Self.agyTargetIdentity(at: databasePath),
              postFileID.dev == preFileID.dev, postFileID.ino == preFileID.ino else {
            return .conflict
        }
        let newDigest = digestBuilder(nextStoreID, nextNonce, completed, unconfirmed, guards)
        do {
            guard try verifyOnDiskAgyMatches(
                expectedStoreID: nextStoreID,
                expectedNonce: nextNonce,
                expectedDigest: newDigest,
                digestBuilder: digestBuilder
            ) == .matched else {
                return .conflict
            }
            return .updated(storeID: nextStoreID, writeNonce: nextNonce, digest: newDigest, fileDev: postFileID.dev, fileIno: postFileID.ino)
        } catch StrictReadError.busy {
            return .postCommitBusy(storeID: nextStoreID, writeNonce: nextNonce, digest: newDigest, fileDev: postFileID.dev, fileIno: postFileID.ino)
        }
    }

    /// Acquires a `BEGIN IMMEDIATE` SQLite write lock to serialize against external SQLite writers,
    /// verifies target file identity (`stat(2)`), connection state, live `SQLITE_OPEN_READONLY`
    /// on-disk state matching `(expectedStoreID, expectedNonce, expectedDigest)`, and external marker
    /// absence, publishes the clean seal while holding the write lock, and re-verifies identity,
    /// on-disk DB state, and markers afterwards (rolling back the seal on any conflict or error).
    func sealAgyValuesIfMatching(
        expectedStoreID: String,
        expectedNonce: String,
        expectedDigest: String,
        expectedFileIdentity: (dev: UInt64, ino: UInt64)? = nil,
        digestBuilder: (String, String, String, String, String) -> String,
        verifyExternalMarkers: () throws -> Bool,
        publishSeal: () throws -> Void,
        verifyMarkersAfterSeal: () throws -> Bool,
        rollbackSealOnConflict: () -> Void
    ) throws -> AgySealOutcome {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try strictExecuteLocked("BEGIN IMMEDIATE", failureMessage: "agy 봉인 검증 잠금을 획득하지 못했습니다.")
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        guard let preFileID = Self.agyTargetIdentity(at: databasePath),
              expectedFileIdentity == nil || (preFileID.dev == expectedFileIdentity?.dev && preFileID.ino == expectedFileIdentity?.ino),
              try verifyExternalMarkers() else {
            return .conflict
        }
        let existingInit = try strictValueLocked("agyHookGuardsInitialized")
        let existingStoreID = try strictValueLocked("agyStoreID")
        let existingNonce = try strictValueLocked("agyWriteNonce")
        let existingCompleted = try strictValueLocked("agyApprovalReceipts")
        let existingUnconfirmed = try strictValueLocked("agyUnconfirmedReceipts")
        let existingGuards = try strictValueLocked("agyHookGuards")
        guard existingInit == "true",
              let existingStoreID, existingStoreID == expectedStoreID,
              let existingNonce, existingNonce == expectedNonce,
              let existingCompleted, let existingUnconfirmed, let existingGuards,
              digestBuilder(existingStoreID, existingNonce, existingCompleted, existingUnconfirmed, existingGuards) == expectedDigest else {
            return .conflict
        }
        guard try verifyOnDiskAgyMatches(
            expectedStoreID: expectedStoreID,
            expectedNonce: expectedNonce,
            expectedDigest: expectedDigest,
            digestBuilder: digestBuilder
        ) == .matched else {
            return .conflict
        }
        try publishSeal()
        do {
            let postIdentityOK: Bool
            if let postFileID = Self.agyTargetIdentity(at: databasePath),
               postFileID.dev == preFileID.dev, postFileID.ino == preFileID.ino {
                postIdentityOK = true
            } else {
                postIdentityOK = false
            }
            let onDiskOK = try verifyOnDiskAgyMatches(
                expectedStoreID: expectedStoreID,
                expectedNonce: expectedNonce,
                expectedDigest: expectedDigest,
                digestBuilder: digestBuilder
            ) == .matched
            let markersOK = try verifyMarkersAfterSeal()
            if !postIdentityOK || !onDiskOK || !markersOK {
                rollbackSealOnConflict()
                return .conflict
            }
            return .sealed
        } catch {
            rollbackSealOnConflict()
            throw error
        }
    }
    public func set(_ key: String, _ value: String) throws {
        connectionLock.lock(); defer { connectionLock.unlock() }
        guard let statement = prepared("INSERT OR REPLACE INTO settings VALUES (?, ?)") else { throw AppError.message("설정을 저장하지 못했습니다.") }
        defer { release(statement) }
        bind(key, to: statement, at: 1); bind(value, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw AppError.message("설정을 저장하지 못했습니다.") }
    }
    func discardSetting(_ key: String, matching value: String) throws {
        connectionLock.lock(); defer { connectionLock.unlock() }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "DELETE FROM settings WHERE key=? AND value=?", -1, &statement, nil) == SQLITE_OK else { throw AppError.message("이전 보호 상태를 정리하지 못했습니다.") }
        bind(key, to: statement, at: 1)
        bind(value, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw AppError.message("이전 보호 상태를 정리하지 못했습니다.") }
    }
    public func setValues(_ values: [String: String]) throws {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            for (key, value) in values { try set(key, value) }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    // Private migration authority. Reads distinguish an absent row from a read
    // failure; the general settings getter deliberately has weaker semantics.
    struct MigrationRow {let id:String,revision:Int,terminal:Bool,data:Data}
    func prepareMigrationJournal() throws {
        // Use a dedicated AuditStore connection for migrations. These flags are
        // connection-local; do not weaken the existing approval connection.
        // https://www.sqlite.org/pragma.html#pragma_fullfsync
        try execute("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; CREATE TABLE IF NOT EXISTS codex_migration_journals (id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL, terminal INTEGER NOT NULL, json BLOB NOT NULL)")
        var ownerTable:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='codex_migration_thread_owners'",-1,&ownerTable,nil)==SQLITE_OK else{throw AppError.message("대화 소유권 테이블을 확인하지 못했습니다.")}
        let ownerTableResult=sqlite3_step(ownerTable);sqlite3_finalize(ownerTable)
        guard ownerTableResult==SQLITE_ROW || ownerTableResult==SQLITE_DONE else{throw AppError.message("대화 소유권 테이블 조회에 실패했습니다.")}
        if ownerTableResult==SQLITE_DONE {
            guard try !migrationOwnershipExists() else{throw AppError.message("완료 이관의 소유권 기록이 없습니다. 빈 기록으로 다시 시작하지 않습니다.")}
            try execute("CREATE TABLE codex_migration_thread_owners (thread_id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL, json BLOB NOT NULL)")
        }
        for (pragma,expected) in [("synchronous",2),("fullfsync",1)] {
            var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
            guard sqlite3_prepare_v2(db,"PRAGMA "+pragma,-1,&statement,nil)==SQLITE_OK,
                  sqlite3_step(statement)==SQLITE_ROW,sqlite3_column_int(statement,0)==expected else{throw AppError.message("이관 저널 동기화를 확인하지 못했습니다.")}
        }
    }
    func migrationRows(id:String?=nil,activeOnly:Bool=false) throws ->[MigrationRow] {
        var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
        let sql="SELECT id,revision,terminal,json FROM codex_migration_journals"+(id != nil ? " WHERE id=?":activeOnly ? " WHERE terminal=0":"")+" ORDER BY id"
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{throw AppError.message("이관 저널을 읽지 못했습니다.")}
        if let id{bind(id,to:statement,at:1)}
        var rows:[MigrationRow]=[],totalBytes=0
        while true {
            let result=sqlite3_step(statement);if result==SQLITE_DONE{return rows}
            guard result==SQLITE_ROW,rows.count<512,sqlite3_column_type(statement,0)==SQLITE_TEXT,
                  sqlite3_column_type(statement,1)==SQLITE_INTEGER,sqlite3_column_type(statement,2)==SQLITE_INTEGER,
                  sqlite3_column_type(statement,3)==SQLITE_BLOB,
                  let key=sqlite3_column_text(statement,0),let bytes=sqlite3_column_blob(statement,3) else{throw AppError.message("이관 저널 형식을 확인하지 못했습니다.")}
            let size=Int(sqlite3_column_bytes(statement,3)),revision=sqlite3_column_int64(statement,1),terminal=sqlite3_column_int(statement,2)
            totalBytes+=max(0,size)
            guard size>0,size<=12*1024*1024,totalBytes<=32*1024*1024,revision>0,revision<=Int64(Int.max),[0,1].contains(terminal) else{throw AppError.message("이관 저널 범위를 확인하지 못했습니다.")}
            rows.append(.init(id:String(cString:key),revision:Int(revision),terminal:terminal==1,data:Data(bytes:bytes,count:size)))
        }
    }
    func saveMigrationRow(_ row:MigrationRow,expectedRevision:Int) throws {
        var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
        guard row.revision==expectedRevision+1,row.data.count<=12*1024*1024 else{throw AppError.message("이관 저널 순서가 바뀌었습니다.")}
        let sql=expectedRevision==0
            ? "INSERT INTO codex_migration_journals(id,revision,terminal,json) VALUES (?,?,?,?)"
            : "UPDATE codex_migration_journals SET revision=?,terminal=?,json=? WHERE id=? AND revision=?"
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{throw AppError.message("이관 저널을 저장하지 못했습니다.")}
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        if expectedRevision==0 {
            bind(row.id,to:statement,at:1);sqlite3_bind_int64(statement,2,Int64(row.revision));sqlite3_bind_int(statement,3,row.terminal ? 1:0)
            _=row.data.withUnsafeBytes{sqlite3_bind_blob(statement,4,$0.baseAddress,Int32(row.data.count),transient)}
        }else{
            sqlite3_bind_int64(statement,1,Int64(row.revision));sqlite3_bind_int(statement,2,row.terminal ? 1:0)
            _=row.data.withUnsafeBytes{sqlite3_bind_blob(statement,3,$0.baseAddress,Int32(row.data.count),transient)}
            bind(row.id,to:statement,at:4);sqlite3_bind_int64(statement,5,Int64(expectedRevision))
        }
        guard sqlite3_step(statement)==SQLITE_DONE,sqlite3_changes(db)==1 else{throw AppError.message("이관 저널 저장 또는 순서 검증에 실패했습니다.")}
    }
    struct MigrationOwnerRow {let id:String,revision:Int,data:Data}
    struct MigrationOwnerUpdate {let previous:MigrationOwnerRow?,next:MigrationOwnerRow}
    func migrationOwnershipExists(threadID:String?=nil)throws->Bool {
        var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
        let sql=threadID==nil
            ? "SELECT 1 FROM codex_migration_journals WHERE json_type(CAST(json AS TEXT),'$.ownership') IS NOT NULL LIMIT 1"
            : "SELECT 1 FROM codex_migration_journals AS journals,json_each(CAST(journals.json AS TEXT),'$.ownership') AS ownership WHERE json_extract(ownership.value,'$.threadID')=? LIMIT 1"
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{throw AppError.message("이관 소유권 이력을 확인하지 못했습니다.")}
        if let threadID{bind(threadID,to:statement,at:1)}
        let result=sqlite3_step(statement)
        guard result==SQLITE_ROW || result==SQLITE_DONE else{throw AppError.message("이관 소유권 이력 조회에 실패했습니다.")}
        return result==SQLITE_ROW
    }
    func migrationOwner(threadID:String)throws->MigrationOwnerRow? {
        var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
        guard sqlite3_prepare_v2(db,"SELECT thread_id,revision,json FROM codex_migration_thread_owners WHERE thread_id=?",-1,&statement,nil)==SQLITE_OK else{throw AppError.message("대화 소유권을 읽지 못했습니다.")}
        bind(threadID,to:statement,at:1)
        let result=sqlite3_step(statement);if result==SQLITE_DONE{return nil}
        guard result==SQLITE_ROW,sqlite3_column_type(statement,0)==SQLITE_TEXT,sqlite3_column_type(statement,1)==SQLITE_INTEGER,
              sqlite3_column_type(statement,2)==SQLITE_BLOB,let key=sqlite3_column_text(statement,0),let bytes=sqlite3_column_blob(statement,2) else{throw AppError.message("대화 소유권 형식을 확인하지 못했습니다.")}
        let size=Int(sqlite3_column_bytes(statement,2)),revision=sqlite3_column_int64(statement,1)
        guard size>0,size<=65536,revision>0,revision<Int64(Int.max) else{throw AppError.message("대화 소유권 범위를 확인하지 못했습니다.")}
        return .init(id:String(cString:key),revision:Int(revision),data:Data(bytes:bytes,count:size))
    }
    private func saveMigrationOwner(_ update:MigrationOwnerUpdate)throws {
        let previous=update.previous,next=update.next
        guard next.revision==(previous?.revision ?? 0)+1,next.data.count>0,next.data.count<=65536,
              previous.map({$0.id==next.id}) ?? true else{throw AppError.message("대화 소유권 순서가 바뀌었습니다.")}
        var statement:OpaquePointer?;defer{sqlite3_finalize(statement)}
        let sql=previous==nil ? "INSERT INTO codex_migration_thread_owners(thread_id,revision,json) VALUES (?,?,?)":"UPDATE codex_migration_thread_owners SET revision=?,json=? WHERE thread_id=? AND revision=? AND json=?"
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else{throw AppError.message("대화 소유권을 저장하지 못했습니다.")}
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        if let previous {
            sqlite3_bind_int64(statement,1,Int64(next.revision));_=next.data.withUnsafeBytes{sqlite3_bind_blob(statement,2,$0.baseAddress,Int32(next.data.count),transient)}
            bind(next.id,to:statement,at:3);sqlite3_bind_int64(statement,4,Int64(previous.revision))
            _=previous.data.withUnsafeBytes{sqlite3_bind_blob(statement,5,$0.baseAddress,Int32(previous.data.count),transient)}
        }else{
            bind(next.id,to:statement,at:1);sqlite3_bind_int64(statement,2,Int64(next.revision))
            _=next.data.withUnsafeBytes{sqlite3_bind_blob(statement,3,$0.baseAddress,Int32(next.data.count),transient)}
        }
        guard sqlite3_step(statement)==SQLITE_DONE,sqlite3_changes(db)==1 else{throw AppError.message("대화 소유권 저장 또는 비교에 실패했습니다.")}
    }
    func saveMigrationCompletion(_ row:MigrationRow,expectedRevision:Int,ownership:[MigrationOwnerUpdate])throws {
        guard row.terminal,!ownership.isEmpty,ownership.count<=512,Set(ownership.map{$0.next.id}).count==ownership.count else{throw AppError.message("이관 완료 범위를 확인하지 못했습니다.")}
        try execute("BEGIN IMMEDIATE");var committed=false;defer{if !committed{try? execute("ROLLBACK")}}
        try saveMigrationRow(row,expectedRevision:expectedRevision)
        for update in ownership {try saveMigrationOwner(update)}
        try execute("COMMIT");committed=true
    }
    public func append(_ event: AuditEvent) throws {
        _ = try writeEvent(event, insertOnly: false)
    }
    /// Save the audit row and its active screen identity together. Identical
    /// commands can recur after a confirmed return to work or an idle composer.
    func recordScreenGuard(_ event: AuditEvent, sessionID: String, identity: String) throws -> Bool {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK") } }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw AppError.message("승인창 판정을 저장하지 못했습니다.") }
        bind("screenGuardAudit:" + sessionID, to: statement, at: 1)
        bind(identity, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw AppError.message("승인창 판정을 저장하지 못했습니다.") }
        let changed = sqlite3_changes(db) > 0
        if changed { try append(event) }
        try execute("COMMIT")
        committed = true
        return changed
    }
    /// The one-time deletion decision and the receipt for its terminal input survive a restart together.
    func saveGroupDeletionReply(key: String, receipt: String, audit: AuditEvent) throws -> Bool {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK") } }
        try set(key, receipt)
        let inserted = try writeEvent(audit, insertOnly: true)
        try execute("COMMIT")
        committed = true
        return inserted
    }
    @discardableResult func writeEvent(_ event: AuditEvent, insertOnly: Bool) throws -> Bool {
        connectionLock.lock(); defer { connectionLock.unlock() }
        let data = try encoder.encode(event)
        let conflict = insertOnly ? "DO NOTHING" : "DO UPDATE SET json=excluded.json"
        guard let statement = prepared("INSERT INTO events VALUES (?, ?, ?) ON CONFLICT(id) " + conflict) else { throw AppError.message("승인 내역을 저장하지 못했습니다.") }
        defer { release(statement) }
        bind(event.id, to: statement, at: 1); sqlite3_bind_double(statement, 2, event.date.timeIntervalSince1970)
        bind(String(decoding: data, as: UTF8.self), to: statement, at: 3)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw AppError.message("승인 내역을 저장하지 못했습니다.") }
        return sqlite3_changes(db) > 0
    }
    func claudeHook(id: String? = nil, logicalID: String? = nil) throws -> ClaudeHookReceipt? {
        connectionLock.lock(); defer { connectionLock.unlock() }
        let column = id != nil ? "id" : "logical_id"
        guard let statement = prepared("SELECT json FROM claude_hooks WHERE \(column) = ? ORDER BY expires DESC LIMIT 1") else {
            throw AppError.message("Claude 응답 기록을 읽지 못했습니다.")
        }
        defer { release(statement) }
        bind(id ?? logicalID ?? "", to: statement, at: 1)
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw AppError.message("Claude 응답 기록을 읽지 못했습니다.") }
        return try decoder.decode(ClaudeHookReceipt.self, from: Data(String(cString: value).utf8))
    }
    /// The decision and its audit commit together before either is exposed to the helper.
    func saveClaudeHook(_ receipt: ClaudeHookReceipt) throws {
        connectionLock.lock(); defer { connectionLock.unlock() }
        let json = String(decoding: try encoder.encode(receipt), as: UTF8.self)
        try execute("BEGIN IMMEDIATE")
        do {
            guard let statement = prepared("INSERT OR REPLACE INTO claude_hooks VALUES (?, ?, ?, ?)") else { throw AppError.message("Claude 응답을 저장하지 못했습니다.") }
            defer { release(statement) }
            bind(receipt.id, to: statement, at: 1)
            if let logicalID = receipt.logicalID { bind(logicalID, to: statement, at: 2) } else { sqlite3_bind_null(statement, 2) }
            sqlite3_bind_double(statement, 3, receipt.expiresAt.timeIntervalSince1970)
            bind(json, to: statement, at: 4)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw AppError.message("Claude 응답을 저장하지 못했습니다.") }
            if let audit = receipt.audit { try append(audit) }
            try execute("DELETE FROM claude_hooks WHERE expires < \(Date().addingTimeInterval(-60).timeIntervalSince1970)")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func recent(limit: Int = 200) -> [AuditEvent] {
        connectionLock.lock(); defer { connectionLock.unlock() }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT json FROM events ORDER BY date DESC LIMIT ?", -1, &statement, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int(statement, 1, Int32(limit))
        var events: [AuditEvent] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let data = eventData(from: statement), let event = try? decoder.decode(AuditEvent.self, from: data) { events.append(event) }
        }
        return events
    }

    public func history(search: String = "", result: AuditResult? = nil, through: Date = Date(), offset: Int = 0, limit: Int = 100,
                        before: AuditCursor? = nil, countTotal: Bool = true) throws -> AuditPage {
        connectionLock.lock(); defer { connectionLock.unlock() }
        try Task.checkCancellation()
        // A dedicated reader owns this connection for the entire request.
        // Never interrupt a writer, hook receipt, or another window's query.
        sqlite3_progress_handler(db, 1024, { _ in Task.isCancelled ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        var conditions = ["date <= ?1"]
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            let fields = ["summary", "request", "answer", "outcome", "source", "tool", "sessionID", "context.cwd", "context.agent", "context.tty", "context.pid"]
            conditions.append("(" + fields.map { "COALESCE(json_extract(json, '$.\($0)'), '') LIKE ?2 ESCAPE '\\'" }.joined(separator: " OR ") + ")")
        }
        if let result { conditions.append(result.predicate("json_extract(json, '$.outcome')")) }
        let predicate = conditions.joined(separator: " AND ")
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        func prepare(_ sql: String) throws -> OpaquePointer? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
            sqlite3_bind_double(statement, 1, through.timeIntervalSince1970)
            if !query.isEmpty { bind("%\(escaped)%", to: statement, at: 2) }
            if let before, sqlite3_bind_parameter_count(statement) >= 4 {
                sqlite3_bind_double(statement, 3, before.date)
                bind(before.id, to: statement, at: 4)
            }
            return statement
        }
        let pageLimit = max(1, min(limit, 200))
        let pageOffset = max(0, offset)
        if !countTotal || before != nil {
            let seek = before == nil ? "" : " AND (date,id) < (?3,?4)"
            let skip = before == nil ? pageOffset : 0
            let sql = "SELECT json,date,id FROM events WHERE \(predicate)\(seek) ORDER BY date DESC,id DESC LIMIT \(pageLimit + 1) OFFSET \(skip)"
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            var events: [AuditEvent] = [], last: AuditCursor?
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW, events.count < pageLimit {
                try Task.checkCancellation()
                guard let data = eventData(from: statement), let id = sqlite3_column_text(statement, 2) else {
                    throw AppError.message("승인 내역에 읽을 수 없는 데이터가 있습니다.")
                }
                events.append(try decoder.decode(AuditEvent.self, from: data))
                last = AuditCursor(date: sqlite3_column_double(statement, 1), id: String(cString: id))
                status = sqlite3_step(statement)
            }
            try Task.checkCancellation()
            guard status == SQLITE_ROW || status == SQLITE_DONE else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
            let more = status == SQLITE_ROW
            let base = min(pageOffset, Int.max - pageLimit - 1)
            var total = base + events.count + (more ? 1 : 0)
            if countTotal {
                let count = try prepare("SELECT COUNT(*) FROM events WHERE \(predicate)")
                defer { sqlite3_finalize(count) }
                guard sqlite3_step(count) == SQLITE_ROW else { throw AppError.message("승인 내역의 건수를 읽지 못했습니다.") }
                total = Int(sqlite3_column_int64(count, 0))
            }
            return AuditPage(events: events, total: total, totalIsExact: countTotal || !more, last: last)
        }
        if !query.isEmpty {
            // Evaluate the JSON predicate once. Materialize keys only, then load the page's payloads.
            let sql = """
                WITH matches AS MATERIALIZED (SELECT rowid AS rid, date, id FROM events WHERE \(predicate)),
                page AS (SELECT * FROM matches ORDER BY date DESC, id DESC LIMIT \(pageLimit) OFFSET \(pageOffset))
                SELECT events.json, totals.n FROM (SELECT COUNT(*) AS n FROM matches) AS totals
                LEFT JOIN page ON 1 LEFT JOIN events ON events.rowid = page.rid
                ORDER BY page.date DESC, page.id DESC
                """
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            var events: [AuditEvent] = [], total = 0
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                total = Int(sqlite3_column_int64(statement, 1))
                if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                    guard let data = eventData(from: statement) else { throw AppError.message("승인 내역에 읽을 수 없는 데이터가 있습니다.") }
                    events.append(try decoder.decode(AuditEvent.self, from: data))
                }
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
            return AuditPage(events: events, total: total)
        }
        let count = try prepare("SELECT COUNT(*) FROM events WHERE \(predicate)")
        defer { sqlite3_finalize(count) }
        guard sqlite3_step(count) == SQLITE_ROW else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
        let total = Int(sqlite3_column_int64(count, 0))
        let statement = try prepare("SELECT json FROM events WHERE \(predicate) ORDER BY date DESC, id DESC LIMIT \(pageLimit) OFFSET \(pageOffset)")
        defer { sqlite3_finalize(statement) }
        var events: [AuditEvent] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            guard let data = eventData(from: statement) else { throw AppError.message("승인 내역에 읽을 수 없는 데이터가 있습니다.") }
            events.append(try decoder.decode(AuditEvent.self, from: data))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
        return AuditPage(events: events, total: total)
    }
}
