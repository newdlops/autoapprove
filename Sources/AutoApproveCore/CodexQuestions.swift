import Foundation
import CSQLite

public struct QuestionAutomation: Codable, Equatable {
    public enum Phase: String, Codable { case scheduled, paused, editing, cancelled, restored, duplicate, needsReview, unavailable }
    public var phase: Phase
    public var deadline: Date?
    public var answer: String?
    public init(phase: Phase, deadline: Date? = nil, answer: String? = nil) {
        self.phase = phase; self.deadline = deadline; self.answer = answer
    }
    public var canCancel: Bool { [.scheduled, .paused, .unavailable].contains(phase) }
}

public struct QueuedQuestion: Identifiable, Codable, Equatable {
    public var id: String
    public var threadID: String
    public var title: String
    public var options: [String]
    public var multiSelect: Bool? = nil
    public var reply: QuestionReply?
    public var automation: QuestionAutomation?
    /// A later unquoted message may already answer this question; keep it visible,
    /// but require a person to resolve it instead of guessing another answer.
    public var hasLaterUserMessage: Bool?
    /// Supplied only by the web inventory; cleanup must still recheck live state.
    public var cleanupToken: String? = nil
    public var isPastForCleanup: Bool {
        (hasLaterUserMessage == true || reply?.phase == .queued) && reply?.phase != .sending && reply?.phase != .uncertain
    }
    public func cleanupIdentity(sessionID: String) -> String {
        let fields = [sessionID,id,threadID,title,(multiSelect ?? false) ? "1":"0"] + options
        return PromptDetector.fingerprint(fields.map {String($0.utf8.count)+":"+$0}.joined())
    }
    public var needsAnswer: Bool { reply?.phase != .queued && reply?.phase != .sending }
    public var summary: String {
        ([title] + options.enumerated().map { "\($0.offset + 1). \($0.element)" }).joined(separator: "\n")
    }
    public init(id: String, threadID: String, title: String, options: [String] = []) {
        self.id = id; self.threadID = threadID; self.title = title; self.options = options
    }
    func isSameRequest(as other: QueuedQuestion) -> Bool {
        id == other.id && threadID == other.threadID && title == other.title && options == other.options
            && (multiSelect ?? false) == (other.multiSelect ?? false)
    }
    var titleIdentity: String {
        title.precomposedStringWithCanonicalMapping.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

public struct CodexQuestionUpdate {
    public var progressToken:String?=nil
    public var sessionID: String
    public var threadID: String?
    /// nil means the read did not succeed; [] is a successfully observed empty queue.
    public var questions: [QueuedQuestion]?
    public var error: String?
    public var turn: CodexTurnState?
    public var completionError: String?
    public var completionReadPending: Bool
    public init(sessionID: String, questions: [QueuedQuestion]? = [], error: String? = nil, turn: CodexTurnState? = nil, completionError: String? = nil, completionReadPending: Bool = false, threadID: String? = nil) {
        self.sessionID = sessionID; self.threadID = threadID; self.questions = questions; self.error = error
        self.turn = turn; self.completionError = completionError
        self.completionReadPending = completionReadPending
    }
}

/// The history projection exposes async questions, but no authoritative pending flag.
/// Resolve only a unique, exact quoted question followed by an answer. Ordinary input,
/// tool completion, compaction, and a new turn must not discard unanswered questions.
struct CodexQuestionProjection: Equatable {
    struct Question: Equatable { let title: String; let options: [String]; let multiSelect: Bool? }
    struct Reply: Equatable { let call: String; let index: Int; let title: String }
    enum Kind: Equatable {
        case asynchronous(id: String, questions: [Question?]?)
        case userMessage(answers: [String])
        case replies([Reply])
    }
    let kind: Kind
    var isAsynchronous: Bool { if case .asynchronous = kind { return true }; return false }
}

public enum CodexQuestionHistory {
    public struct Item {
        public var ordinal: Int64
        public var json: JSONObject
        public init(ordinal: Int64, json: JSONObject) { self.ordinal = ordinal; self.json = json }
    }
    /// Only question fields and quote matchers affect pending decisions. This
    /// private cache representation is never sent as user input or displayed.
    /// In particular, a long ordinary message needs only a nonempty-input flag.
    static func compactProjection(_ item: JSONObject) -> CodexQuestionProjection? {
        if item["type"] as? String == "agentMessage", item["delivery"] as? String == "async",
           let id = item["id"] as? String, !id.isEmpty {
            var questionsValue: [CodexQuestionProjection.Question?]?
            if let questions = item["questions"] as? [JSONObject] {
                // Preserve positions, including invalid questions: they are part
                // of the request ID. A missing array must still consume seenID.
                questionsValue = questions.map { question in
                    guard let title = question["title"] as? String, !normalized(title).isEmpty else { return nil }
                    return CodexQuestionProjection.Question(title: title, options: question["options"] as? [String] ?? [],
                        multiSelect: question["multiSelect"] as? Bool)
                }
            }
            return CodexQuestionProjection(kind: .asynchronous(id: id, questions: questionsValue))
        }
        guard item["type"] as? String == "userMessage", let content = item["content"] as? [JSONObject] else { return nil }
        var textParts: [String] = [], quotedAnswerCandidate = false
        for block in content where block["type"] as? String == "text" {
            guard let text = block["text"] as? String else { continue }
            if !quotedAnswerCandidate {
                guard let firstSignificant = text.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
                    textParts.append(text); continue
                }
                // Most user input is ordinary text. Stop scanning as soon as
                // the leading non-whitespace scalar rules out an answer quote.
                guard firstSignificant.value == 62 || firstSignificant.value == 60 else {
                    return CodexQuestionProjection(kind: .userMessage(answers: []))
                }
                quotedAnswerCandidate = true
            }
            textParts.append(text)
        }
        guard quotedAnswerCandidate else { return nil }
        // Only messages beginning with a quote need full text joining and analysis.
        let text=textParts.joined(separator: "\n")
        if let replies=structuredReplies(text) {return CodexQuestionProjection(kind:.replies(replies))}
        let quotes = answeredQuotes(text)
        // Retain only normalized question titles, never the answer or surrounding text.
        return CodexQuestionProjection(kind: .userMessage(answers: quotes))
    }
    public static func pending(threadID: String, items: [Item]) -> [QueuedQuestion] {
        let orderedItems = items.sorted(by: { $0.ordinal < $1.ordinal })
        var pending: [QueuedQuestion] = []
        var seen = Set<String>()
        for row in orderedItems { apply(row, threadID: threadID, pending: &pending, seen: &seen) }
        return pending
    }

    fileprivate static func apply(_ row: Item, threadID: String, pending: inout [QueuedQuestion], seen: inout Set<String>) {
        guard let projection = compactProjection(row.json) else { return }
        apply(projection, threadID: threadID, pending: &pending, seen: &seen)
    }

    fileprivate static func apply(_ projection: CodexQuestionProjection, threadID: String,
                                  pending: inout [QueuedQuestion], seen: inout Set<String>) {
        switch projection.kind {
        case let .asynchronous(id, questions):
            guard seen.insert(id).inserted, let questions else { return }
            for (index, question) in questions.enumerated() {
                guard let question else { continue }
                var pendingQuestion = QueuedQuestion(id: "codex:\(threadID):\(id):\(index)", threadID: threadID,
                    title: question.title, options: question.options)
                pendingQuestion.multiSelect = question.multiSelect
                pending.append(pendingQuestion)
            }
        case let .userMessage(answers):
            if answers.isEmpty {
                for index in pending.indices where pending[index].hasLaterUserMessage != true {
                    pending[index].hasLaterUserMessage = true
                }
            }
            for quote in answers {
                let matches = pending.indices.filter { normalized(pending[$0].title) == quote }
                // The transcript does not identify which copy was answered.
                if matches.count == 1 { pending.remove(at: matches[0]) }
            }
        case let .replies(replies):
            for reply in replies {
                let id="codex:\(threadID):\(reply.call):\(reply.index)"
                pending.removeAll { $0.id==id && normalized($0.title)==reply.title }
            }
        }
    }
    private static func structuredReplies(_ value:String) -> [CodexQuestionProjection.Reply]? {
        let text=value.trimmingCharacters(in:.whitespacesAndNewlines)
        let opening="<send_user_message_question_reply>",closing="</send_user_message_question_reply>"
        guard text.hasPrefix(opening),text.hasSuffix(closing),
              let rows=try? JSONSerialization.jsonObject(with:Data(text.dropFirst(opening.count).dropLast(closing.count).utf8)) as? [JSONObject],
              !rows.isEmpty,rows.count<=100 else {return nil}
        var replies:[CodexQuestionProjection.Reply]=[]
        for row in rows {
            guard let answer=row["answer"] as? String,!normalized(answer).isEmpty,
                  let title=row["question"] as? String,!normalized(title).isEmpty,
                  let encoded=row["questionItemId"] as? String,
                  let key=try? JSONSerialization.jsonObject(with:Data(encoded.utf8)) as? [Any],key.count==3,
                  key[0] as? String=="request_user_input_async",let call=key[1] as? String,!call.isEmpty,
                  let number=key[2] as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let index=key[2] as? Int,index>=0 else {continue}
            replies.append(.init(call:call,index:index,title:normalized(title)))
        }
        return replies.isEmpty ? nil:replies
    }
    private static func normalized(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    private static func answeredQuotes(_ text: String) -> [String] {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">") else { return [] }
        var quotes: [String] = [], block: [String] = [], answered = false
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(">") {
                if answered { quotes.append(normalized(block.joined(separator: "\n"))); block = []; answered = false }
                block.append(String(line.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else if !line.isEmpty && !block.isEmpty { answered = true }
        }
        if answered { quotes.append(normalized(block.joined(separator: "\n"))) }
        return quotes
    }
}

public enum CodexThreadLocationFailure: LocalizedError {
    case missing, ambiguous
    public var errorDescription: String? {
        switch self {
        case .missing: return "이 Codex 세션의 질문 기록을 찾지 못했습니다."
        case .ambiguous: return "여러 Codex 대화가 연결되어 질문 대기열을 확정할 수 없습니다."
        }
    }
}

public struct CodexThreadLocation: Equatable {
    public var threadID: String
    public var database: String
    public init(threadID: String, database: String) { self.threadID = threadID; self.database = database }

    /// Bind by the exact process's open root rollout, never by project or newest file.
    public static func locate(paths: [String]) throws -> CodexThreadLocation {
        try locate(paths: paths, rootThreadID: { _, data in rootThreadID(data) })
    }
    static func locateLive(_ process: ProcessRecord, paths: (ProcessRecord) throws -> [String] = {
        try ProcessOpenFiles.codexRolloutPaths(pid: $0.pid, expectedStart: $0.started)
    }) throws -> CodexThreadLocation {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let candidates = try paths(process)
            do { return try locate(paths: candidates) }
            catch CodexThreadLocationFailure.missing where attempt < 2 && !candidates.isEmpty {
                // /new can open a rollout before its header is complete. Read
                // fresh process descriptors again; never reuse a previous UUID.
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        throw CodexThreadLocationFailure.missing
    }
    fileprivate static func rootThreadID(_ data: Data) -> String? {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              row["type"] as? String == "session_meta", let meta = row["payload"] as? JSONObject,
              meta["source"] as? String == "cli", let id = meta["id"] as? String, !id.isEmpty else { return nil }
        return id
    }
    fileprivate static func locate(paths: [String], rootThreadID: (String, Data) -> String?) throws -> CodexThreadLocation {
        var seenRolloutPaths = Set<String>(), matches = Set<String>(), locations: [CodexThreadLocation] = []
        for path in paths {
            guard path.hasSuffix(".jsonl"), let slash = path.lastIndex(of: "/"),
                  path[path.index(after: slash)...].hasPrefix("rollout-") else { continue }
            guard seenRolloutPaths.insert(path).inserted else { continue }
            let url = URL(fileURLWithPath: path)
            let home = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            guard url.path.hasPrefix(home.appendingPathComponent("sessions/").path + "/") else { continue }
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let data = try? readMetadataLine { try handle.read(upToCount: $0) }
            try? handle.close()
            guard let data, let id = rootThreadID(path, data) else { continue }
            let db = home.appendingPathComponent("thread_history_1.sqlite").path
            if matches.insert(db + "\n" + id).inserted { locations.append(CodexThreadLocation(threadID: id, database: db)) }
        }
        guard locations.count == 1 else {
            throw locations.isEmpty ? CodexThreadLocationFailure.missing : CodexThreadLocationFailure.ambiguous
        }
        return locations[0]
    }

    /// Read a fresh, newline-terminated header, retaining the existing 1-MiB
    /// bound. Chunking stops at the first line instead of fetching scrollback.
    /// The injected read is also used by the real FileHandle path above.
    public static func readMetadataLine(_ read: (Int) throws -> Data?) throws -> Data? {
        let limit = 1_048_576
        var line = Data()
        while line.count < limit {
            let count = min(4096, limit - line.count)
            guard let chunk = try read(count), !chunk.isEmpty, chunk.count <= count else { return nil }
            if let end = chunk.firstIndex(of: 10) {
                line.append(contentsOf: chunk[..<end])
                return line
            }
            line.append(chunk)
        }
        return nil
    }

    public static func openFiles(_ output: String) -> [Int32: [String]] {
        var paths: [Int32: [String]] = [:], pid: Int32?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()) }
            else if let pid, line.hasPrefix("n/") { paths[pid, default: []].append(String(line.dropFirst())) }
        }
        return paths
    }
}

/// Read-only support for the installed Codex 0.155 history projection. A changed or
/// missing schema fails visibly; no daemon is started and no Codex state is written.
public final class CodexHistoryReader {
    private struct CachedItem {
        let ordinal: Int64
        let projection: CodexQuestionProjection
    }
    private struct Delta {
        let itemID: String?
        let item: CachedItem?
        let projection: CodexQuestionProjection?
    }
    /// Separate the append and rewrite cursors so SQLite can use both covering
    /// ordinal indexes. The former OR predicate fell back to a thread-only
    /// search on large histories, even when the delta was empty.
    static let incrementalQuery = """
        SELECT item_id, rollout_ordinal, item_json, item_type FROM thread_items INDEXED BY idx_thread_items_page
        WHERE thread_id = ? AND rollout_ordinal >= ?
          AND (item_type = 'userMessage' OR (item_type = 'agentMessage' AND json_extract(item_json, '$.delivery') = 'async'))
        UNION ALL
        SELECT item_id, rollout_ordinal,
               -- The ID invalidates an old async question; the body is not needed.
               CASE WHEN item_type = 'agentMessage' AND json_type(item_json, '$') = 'object'
                      AND json_extract(item_json, '$.delivery') IS NOT 'async'
                    THEN NULL ELSE item_json END,
               item_type
        FROM thread_items INDEXED BY idx_thread_items_updated_page
        WHERE thread_id = ? AND updated_at_ordinal >= ? AND rollout_ordinal < ?
          -- Include edited agent rows even when an async question was changed
          -- into a synchronous message; otherwise the old cached question can
          -- remain pending forever because the JSON filter hides its rewrite.
          AND item_type IN ('userMessage', 'agentMessage')
        ORDER BY rollout_ordinal
        """
    private static let rebuildQuery = """
        SELECT item_id, rollout_ordinal, item_json, item_type FROM thread_items INDEXED BY idx_thread_items_page
        WHERE thread_id = ?
          AND (item_type = 'userMessage' OR (item_type = 'agentMessage' AND json_extract(item_json, '$.delivery') = 'async'))
        ORDER BY rollout_ordinal
        """
    private var cursor: Int64 = 0
    var progressOrdinal:Int64 {cursor}
    // User-message projections are applied incrementally or during a rare
    // replay; only async question rows need to remain in this cache.
    private var items: [String: CachedItem] = [:]
    private var seenQuestionIDs = Set<String>()
    // Track all relevant rows even when an ordinary user message is not retained.
    private var maxOrdinal = Int64.min
    private var location: CodexThreadLocation?
    private var pending: [QueuedQuestion] = []
    private var preparedDatabase: OpaquePointer?
    private var stateStatement: OpaquePointer?
    private var incrementalStatement: OpaquePointer?
    private var rebuildStatement: OpaquePointer?
#if DEBUG
    private(set) var debugPrepareCount = 0
#endif
#if DEBUG
    var cachedQuestionProjectionCount: Int { items.count }
#endif
    public init() {}
    deinit { finalizePreparedStatements() }

