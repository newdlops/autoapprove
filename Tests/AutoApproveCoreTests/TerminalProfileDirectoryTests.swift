import Foundation
import CSQLite
import os
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

extension ApprovalTests {
    @MainActor func testProfileVolumeReconnect() async throws {
        let window = UUID()
        let external = TerminalProfileEntry(title: "External", agent: "claude", cwd: "/Volumes/Offline/work",
            conversationID: UUID().uuidString, terminalTab: .init(window: window, windowOrder: 0, tabOrder: 0, selected: true))
        let local = TerminalProfileEntry(title: "Local", agent: "agy", cwd: "/work", conversationID: UUID().uuidString,
            terminalTab: .init(window: window, windowOrder: 0, tabOrder: 1))
        let profile = TerminalSessionProfile(name: "External", entries: [external, local])
        let selected: Set<UUID> = [external.id, local.id]
        let restorer = TerminalProfileRestorer(terminalProcess: { nil })
        let launches = OSAllocatedUnfairLock(initialState: [UUID]())
        let open: @Sendable (TerminalProfileEntry, String?) async throws -> String = { entry, anchor in
            launches.withLock { $0.append(entry.id) }
            #if DEBUG
            let count = await CodexProfileLaunchBatch.current?.pendingCount(for: entry)
            try expectEqual(count, 1)
            #endif
            if entry.id == local.id {
                try expectNil(anchor)
                try expectEqual(entry.terminalTab?.tabOrder, 1)
                return "/dev/ttys580"
            }
            try expectEqual(anchor, "/dev/ttys580")
            try expectEqual(UUID(uuidString: entry.conversationID), UUID(uuidString: external.conversationID))
            return "/dev/ttys581"
        }
        let first = try await restorer.restore(profile, selected: selected, active: [],
            directoryExists: { $0 == local.cwd }, launch: open)
        try expectEqual(first.map(\.phase), [.needsReview, .opened])
        try expectEqual(launches.withLock { $0 }, [local.id])
        let retry = try await restorer.restore(profile, selected: selected, active: [], directoryExists: { _ in true },
            terminalIsOpen: { _ in true }, launch: open)
        try expectEqual(retry.map(\.phase), [.opened, .alreadyOpen])
        try expectEqual(launches.withLock { $0 }, [local.id, external.id])
    }

    @MainActor func testProfileMovedRootDirectory() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let moved = base.appendingPathComponent("New folder")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let entry = TerminalProfileEntry(title: "Moved", agent: "codex", cwd: base.appendingPathComponent("Deleted").path,
            conversationID: UUID().uuidString.lowercased(), providerHome: base.path, executionSettings: .init(model: "fixture"))
        let member = SessionGroupMember(agent: .codex, title: entry.title, cwd: entry.cwd, conversationID: entry.conversationID, providerHome: base.path)
        let group = SessionGroup(name: "Saved", members: [member], leaderMemberID: member.id)
        let profile = TerminalSessionProfile(name: "Move", entries: [entry], groups: [
            .init(group: group, links: [.init(entryID: entry.id, memberID: member.id)])
        ])
        let store = TerminalProfileStore(directory: base.appendingPathComponent("profiles"))
        let saved = try store.save(profile)
        let bytes = try Data(contentsOf: store.file(profile.id))
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(base.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ query: String) throws { try expectEqual(sqlite3_exec(db, query, nil, nil, nil), SQLITE_OK) }
        try sql("CREATE TABLE threads (id TEXT, cwd TEXT, source TEXT, archived INTEGER, attached_thread_parent_id TEXT)")
        let path = moved.path.replacingOccurrences(of: "'", with: "''")
        try sql("INSERT INTO threads VALUES('\(UUID().uuidString)','\(path)','cli',0,NULL)")
        let opened = OSAllocatedUnfairLock(initialState: [TerminalProfileEntry]())
        func restore() async throws -> TerminalProfileRestoreResult {
            try await TerminalProfileRestorer(terminalProcess: { nil }).restore(saved, selected: [entry.id], active: [],
                launch: { value,_ in opened.withLock { $0.append(value) }; return "/dev/ttys583" })[0]
        }
        try expectEqual(try await restore().phase, .failed)
        try sql("INSERT INTO threads VALUES('\(entry.conversationID)','\(path)','cli',1,NULL)")
        try expectEqual(try await restore().phase, .failed)
        try sql("UPDATE threads SET archived=0,attached_thread_parent_id='parent'")
        try expectEqual(try await restore().phase, .failed)
        try sql("UPDATE threads SET attached_thread_parent_id=NULL")
        let result = try await restore()
        try expectEqual(result.phase, .opened)
        var expected = saved.entries[0]
        expected.cwd = moved.path
        try expectEqual(opened.withLock { $0 }, [expected])
        #if DEBUG
        let attached = try saved.applyingRestoredDirectories([result]).validated()
        try expectEqual(attached.groups?.first?.group.members.first?.cwd, moved.path)
        #endif
        try expectEqual(try Data(contentsOf: store.file(profile.id)), bytes)
    }

    @MainActor func testProfileVolumeDisconnect() async throws {
        let drive = TerminalProfileEntry(title: "Drive", agent: "claude", cwd: "/Volumes/Example/project", conversationID: UUID().uuidString)
        let local = TerminalProfileEntry(title: "Local", agent: "agy", cwd: "/local", conversationID: UUID().uuidString)
        let profile = TerminalSessionProfile(name: "Unplug", entries: [drive, local])
        let mounted = OSAllocatedUnfairLock(initialState: true)
        let launches = OSAllocatedUnfairLock(initialState: [UUID]())
        let values = try await TerminalProfileRestorer(terminalProcess: { nil }).restore(profile, selected: [local.id, drive.id],
            active: [], directoryExists: { $0 == local.cwd || mounted.withLock { $0 } }, prepareTerminal: { row,_ in
                mounted.withLock { $0 = false }
                return row.id == drive.id ? "/dev/ttys584" : "/dev/ttys585"
            }, launch: { row,_ in launches.withLock { $0.append(row.id) }; return "/dev/ttys585" })
        try expectEqual(values.map(\.phase), [.failed, .opened])
        try expectEqual(launches.withLock { $0 }, [local.id])
        #if DEBUG
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let paths = await TerminalProfileDirectories.resolve([drive, local], check: { path in
            if path == drive.cwd { _ = release.wait(timeout: .now() + 4) }
            return true
        }, timeout: 0.4)
        try expectEqual(paths, [local.id: local.cwd])
        #endif
    }
}
