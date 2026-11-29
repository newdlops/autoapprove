import AutoApproveCore
import CSQLite
import CryptoKit
import Foundation

private let auditRecords = ProcessDiscovery.parse("""
1 0 ?? 1 0 Tue Oct 13 09:00:00 2026 /sbin/launchd
20 1 ?? 20 0 Tue Oct 13 09:00:00 2026 /fixture/iTerm2/iTermServer
40 20 ttys980 40 41 Tue Oct 13 09:00:00 2026 /bin/zsh
41 40 ttys980 41 41 Tue Oct 13 09:00:00 2026 codex
50 20 ttys981 50 51 Tue Oct 13 09:00:00 2026 /bin/zsh
51 50 ttys981 51 51 Tue Oct 13 09:00:00 2026 claude
""")

@MainActor private func auditEngine(_ paths: AppPaths) throws -> ApprovalEngine {
    let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { auditRecords },
        terminalInputAvailable: { false }, isolateByDefault: true, codexAccountTargets: { _ in [] },
        codexManagedServers: .init(inspect: { _, _ in .init(phase: .unavailable, detail: "fixture") },
                                   prepare: { _, _ in .init(phase: .unavailable, detail: "fixture") }))
    let sessions = ProcessDiscovery.sessions(auditRecords, environment: { _ in [:] }).map { session in
        var session = session
        session.cwd = "/fixture"
        if session.agent == .codex { session.channel = .itermScreen }
        return session
    }
    engine.updateDiscovery(sessions, records: auditRecords)
    return engine
}

private func auditScreen(_ command: String) -> String {
    "Would you like to run the following command?\n\nReason: fixture command review\n\n$ " + command +
    "\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel"
}

private func auditJSON(_ object: JSONObject) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
}

// Store the actual pre-upgrade JSON shape, including an audit event nested in a saved hook reply.
private func insertLegacyReceipt(path: String, payload: JSONObject, audit: JSONObject, now: Date) throws {
    let digest = SHA256.hash(data: Data(try auditJSON(payload).utf8)).map { String(format: "%02x", $0) }.joined()
    let reply = try auditJSON(["legacyReply": true])
    let object: JSONObject = ["id": payload["requestID"]!, "fingerprint": digest, "sessionID": audit["sessionID"]!,
        "createdAt": now.timeIntervalSinceReferenceDate, "expiresAt": now.addingTimeInterval(600).timeIntervalSinceReferenceDate,
        "acknowledged": true, "response": reply, "audit": audit]
    var db: OpaquePointer?
    try expectEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    let sql = "INSERT INTO claude_hooks(id,expires,json) VALUES(json_extract(?1,'$.id'),?2,?1)"
    try expectEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    try expectEqual(sqlite3_bind_text(statement, 1, try auditJSON(object), -1, transient), SQLITE_OK)
    try expectEqual(sqlite3_bind_double(statement, 2, now.addingTimeInterval(600).timeIntervalSince1970), SQLITE_OK)
    try expectEqual(sqlite3_step(statement), SQLITE_DONE)
}

extension ApprovalTests {
    @MainActor func testDeletionGuardAuditScreenOccurrencesAndLegacyState() async throws {
        let record = auditRecords.first { $0.pid == 41 }!, now = Date()
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        try paths.prepare()
        let store = try AuditStore(path: paths.database), key = "systemSafety:" + record.key
        let notice: JSONObject = ["id": "old-notice", "risk": ["kind": "fileDeletion", "evidence": "legacy reason"],
            "request": "old request", "phase": "cancelled", "message": "fixture",
            "date": now.timeIntervalSinceReferenceDate, "updatedAt": now.timeIntervalSinceReferenceDate]
        try store.set(key, try auditJSON(["notice": notice, "submitAttempts": 0]))
        var engine = try auditEngine(paths)
        defer { engine.stop() }
        try expectNil(store.value(key))
        try expectNil(engine.snapshot.sessions.first { $0.id == record.key }?.systemSafety)
        func frame(_ text: String) { engine.receiveScreen(sessionID: record.key, raw: text, generation: record.key, source: .itermScreen) }
        func guardEvents() -> [AuditEvent] { store.recent().filter { $0.guardDecision != nil } }
        let prompt = auditScreen("sudo id")
        frame(prompt)
        let first = guardEvents()
        try expectEqual(first.map { $0.guardDecision?.rule }, [.privileged])
        try expectEqual(first.first?.outcome, "자동 승인 보류 · privilege.admin")
        frame(""); frame(prompt)
        try expectEqual(guardEvents().map(\.id), first.map(\.id))
        engine.stop()
        engine = try auditEngine(paths)
        frame(prompt)
        try expectEqual(guardEvents().map(\.id), first.map(\.id))
        frame("• Working · esc to interrupt\n\n› \nfixture-model · /fixture · 89% context left")
        try expectEqual(engine.snapshot.sessions.first { $0.id == record.key }?.phase, .working)
        frame(prompt)
        let repeated = guardEvents()
        try expectEqual(Set(repeated.map(\.id)).count, 2)
        try expect(repeated.allSatisfy { $0.guardDecision?.disposition == .hold })
        frame(auditScreen("rm /System/Library/fixture-report.txt"))
        frame(auditScreen("rm /System/Library/fixture-report.txt"))
        let block = guardEvents().filter { $0.guardDecision?.rule == .osPath }
        try expectEqual(block.count, 1)
        try expectEqual(block.first?.guardDecision?.target, "/System/Library/fixture-report.txt")
        try expectEqual(block.first?.guardDecision?.disposition, .block)
        let counts = (await engine.diagnostics())["guardDecisions"] as? [String: [String: Int]]
        try expectEqual(counts, ["privilege.admin": ["hold": 1], "delete.os-path": ["block": 1]])
    }