    private func finalizePreparedStatements() {
        if let stateStatement { sqlite3_finalize(stateStatement) }
        if let incrementalStatement { sqlite3_finalize(incrementalStatement) }
        if let rebuildStatement { sqlite3_finalize(rebuildStatement) }
        stateStatement = nil; incrementalStatement = nil; rebuildStatement = nil
        preparedDatabase = nil
    }

    func invalidatePreparedStatements() { finalizePreparedStatements() }

    func resetProjection() {
        finalizePreparedStatements()
        cursor = 0
        items.removeAll(keepingCapacity: false)
        seenQuestionIDs.removeAll(keepingCapacity: false)
        maxOrdinal = Int64.min
        location = nil
        pending.removeAll(keepingCapacity: false)
    }

    /// Change the statement owner before passing any stored statement slot as
    /// `inout`. Finalizing all slots from inside `prepare(_:slot:)` overlaps
    /// Swift's exclusive access to that slot and traps under runtime checks.
    private func prepareDatabase(_ database: OpaquePointer) {
        guard preparedDatabase != database else { return }
        finalizePreparedStatements()
        preparedDatabase = database
    }

    private func prepare(_ sql: String, slot: inout OpaquePointer?, database db: OpaquePointer,
                         threadID: String) throws -> OpaquePointer {
        if slot == nil {
            var statement: OpaquePointer?
            let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
            guard result == SQLITE_OK, let statement else {
                throw CodexHistoryAccess.failure(db, subject: "질문", result: result)
            }
            slot = statement
#if DEBUG
            debugPrepareCount += 1
#endif
        } else if let statement = slot {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        guard let statement = slot else { throw CodexHistoryReadError(.invalidData, subject: "질문") }
        sqlite3_bind_text(statement, 1, threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        return statement
    }

    public func read(_ location: CodexThreadLocation) throws -> [QueuedQuestion] {
        let db = try CodexHistoryAccess.open(location.database, subject: "질문")
        defer { sqlite3_close_v2(db) }
        return try read(location, database: db)
    }
    func read(_ location: CodexThreadLocation, database db: OpaquePointer) throws -> [QueuedQuestion] {
        let begin = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        guard begin == SQLITE_OK else { throw CodexHistoryAccess.failure(db, subject: "질문", result: begin) }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        prepareDatabase(db)
        let state = try prepare("SELECT next_rollout_ordinal FROM thread_history_projection_state WHERE thread_id = ?",
            slot: &stateStatement, database: db, threadID: location.threadID)
        defer { sqlite3_reset(state) }
        let stateResult = sqlite3_step(state)
        if stateResult == SQLITE_DONE { throw CodexHistoryReadError(.notReady, subject: "질문") }
        guard stateResult == SQLITE_ROW else { throw CodexHistoryAccess.failure(db, subject: "질문", result: stateResult) }
        let next = sqlite3_column_int64(state, 0)
        let reset = self.location != location || next < cursor
        let from: Int64 = reset ? 0 : cursor
        var resetItems: [String: CachedItem] = [:]
        var resetPending: [QueuedQuestion] = []
        var resetSeen = Set<String>()
        var deltas: [Delta] = []
        var nextMaxOrdinal = reset ? Int64.min : maxOrdinal
        var rebuild = false
        let statement: OpaquePointer
        if reset {
            statement = try prepare(Self.rebuildQuery, slot: &rebuildStatement, database: db, threadID: location.threadID)
        } else {
            statement = try prepare(Self.incrementalQuery, slot: &incrementalStatement, database: db, threadID: location.threadID)
        }
        defer { sqlite3_reset(statement) }
        if !reset {
            sqlite3_bind_int64(statement, 2, from)
            sqlite3_bind_text(statement, 3, location.threadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(statement, 4, from)
            sqlite3_bind_int64(statement, 5, from)
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            let (id, ordinal, value, omittedAgentMessage) = try autoreleasepool { () throws -> (String, Int64, CodexQuestionProjection?, Bool) in
                guard let rawID = sqlite3_column_text(statement, 0), let rawType = sqlite3_column_text(statement, 3) else {
                    throw CodexHistoryReadError(.invalidData, subject: "질문")
                }
                let itemType = String(cString: rawType)
                if sqlite3_column_type(statement, 2) == SQLITE_NULL, itemType == "agentMessage" {
                    // The SQL projection omits non-question agent bodies. The
                    // ID is enough to invalidate an earlier async question.
                    return (String(cString: rawID), sqlite3_column_int64(statement, 1), nil, true)
                }
                guard let raw = sqlite3_column_text(statement, 2) else {
                    throw CodexHistoryReadError(.invalidData, subject: "질문")
                }
                let bytes = Int(sqlite3_column_bytes(statement, 2))
                guard bytes > 0,
                      let json = try? JSONSerialization.jsonObject(with: Data(bytes: raw, count: bytes)) as? JSONObject else {
                    throw CodexHistoryReadError(.invalidData, subject: "질문")
                }
                return (String(cString: rawID), sqlite3_column_int64(statement, 1), CodexQuestionHistory.compactProjection(json), false)
            }
            let isNewTail = ordinal > nextMaxOrdinal
            nextMaxOrdinal = max(nextMaxOrdinal, ordinal)
            let previous = reset ? nil : items[id]
            if reset {
                if let value {
                    if value.isAsynchronous { resetItems[id] = CachedItem(ordinal: ordinal, projection: value) }
                    CodexQuestionHistory.apply(value, threadID: location.threadID, pending: &resetPending, seen: &resetSeen)
                }
            } else if omittedAgentMessage {
                if previous != nil { rebuild = true }
            } else if ordinal < from {
                // Ignore metadata-only rewrites of unchanged cached questions.
                // Old user messages are not cached, so their edits need replay.
                let unchangedQuestion: Bool
                if let value, value.isAsynchronous, let previous {
                    unchangedQuestion = previous.ordinal == ordinal && previous.projection == value
                } else { unchangedQuestion = false }
                if !unchangedQuestion { rebuild = true }
            } else if let value {
                if value.isAsynchronous {
                    let unchanged: Bool
                    if let previous { unchanged = previous.ordinal == ordinal && previous.projection == value }
                    else { unchanged = false }
                    if !unchanged {
                        if previous != nil || !isNewTail { rebuild = true }
                        else {
                            let item = CachedItem(ordinal: ordinal, projection: value)
                            deltas.append(Delta(itemID: id, item: item, projection: value))
                        }
                    }
                } else if previous != nil {
                    rebuild = true
                } else {
                    deltas.append(Delta(itemID: nil, item: nil, projection: value))
                }
            } else if previous != nil {
                rebuild = true
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw CodexHistoryAccess.failure(db, subject: "질문", result: status) }

        if reset {
            items = resetItems; pending = resetPending; seenQuestionIDs = resetSeen
        } else if rebuild {
            let statement = try prepare(Self.rebuildQuery, slot: &rebuildStatement, database: db, threadID: location.threadID)
            defer { sqlite3_reset(statement) }
            var rebuiltItems: [String: CachedItem] = [:]
            var rebuiltPending: [QueuedQuestion] = []
            var rebuiltSeen = Set<String>()
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                let (id, ordinal, value) = try autoreleasepool { () throws -> (String, Int64, CodexQuestionProjection?) in
                    guard let rawID = sqlite3_column_text(statement, 0), let raw = sqlite3_column_text(statement, 2) else {
                        throw CodexHistoryReadError(.invalidData, subject: "질문")
                    }
                    let bytes = Int(sqlite3_column_bytes(statement, 2))
                    guard bytes > 0,
                          let json = try? JSONSerialization.jsonObject(with: Data(bytes: raw, count: bytes)) as? JSONObject else {
                        throw CodexHistoryReadError(.invalidData, subject: "질문")
                    }
                    return (String(cString: rawID), sqlite3_column_int64(statement, 1), CodexQuestionHistory.compactProjection(json))
                }
                if let value {
                    if value.isAsynchronous { rebuiltItems[id] = CachedItem(ordinal: ordinal, projection: value) }
                    CodexQuestionHistory.apply(value, threadID: location.threadID, pending: &rebuiltPending, seen: &rebuiltSeen)
                }
                result = sqlite3_step(statement)
            }
            guard result == SQLITE_DONE else { throw CodexHistoryAccess.failure(db, subject: "질문", result: result) }
            items = rebuiltItems; pending = rebuiltPending; seenQuestionIDs = rebuiltSeen
        } else {
            for delta in deltas {
                if let id = delta.itemID, let item = delta.item { items[id] = item }
                if let projection = delta.projection {
                    CodexQuestionHistory.apply(projection, threadID: location.threadID, pending: &pending, seen: &seenQuestionIDs)
                }
            }
        }
        maxOrdinal = nextMaxOrdinal; cursor = next; self.location = location
        return pending
    }

}

/// Reuse only the JSON projection of a freshly read, byte-identical header.
/// Neither open-file identity nor a derived database location is retained here.
private struct CodexRolloutMetadataCache {
    private struct Entry { let data: Data; let rootID: String?; let cost: Int }
    private var entries: [String: Entry] = [:]
    private var bytes = 0
    private let byteLimit = 4 * 1_048_576
    private let capacity = 64

    mutating func rootThreadID(path: String, data: Data, decode: (Data) -> String?) -> String? {
        if let entry = entries[path], entry.data == data { return entry.rootID }
        let id = decode(data)
        if let old = entries.removeValue(forKey: path) { bytes -= old.cost }
        let cost = data.count + 2 * (id?.utf16.count ?? 0)
        guard cost <= byteLimit else { return id }
        while entries.count >= capacity || bytes > byteLimit - cost {
            guard let key = entries.keys.first, let old = entries.removeValue(forKey: key) else { break }
            bytes -= old.cost
        }
        entries[path] = Entry(data: data, rootID: id, cost: cost); bytes += cost
        return id
    }
    mutating func retain(paths: Set<String>) {
        entries = entries.filter { paths.contains($0.key) }
        bytes = entries.values.reduce(0) { $0 + $1.cost }
    }
}

private actor CodexBoundQuestionLocations {
    private struct Owner: Hashable {
        let id: String, started: String, tty: String, cwd: String, thread: String
        let pid: Int32
        init(_ session: AgentSession, thread: String) {
            id = session.id; started = session.started; tty = session.tty
            cwd = session.cwd; pid = session.pid; self.thread = thread
        }
    }
    private final class Lookup {
        let deadline = ContinuousClock.now + .milliseconds(1800)
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var result: Result<CodexThreadLocation, Error>?
        var discarded = false
    }
    private var jobs: [Owner: Lookup] = [:]
    private var lastStarted: [String: ContinuousClock.Instant] = [:]
    private var running = 0
    private let changed = RemoteTerminalChangeSignal()
    private let locate: @Sendable (AgentSession) async throws -> CodexThreadLocation

    init(locate: @escaping @Sendable (AgentSession) async throws -> CodexThreadLocation) { self.locate = locate }

    private func timeout(_ job: Lookup) {
        guard job.result == nil else { return }
        job.result = .failure(AppError.message("Codex의 질문 기록 연결 응답 시간이 지났습니다."))
        job.work?.cancel()
        changed.notify()
    }

    private func start(_ session: AgentSession, owner: Owner) -> Lookup {
        let job = Lookup(), locate = locate
        jobs[owner] = job
        running += 1
        lastStarted[owner.id] = .now
        job.work = Task.detached(priority: .utility) { [weak self] in
            let result: Result<CodexThreadLocation, Error>
            do {
                let location = try await locate(session)
                guard location.threadID == owner.thread else { throw AppError.message("질문을 읽는 Codex 대화 연결이 바뀌었습니다.") }
                result = .success(location)
            } catch { result = .failure(error) }
            await self?.finish(job, owner: owner, result: result)
        }
        job.timer = Task {
            do { try await Task.sleep(until: job.deadline, clock: .continuous) } catch { return }
            timeout(job)
        }
        return job
    }

    private func finish(_ job: Lookup, owner: Owner, result: Result<CodexThreadLocation, Error>) {
        if ContinuousClock.now >= job.deadline { timeout(job) }
        if job.result == nil { job.result = result }
        job.timer?.cancel()
        job.work = nil; job.timer = nil
        if job.discarded, jobs[owner] === job { jobs.removeValue(forKey: owner) }
        // A cancelled WebSocket may still be unwinding. Only its actual return frees a slot.
        running -= 1
        changed.notify()
    }

    func resolve(_ sessions: [AgentSession], inspected: Set<String>, partial: Bool) async -> [String: Result<CodexThreadLocation, Error>] {
        let requests = sessions.compactMap { session in session.codexApprovalBinding.map { (Owner(session, thread: $0.threadID), session) } }
        let owners = Set(requests.map { $0.0 })
        for (owner, job) in jobs where (!owners.contains(owner) && (!partial || inspected.contains(owner.id)))
            || (job.work == nil && ContinuousClock.now > job.deadline + .seconds(4)) {
            job.result = .failure(CancellationError())
            job.discarded = true
            job.work?.cancel(); job.timer?.cancel()
            if job.work == nil { jobs.removeValue(forKey: owner) }
        }
        if !partial { lastStarted = lastStarted.filter { inspected.contains($0.key) } }
        guard !requests.isEmpty, !Task.isCancelled else { return [:] }
        let signal = changed.observe(initiallyPending: false)
        // Healthy and descriptor-backed sessions can publish on this poll. The
        // remaining bindings keep their own 1.8 s deadline across polls.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.45
        var joined: [Owner: Lookup] = [:], results: [String: Result<CodexThreadLocation, Error>] = [:]
        let order = requests.sorted {
            guard let left = lastStarted[$0.0.id] else { return lastStarted[$1.0.id] != nil }
            return lastStarted[$1.0.id].map { left < $0 } ?? false
        }
        while !Task.isCancelled {
            for (owner, session) in order where results[owner.id] == nil {
                if joined[owner] == nil {
                    if let job = jobs[owner] { joined[owner] = job }
                    else if running < 4 { joined[owner] = start(session, owner: owner) }
                }
                guard let job = joined[owner], let result = job.result else { continue }
                results[owner.id] = result
                if job.work == nil, jobs[owner] === job { jobs.removeValue(forKey: owner) }
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if results.count == owners.count || remaining <= 0 { break }
            await signal.waitForChange(timeout: remaining)
        }
        return results
    }
}

public actor CodexQuestionCollector {
    private var readers: [String: CodexSessionHistoryReader] = [:]
    private let historyConnections = CodexHistoryConnectionCache(capacity: 4)
    private var metadata = CodexRolloutMetadataCache()
    private var hasCollectedMetadata = false
    private let fileReader: @Sendable (AgentSession, TimeInterval) throws -> [String]
    private let boundLocations: CodexBoundQuestionLocations
    public init(fileReader: @escaping @Sendable (AgentSession, TimeInterval) throws -> [String] = {
        try ProcessOpenFiles.codexRolloutPaths(pid:$0.pid,expectedStart:$0.started,timeout:$1)
    }, boundLocation: @escaping @Sendable (AgentSession) async throws -> CodexThreadLocation = {
        try await CodexReplyTransport.historyLocation($0,paths:[])
    }) { self.fileReader = fileReader; self.boundLocations = CodexBoundQuestionLocations(locate: boundLocation) }
    public func collect(_ sessions: [AgentSession], partial: Bool = false) async -> [CodexQuestionUpdate] {
        let targets = sessions.filter { $0.agent == .codex && $0.phase != .ended }
        let liveIDs = Set(targets.map(\.id))
        if !partial { readers = readers.filter { liveIDs.contains($0.key) } }
        if partial && targets.isEmpty { return [] }
        guard !targets.isEmpty else {
            historyConnections.closeAll(); metadata.retain(paths: []); hasCollectedMetadata = false
            _ = await boundLocations.resolve([], inspected: [], partial: false)
            return []
        }
        // A one-shot collection should release its large header buffers. Start
        // retaining byte-verified projections only when the collector is reused.
        let cacheMetadata = hasCollectedMetadata
        hasCollectedMetadata = true
        // Share one bounded time budget across all process metadata reads.
        // Resolve exact open rollout paths before using the history connection.
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var locations = [String:CodexThreadLocation](), failures = [String:String]()
        var bound: [AgentSession] = []
        var liveMetadataPaths = Set<String>()
        defer { if !partial { metadata.retain(paths: liveMetadataPaths) } }
        for session in targets {
            do {
                let files = try fileReader(session,max(0,deadline-ProcessInfo.processInfo.systemUptime))
                if files.isEmpty,session.codexApprovalBinding != nil {
                    bound.append(session)
                } else if cacheMetadata {
                    locations[session.id] = try CodexThreadLocation.locate(paths:files, rootThreadID: { path, data in
                        liveMetadataPaths.insert(path)
                        return metadata.rootThreadID(path: path, data: data, decode: CodexThreadLocation.rootThreadID)
                    })
                } else { locations[session.id] = try CodexThreadLocation.locate(paths:files) }
            } catch { failures[session.id] = error.localizedDescription }
        }
        let resolved = await boundLocations.resolve(bound, inspected: liveIDs, partial: partial)
        guard !Task.isCancelled else { return [] }
        for (id, result) in resolved {
            do { locations[id] = try result.get() } catch { failures[id] = error.localizedDescription }
        }
        let activeDatabases = Set(locations.values.map(\.database))
        if !partial {
            for reader in readers.values { reader.releaseConnection(unlessRetained: activeDatabases) }
            historyConnections.retain(paths: activeDatabases)
        }
        let releaseOversubscribedConnections = !partial && activeDatabases.count > 4
        defer {
            if releaseOversubscribedConnections {
                // Per-session prepared statements pin SQLite handles. When
                // roots exceed the bounded connection cache, release them
                // after this serialized batch rather than retaining one
                // zombie connection per active session behind LRU eviction.
                for reader in readers.values { reader.releaseConnection(unlessRetained: []) }
                historyConnections.closeAll()
            }
        }
        var updates = [String:CodexQuestionUpdate]()
        for session in bound where resolved[session.id] == nil {
            updates[session.id] = CodexQuestionUpdate(sessionID: session.id, questions: nil, completionReadPending: true)
        }
        for (id, error) in failures { updates[id] = CodexQuestionUpdate(sessionID:id,questions:nil,error:error) }
        let batches = Dictionary(grouping: locations, by: { $0.value.database })
        for (database, members) in batches {
            do {
                let connection = try historyConnections.open(database, subject: "질문")
                let dataVersion = try historyConnections.dataVersion(connection)
                for (id, location) in members {
                    let reader = readers[id] ?? CodexSessionHistoryReader()
                    readers[id] = reader
                    updates[id] = reader.read(sessionID:id, location:location, database:connection,
                        dataVersion:dataVersion, databaseIdentity:historyConnections.identity(for: database))
                }
            } catch {
                // Preserve each reader's independent error/recovery state if
                // the batch connection cannot be opened.
                for (id, location) in members {
                    let reader = readers[id] ?? CodexSessionHistoryReader()
                    readers[id] = reader
                    updates[id] = reader.read(sessionID:id, location:location)
                }
            }
        }
        return targets.map { updates[$0.id] ?? CodexQuestionUpdate(sessionID:$0.id, error:"Codex 질문 기록을 확인할 수 없습니다.") }
    }
}
