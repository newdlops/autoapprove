import CSQLite
import Foundation

/// A tab title can identify a root conversation only in the home and working
/// directory of that TUI. Read names, never message text or picker previews.
enum CodexGroupNamedConversation {
    /// Saved roots are picker suggestions only. Their presence in a project
    /// does not identify which conversation a running TUI has selected.
    static func profileChoices(home: String, cwd: String) -> [CodexProfileConversation] {
        let path = URL(fileURLWithPath: home).appendingPathComponent("state_5.sqlite").path
        guard let db = try? CodexHistoryAccess.open(path, subject: "프로필 대화 목록") else { return [] }
        defer { sqlite3_close_v2(db) }
        // Older Codex databases used title and did not have a separate name.
        let hasName = sqlite3_table_column_metadata(db, nil, "threads", "name", nil, nil, nil, nil, nil) == SQLITE_OK
        let hasParent = sqlite3_table_column_metadata(db, nil, "threads", "attached_thread_parent_id", nil, nil, nil, nil, nil) == SQLITE_OK
        let label = hasName ? "coalesce(nullif(name,''),title)" : "title"
        let sql = """
            SELECT id, substr(\(label),1,256) FROM threads
            WHERE archived=0 AND cwd IN (?1,?2) AND source IN ('cli','vscode','{"custom":"atlas"}','{"custom":"chatgpt"}')
            \(hasParent ? "AND attached_thread_parent_id IS NULL" : "")
            ORDER BY updated_at DESC, id
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let canonical = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        guard sqlite3_bind_text(stmt, 1, cwd, -1, transient) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, canonical, -1, transient) == SQLITE_OK else { return [] }
        var choices: [CodexProfileConversation] = []
        while !Task.isCancelled {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let raw = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: raw)) else { continue }
                let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                choices.append(.init(id: id.uuidString.lowercased(), title: title))
            case SQLITE_DONE: return choices
            default: return []
            }
        }
        return []
    }

    static func lookup(title: String, cwd: String, home: String) -> String? {
        guard let name = CodexProfileConversationBinding.terminalName(title, cwd: cwd),
              let db = try? CodexHistoryAccess.open(URL(fileURLWithPath: home).appendingPathComponent("state_5.sqlite").path,
                                                    subject: "대화 이름") else { return nil }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        let sql = "SELECT id, name FROM threads WHERE cwd = ? AND archived = 0 AND name IS NOT NULL"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, cwd, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { return nil }
        var matches: [CodexQueueConversation] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 1), String(cString: raw) == name,
               let id = sqlite3_column_text(statement, 0) {
                matches.append(.init(id: String(cString: id), title: name, name: name))
                if matches.count > 1 { return nil }
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { return nil }
        return CodexProfileConversationBinding.match(title: title, cwd: cwd, conversations: matches)?.id
    }

    static func title(in frame: TerminalScreen, cwd: String) -> String? {
        guard !frame.contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !CodexStatusIdentity.isWelcomeReset(frame.contents),
              let title = frame.title, CodexProfileConversationBinding.terminalName(title, cwd: cwd) != nil else { return nil }
        return title
    }
}