    @MainActor func testDeletionGuardAuditHookIdentityAndLegacyReceipt() async throws {
        let record = auditRecords.first { $0.pid == 51 }!, now = Date()
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        var engine = try auditEngine(paths)
        defer { engine.stop() }
        let store = try AuditStore(path: paths.database)
        let provider = "fixture-audit-claude"
        _ = engine.handleHook(["requestID": UUID().uuidString, "session_id": provider, "hook_event_name": "SessionStart",
                               "agentPID": NSNumber(value: record.pid), "agentStarted": record.started])
        var request: JSONObject = ["autoapproveProtocol": 1, "requestID": UUID().uuidString,
            "autoapproveExpiresAt": now.addingTimeInterval(600).timeIntervalSince1970, "session_id": provider,
            "agentPID": NSNumber(value: record.pid), "agentStarted": record.started, "cwd": "/fixture", "tty": "/dev/ttys981",
            "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "one", "tool_input": ["command": "sudo id"]]
        func events() -> [AuditEvent] { store.recent().filter { $0.guardDecision != nil } }
        _ = try engine.handleClaudeHook(request, at: now)
        let one = events()
        try expectEqual(one.map { $0.guardDecision?.rule }, [.privileged])
        _ = try engine.handleClaudeHook(request, at: now)
        request["requestID"] = UUID().uuidString
        request["hook_event_name"] = "PermissionRequest"
        _ = try engine.handleClaudeHook(request, at: now)
        try expectEqual(events().map(\.id), one.map(\.id))
        request["tool_use_id"] = "two"
        request["requestID"] = UUID().uuidString
        _ = try engine.handleClaudeHook(request, at: now)
        try expectEqual(Set(events().map(\.id)).count, 2)
        let counts = (await engine.diagnostics())["guardDecisions"] as? [String: [String: Int]]
        try expectEqual(counts, ["privilege.admin": ["hold": 2]])

        let legacy: JSONObject = ["id": "legacy-audit", "sessionID": record.key, "date": now.timeIntervalSinceReferenceDate,
            "summary": "ordinary fixture", "outcome": "승인 전달", "source": "Claude 훅"]
        let event = try JSONDecoder().decode(AuditEvent.self, from: Data(try auditJSON(legacy).utf8))
        try store.append(event)
        request["requestID"] = UUID().uuidString
        request["tool_input"] = ["command": "pwd"]
        try insertLegacyReceipt(path: paths.database, payload: request, audit: legacy, now: now)
        engine.stop()
        engine = try auditEngine(paths)
        let result = try engine.handleClaudeHook(request, at: now)
        let bridge = result["autoapproveBridge"] as? JSONObject
        try expectEqual((bridge?["response"] as? JSONObject)?["legacyReply"] as? Bool, true)
        try expectEqual(try store.history(search: "ordinary fixture").events, [event])
        try expectEqual(events().count, 2)
    }

    func testDeletionGuardAuditDecodesPolicyFromRule() throws {
        let forged: JSONObject = ["rule": "privilege.admin", "target": "sudo id", "unresolved": false,
            "kind": "fileDeletion", "disposition": "block", "evidence": "obsolete classification"]
        let restored = try JSONDecoder().decode(SystemCommandRisk.self, from: Data(try auditJSON(forged).utf8))
        try expectEqual(restored, SystemCommandRisk.detect("sudo id"))
        var protected = forged
        protected["rule"] = "delete.os-path"; protected["disposition"] = "hold"; protected["target"] = "/System/Library/fixture"
        let block = try JSONDecoder().decode(SystemCommandRisk.self, from: Data(try auditJSON(protected).utf8))
        try expectEqual(block, SystemCommandRisk.detect("rm /System/Library/fixture"))
    }

    @MainActor func testDeletionGuardAuditAgyToolIdentifiers() async throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let engine = try auditEngine(paths)
        defer { engine.stop() }
        let agent = ProcessDiscovery.parse("61 1 ttys982 61 61 Tue Oct 13 09:00:00 2026 agy")[0]
        let provider = UUID().uuidString
        func decision(_ id: String?, _ command: String) throws -> String? {
            var call: JSONObject = ["name": "run_command", "args": ["CommandLine": command]]
            if let id { call["id"] = id }
            let envelope: JSONObject = ["hookEventName": "PreToolUse", "conversationId": provider, "toolCall": call]
            let event = try JSONDecoder().decode(AgyHookRequest.self, from: Data(try auditJSON(envelope).utf8))
            return engine.agyPermission(event, from: agent)["decision"] as? String
        }
        for id in ["first", "first", "second", nil] {
            try expectEqual(try decision(id, "sudo echo private-fixture"), "ask")
        }
        try expectEqual(try decision("third", "rm /System/Library/fixture"), "deny")
        try expectEqual(try decision("third", "rm /System/Library/fixture"), "deny")
        let events = try AuditStore(path: paths.database).recent().filter { $0.guardDecision != nil }
        try expectEqual(events.count, 3)
        try expect(events.allSatisfy { $0.source == "agy 훅" && $0.request == nil })
        try expectFalse(String(decoding: try JSONEncoder().encode(events), as: UTF8.self).contains("private-fixture"))
        try expectEqual(events.first { $0.guardDecision?.rule == .osPath }?.guardDecision?.target, "/System/Library/fixture")
        let counts = (await engine.diagnostics())["guardDecisions"] as? [String: [String: Int]]
        try expectEqual(counts, ["privilege.admin": ["hold": 2], "delete.os-path": ["block": 1]])
    }
}
