import Foundation
import AutoApproveCore

extension ApprovalTests {
    func testCodexProfileRecoversEmptyClearedThread() throws {
        let old = UUID().uuidString.lowercased(), fresh = UUID().uuidString.lowercased()
        let entry = TerminalProfileEntry(title: "작업 탭", agent: "codex", cwd: "/fixture", conversationID: old,
                                         executionSettings: .init(model: "fixture", reasoningEffort: "high", serviceTier: "priority"))
        var named = false, calls = [String]()
        let rpc: CodexProfileResume.Request = { method, params in
            calls.append(method)
            let id = params["threadId"] as? String ?? fresh
            let row: JSONObject = ["id": id, "cwd": entry.cwd, "source": "cli", "status": ["type": "idle"]]
            switch method {
            case "thread/read": return ["thread": row]
            case "thread/resume":
                if !named { throw CodexControlRPCError(method: method, code: -32600, reason: "no rollout found for thread id " + id) }
                return ["thread": row]
            case "thread/name/set":
                try expectEqual(params["name"] as? String, entry.title)
                named = true
                return [:]
            case "thread/start":
                try expectEqual(params["model"] as? String, "fixture")
                try expectEqual((params["config"] as? JSONObject)?["model_reasoning_effort"] as? String, "high")
                try expectEqual(params["serviceTier"] as? String, "priority")
                return ["thread": row]
            default: throw AppError.message("Unexpected RPC " + method)
            }
        }
        try expectEqual(try CodexProfileResume.check(entry, request: rpc), .ready)
        try expectEqual(calls, ["thread/read","thread/resume","thread/name/set","thread/resume"])
        var reads = 0, waits = [TimeInterval]()
        let status = try CodexProfileResume.preflight(entry, read: { _ in
            reads += 1
            if reads == 1 { throw CodexControlRPCError(method: "thread/read", code: -32001, reason: "busy") }
            return reads == 2 ? .missing : .ready
        }, pause: { waits.append($0) })
        try expectEqual(status, .ready); try expectEqual(waits.count, 2)
        reads = 0
        try expectThrows(try CodexProfileResume.preflight(entry, read: { _ in
            reads += 1; throw CodexControlRPCError(method: "thread/read", code: -32600, reason: "permission denied")
        }, pause: { _ in }))
        try expectEqual(reads, 1)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TerminalProfileStore(directory: dir)
        let profile = try store.save(.init(name: "복구", entries: [entry]))
        var created = 0
        func replace(_ value: TerminalProfileEntry) throws -> String {
            named = false; created += 1
            return try CodexProfileResume.replacement(for: value, request: rpc)
        }
        let first = try store.recoverMissing(entry, profileID: profile.id, makeReplacement: replace)
        let second = try store.recoverMissing(entry, profileID: profile.id, makeReplacement: replace)
        try expectEqual(first, second); try expectEqual(created, 1)
        try expectEqual(first.id, entry.id); try expectEqual(first.conversationID, fresh)
        try expectEqual(first.recoveredFromConversationID, old); try expectEqual(first.executionSettings, entry.executionSettings)
    }
}
