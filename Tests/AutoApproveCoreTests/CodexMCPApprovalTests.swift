import Foundation
import AutoApproveCore

private let autoApproveMenu = """
Field 1/1
Allow the autoapprove MCP server to run tool "manage_group_member_goal"?

action: create
goalRevision: none
groupID: 00000000-0000-4000-8000-000000000001

› 1. Allow                  Run the tool and continue
  2. Allow for this session Run the tool and remember this choice for this session
  3. Always allow           Run the tool and remember this choice for future tool calls
  4. Cancel                 Cancel this tool call
enter to submit | esc to cancel
"""

extension ApprovalTests {
    func testIdenticalAutoApproveToolCallsRequireSeparateItems() throws {
        guard let prompt = PromptDetector.detect(autoApproveMenu, agent: .codex),
              let permission = AutoApproveToolPermission(prompt) else { throw AppError.message("Missing MCP approval") }
        try expectEqual(prompt.answer, "1")
        for other in ["fixture", "autoapprove-local"] {
            let raw = autoApproveMenu.replacingOccurrences(of: "autoapprove MCP", with: other + " MCP")
            try expectNil(PromptDetector.detect(raw, agent: .codex).flatMap(AutoApproveToolPermission.init))
        }
        try expectNil(PromptDetector.detect(autoApproveMenu.replacingOccurrences(of: "1. Allow ", with: "1. Always allow "), agent: .codex))
        let visible = ["action": "create", "goalRevision": "none", "groupID": "00000000-0000-4000-8000-000000000001"]
        let first: JSONObject = ["type": "mcpToolCall", "server": "autoapprove", "tool": "manage_group_member_goal",
            "id": "original", "status": "completed", "startedAtMs": Int64(100), "completedAtMs": Int64(1250),
            "arguments": visible.merging(["memberID": "first"]) { $1 }]
        let next: JSONObject = ["type": "mcpToolCall", "server": "autoapprove", "tool": "manage_group_member_goal",
            "id": "next", "status": "inProgress", "startedAtMs": Int64(1254), "durationMs": NSNull(),
            "arguments": visible.merging(["memberID": "second"]) { $1 }]
        func verified(_ items: [JSONObject]) throws -> String? {
            let turns: [JSONObject] = [["status": "inProgress", "id": "turn", "items": items]]
            let json = try JSONSerialization.data(withJSONObject: turns)
            let decoded = try JSONSerialization.jsonObject(with: json) as? [JSONObject] ?? []
            return CodexSubagentApprovals.nextAutoApproveItem(turns: decoded, permission: permission,
                dispatchedAt: Date(timeIntervalSince1970: 1), now: Date(timeIntervalSince1970: 2))
        }
        try expectEqual(try verified([first, next]), "next")
        try expectEqual(try verified([first.merging(["status": "failed"]) { $1 }, next]), "next")
        try expectNil(try verified([next]))
        try expectNil(try verified([first, first, next]))
        try expectNil(try verified([first, next, ["type": "commandExecution", "status": "inProgress"]]))
        for change: JSONObject in [["id": "original"], ["server": "other"], ["tool": "manage_group_task"],
            ["startedAtMs": 1200], ["startedAtMs": 3000], ["result": [:]], ["durationMs": 10],
            ["arguments": visible.merging(["action": "pause"]) { $1 }]] {
            try expectNil(try verified([first, next.merging(change) { $1 }]))
        }
        for change: JSONObject in [["completedAtMs": 900], ["startedAtMs": 1100], ["status": "inProgress"]] {
            try expectNil(try verified([first.merging(change) { $1 }, next]))
        }

        func paged(_ scenario: String) throws -> String? {
            func entry(_ item: JSONObject) -> JSONObject {
                var payload = item
                let started = payload.removeValue(forKey: "startedAtMs") ?? NSNull()
                let completed = payload.removeValue(forKey: "completedAtMs") ?? NSNull()
                return ["turnId": "turn", "item": payload, "startedAtMs": started, "completedAtMs": completed]
            }
            let turns = try CodexSubagentApprovals.autoApproveTurns(threadID: "root", permission: permission) { method, params in
                try expectEqual(params["threadId"] as? String, "root")
                if method == "thread/turns/list" {
                    try expectEqual(params["itemsView"] as? String, "notLoaded")
                    return ["data": [["id": "turn", "status": "inProgress"]]]
                }
                try expectEqual(method, "thread/items/list")
                try expectEqual(params["turnId"] as? String, "turn")
                if params["cursor"] == nil { return ["data": [entry(next)], "nextCursor": "page2"] }
                var page = [entry(first)]
                if scenario == "parallel" { page.append(entry(["type": "commandExecution", "status": "inProgress"])) }
                if scenario == "foreign" { page[0]["turnId"] = "other" }
                if scenario == "loop" { return ["data": page, "nextCursor": "page2"] }
                return ["data": page, "nextCursor": NSNull()]
            }
            return CodexSubagentApprovals.nextAutoApproveItem(turns: turns, permission: permission,
                dispatchedAt: Date(timeIntervalSince1970: 1), now: Date(timeIntervalSince1970: 2))
        }
        try expectEqual(try paged("complete"), "next")
        for scenario in ["parallel", "foreign", "loop"] { try expectNil(try paged(scenario)) }
    }

    func testIdenticalAutoApproveMenusDispatchOncePerVerifiedCall() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var writes = 0, checks = 0
            func write() -> TerminalDelivery { lock.withLock { writes += 1 }; return .sent }
            func verify() -> String { lock.withLock { checks += 1 }; return "next" }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-mcp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory), probe = Probe()
        try paths.prepare()
        let records = ProcessDiscovery.parse("82071 1 ttys875 82071 82071 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        var session = AgentSession(id: records[0].key, agent: .codex, pid: records[0].pid, started: records[0].started,
            tty: "/dev/ttys875", cwd: directory.path, terminal: .terminal)
        session.channel = .terminalScreen
        let thread = "00000000-0000-4000-8000-000000000042"
        let binding = CodexApprovalBinding(threadID: thread, title: "fixture")
        try AuditStore(path: paths.database).set("codexApprovalBinding:" + session.id, String(decoding: try JSONEncoder().encode(binding), as: UTF8.self))
        let reply = CodexReplyTarget(executable: "", home: directory.path, threadID: thread)
        let transport = CodexReplyTransport(prepare: { _, _ in reply }, send: { _, _ in "queued" }, prepareMessage: { _ in reply })
        var queue = CodexQueueTransport(list: { _ in [] }, delete: { _, _ in .init(removed: []) })
        queue.nextAutoApproveCall = { target, cwd, _, _ in
            guard target.threadID == thread, cwd == directory.path else { return nil }
            return probe.verify()
        }
        let adapter = ScreenHostAdapter(screens: { _ in .init() }, approve: { target, raw, _ in
            guard target.tty == "/dev/ttys875", raw == autoApproveMenu else { return .screenChanged }
            return probe.write()
        }, reveal: { _ in nil })
        let engine = try ApprovalEngine(paths: paths, questionTransport: transport, processReader: { records },
            screenAdapters: [.terminal: adapter], codexQueue: queue, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.updateDiscovery([session], records: records)
        try engine.setAutomatic(session.id, enabled: true)
        for _ in 0..<18 {
            engine.receiveScreen(sessionID: session.id, raw: autoApproveMenu, generation: "same-tab")
            try await Task.sleep(for: .milliseconds(200))
        }
        try expectEqual(probe.lock.withLock { probe.checks }, 2)
        try expectEqual(probe.lock.withLock { probe.writes }, 2, "A duplicate server item must not authorize a third Return")
    }
}
