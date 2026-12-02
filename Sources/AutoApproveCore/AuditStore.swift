import Foundation
import CSQLite

public final class AuditStore {
    private var db: OpaquePointer?
    private let connectionLock = NSRecursiveLock()
    private var statements: [String: OpaquePointer] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw AppError.message("승인 기록 데이터베이스를 열지 못했습니다.") }
        sqlite3_busy_timeout(db, readOnly ? 1000 : 250)
        if !readOnly {
            try execute("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, date REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS events_date ON events(date DESC, id DESC); CREATE TABLE IF NOT EXISTS claude_hooks (id TEXT PRIMARY KEY, logical_id TEXT, expires REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX IF NOT EXISTS claude_hooks_logical ON claude_hooks(logical_id);")
        }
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

    public func history(search: String = "", result: AuditResult? = nil, through: Date = Date(), offset: Int = 0, limit: Int = 100) throws -> AuditPage {
        connectionLock.lock(); defer { connectionLock.unlock() }
        var conditions = ["date <= ?"]
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            let fields = ["summary", "request", "answer", "outcome", "source", "tool", "sessionID", "context.cwd", "context.agent", "context.tty", "context.pid"]
            conditions.append("(" + fields.map { "COALESCE(json_extract(json, '$.\($0)'), '') LIKE ?2 ESCAPE '\\'" }.joined(separator: " OR ") + ")")
        }
        if let result {
            let outcome = "json_extract(json, '$.outcome')"
            switch result {
            case .delivered: conditions.append("\(outcome) IN ('승인 전달', '승인 입력 전달', '질문 응답 전달', '이어서 진행 요청 전달')")
            case .manual: conditions.append("\(outcome) = '터미널에서 확인'")
            case .queued: conditions.append("\(outcome) = '답변 대기열 등록'")
            case .review: conditions.append("\(outcome) NOT IN ('승인 전달', '승인 입력 전달', '질문 응답 전달', '이어서 진행 요청 전달', '터미널에서 확인', '답변 대기열 등록')")
            }
        }
        let predicate = conditions.joined(separator: " AND ")
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        func prepare(_ sql: String) throws -> OpaquePointer? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw AppError.message("저장된 승인 내역을 읽지 못했습니다.") }
            sqlite3_bind_double(statement, 1, through.timeIntervalSince1970)
            if !query.isEmpty { bind("%\(escaped)%", to: statement, at: 2) }
            return statement
        }
        let pageLimit = max(1, min(limit, 200))
        let pageOffset = max(0, offset)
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
