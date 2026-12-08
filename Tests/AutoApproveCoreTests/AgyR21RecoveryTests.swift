#if DEBUG
import Foundation
import Darwin
import CSQLite
@testable import AutoApproveCore

extension ApprovalTests {
    @MainActor func testAgyUncleanCrashRecoveryAndDatabaseStartup() async throws {
        let agentRecord = ProcessDiscovery.parse("9981 1 ttys098 9981 9981 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        var session = AgentSession(id: agentRecord.key, agent: .agy, pid: agentRecord.pid, started: agentRecord.started,
                                   tty: "/dev/ttys098", cwd: "/tmp/proj", terminal: .iterm)
        session.channel = .itermScreen
        let noopITerm = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .sent }, reveal: { _ in nil })
        let conv = UUID().uuidString.lowercased()
        func decodeHook(_ name: String, _ conversation: String, _ extra: JSONObject = [:]) throws -> AgyHookRequest {
            var payload = extra
            payload["hookEventName"] = name
            payload["conversationId"] = conversation
            return try JSONDecoder().decode(AgyHookRequest.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        let safePwdHook = try decodeHook("PreToolUse", conv, [
            "toolCall": ["id": "call-r21-pwd", "name": "run_command", "args": ["CommandLine": "/bin/pwd"]]
        ])
        let dangerousHook = try decodeHook("PreToolUse", conv, [
            "toolCall": ["id": "call-r21-danger", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ])

        // 1) R20 P2-1: Unclean crash (leaving active:<old-token> in .agy-owner.lock) MUST:
        //    - NEVER set global `snapshot.health.auditError` (zero non-agy banner regression)
        //    - set dedicated `snapshot.health.agyHoldReason`
        //    - hold agy automatic approval while allowing safe manual `ask` (not blanket `deny`)
        //    - keep dangerous commands denied
        //    - recover cleanly via explicit `resetAgyApprovalHold()`, preserving prior receipts and
        //      clearing clean-session flags so pre-reset dialogs still require a fresh idle boundary.
        let crashDir = URL(fileURLWithPath: "/tmp/aa-r21-crash-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: crashDir) }
        let crashPaths = AppPaths(directory: crashDir)
        let e1 = try ApprovalEngine(paths: crashPaths, processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        try e1.start(poll: false)
        e1.stop()
        // Seed a recorded receipt and simulate unclean previous exit by leaving `active:<dead-token>` in `.agy-owner.lock`:
        let prevReceipt = "agy:\(conv):42:0"
        let prevCompleted = String(decoding: try JSONEncoder().encode([prevReceipt]), as: UTF8.self)
        let prevSID = UUID().uuidString, prevNonce = UUID().uuidString
        try AuditStore(path: crashPaths.database).setValues([
            "agyStoreID": prevSID,
            "agyWriteNonce": prevNonce,
            "agyApprovalReceipts": prevCompleted,
            "agyUnconfirmedReceipts": "[]",
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: prevSID, writeNonce: prevNonce, completed: prevCompleted, unconfirmed: "[]", guards: "{}").utf8)
            .write(to: crashDir.appendingPathComponent("agy-hook-guard-clean"))
        let deadSlot = "active:\(UUID().uuidString)\n"
        try Data((deadSlot + String(repeating: " ", count: max(0, 64 - deadSlot.utf8.count))).utf8)
            .write(to: crashDir.appendingPathComponent(".agy-owner.lock"))

        let e2 = try ApprovalEngine(paths: crashPaths, processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        e2.updateDiscovery([session], records: [agentRecord], agyIDs: [agentRecord.key: conv])
        try e2.setAutomatic(agentRecord.key, enabled: true)
        try e2.start(poll: false)
        try expectNil(e2.snapshot.health.auditError, "Unclean agy exit must never pollute global auditError banner")
        try expect(e2.snapshot.health.agyHoldReason != nil, "Unclean agy exit must populate dedicated agyHoldReason")
        try expectEqual(e2.handleAgyHook(safePwdHook, from: agentRecord)["decision"] as? String, "ask", "Unclean-exit hold must fall back to manual ask instead of hard-denying safe agy tools")
        try expectEqual(e2.handleAgyHook(dangerousHook, from: agentRecord)["decision"] as? String, "deny", "Dangerous commands remain blocked during agy hold")
        // Verify hold persists across restart until user explicitly resets it:
        e2.stop()

        let e2b = try ApprovalEngine(paths: crashPaths, processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        e2b.updateDiscovery([session], records: [agentRecord], agyIDs: [agentRecord.key: conv])
        try e2b.setAutomatic(agentRecord.key, enabled: true)
        try e2b.start(poll: false)
        try expectNil(e2b.snapshot.health.auditError)
        try expect(e2b.snapshot.health.agyHoldReason != nil, "Hold must persist until explicit user reset")
        try expectEqual(e2b.handleAgyHook(safePwdHook, from: agentRecord)["decision"] as? String, "ask")

        // Explicit user recovery via `resetAgyApprovalHold()`:
        try e2b.resetAgyApprovalHold()
        try expectNil(e2b.snapshot.health.agyHoldReason, "Explicit reset must clear agyHoldReason")
        try expectNil(e2b.snapshot.health.auditError)
        try expect(e2b.agyObservedCleanSessions.isEmpty, "Reset must require a fresh post-reset idle boundary before auto-approving dialogs")
        try expectEqual(e2b.handleAgyHook(safePwdHook, from: agentRecord)["decision"] as? String, "auto_approve", "Safe agy PreToolUse resumes normal policy after explicit reset")
        try expectEqual(try AuditStore(path: crashPaths.database, readOnly: true).strictValue("agyApprovalReceipts"), prevCompleted, "Explicit reset must preserve prior approval receipts to prevent replay")
        try expectFalse(FileManager.default.fileExists(atPath: crashDir.appendingPathComponent("agy-hook-guard-unsaved").path))
        e2b.stop()

        // Subsequent clean restart has zero hold and zero errors:
        let e3 = try ApprovalEngine(paths: crashPaths, processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        defer { e3.stop() }
        try e3.start(poll: false)
        try expectNil(e3.snapshot.health.agyHoldReason, "Clean restart after reset must stay clear")
        try expectNil(e3.snapshot.health.auditError)

        // Broken unwritable lock file prevents reset cleanly and keeps hold active:
        let brokenDir = URL(fileURLWithPath: "/tmp/aa-r21-broken-\(UUID().uuidString.prefix(8))")
        defer {
            _ = chmod(brokenDir.appendingPathComponent(".agy-owner.lock").path, 0o600)
            try? FileManager.default.removeItem(at: brokenDir)
        }
        try AppPaths(directory: brokenDir).prepare()
        let brokenLockURL = brokenDir.appendingPathComponent(".agy-owner.lock")
        try Data().write(to: brokenLockURL)
        try expectEqual(chmod(brokenLockURL.path, 0o000), 0)
        let brokenEngine = try ApprovalEngine(paths: AppPaths(directory: brokenDir), processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        defer { brokenEngine.stop() }
        try brokenEngine.start(poll: false)
        try expectNil(brokenEngine.snapshot.health.auditError, "Broken agy lock must not pollute global auditError")
        try expect(brokenEngine.snapshot.health.agyHoldReason != nil)
        try expectThrows(try brokenEngine.resetAgyApprovalHold())
        try expect(brokenEngine.snapshot.health.agyHoldReason != nil)

        // 2) R20 P2-2: 0-byte `state.sqlite` initializes cleanly without blocking app startup:
        let zeroDir = URL(fileURLWithPath: "/tmp/aa-r21-zero-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: zeroDir) }
        let zeroPaths = AppPaths(directory: zeroDir)
        try zeroPaths.prepare()
        try Data().write(to: URL(fileURLWithPath: zeroPaths.database))
        let zeroEngine = try ApprovalEngine(paths: zeroPaths, processReader: { [] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        defer { zeroEngine.stop() }
        try zeroEngine.start(poll: false)
        try expectNil(zeroEngine.snapshot.health.auditError)
        try expectNil(zeroEngine.snapshot.health.agyHoldReason)

        // 0-byte DB alongside pre-existing agy seal still starts for non-agy while isolating agy fail-closed:
        let zeroAgyDir = URL(fileURLWithPath: "/tmp/aa-r21-zero-agy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: zeroAgyDir) }
        let zeroAgyPaths = AppPaths(directory: zeroAgyDir)
        try zeroAgyPaths.prepare()
        try Data().write(to: URL(fileURLWithPath: zeroAgyPaths.database))
        try Data("preexisting-seal\n".utf8).write(to: zeroAgyDir.appendingPathComponent("agy-hook-guard-clean"))
        let zeroAgyEngine = try ApprovalEngine(paths: zeroAgyPaths, processReader: { [agentRecord] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        defer { zeroAgyEngine.stop() }
        try zeroAgyEngine.start(poll: false)
        try expectNil(zeroAgyEngine.snapshot.health.auditError)
        try expect(zeroAgyEngine.snapshot.health.agyHoldReason != nil)

        // 3) R20 P2-2: Pre-v0.2.22 partial non-WAL AutoApprove DB (`settings` + `events`, no `claude_hooks`)
        //    starts cleanly, upgrades to WAL, and repairs missing `claude_hooks` table:
        let partialDir = URL(fileURLWithPath: "/tmp/aa-r21-partial-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: partialDir) }
        let partialPaths = AppPaths(directory: partialDir)
        try partialPaths.prepare()
        var pRaw: OpaquePointer?
        try expectEqual(sqlite3_open(partialPaths.database, &pRaw), SQLITE_OK)
        let preLegacySQL = "PRAGMA journal_mode=DELETE; CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE events (id TEXT PRIMARY KEY, date REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX events_date ON events(date DESC, id DESC);"
        try expectEqual(sqlite3_exec(pRaw, preLegacySQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(pRaw)
        let partialEngine = try ApprovalEngine(paths: partialPaths, processReader: { [] }, screenAdapters: [.iterm: noopITerm], nativeKeyboardActivity: .inactive)
        defer { partialEngine.stop() }
        try partialEngine.start(poll: false)
        try expectNil(partialEngine.snapshot.health.auditError)
        try expectNil(partialEngine.snapshot.health.agyHoldReason)
    }
}
#endif
