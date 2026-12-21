import Foundation
import AutoApproveCore
import os

@MainActor private final class CustomizationFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-customization-" + UUID().uuidString)
    let engine: ApprovalEngine
    let sessions: [AgentSession]
    var paths: AppPaths { AppPaths(directory: root) }

    init() throws {
        engine = try ApprovalEngine(paths: AppPaths(directory: root), terminalReader: { ttys in
            TerminalSnapshot(screens: ttys.map { TerminalScreen(tty: $0, contents: "Working", title: "도구가 갱신한 제목") })
        })
        sessions = (0..<2).map { index in
            var session = AgentSession(id: "process:\(1400 + index):customization", agent: .claude,
                pid: Int32(1400 + index), started: "customization", tty: "/dev/customization-\(index)", cwd: "/tmp/shared-project", terminal: .terminal)
            session.channel = .hook; session.terminalTitle = "원래 제목 \(index)"
            return session
        }
        engine.updateDiscovery(sessions, records: [])
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

extension ApprovalTests {
    func testSessionTabTitleTargetsOnlyTheOriginalTab() async throws {
        let records = ProcessDiscovery.parse("""
        95181 1 ttys811 95181 95181 Wed Oct 28 22:00:00 2026 /fixture/codex
        95182 1 ttys812 95182 95182 Wed Oct 28 22:01:00 2026 /fixture/claude
        """)
        for host in [ScreenHost.terminal, .iterm] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let gate = ObservationReadGate(blocking: 1)
            let writes = OSAllocatedUnfairLock(initialState: [ScreenTarget]())
            var adapter = gate.adapter
            adapter.setTabLabel = { target, label in
                writes.withLock { $0.append(target) }
                return label.rendered
            }
            let engine = try ApprovalEngine(paths: .init(directory: root), claudeRegistryReader: { _ in [] },
                processReader: { records }, screenAdapters: [host: adapter], isolateByDefault: true, nativeKeyboardActivity: .inactive)
            defer { gate.release(0); engine.stop() }
            await engine.connectScreenHost(host)
            var sessions = records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid,
                started: $0.started, tty: "/dev/" + $0.tty, cwd: "/shared", terminal: host.kind) }
            sessions[0].terminalTitle = "🔵 기존 이름"
            let first = sessions[0], second = sessions[1]
            engine.updateDiscovery(sessions, records: records)
            let metadata = SessionCustomization(title: "표시 이름", note: "유지", color: .red)
            try engine.setCustomization(first.id, value: metadata)
            try expect(first.canRenameTerminalTab)
            try expectEqual(first.editableTabTitle, "기존 이름")
            let read = Task { await engine.refreshScreenHost(host) }
            try await gate.waitForReads(1)
            try await engine.renameTerminalTab(first, title: "  🔵 새 '제목'  ")
            try expectEqual(engine.snapshot.sessions.first { $0.id == first.id }?.terminalTitle, "🔵 새 '제목'")
            try expectNil(engine.snapshot.sessions.first { $0.id == second.id }?.terminalTitle)
            gate.release(0)
            await read.value
            let updated = engine.snapshot.sessions.first { $0.id == first.id }
            try expectEqual(updated?.terminalTitle, "🔵 새 '제목'", "A pending screen read must not undo an edit")
            try expectEqual(updated?.customization, metadata)
            try expectEqual(updated?.displayedTerminalTitle, metadata.title)
            try expectEqual(writes.withLock { $0 }, [ScreenTarget(tty: first.tty, jobPIDs: [first.pid],
                sourcePID: first.pid, sourceStarted: first.started)])
        }
    }

    func testSessionTabTitleRejectsStaleOrUnconfirmedEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = ProcessDiscovery.parse("95183 1 ttys813 95183 95183 Wed Oct 28 22:00:00 2026 /fixture/codex")
        let process = records[0], live = OSAllocatedUnfairLock(initialState: records)
        let writes = OSAllocatedUnfairLock(initialState: [String]())
        var adapter = ObservationReadGate(blocking: 0).adapter
        adapter.setTabLabel = { _, label in
            writes.withLock { $0.append(label.rendered) }
            if label.title == "busy" { throw AutomationIPC.Failure.busy }
            return label.title == "mismatch" ? "unexpected" : label.rendered
        }
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { live.withLock { $0 } },
            screenAdapters: [.terminal: adapter], isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        let session = AgentSession(id: process.key, agent: .codex, pid: process.pid, started: process.started,
                                   tty: "/dev/" + process.tty, cwd: "/shared", terminal: .terminal)
        engine.updateDiscovery([session], records: records)
        func reject(_ original: AgentSession, _ title: String) async throws {
            do { try await engine.renameTerminalTab(original, title: title) }
            catch { return }
            throw AppError.message("Unexpected tab title success")
        }
        var stale = session
        stale.started = "different"; try await reject(stale, "stale")
        stale = session; stale.tty = "/dev/ttys814"; try await reject(stale, "wrong tab")
        stale = session; stale.terminal = .vscode; try expect(!stale.canRenameTerminalTab)
        stale = session; stale.phase = .ended; try expect(!stale.canRenameTerminalTab)
        live.withLock { $0[0].started = "reused" }
        try await reject(session, "reused")
        live.withLock { $0 = records }
        for title in [" ", "a\nb", "bad\u{1b}input", String(repeating: "가", count: 81), "busy", "mismatch"] {
            try await reject(session, title)
        }
        try expectNil(engine.snapshot.sessions.first?.terminalTitle)
        let valid = String(repeating: "가", count: 80)
        try await engine.renameTerminalTab(session, title: valid)
        try expectEqual(engine.snapshot.sessions.first?.terminalTitle, valid)
        engine.updateDiscovery([], records: [])
        try await reject(session, "ended")
        try expectEqual(writes.withLock { $0 }, ["busy", "mismatch", valid], "Failures cannot queue a delayed write")
    }

    func testCustomizationPersistsAndStaysInItsSession() async throws {
        let fixture = try CustomizationFixture(), engine = fixture.engine, first = fixture.sessions[0], second = fixture.sessions[1]
        try engine.setAutomatic(first.id, enabled: true)
        let label = SessionCustomization(title: "결제 API", note: "내일 확인\n중복 결제 회귀 검사", color: .blue)
        try engine.setCustomization(first.id, value: label)
        try expectEqual(engine.snapshot.sessions.first { $0.id == first.id }?.customization, label)
        try expect(engine.snapshot.sessions.first { $0.id == second.id }?.customization == nil, "The same project cannot share labels")
        engine.updateDiscovery(fixture.sessions.reversed(), records: [], directories: [first.id: "/tmp/moved-project"])
        await engine.connectTerminal()
        let changed = engine.snapshot.sessions.first { $0.id == first.id }!
        try expectEqual(changed.displayedTerminalTitle, "결제 API")
        try expectEqual(changed.terminalTitle, "도구가 갱신한 제목")
        try expectEqual(changed.customization, label)
        try expect(changed.automatic, "Editing labels must not change automation")
        try expectEqual(changed.pid, first.pid); try expectEqual(changed.tty, first.tty)
        let restored = try ApprovalEngine(paths: fixture.paths)
        restored.updateDiscovery([second], records: [])
        restored.updateDiscovery(fixture.sessions, records: [])
        try expectEqual(restored.snapshot.sessions.first { $0.id == first.id }?.customization, label)
        var reused = first; reused.id = "process:\(first.pid):new-start"; reused.started = "new-start"
        restored.updateDiscovery([reused, second], records: [])
        try expect(restored.snapshot.sessions.first { $0.id == reused.id }?.customization == nil, "PID or TTY reuse cannot inherit another execution's notes")
    }

    func testCustomizationResetAndSearch() throws {
        let fixture = try CustomizationFixture(), id = fixture.sessions[0].id
        try fixture.engine.setCustomization(id, value: SessionCustomization(title: "  Payment API  ", note: "\n메모로 찾기\n줄바꿈 유지\n", color: .green))
        let edited = fixture.engine.snapshot.sessions.first { $0.id == id }!
        try expectEqual(edited.customization?.title, "Payment API")
        try expectEqual(edited.customization?.note, "메모로 찾기\n줄바꿈 유지")
        for query in ["payment", "메모로 찾기", "원래 제목 0", "shared-project", "/dev/customization-0", "1400", "Claude"] {
            try expect(edited.matchesSearch(query), "Search must retain original fields and include names and notes: \(query)")
        }
        try expect(!edited.matchesSearch("다른 세션만의 메모"))
        try fixture.engine.setCustomization(id, value: SessionCustomization())
        try expect(fixture.engine.snapshot.sessions.first { $0.id == id }?.customization == nil)
        let restored = try ApprovalEngine(paths: fixture.paths)
        restored.updateDiscovery(fixture.sessions, records: [])
        let reset = restored.snapshot.sessions.first { $0.id == id }!
        try expectEqual(reset.displayedTerminalTitle, "원래 제목 0")
        try expect(!reset.matchesSearch("Payment API"))
    }

    func testCustomizationValidationAndCompatibility() throws {
        let valid = SessionCustomization(title: String(repeating: "👩‍💻", count: 80), note: String(repeating: "한", count: 2_000), color: .yellow)
        try expectEqual(try valid.normalized(), valid)
        try expectThrows(try SessionCustomization(title: String(repeating: "가", count: 81)).normalized())
        try expectThrows(try SessionCustomization(title: "첫째\n둘째").normalized())
        try expectThrows(try SessionCustomization(note: String(repeating: "가", count: 2_001)).normalized())
        let unknown = try JSONDecoder().decode(SessionCustomization.self, from: Data(#"{"title":"기록","note":"유지","color":"future-color"}"#.utf8))
        try expectEqual(unknown.title, "기록"); try expectEqual(unknown.note, "유지"); try expect(unknown.color == nil)
        let fixture = try CustomizationFixture(), store = try AuditStore(path: fixture.paths.database)
        try store.set("customization:\(fixture.sessions[0].id)", "broken json")
        let restored = try ApprovalEngine(paths: fixture.paths)
        restored.updateDiscovery(fixture.sessions, records: [])
        try expect(restored.snapshot.sessions.allSatisfy { $0.customization == nil })
        let legacy = try JSONEncoder().encode(fixture.sessions[0])
        try expect(!String(decoding: legacy, as: UTF8.self).contains("customization" + "\"" + ":"), "Legacy-compatible snapshots omit nil metadata")
        try expectEqual(try JSONDecoder().decode(AgentSession.self, from: legacy).displayedTerminalTitle, "원래 제목 0")
    }

    func testCustomizationFailureDoesNotPublishOrReviveSessions() throws {
        let fixture = try CustomizationFixture(), id = fixture.sessions[0].id
        try fixture.engine.setCustomization(id, value: SessionCustomization(title: "저장된 이름", color: .purple))
        let before = fixture.engine.snapshot.sessions
        try expectThrows(try fixture.engine.setCustomization("missing", value: SessionCustomization(title: "없음")))
        try expectThrows(try fixture.engine.setCustomization(id, value: SessionCustomization(title: String(repeating: "x", count: 81))))
        try expectEqual(fixture.engine.snapshot.sessions, before)
        let dropped = try CommandRunner.run("/usr/bin/sqlite3", [fixture.paths.database, "DROP TABLE settings;"])
        try expectEqual(dropped.status, 0)
        try expectThrows(try fixture.engine.setCustomization(id, value: SessionCustomization(title: "실패한 이름")))
        try expectEqual(fixture.engine.snapshot.sessions, before, "A failed save cannot look successful")
        fixture.engine.updateDiscovery([], records: [])
        try expectThrows(try fixture.engine.setCustomization(id, value: SessionCustomization(title: "종료됨")))
        try expect(fixture.engine.snapshot.sessions.allSatisfy { $0.phase == .ended })
    }
}
