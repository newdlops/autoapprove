import CSQLite
import Darwin
import Foundation
import os

enum TerminalProfileDirectories {
    typealias Check = @Sendable (String) -> Bool

    static func accessible(_ path: String) -> Bool {
        guard TerminalProfileEntry.path(path) else { return false }
        var item = stat()
        guard stat(path, &item) == 0, item.st_mode & S_IFMT == S_IFDIR, access(path, X_OK) == 0 else { return false }
        // A detached volume can leave an ordinary directory at its mount point.
        if path.hasPrefix("/Volumes/"), let name = path.dropFirst("/Volumes/".count).split(separator: "/").first {
            var parent = stat(), volume = stat()
            guard stat("/Volumes", &parent) == 0, stat("/Volumes/" + name, &volume) == 0,
                  volume.st_dev != parent.st_dev else { return false }
        }
        return true
    }

    // A slow disk must not block the main actor or monopolize all local probes.
    // Late results never launch a CLI, touch a profile or change the restore plan.
    private static func queue() -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }
    private static let local = queue()
    private static let volumes = queue()

    static func resolve(_ entries: [TerminalProfileEntry], check: @escaping Check,
                        timeout: TimeInterval = 2, allowMoved: Bool = true) async -> [UUID: String] {
        guard !entries.isEmpty, !Task.isCancelled else { return [:] }
        let deadline = DispatchTime.now() + timeout
        let ready = OSAllocatedUnfairLock(initialState: [UUID: String]())
        let group = DispatchGroup()
        for (path, items) in Dictionary(grouping: entries, by: \.cwd) {
            group.enter()
            let queue = path.hasPrefix("/Volumes/") ? volumes : local
            queue.addOperation {
                defer { group.leave() }
                guard DispatchTime.now() < deadline else { return }
                let exists = check(path)
                for entry in items {
                    guard DispatchTime.now() < deadline else { return }
                    let directory: String
                    if exists { directory = path }
                    else if allowMoved, let current = codexDirectory(entry), current != path, check(current) { directory = current }
                    else { continue }
                    ready.withLock { $0[entry.id] = directory }
                }
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let pending = OSAllocatedUnfairLock(initialState: true)
            let finish: @Sendable () -> Void = {
                if pending.withLock({ guard $0 else { return false }; $0 = false; return true }) {
                    continuation.resume()
                }
            }
            group.notify(queue: .global(), execute: finish)
            DispatchQueue.global().asyncAfter(deadline: deadline, execute: finish)
        }
        return ready.withLock { $0 }
    }

    // Only a root conversation in the saved Codex home can supply a moved
    // project. Never search by project name, newest activity or directory leaf.
    private static func codexDirectory(_ entry: TerminalProfileEntry) -> String? {
        guard entry.agent == "codex", let uuid = UUID(uuidString: entry.conversationID) else { return nil }
        let home = entry.providerHome ?? NSHomeDirectory() + "/.codex"
        guard let db = try? CodexHistoryAccess.open(home + "/state_5.sqlite", subject: "프로필 작업 폴더") else { return nil }
        defer { sqlite3_close_v2(db) }
        let hasParent = sqlite3_table_column_metadata(db, nil, "threads", "attached_thread_parent_id", nil, nil, nil, nil, nil) == SQLITE_OK
        let sql = """
            SELECT cwd FROM threads WHERE id=? AND archived=0
              AND source IN ('cli','vscode','{"custom":"atlas"}','{"custom":"chatgpt"}')
              \(hasParent ? "AND attached_thread_parent_id IS NULL" : "")
            """
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { return nil }
        defer { sqlite3_finalize(query) }
        guard sqlite3_bind_text(query, 1, uuid.uuidString.lowercased(), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_ROW, let raw = sqlite3_column_text(query, 0) else { return nil }
        let path = String(cString: raw)
        guard path.utf8.count == sqlite3_column_bytes(query, 0), TerminalProfileEntry.path(path),
              sqlite3_step(query) == SQLITE_DONE else { return nil }
        return path
    }
}
