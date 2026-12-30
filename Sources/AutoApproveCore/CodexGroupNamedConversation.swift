import CSQLite
import Foundation

/// A tab title can identify a root conversation only in the home and working
/// directory of that TUI. Read names, never message text or picker previews.
package enum CodexGroupNamedConversation {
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

    // The name itself may start with a braille character that looks exactly
    // like the TUI's activity indicator. Compare both interpretations.
    static func labels(title: String, cwd: String) -> Set<String> {
        let suffix = " | " + URL(fileURLWithPath: cwd).lastPathComponent
        let full = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard full.hasSuffix(suffix),
              let label = CodexProfileConversationBinding.terminalName(title, cwd: cwd) else { return [] }
        return [label, String(full.dropLast(suffix.count))]
    }

    static func rendered(_ name: String) -> String {
        name.count > 48 ? String(name.prefix(45)) + "..." : name
    }

    /// A resumed TUI can abbreviate the name to 48 graphemes and prepend an
    /// activity indicator. Old threads in the same directory can share that label.
    package static func lookup(title: String, cwd: String, home: String, resumed: UUID? = nil,
                       loadedIDs: () throws -> [String] = { [] }) -> String? {
        guard CodexProfileConversationBinding.terminalName(title, cwd: cwd) != nil else { return nil }
        return names(home: home, cwd: cwd)?.lookup(title: title, cwd: cwd, resumed: resumed, loadedIDs: loadedIDs)
    }

    /// Immutable for one observation of a server/folder. Preserve all UUIDs
    /// for a label so duplicate or truncated names never become first wins.
    struct Names {
        var full: [String: Set<UUID>] = [:]
        var abbreviated: [String: Set<UUID>] = [:]

        func lookup(title: String, cwd: String, resumed: UUID?, loadedIDs: () throws -> [String]) -> String? {
            guard let label = CodexProfileConversationBinding.terminalName(title, cwd: cwd) else { return nil }
            let exact = full[label] ?? []
            let matches = resumed == nil ? exact : labels(title: title, cwd: cwd).reduce(into: Set<UUID>()) {
                $0.formUnion(abbreviated[$1] ?? [])
            }
            if let resumed, matches.contains(resumed) {
                if matches.count > 1 {
                    guard let loaded = try? loadedIDs(),
                          matches.intersection(loaded.compactMap(UUID.init(uuidString:))) == [resumed] else { return nil }
                }
                return resumed.uuidString.lowercased()
            }
            guard matches.count == 1, let only = matches.first, exact.contains(only) else { return nil }
            return only.uuidString.lowercased()
        }
    }

    static func names(home: String, cwd: String) -> Names? {
        guard let db = try? CodexHistoryAccess.open(URL(fileURLWithPath: home).appendingPathComponent("state_5.sqlite").path,
                                                   subject: "대화 이름") else { return nil }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        let sql = "SELECT id, name FROM threads WHERE cwd = ? AND archived = 0 AND name IS NOT NULL"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, cwd, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { return nil }
        var result = Names()
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 1), let column = sqlite3_column_text(statement, 0),
               let id = UUID(uuidString: String(cString: column)) {
                let name = String(cString: raw)
                result.full[name, default: []].insert(id)
                result.abbreviated[rendered(name), default: []].insert(id)
            }
            step = sqlite3_step(statement)
        }
        return step == SQLITE_DONE ? result : nil
    }

    static func title(in frame: TerminalScreen, cwd: String) -> String? {
        guard !frame.contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !CodexStatusIdentity.isWelcomeReset(frame.contents),
              let title = frame.title, CodexProfileConversationBinding.terminalName(title, cwd: cwd) != nil else { return nil }
        return title
    }

    static func compatible(_ frame: TerminalScreen, id: String) -> Bool {
        if let visible = CodexStatusIdentity.visibleModalSessionID(frame.contents) { return visible == UUID(uuidString: id) }
        let cards = CodexStatusIdentity.cards(frame.contents)
        return cards.isEmpty || Set(cards.keys) == [id.lowercased()]
    }
}
