import Foundation
import CSQLite
import JavaScriptCore
import TerminalInputSupport
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

private func awaitProfileIDs(_ store: TerminalProfileStore, _ profile: UUID, _ ids: [String]) async throws -> TerminalSessionProfile {
    let end = Date().addingTimeInterval(5)
    while true {
        let saved = try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(profile)))
        if saved.entries.map(\.conversationID) == ids { return saved }
        guard Date() < end else { throw AppError.message("Timed out waiting for the profile to follow the cleared session") }
        try await Task.sleep(for: .milliseconds(25))
    }
}

private final class GroupClearFixture: @unchecked Sendable {
    private let lock = NSLock()
    var records: [ProcessRecord]
    private var ids: [String]
    private var heldRegistryID: String?
    private var screens: [String]
    private var clears = [0, 0, 0]
    private var statusReads = [0, 0, 0]
    private var labels: [String: String] = [:]
    private var labelWrites = 0
    private var labelBusy: AutomationIPC.Failure?
    func deferLabels(_ reason: AutomationIPC.Failure?) { lock.withLock { labelBusy = reason } }
    func label(on tty: String) -> String? { lock.withLock { labels[tty] } }
    private var activeTTY: String?
    private var keyboardOnMain=false
    private var lost = false
    let loseFirstReply: Bool
    init(leader: AgentKind, loseFirstReply: Bool = false) {
        records = ProcessDiscovery.parse("""
        105001 1 fixture501 105001 105001 Wed Oct 28 12:00:00 2026 /fixture/\(leader.rawValue)
        105002 1 fixture502 105002 105002 Wed Oct 28 12:00:00 2026 /fixture/\(leader == .codex ? "claude" : "codex")
        105003 1 fixture503 105003 105003 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        ids = records.map { _ in UUID().uuidString.lowercased() }
        screens = records.map { $0.agent == .codex ? ">_ OpenAI Codex (v0.169.0)\n /project\n› \n ? for shortcuts" : "Claude\n❯ \n ? for shortcuts" }
        self.loseFirstReply = loseFirstReply
    }
    func id(_ index: Int) -> String { lock.lock(); defer { lock.unlock() }; return ids[index] }
    func holdWorkerRegistry(_ hold: Bool) { lock.withLock { heldRegistryID = hold ? ids[1] : nil } }
    func workerRegistryID() -> String { lock.withLock { heldRegistryID ?? ids[1] } }
    func counts() -> [Int] { lock.lock(); defer { lock.unlock() }; return clears }
    func queries() -> Int { lock.lock(); defer { lock.unlock() }; return statusReads.reduce(0,+) }
    func setLabel(_ target: ScreenTarget, _ label: TerminalTabLabel) throws -> String {
        try lock.withLock {
            if let labelBusy { throw labelBusy }
            labels[target.tty] = label.rendered
            labelWrites += 1
            return label.rendered
        }
    }
    func labelCount() -> Int { lock.lock(); defer { lock.unlock() }; return labelWrites }
    func setActiveTTY(_ tty:String?) {lock.lock();defer {lock.unlock()};activeTTY=tty}
    func keyboardTTY() -> String? {lock.lock();defer {lock.unlock()};keyboardOnMain = keyboardOnMain || Thread.isMainThread;return activeTTY}
    func readKeyboardOnMain() -> Bool {lock.lock();defer {lock.unlock()};return keyboardOnMain}
    func draft(_ index: Int, enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        screens[index] = "fixture\n" + (records[index].agent == .codex ? "›" : "❯") + (enabled ? " unfinished draft" : " ") + "\n ? for shortcuts"
    }
    func resetIdentity(_ index: Int) { lock.lock(); defer { lock.unlock() }; ids[index] = UUID().uuidString.lowercased() }
    func screen(_ tty: String) -> String {
        lock.lock(); defer { lock.unlock() }; return screens[records.firstIndex { "/dev/" + $0.tty == tty }!]
    }
    func send(_ target: ScreenTarget, _ input: RemoteTerminalInput) throws -> TerminalDelivery {
        lock.lock(); defer { lock.unlock() }
        let index = records.firstIndex { "/dev/" + $0.tty == target.tty }!
        if input.bytes.contains("/clear") {
            clears[index] += 1; ids[index] = UUID().uuidString.lowercased()
            screens[index] = records[index].agent == .codex ? ">_ OpenAI Codex (v0.169.0)\n /project\n› \n ? for shortcuts" : "Claude\n❯ \n ? for shortcuts"
            if loseFirstReply && !lost { lost = true; throw RemoteHTTPError(409, "Owned lost reply", diagnostics: ["delivery": "unknown"]) }
        } else if input.bytes.contains("/status") {
            statusReads[index] += 1
            screens[index] += "\n>_ OpenAI Codex (v0.169.0)\nModel: fixture (reasoning high)\nDirectory: /project\nPermissions: workspace\nAgents.md: none\nSession: \(ids[index])\nstatus observation \(statusReads[index])\n› \n ? for shortcuts"
        }
        return .sent
    }
}

private actor ClearModelFixture {
    var requests: [String] = []

    func apply(_ id: String, model: String) throws {
        requests.append(id + "/" + model)
        if requests.count == 1 { throw AppError.message("Codex server reconnecting") }
    }
}

private actor AppliedClearSettings {
    var calls: [String: [TerminalProfileExecutionSettings]] = [:]
    func record(_ id: String, _ settings: TerminalProfileExecutionSettings) {
        calls[id, default: []].append(settings)
    }
}

extension ApprovalTests {
    func testRestoreClearedThreadModel() throws {
        let target = CodexReplyTarget(executable: "", home: "/fixture", threadID: UUID().uuidString)
        var model = "default", writes = 0, accepts = true
        var row: JSONObject = ["id": target.threadID, "cwd": "/project", "source": "cli", "status": ["type": "idle"]]
        func request(_ method: String, _ params: JSONObject) throws -> JSONObject {
            try expectEqual(params["threadId"] as? String, target.threadID)
            if method == "thread/read" { row["model"] = model; return ["thread": row] }
            try expectEqual(method, "thread/settings/update")
            try expectEqual(Set(params.keys), ["threadId", "model"])
            writes += 1
            if accepts { model = params["model"] as! String }
            return [:]
        }
        func apply() throws { try CodexSessionModelOptions.restoreAfterClear(target, cwd: "/project", settings: .init(model: "chosen"), request: request) }
        try apply(); try apply()
        try expectEqual(writes, 1)
        accepts = false; model = "default"
        try expect((try? apply()) == nil)
        row["parentThreadId"] = UUID().uuidString
        try expect((try? apply()) == nil)
        try expectEqual(writes, 2)
    }

    func testClearedCodexExecutionSettings() throws {
        let target = CodexReplyTarget(executable: "", home: "/fixture", threadID: UUID().uuidString.lowercased())
        var row: JSONObject = ["id": target.threadID, "cwd": "/project", "source": "cli", "status": ["type": "idle"],
                               "model": "chosen", "reasoningEffort": "low"]
        var tier = "default", writes = [JSONObject](), empty = false, ignoreTier = false
        func call(_ method: String, _ params: JSONObject) throws -> JSONObject {
            try expectEqual(params["threadId"] as? String, target.threadID)
            switch method {
            case "thread/read": return ["thread": row]
            case "thread/resume":
                try expectEqual(Set(params.keys), ["threadId", "excludeTurns"])
                if empty { throw CodexControlRPCError(method: method, code: -32600, reason: "no rollout found for thread id " + target.threadID) }
                return ["thread": row, "serviceTier": tier]
            case "thread/settings/update":
                writes.append(params)
                if let model = params["model"] { row["model"] = model }
                if let effort = params["effort"] { row["reasoningEffort"] = effort }
                if !ignoreTier, let speed = params["serviceTier"] as? String { tier = speed }
                return [:]
            default: throw AppError.message("Unexpected RPC " + method)
            }
        }
        func apply(_ value: TerminalProfileExecutionSettings) throws {
            try CodexSessionModelOptions.restoreAfterClear(target, cwd: "/project", settings: value, request: call)
        }
        let desired = TerminalProfileExecutionSettings(model: "chosen", reasoningEffort: "xhigh", serviceTier: "priority")
        try apply(desired)
        try expectEqual(Set(writes[0].keys), ["threadId", "model", "effort", "serviceTier"])
        tier = "fast"
        try expectEqual(try CodexSessionModelOptions.settingsForClear(target, cwd: "/project", request: call), desired)
        try apply(desired)
        try expectEqual(writes.count, 1)
        try apply(.init(serviceTier: "default"))
        try expectEqual(Set(writes.last!.keys), ["threadId", "serviceTier"])
        try apply(.init(reasoningEffort: "high"))
        try expectEqual(Set(writes.last!.keys), ["threadId", "effort"])
        ignoreTier = true
        try expectThrows(try apply(.init(serviceTier: "ultrafast")))
        ignoreTier = false
        empty = true
        try apply(desired)
        try expectEqual(tier, "priority")
        empty = false
        try apply(desired)
        let count = writes.count
        row["id"] = UUID().uuidString
        try expectThrows(try apply(.init(reasoningEffort: "low")))
        row["id"] = target.threadID
        row["cwd"] = "/different"
        try expectThrows(try apply(.init(serviceTier: "default")))
        try expectThrows(try apply(.init(reasoningEffort: "invalid")))
        try expectEqual(writes.count, count)
    }

    @MainActor private func settingsClearEngine(_ fixture: GroupClearFixture, directory: URL,
                                               settings: [String: TerminalProfileExecutionSettings]) throws -> ApprovalEngine {
        let adapter = ScreenHostAdapter(screens: { targets in
            .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { fixture.records },
            screenAdapters: [.iterm: adapter], codexGroupReader: { record in
                guard let i = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(threadID: fixture.id(i), database: "/fixture/home/thread_history_1.sqlite")
            }, codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] },
            profileExecutionSettingsReader: { session in session.conversationID.flatMap { settings[$0] } },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        engine.groupClearInterval = 0.05
        return engine
    }

    @MainActor func testGroupClearKeepsPerMemberSettings() async throws {
        let fixture = GroupClearFixture(leader: .codex)
        let directory = URL(fileURLWithPath: "/private/tmp/aa-clear-settings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originals = [0, 2].map(fixture.id)
        let choices = [TerminalProfileExecutionSettings(model: "first", reasoningEffort: "high", serviceTier: "default"),
                       TerminalProfileExecutionSettings(model: "second", reasoningEffort: "xhigh", serviceTier: "priority")]
        let engine = try settingsClearEngine(fixture, directory: directory, settings: Dictionary(uniqueKeysWithValues: zip(originals, choices)))
        defer { engine.stop() }
        let sessions = [0, 2].map { i -> AgentSession in
            let row = fixture.records[i]
            return .init(id: row.key, agent: .codex, pid: row.pid, started: row.started, tty: "/dev/" + row.tty, cwd: "/project", terminal: .iterm)
        }
        engine.updateDiscovery(sessions, records: fixture.records)
        await engine.connectScreenHost(.iterm)
        let live = try await engine.sessionGroupSessions()
        let members = try sessions.map { session -> SessionGroupMember in
            guard let row = live.first(where: { $0.id == session.id }) else { throw AppError.message("Missing fixture session") }
            return row.member
        }
        try expectEqual(members.map(\.conversationID), originals)
        try expectEqual(members.map(\.providerHome), ["/fixture/home", "/fixture/home"])
        let group = SessionGroup(name: "per member", members: members, leaderMemberID: members[0].id)
        let groups = SessionGroupStore(directory: directory)
        try groups.save([group])
        let profiles = TerminalProfileStore(directory: directory.appendingPathComponent("session-profiles"))
        let profile = try profiles.save(.init(name: "retained", entries: members.map {
            TerminalProfileEntry(title: $0.title, agent: "codex", cwd: $0.cwd, conversationID: $0.conversationID,
                                 providerHome: $0.providerHome, host: .iterm)
        }))
        try profiles.selectAutosaveProfile(profile.id)
        let changes = AppliedClearSettings()
        engine.applyClearedCodexSettings = { session, target, value in
            guard let i = sessions.firstIndex(where: { $0.id == session.id }) else { throw AppError.message("Unknown session") }
            try expectEqual(target.threadID, fixture.id(i == 0 ? 0 : 2))
            try expectEqual(target.home, "/fixture/home")
            try expectEqual(value, choices[i])
            await changes.record(target.threadID, value)
        }
        let args: JSONObject = ["tool": "clear_session_group", "sessionID": sessions[0].id, "owner": UUID().uuidString,
                                "groupID": group.id.uuidString, "requestID": UUID().uuidString]
        _ = try await engine.mcpAction(args)
        // A caller included in the clear cannot wait inside its own MCP request.
        let status = args.merging(["tool": "get_group_clear_status"]) { $1 }
        var result: JSONObject = [:]
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            result = try await engine.mcpAction(status)
            if result["done"] as? Bool == true { break }
        }
        try expectEqual(result["status"] as? String, "completed", String(describing: result))
        let ids = [0, 2].map(fixture.id)
        try expectEqual(fixture.counts(), [1,0,1])
        try expectEqual(try groups.load()[0].members.map(\.conversationID), ids)
        let saved = try await awaitProfileIDs(profiles, profile.id, ids)
        try expectEqual(saved.entries.compactMap(\.executionSettings), choices)
        let calls = await changes.calls
        for i in ids.indices {
            try expectEqual(calls[ids[i]], [choices[i]])
            try expectEqual(engine.selectedCodexSettings(home: "/fixture/home", thread: ids[i]), choices[i])
            try expect(engine.selectedCodexSettings(home: "/other-home", thread: ids[i]).isEmpty)
        }
    }

    @MainActor func testMCPMemberClearSettingsAfterRestart() async throws {
        let fixture = GroupClearFixture(leader: .codex)
        let directory = URL(fileURLWithPath: "/private/tmp/aa-member-settings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = [0, 2].map { i -> AgentSession in
            let row = fixture.records[i]
            return .init(id: row.key, agent: .codex, pid: row.pid, started: row.started, tty: "/dev/" + row.tty, cwd: "/project", terminal: .iterm)
        }
        let before = fixture.id(2)
        let members = [0, 2].enumerated().map { SessionGroupLiveSession(session: sessions[$0.offset], conversationID: fixture.id($0.element), providerHome: "/fixture/home").member }
        let group = SessionGroup(name: "member retry", members: members, leaderMemberID: members[0].id)
        let groups = SessionGroupStore(directory: directory)
        let settings = TerminalProfileExecutionSettings(model: "worker-model", reasoningEffort: "max", serviceTier: "ultrafast")
        let args: JSONObject = ["tool": "clear_group_member", "sessionID": sessions[0].id, "owner": UUID().uuidString,
            "memberID": members[1].id.uuidString, "groupID": group.id.uuidString, "requestID": UUID().uuidString, "waitSeconds": 0]
        let calls = AppliedClearSettings()
        do {
            let engine = try settingsClearEngine(fixture, directory: directory, settings: [before: settings])
            defer { engine.stop() }
            try groups.save([group])
            engine.applyClearedCodexSettings = { _, target, value in
                await calls.record(target.threadID, value)
                throw AppError.message("Disconnected after clear")
            }
            engine.updateDiscovery(sessions, records: fixture.records)
            await engine.connectScreenHost(.iterm)
            _ = try await engine.mcpAction(args)
            let audit = try AuditStore(path: AppPaths(directory: directory).database)
            var saved: SessionGroupClearTarget?
            for _ in 0..<180 {
                let raw = audit.value("sessionGroupClearOperations") ?? "[]"
                saved = try JSONDecoder().decode([SessionGroupClearOperation].self, from: Data(raw.utf8)).first?.targets.first
                if saved?.afterID != nil && saved?.identityAttempts == 1 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            try expectEqual(saved?.phase, "issued")
            try expectEqual(saved?.afterID, fixture.id(2))
            try expectEqual(try groups.load()[0].members[1].conversationID, before)
        }
        let engine = try settingsClearEngine(fixture, directory: directory, settings: [:])
        defer { engine.stop() }
        engine.applyClearedCodexSettings = { _, target, value in await calls.record(target.threadID, value) }
        try engine.start(poll: false)
        engine.updateDiscovery(sessions, records: fixture.records)
        await engine.connectScreenHost(.iterm)
        let status = args.merging(["tool": "get_group_clear_status", "waitSeconds": 10]) { $1 }
        let result = try await engine.mcpAction(status)
        try expectEqual(result["status"] as? String, "completed", String(describing: result))
        try expectEqual(fixture.counts(), [0,0,1])
        let after = fixture.id(2), recorded = await calls.calls
        try expectEqual(recorded, [after: [settings, settings]])
        try expectEqual(engine.selectedCodexSettings(home: "/fixture/home", thread: after), settings)
        try expectEqual(try groups.load()[0].members[1].conversationID, after)
    }

    @MainActor func testLeaderSelfClearRetryAndHandoff() async throws {
        for changed in [false, true] {
            let fixture = GroupClearFixture(leader: .codex), record = fixture.records[0]
            let directory = URL(fileURLWithPath: "/tmp/aa-leader-handoff-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let paths = AppPaths(directory: directory)
            try paths.prepare()
            try "목표와 미완료 과제".write(to: directory.appendingPathComponent("LEADER_HANDOFF.md"), atomically: true, encoding: .utf8)
            let session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
                tty: "/dev/" + record.tty, cwd: directory.path, terminal: .iterm)
            let before = fixture.id(0), live = SessionGroupLiveSession(session: session, conversationID: before, providerHome: directory.path)
            let member = live.member, group = SessionGroup(name: "self clear", members: [member], leaderMemberID: member.id)
            try SessionGroupStore(directory: directory).save([group])
            var target = SessionGroupClearTarget(member: member, live: live)
            target.phase = "needs_review"
            let initial = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: member.id, targets: [target], selectedMemberID: member.id)
            let audit = try AuditStore(path: paths.database)
            try audit.set("sessionGroupClearOperations", String(decoding: JSONEncoder().encode([initial]), as: UTF8.self))
            var db: OpaquePointer?
            try expectEqual(sqlite3_open(directory.appendingPathComponent("goals_1.sqlite").path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            try expectEqual(sqlite3_exec(db, """
                CREATE TABLE thread_goals(thread_id TEXT PRIMARY KEY,goal_id TEXT,objective TEXT,status TEXT,token_budget INTEGER,tokens_used INTEGER,time_used_seconds INTEGER,created_at_ms INTEGER,updated_at_ms INTEGER);
                INSERT INTO thread_goals VALUES('\(before)','original','검증할 목표','paused',900,120,3,1000,2000);
                """, nil, nil, nil), SQLITE_OK)
            let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map {
                .init(tty: $0.tty, contents: fixture.screen($0.tty).replacingOccurrences(of: "/project", with: directory.path))
            }) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
            let engine = try ApprovalEngine(paths: paths, processReader: { [record] }, screenAdapters: [.iterm: adapter],
                codexGroupReader: { _ in .init(threadID: before, database: directory.appendingPathComponent("state.sqlite").path) },
                codexGroupEnvironment: { _ in ["CODEX_HOME": directory.path] }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
            defer { engine.stop() }
            engine.groupClearInterval = 0.05
            engine.updateDiscovery([session], records: [record])
            await engine.connectScreenHost(.iterm)
            let changes = ClearModelFixture()
            try audit.set("codexSelectedModel:" + directory.standardizedFileURL.path + ":" + before, "chosen")
            engine.applyClearedCodexSettings = { verified, target, settings in
                try expectEqual(settings, .init(model: "chosen"))
                try expectEqual(verified.id, session.id)
                try expectEqual(target.home, directory.path)
                try expectEqual(target.threadID, fixture.id(0))
                let box = try SessionGroupMailbox(directory: directory)
                let notices = try box.list(groupID: group.id, memberID: member.id, includeAcknowledged: true, limit: 10)
                try expect(!notices.contains { $0.sourceKey == "leaderHandoff:" + target.threadID })
                try expectEqual(try SessionGroupStore(directory: directory).load()[0].members[0].conversationID, before)
                try await changes.apply(target.threadID, model: settings.model ?? "")
            }
            if changed { fixture.resetIdentity(0) }
            let request = UUID(), args: JSONObject = ["tool":"clear_group_member","owner":UUID().uuidString,"sessionID":session.id,
                "groupID":group.id.uuidString,"memberID":member.id.uuidString,"requestID":request.uuidString]
            _ = try await engine.mcpAction(args)
            var completed: SessionGroupClearTarget?
            for _ in 0..<160 {
                let jobs = try JSONDecoder().decode([SessionGroupClearOperation].self, from: Data((audit.value("sessionGroupClearOperations") ?? "").utf8))
                completed = jobs.first { $0.id == request }?.targets.first
                if completed?.terminal == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(completed?.phase, "completed", completed?.detail ?? "Missing receipt")
            try expectEqual(completed?.afterID, fixture.id(0))
            let applied = await changes.requests
            try expectEqual(applied, Array(repeating: fixture.id(0) + "/chosen", count: 2))
            try expectEqual(fixture.counts()[0], changed ? 0 : 1)
            let box = try SessionGroupMailbox(directory: directory)
            let notices = try box.list(groupID: group.id, memberID: member.id, includeAcknowledged: true, limit: 10)
                .filter { $0.sourceKey == "leaderHandoff:" + fixture.id(0) }
            try expectEqual(notices.count, 1)
            try expect(notices[0].text.contains("LEADER_HANDOFF.md") && notices[0].text.contains("검증할 목표") && notices[0].text.contains("780"))
        }
    }

    @MainActor func testBulkRefreshDuringAndAfterClear() async throws {
        let fixture = GroupClearFixture(leader: .claude), records = fixture.records
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-refresh-clear-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        let sessions = records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        let oldIDs = records.indices.map(fixture.id)
        let live = sessions.enumerated().map { SessionGroupLiveSession(session: $0.element, conversationID: oldIDs[$0.offset], providerHome: "/fixture/home") }
        let original = SessionGroup(name: "bulk refresh", members: live.map(\.member))
        let store = SessionGroupStore(directory: directory)
        func job(_ index: Int, _ phase: String, after: String? = nil) -> SessionGroupClearOperation {
            var target = SessionGroupClearTarget(member: original.members[index], live: live[index])
            target.phase = phase; target.afterID = after
            return .init(id: UUID(), groupID: original.id, callerMemberID: original.members[0].id,
                         targets: [target], selectedMemberID: target.memberID)
        }
        fixture.draft(0, enabled: true)
        fixture.resetIdentity(1); fixture.resetIdentity(2)
        var saved = original
        saved.members[2].conversationID = fixture.id(2)
        saved.members[2].nickname = "updated name"
        try store.save([saved])
        let jobs = [job(0, "waiting"), job(1, "needs_review"), job(2, "completed", after: fixture.id(2))]
        let ledger = try AuditStore(path: paths.database)
        try ledger.set("sessionGroupClearOperations", String(decoding: JSONEncoder().encode(jobs), as: UTF8.self))
        let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) },
            approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
        let engine = try ApprovalEngine(paths: paths, processReader: { records }, screenAdapters: [.iterm:adapter],
            codexGroupReader: { record in
                guard record.agent == .codex, let index = records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(threadID: oldIDs[index], database: "/fixture/home/state.sqlite")
            }, codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: records); await engine.connectScreenHost(.iterm)
        let refreshed = try await engine.refreshGroupTerminals(original)
        try expectEqual(refreshed, saved, "Use the saved clear result and keep subsequent edits")
        do {
            _ = try await engine.refreshSessionGroupMemberID(groupID: original.id, memberID: original.members[0].id)
            throw AppError.message("Queried a pending clear")
        } catch let error as AppError { try expect(error.localizedDescription.contains("초기화 대기")) }
        for index in [1,2] {
            let result = try await engine.refreshSessionGroupMemberID(groupID: original.id, memberID: original.members[index].id, expectedMember: refreshed.members[index])
            try expectEqual(result.conversationID, fixture.id(index))
        }
        let finalJobs = try JSONDecoder().decode([SessionGroupClearOperation].self, from: Data((ledger.value("sessionGroupClearOperations") ?? "").utf8))
        try expectEqual(finalJobs.map { $0.targets[0].phase }, ["waiting","completed","completed"])
        try expectEqual(finalJobs[1].targets[0].afterID, fixture.id(1))
        try expectEqual(try store.load()[0].members.map(\.conversationID), [oldIDs[0],fixture.id(1),fixture.id(2)])
        try expectEqual(fixture.counts(), [0,0,0], "An identity refresh never repeats the clear")
        var changed = try store.load()[0]; changed.members.removeLast()
        try store.save([changed])
        do { _ = try await engine.refreshGroupTerminals(original); throw AppError.message("Accepted a removed member") }
        catch let error as AppError { try expect(error.localizedDescription.contains("그룹 구성이 바뀌었습니다")) }
    }

    func testKeyboardTargetReadRejectsChangingAndAmbiguousFocus() throws {
        for values in [["/dev/one"],["/dev/one","/dev/two"],[]] {
            var reads=0
            let reader=TerminalAppleEventReader(timeout:0.4) {_,timeout in
                try expect(timeout <= 0.2)
                let list=NSAppleEventDescriptor.list()
                for (index,value) in values.enumerated() {list.insert(.init(string:value),at:index+1)}
                reads += 1;return list
            }
            try expectEqual(try reader.keyboardTargetTTY(),values.count == 1 ? values[0]:nil)
            try expectEqual(reads,values.count == 1 ? 2:1)
        }
        for (values, delivery): ([String], TerminalDelivery) in [
            (["/dev/one", "codex", "same", "/dev/one"], .sent),
            (["/dev/two"], .missingTarget),
            (["/dev/one", "zsh"], .agentMissing),
            (["/dev/one", "codex", "different"], .screenChanged),
            (["/dev/one", "codex", "same", "/dev/two"], .missingTarget)
        ] {
            var replies = values[...]
            let reader = TerminalAppleEventReader(timeout: 2) { _, _ in
                guard let value = replies.popFirst() else { throw AppError.message("Unexpected keyboard preparation read") }
                return .init(string: value)
            }
            try expectEqual(try reader.keyboardPreparation(tty: "/dev/one", windowID: 42, agent: .codex,
                                                           expected: "same", goalWorkingComparison: false), delivery)
            try expect(replies.isEmpty)
        }
        var reads=0
        let changing=TerminalAppleEventReader(timeout:0.4) {_,_ in
            reads += 1;return .init(string:reads == 1 ? "/dev/one":"/dev/two")
        }
        try expectNil(try changing.keyboardTargetTTY());try expectEqual(reads,2)
    }

    private nonisolated static func evaluateBackgroundScript(_ script:String,tty:String,raw:String,agent:AgentKind,conflict:Bool = false,expectedBody:String? = nil) throws -> String {
        func literal(_ value:Any) throws -> String {String(decoding:try JSONSerialization.data(withJSONObject:value,options:[.fragmentsAllowed]),as:UTF8.self)}
        let context=JSContext()!
        context.evaluateScript("""
        const raw=\(try literal(raw)), tty=\(try literal(tty)), agent=\(try literal(agent.rawValue)), writes=[];
        const chosen={tty:()=>tty,contents:()=>raw,processes:()=>[agent]};
        const alias={tty:()=>tty,contents:()=>raw+\(try literal(conflict ? " changed" : "")),processes:()=>[agent]};
        const other={tty:()=>'/dev/unrelated',contents:()=>{throw Error('unrelated screen read')},processes:()=>[]};
        const app={frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>{throw Error('closed window')}},{tabs:()=>[other,chosen]},{tabs:()=>[alias]}],doScript:(text,options)=>{if(options.in!==chosen)throw Error('wrong tab');writes.push(text);}};
        function Application(){return app;}
        """)
        let result=context.evaluateTerminalFixture(script)?.toString() ?? ""
        try expect(context.exception == nil,context.exception?.toString() ?? "Background script failed")
        try expectEqual(context.evaluateScript("writes.length")?.toInt32(),conflict ? 0:1)
        if let expectedBody { try expectEqual(context.evaluateScript("writes[0]")?.toString(), expectedBody) }
        if !conflict,agent == .claude {try expectEqual(context.evaluateScript("writes[0]")?.toString(),"/clear")}
        for forbidden in ["activate","selectedTab=","selectedTab =", "System Events"] {try expectFalse(script.contains(forbidden))}
        return result
    }

#if DEBUG
    @MainActor func testCompletedGroupClearRestoresQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-clear-restart-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        let fixture = GroupClearFixture(leader: .claude)
        let sessions = fixture.records.prefix(2).map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid,
            started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        let old = fixture.id(1), next = UUID().uuidString.lowercased()
        let parent = SessionGroupLiveSession(session: sessions[0], conversationID: fixture.id(0), providerHome: nil).member
        let row = SessionGroupLiveSession(session: sessions[1], conversationID: old, providerHome: "/fixture/home")
        var worker = row.member
        var target = SessionGroupClearTarget(member: worker, live: row)
        target.phase = "completed"; target.issuedAt = Date(); target.afterID = next
        worker.conversationID = next
        let group = SessionGroup(name: "restored", members: [parent,worker], leaderMemberID: parent.id)
        let job = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: parent.id, targets: [target])
        try SessionGroupStore(directory: directory).save([group])
        var queue = SessionGroupOrchestration()
        func reservation(_ id: String, _ request: UUID) -> SessionGroupOrchestration.Queued {
            var task = SessionGroupAssignment(groupID: group.id, workerMemberID: worker.id, parentMemberID: parent.id,
                workerSessionID: row.id, parentSessionID: sessions[0].id, task: "fixture")
            task.workerConversationID = id
            return .init(assignment: task, parentConversation: parent.conversationID, waitingForClear: request)
        }
        let other = UUID()
        queue.queue = [reservation(next, job.id), reservation(old, job.id), reservation(next, other), reservation(UUID().uuidString, job.id)]
        let ledger = try AuditStore(path: paths.database)
        try ledger.set("sessionGroupClearOperations", String(decoding: JSONEncoder().encode([job]), as: UTF8.self))
        try ledger.set(SessionGroupOrchestration.storeKey, String(decoding: JSONEncoder().encode(queue), as: UTF8.self))
        let engine = try ApprovalEngine(paths: paths, processReader: { fixture.records }, codexGroupReader: { record in
            guard record.key == sessions[1].id else { return nil }
            return .init(threadID: old, database: "/fixture/home/state.sqlite")
        }, codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] }, isolateByDefault: true)
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: fixture.records)
        let items = try engine.groupOrchestration().queue ?? []
        try expectEqual(items.map(\.waitingForClear), [nil,nil,other,job.id])
        try expectEqual(items.prefix(2).compactMap { $0.assignment.workerConversationID }, [next,next])
        try expectEqual(try await engine.sessionGroupSessions().first { $0.id == row.id }?.conversationID, next)
        try expectEqual(engine.codexDirectories[row.id]?.id, UUID(uuidString: next))
        try expectEqual(engine.groupConversationStarts[row.id]?.id, next)
        try expectEqual(try engine.loadGroupClears(), [job])
    }

    @MainActor func testDelayedGroupClearProof() async throws {
        for agent in [AgentKind.codex, .agy] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-clear-proof-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { [] }, isolateByDefault: true)
            defer { engine.stop() }
            let session = AgentSession(id: "process:8822:fixture", agent: agent, pid: 8822, started: "fixture",
                tty: "/dev/fixture", cwd: "/project", terminal: .iterm)
            let old = UUID().uuidString, next = UUID().uuidString
            var row = SessionGroupLiveSession(session: session, conversationID: old, providerHome: "/fixture/home")
            let member = row.member
            let group = SessionGroup(name: "proof", members: [member])
            var target = SessionGroupClearTarget(member: member, live: row)
            target.issuedAt = Date(); target.phase = "needs_review"; target.processVerifiedBefore = true
            let job = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: member.id, targets: [target])
            try engine.saveGroupClears([job])
            row.conversationID = next
            try engine.resumeDelayedGroupClears([group], live: [row], sources: [])
            var ambiguous = row; ambiguous.providerIdentityAmbiguous = true
            try engine.resumeDelayedGroupClears([group], live: [ambiguous], sources: [row])
            var changed = row; changed.session.tty = "/dev/other"
            try engine.resumeDelayedGroupClears([group], live: [changed], sources: [changed])
            var duplicate = row; duplicate.session.id = "process:8823:other"
            try engine.resumeDelayedGroupClears([group], live: [row,duplicate], sources: [row,duplicate])
            try expectEqual(try engine.loadGroupClears(), [job], "Cached, ambiguous or replaced sessions cannot settle an old write")
            try engine.resumeDelayedGroupClears([group], live: [row], sources: [row])
            let resumed = try engine.loadGroupClears().first
            try expectEqual(resumed?.id, job.id)
            try expectEqual(resumed?.targets.first?.phase, "issued")
            try expectEqual(resumed?.targets.first?.beforeID, member.conversationID)
        }
    }

    func testGroupClearCompactWarningFooter() throws {
        for hint in ["← for agents               ⚠ 1 · f2", "← for agents              ⚠ 1 warning · f2 to view"] {
            let ready = "› Ask Codex to do anything\ngpt-5.4 default · ~\n" + hint
            try expect(CodexStatusIdentity.canQuery(ready))
            try expect(CodexGoalScreen.ready(ready))
            for raw in ["› \n" + hint, ready + " draft", ready.replacingOccurrences(of: "Ask Codex to do anything", with: "my draft"),
                        "› \ngpt-5.4 high · ~/fixture · Working · Context 35% left\n" + hint] {
                try expectFalse(CodexGoalScreen.ready(raw))
            }
        }
    }

    func testBackgroundStatusKeysRequireOriginalModal() throws {
        let identity = TTYInputIdentity(pid: 12345, processGroup: 12345, uid: getuid(), effectiveUID: geteuid(),
            device: 42, startSeconds: 1700000000, startMicroseconds: 123)
        let target = ScreenTarget(tty: "/dev/fixture", jobPIDs: [identity.pid], sourcePID: identity.pid,
                                  sourceStarted: identity.processStart, sourceIdentity: identity)
        let header = ">_ Session status         v0.177.4\n"
        let footer = "\n←→  ↑/↓/j/k  c all  esc"
        let overview = header + "Overview   Configuration        ›\nModel: codex\nToken usage: 0" + footer
        let id = UUID()
        let detail = header + "‹  Configuration   Session\nCollaboration mode: Default\nSession:\n" +
            "\(id.uuidString.prefix(20))\n\(id.uuidString.suffix(16))" + footer
        try expectEqual(CodexStatusIdentity.visibleModalSessionID(detail), id)
        let composer = ">_ OpenAI Codex (v0.177.4)\n /project\n› \n ? for shortcuts"
        let probes: [(String, RemoteTerminalInput.Kind, String)] = [
            (composer, .submit, "\u{1b}[200~/status\u{1b}[201~"), (overview, .left, "\u{1b}[D"), (detail, .escape, "\u{1b}[27u")
        ]
        for (raw, key, bytes) in probes {
            let run: @Sendable (String) throws -> String = { script in
                let js = JSContext()!
                js.setObject(raw, forKeyedSubscript: "raw" as NSString)
                js.evaluateScript("""
                let active = false, duplicate = false, writes = [];
                const ObjC = {import:()=>{}}, $ = {CGEventSourceSecondsSinceLastEventType:()=>0,CGEventSourceFlagsState:()=>0};
                const tab = {tty:()=>'/dev/fixture', processes:()=>['codex'], contents:()=>raw};
                const windows = () => [{frontmost:()=>true,miniaturized:()=>false,tabs:()=>[tab],selectedTab:()=>tab}];
                windows.id = () => [71];
                windows.tabs = {tty:()=>[duplicate?[tab.tty(),tab.tty()]:[tab.tty()]]};
                windows.byId = id=>({tabs:{whose:query=>()=>id===71 && query.tty===tab.tty()?[tab]:[]}});
                function Application(){return {windows, running:()=>true, frontmost:()=>active,
                  doScript:(text, options)=>{ if (options.in !== tab) throw Error('Wrong tab'); writes.push(text); }};}
                """)
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
                try expectEqual(js.evaluateScript("writes[0]")?.toString(), bytes)
                js.evaluateScript("active=true")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "focusHeld")
                js.evaluateScript("active=false; duplicate=true")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "missingTarget")
                js.evaluateScript("duplicate=false; raw='› draft'")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "screenChanged")
                try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 1)
                try expectNil(js.exception)
                return "sent"
            }
            let sent: TerminalDelivery
            if key == .submit {
                sent = try TerminalDeviceInput.deliverBackground(target: target, screen: raw, agent: .codex,
                    input: .init(kind: key, text: "/status"), captureIdentity: { _ in identity }, run: run)
            } else {
                sent = try TerminalDeviceInput.deliverBackgroundStatus(target: target, screen: raw, agent: .codex,
                    input: .init(kind: key), captureIdentity: { _ in identity }, run: run)
            }
            try expectEqual(sent, .sent)
        }
        for (raw, key) in [(detail, RemoteTerminalInput.Kind.left), (overview, .enter), (overview, .right), ("› draft", .escape)] {
            let result = try TerminalDeviceInput.deliverBackgroundStatus(target: target, screen: raw, agent: .codex,
                input: .init(kind: key), captureIdentity: { _ in identity },
                run: { _ in throw AppError.message("An unrelated frame or key reached the writer") })
            try expectEqual(result, .screenChanged)
        }
    }

    @MainActor func testResumedCodexClearKeepsTabProof() async throws {
        let fixture = GroupClearFixture(leader: .claude)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-clear-tab-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let records = ProcessDiscovery.parse("""
        105001 1 fixture501 105001 105001 Wed Oct 28 12:00:00 2026 /fixture/claude
        105002 105004 fixture502 105002 105002 Wed Oct 28 12:00:00 2026 /fixture/codex
        105004 1 fixture502 105004 105002 Wed Oct 28 11:00:00 2026 /bin/zsh
        """)
        let sessions = records.filter { $0.agent == .codex || $0.agent == .claude }.map { record -> AgentSession in
            var session = AgentSession(id: record.key, agent: record.agent!, pid: record.pid, started: record.started,
                tty: "/dev/" + record.tty, cwd: "/project", terminal: .iterm)
            if record.agent == .codex { session.terminalTitle = "Fixture | project" }
            return session
        }
        let old = fixture.id(1), tab = UUID()
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE threads(id TEXT, name TEXT, cwd TEXT, archived INTEGER);
            INSERT INTO threads VALUES('\(old)','Fixture','/project',0);
            """
        try expectEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let adapter = ScreenHostAdapter(screens: { targets in
            .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { rows in
            rows.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: fixture.id(0), status: "idle") }
        }, processReader: { records }, screenAdapters: [.iterm: adapter], codexGroupReader: { _ in
            guard fixture.counts()[1] > 0 else { return nil }
            return .init(threadID: fixture.id(1), database: home.appendingPathComponent("state.sqlite").path)
        }, codexGroupEnvironment: { _ in ["CODEX_HOME": home.path, "ITERM_SESSION_ID": tab.uuidString] },
           isolateByDefault: true, singleProcessReader: { pid in records.filter { $0.pid == pid } }, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.processArgumentsReader = { _ in ["codex", "--remote", "unix://", "resume", old] }
        engine.codexDirectoryReader = {
            .init(connected: { pid, path in pid == 105002 && path == home.path },
                  read: { _, _ in ["id": old, "source": "cli", "cwd": "/project", "name": "Fixture", "status": ["type": "idle"]] },
                  loaded: { _ in [old] })
        }
        engine.updateDiscovery(sessions, records: records)
        await engine.connectScreenHost(.iterm)
        let live = try await engine.sessionGroupSessions()
        let members = sessions.compactMap { session in live.first { $0.id == session.id }?.member }
        try expectEqual(members.count, 2)
        try expectEqual(members[1].conversationID, old)
        try expectEqual(members[1].tabShell?.terminalSessionID, tab)
        let group = SessionGroup(name: "bound tab", members: members, leaderMemberID: members[0].id)
        let store = SessionGroupStore(directory: directory)
        try store.save([group])
        let result = try await engine.mcpAction(["owner": UUID().uuidString, "sessionID": sessions[0].id, "tool": "clear_group_member",
            "memberID": members[1].id.uuidString, "groupID": group.id.uuidString, "requestID": UUID().uuidString, "waitSeconds": 10])
        try expectEqual(result["status"] as? String, "completed", String(describing: result))
        try expectEqual(fixture.counts(), [0,1,0])
        try expectEqual(fixture.queries(), 0, "The server and original tab already verify the resumed thread")
        try expectEqual(try store.load()[0].members[1].conversationID, fixture.id(1))
    }

    @MainActor func testMCPMemberClearBackgroundStatusModal() async throws {
        final class Modal: @unchecked Sendable {
            let fixture = GroupClearFixture(leader: .claude)
            private let lock = NSLock()
            private let header = ">_ Session status            v0.177.4\nOverview   Configuration   Session\n"
            private let footer = "\n←/→ tabs · ↑/↓/j/k select · c copy all · u usage settings · esc close"
            private var page: String?
            private var operations: [String] = []
            private var missingSnapshot = false
            private var contended = false
            private var partialOverview = false
            private var partialSession = false
            private var deferredKeys: [RemoteTerminalInput.Kind] = []
            private var closing = false
            private var sawPartialClose = false
            var trace: [String] { lock.withLock { operations } }
            var restored: Bool { lock.withLock {
                page == nil && missingSnapshot && partialOverview && partialSession && contended && sawPartialClose &&
                    deferredKeys == [.left, .escape, .escape]
            } }
            var workerTTY: String { "/dev/" + fixture.records[1].tty }
            func read(_ tty: String) throws -> String? {
                try lock.withLock {
                    guard tty == workerTTY, let page else { return fixture.screen(tty) }
                    if closing {
                        if !sawPartialClose {
                            sawPartialClose = true
                            return header // footer disappeared during a repaint, composer still missing
                        }
                        self.page = nil
                        return fixture.screen(tty)
                    }
                    // A temporarily absent tab produces a 503 instead of an IPC error.
                    if !missingSnapshot {
                        missingSnapshot = true
                        return nil
                    }
                    if !partialOverview, page.contains("Model:") {
                        partialOverview = true
                        return header + footer
                    }
                    // Lose the first read of the new ID, after /clear and the
                    // second left arrow. Recover by reading the same page.
                    if !contended, fixture.counts()[1] == 1, page.contains("Session:") {
                        contended = true
                        throw AutomationIPC.ReadNotStarted(.busy)
                    }
                    if contended, !partialSession, page.contains("Session:") {
                        partialSession = true
                        return header + "Collaboration mode: Default"
                    }
                    return page
                }
            }
            func foreground<T>() throws -> T {
                lock.withLock { operations.append("unexpected foreground operation") }
                throw AppError.message("Foreground access is unavailable")
            }
            func write(_ target: ScreenTarget, _ raw: String, _ agent: AgentKind, _ input: RemoteTerminalInput,
                       navigation: Bool) throws -> TerminalDelivery {
                try lock.withLock {
                    let command = input.kind == .submit || input.kind == .message
                    operations.append(command ? input.text : input.kind.rawValue)
                    guard target.tty == workerTTY, agent == .codex, target.sourcePID == fixture.records[1].pid,
                          target.sourceIdentity?.pid == target.sourcePID,
                          raw == (page ?? fixture.screen(workerTTY)), command != navigation else { return .screenChanged }
                    if command, page == nil, input.text == "/status" {
                        let fresh = fixture.counts()[1] == 1
                        let fields = fresh ? "Server: fixture\nModel: fixture\nWeekly limit: available" : "Model: fixture\nToken usage: 42"
                        page = header + fields + footer
                    } else if navigation, input.kind == .left, page?.contains("Model:") == true {
                        if fixture.counts()[1] == 1, deferredKeys.isEmpty {
                            deferredKeys.append(.left)
                            throw AutomationIPC.InputNotStarted(.busy)
                        }
                        page = header + "Thread name: Fixture\nSession: " + fixture.id(1) + footer
                    } else if navigation, input.kind == .escape, page?.contains("Session:") == true {
                        if fixture.counts()[1] == 1 {
                            if deferredKeys.count < 3 {
                                deferredKeys.append(.escape)
                                throw AutomationIPC.InputNotStarted(.open)
                            }
                            closing = true
                        } else { page = nil }
                    } else if command, page == nil, input.text == "/clear" {
                        return try fixture.send(target, input)
                    } else { return .screenChanged }
                    return .sent
                }
            }
        }
        let modal = Modal(), fixture = modal.fixture, records = fixture.records
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-clear-modal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/project", terminal: .terminal) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let worker = records[1], before = fixture.id(1)
        let identity = TTYInputIdentity(pid: worker.pid, processGroup: worker.pid, uid: getuid(), effectiveUID: geteuid(),
            device: UInt32(worker.pid), startSeconds: UInt64(formatter.date(from: worker.started)!.timeIntervalSince1970), startMicroseconds: 71)
        var adapter = ScreenHostAdapter(screens: { targets in
            .init(screens: try targets.compactMap { target in
                guard let contents = try modal.read(target.tty) else { return nil }
                return .init(tty: target.tty, contents: contents)
            })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in try modal.foreground() },
            input: { _,_,_,_ in try modal.foreground() })
        adapter.canNavigateStatusModal = { _ in false }
        adapter.backgroundInput = { try modal.write($0, $1, $2, $3, navigation: false) }
        adapter.backgroundStatusInput = { try modal.write($0, $1, $2, $3, navigation: true) }
        fixture.setActiveTTY(sessions[0].tty)
        let keyboard = NativeKeyboardActivity(idleSeconds: { 0 }, frontmostBundle: { ScreenHost.terminal.bundleID },
            inputTargetTTY: { _ in fixture.keyboardTTY() })
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { rows in
            rows.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: fixture.id(0), status: "idle") }
        }, processReader: { records }, screenAdapters: [.terminal: adapter], terminalInputAvailable: { false },
            terminalInputIdentity: { $0 == worker.pid ? identity : nil }, codexGroupReader: { _ in nil },
            codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] }, profileExecutionSettingsReader: { _ in nil },
            isolateByDefault: true, nativeKeyboardActivity: keyboard)
        defer { engine.stop() }
        engine.groupClearInterval = 0.05
        engine.updateDiscovery(sessions, records: records)
        await engine.connectScreenHost(.terminal)
        let members = sessions.prefix(2).enumerated().map { index, session in
            SessionGroupLiveSession(session: session, conversationID: fixture.id(index),
                                    providerHome: session.agent == .codex ? "/fixture/home" : nil).member
        }
        let group = SessionGroup(name: "modal clear", members: members, leaderMemberID: members[0].id)
        let store = SessionGroupStore(directory: directory)
        try store.save([group])
        let args: JSONObject = ["tool": "clear_group_member", "sessionID": sessions[0].id, "owner": UUID().uuidString,
            "memberID": members[1].id.uuidString, "groupID": group.id.uuidString, "requestID": UUID().uuidString, "waitSeconds": 20]
        let result = try await engine.mcpAction(args)
        try expectEqual(result["status"] as? String, "completed", "\(result) \(modal.trace)")
        let after = fixture.id(1)
        try expect(before != after)
        try expectEqual(result["newConversationID"] as? String, after)
        try expectEqual(try store.load()[0].members[1].conversationID, after)
        try expectEqual(try await engine.mcpAction(args)["newConversationID"] as? String, after)
        try expectEqual(fixture.counts(), [0, 1, 0])
        try expect(modal.restored, "The busy read must recover and the original composer must be restored")
        try expectEqual(modal.trace, ["/status", "left", "escape", "/clear", "/status", "left", "left", "escape", "escape", "escape"])
    }
#endif

    @MainActor func testGroupClearBackgroundWindowsPreserveActiveInput() async throws {
        for leader in [AgentKind.codex,.claude] {
            let fixture=GroupClearFixture(leader:leader)
            let directory=URL(fileURLWithPath:"/private/tmp/aa-clear-windows-"+UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:directory)}
            let records=fixture.records
            let sessions=records.map {AgentSession(id:$0.key,agent:$0.agent!,pid:$0.pid,started:$0.started,tty:"/dev/"+$0.tty,cwd:"/project",terminal:.terminal)}
            let formatter=DateFormatter();formatter.locale=Locale(identifier:"en_US_POSIX");formatter.timeZone = .current;formatter.dateFormat="EEE MMM d HH:mm:ss yyyy"
            let identities=Dictionary(uniqueKeysWithValues:records.map {record in (record.pid,TTYInputIdentity(pid:record.pid,processGroup:record.pid,uid:getuid(),effectiveUID:geteuid(),device:UInt32(record.pid),startSeconds:UInt64(formatter.date(from:record.started)!.timeIntervalSince1970),startMicroseconds:71))})
            let probe=ScreenTarget(tty:sessions[1].tty,jobPIDs:[sessions[1].pid],sourcePID:sessions[1].pid,sourceStarted:sessions[1].started,sourceIdentity:identities[sessions[1].pid])
            let raw=fixture.screen(probe.tty),agent=sessions[1].agent
            let conflict=try TerminalDeviceInput.deliverBackground(target:probe,screen:raw,agent:agent,input:.init(kind:.submit,text:"/clear"),captureIdentity:{identities[$0]!},run:{script in
                try Self.evaluateBackgroundScript(script,tty:probe.tty,raw:raw,agent:agent,conflict:true)
            })
            try expectEqual(conflict,.screenChanged,"Disagreeing aliases must never select an arbitrary input target")
            for command in agent == .codex ? ["/clear", "/status", "/pwd", "/mcp", "/custom argument"] : ["/clear", "/mcp"] {
                let sent = try TerminalDeviceInput.deliverBackground(target: probe, screen: raw, agent: agent,
                    input: .init(kind: .submit, text: command), captureIdentity: { identities[$0]! }, run: { script in
                        let js = JSContext()!
                        js.setObject(raw, forKeyedSubscript: "raw" as NSString)
                        js.setObject(probe.tty, forKeyedSubscript: "tty" as NSString)
                        let expectedBody = agent == .claude && command == "/clear" ? command : "\u{1b}[200~" + command + "\u{1b}[201~"
                        js.setObject(expectedBody, forKeyedSubscript: "command" as NSString)
                        js.setObject(agent.rawValue, forKeyedSubscript: "agent" as NSString)
                        js.evaluateScript("""
                        const tab={tty:()=>tty,contents:()=>raw,processes:()=>[agent]};
                        let active='/dev/unrelated', writes=0;
                        const windows=()=>[{frontmost:()=>true,miniaturized:()=>false,tabs:()=>[tab],selectedTab:()=>({tty:()=>active})}];
                        windows[0]=windows()[0];
                        const ObjC={import:()=>{}}, $={CGEventSourceSecondsSinceLastEventType:()=>0,CGEventSourceFlagsState:()=>0};
                        function Application(){return {running:()=>true,frontmost:()=>true,windows,doScript:(text,options)=>{
                            if(text!==command || options.in!==tab)throw Error('wrong command or tab'); writes++;
                        }};}
                        """)
                        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
                        js.evaluateScript("active=tty")
                        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "focusHeld")
                        try expectEqual(js.evaluateScript("writes")?.toInt32(), 1)
                        try expectNil(js.exception)
                        return "sent"
                    })
                try expectEqual(sent, .sent)
            }
            if agent == .codex {
                let text = "첫 줄 /경로\n둘째 줄"
                let sent = try TerminalDeviceInput.deliverBackground(target: probe, screen: raw, agent: agent,
                    input: .init(kind: .message, text: text), captureIdentity: { identities[$0]! }, run: { script in
                        try Self.evaluateBackgroundScript(script, tty: probe.tty, raw: raw, agent: agent,
                                                          expectedBody: "\u{1b}[200~" + text + "\u{1b}[201~")
                    })
                try expectEqual(sent, .sent)
            }
            if agent == .claude {
                let unrelated=try TerminalDeviceInput.deliverBackground(target:probe,screen:raw,agent:agent,input:.init(kind:.submit,text:"unrelated command"),captureIdentity:{identities[$0]!},run:{_ in throw AppError.message("Only fixed /clear may use this Claude path")})
                try expectEqual(unrelated,.agentMissing)
            }
            var adapter=ScreenHostAdapter(screens:{targets in .init(screens:targets.map {.init(tty:$0.tty,contents:fixture.screen($0.tty))})},approve:{_,_,_ in .missingTarget},reveal:{_ in throw AppError.message("No window reveal allowed")},input:{_,_,_,_ in throw AppError.message("No foreground keyboard input allowed")},presentationScreens:{_ in throw AppError.message("No cursor/window capture required")})
            adapter.backgroundInput={target,raw,agent,input in
                try TerminalDeviceInput.deliverBackground(target:target,screen:raw,agent:agent,input:input,captureIdentity:{identities[$0]!},run:{script in
                    let result=try Self.evaluateBackgroundScript(script,tty:target.tty,raw:raw,agent:agent)
                    guard result == "sent" else {return result}
                    _ = try fixture.send(target,input);return result
                })
            }
            let keyboard=NativeKeyboardActivity(idleSeconds:{0},frontmostBundle:{ScreenHost.terminal.bundleID},inputTargetTTY:{_ in fixture.keyboardTTY()})
            let engine=try ApprovalEngine(paths:.init(directory:directory),claudeRegistryReader:{records in records.compactMap {record in
                guard record.agent == .claude,let index=fixture.records.firstIndex(where:{$0.key==record.key}) else {return nil}
                return .init(processID:record.key,kind:"interactive",sessionID:fixture.id(index),status:"idle")
            }},processReader:{records},screenAdapters:[.terminal:adapter],terminalInputAvailable:{true},terminalInputIdentity:{identities[$0]},codexGroupReader:{record in
                guard record.agent == .codex,let index=records.firstIndex(where:{$0.key==record.key}) else {return nil}
                return .init(threadID:fixture.id(index),database:"/fixture/home/thread_history_1.sqlite")
            },isolateByDefault:true,nativeKeyboardActivity:keyboard)
            defer {engine.stop()};engine.groupClearInterval=0.05
            engine.updateDiscovery(sessions,records:records);await engine.connectScreenHost(.terminal)
            let live=try await engine.sessionGroupSessions(),members=sessions.map {session in live.first {$0.id==session.id}!.member}
            let group=SessionGroup(name:"background windows",members:Array(members.prefix(2)),leaderMemberID:members[0].id)
            try SessionGroupStore(directory:directory).save([group])
            fixture.setActiveTTY(sessions[0].tty)
            func call(_ tool:String,member:Int,request:UUID) async throws -> JSONObject {
                try await engine.mcpAction(["owner":UUID().uuidString,"tool":tool,"groupID":group.id.uuidString,"memberID":members[member].id.uuidString,"requestID":request.uuidString,"sessionID":sessions[0].id])
            }
            let request=UUID();_ = try await call("clear_group_member",member:1,request:request)
            var result:JSONObject=[:]
            for _ in 0..<150 {
                result=try await call("get_group_clear_status",member:1,request:request)
                if result["done"] as? Bool == true {break};try await Task.sleep(for:.milliseconds(100))
            }
            try expectEqual(result["status"] as? String,"completed",String(describing:result))
            try expectEqual(fixture.counts(),[0,1,0],"Typing in another window must not block the exact background tab")
            let selfRequest=UUID();_ = try await call("clear_group_member",member:0,request:selfRequest)
            try await Task.sleep(for:.milliseconds(300));try expectEqual(fixture.counts(),[0,1,0],"The actual keyboard target must remain protected")
            fixture.setActiveTTY(nil)
            try await Task.sleep(for:.milliseconds(200));try expectEqual(fixture.counts(),[0,1,0],"Unknown focus must remain protected")
            fixture.setActiveTTY(sessions[2].tty)
            for _ in 0..<150 {
                result=try await call("get_group_clear_status",member:0,request:selfRequest)
                if result["done"] as? Bool == true {break};try await Task.sleep(for:.milliseconds(100))
            }
            try expectEqual(result["status"] as? String,"completed",String(describing:result))
            try expectEqual(fixture.counts(),[1,1,0])
            try expectFalse(fixture.readKeyboardOnMain(),"Native focus queries must never block the UI thread")
            let saved=try SessionGroupStore(directory:directory).load()[0]
            for index in 0..<2 {try expectEqual(saved.members[index].conversationID.lowercased(),fixture.id(index))}
        }
    }

    func testProfileExecutionSettingsRoundTripAndQuotedRestore() throws {
        let id = UUID().uuidString
        for tier in ["default", "priority", "ultrafast", "flex"] {
            let entry = TerminalProfileEntry(title: "owned", agent: "codex", cwd: "/tmp/owned path", conversationID: id,
                executionSettings: .init(model: "gpt-6.1-sol", reasoningEffort: "xhigh", serviceTier: tier))
            let encoded = try TerminalProfileStore.encode(.init(name: "execution", entries: [entry]))
            let restored = try TerminalProfileStore.decode(encoded)
            try expectEqual(restored.schema, 4); try expectEqual(restored.entries[0].executionSettings, entry.executionSettings)
            let command = try restored.entries[0].resumeCommand()
            try expect(command.contains("'--model' 'gpt-6.1-sol'"))
            try expect(command.contains("'model_reasoning_effort=\"xhigh\"'"))
            try expect(command.contains("'service_tier=\"\(tier)\"'"))
        }
        var claude = TerminalProfileEntry(title: "Claude", agent: "claude", cwd: "/tmp", conversationID: id, executionSettings: .init(model: "claude-opus-5-5", reasoningEffort: "max"))
        try expect(try claude.resumeCommand().contains("'--effort' 'max'"))
        claude.executionSettings?.serviceTier = "ultrafast"; try expectThrows(try claude.validated())
        for model in ["--dangerously-skip-permissions", "bad model", "x;touch", "x\nrun"] {
            claude.executionSettings = .init(model: model); try expectThrows(try claude.resumeCommand())
        }
        var legacy = TerminalSessionProfile(name: "legacy", entries: [.init(title: "old", agent: "codex", cwd: "/tmp", conversationID: id)])
        for schema in 1...3 { legacy.schema = schema; try expectNil(try TerminalProfileStore.decode(TerminalProfileStore.encode(legacy)).entries[0].executionSettings) }
    }

    func testProfileSettingsReadOwnedCheckpointWithoutGlobalGuessing() throws {
        let root = URL(fileURLWithPath: "/private/tmp/aa-profile-settings-" + UUID().uuidString)
        let directory = root.appendingPathComponent("sessions/2026/11/18", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased(), foreign = UUID().uuidString.lowercased()
        let log = directory.appendingPathComponent("rollout-owned.jsonl")
        var db: OpaquePointer?; try expectEqual(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        try expectEqual(sqlite3_exec(db, "CREATE TABLE threads(id TEXT PRIMARY KEY,model TEXT,reasoning_effort TEXT,updated_at INTEGER,rollout_path TEXT); INSERT INTO threads VALUES('\(id)','old-model','low',1794900000,'\(log.path)')", nil, nil, nil), SQLITE_OK)
        let header: JSONObject = ["type": "session_meta", "payload": ["id": id, "source": "cli"]]
        func row(_ owner: String, tier: String?) -> JSONObject {
            var settings: JSONObject = ["model": "gpt-6.1-sol", "reasoning_effort": "xhigh"]
            if let tier { settings["service_tier"] = tier }
            return ["type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_id": owner, "thread_settings": settings]]
        }
        func write(_ rows: [JSONObject]) throws {
            var data = Data(); for row in [header] + rows { data.append(try JSONSerialization.data(withJSONObject: row)); data.append(10) }; try data.write(to: log)
        }
        let session = AgentSession(id: "fixture", agent: .codex, pid: 1, started: "owned", tty: "/dev/owned", cwd: "/project", terminal: .unknown)
        let live = SessionGroupLiveSession(session: session, conversationID: id, providerHome: root.path)
        try write([row(id, tier: "priority"), row(id, tier: "ultrafast"), row(foreign, tier: "flex")])
        let value = TerminalProfileExecutionSettingsReader.read(live)
        try expectEqual(value?.model, "gpt-6.1-sol"); try expectEqual(value?.reasoningEffort, "xhigh"); try expectEqual(value?.serviceTier, "ultrafast")
        try write([row(id, tier: nil)]); try expectEqual(TerminalProfileExecutionSettingsReader.read(live)?.serviceTier, "default")
        let groupReader = SessionGroupModelSettingsReader(threadReader: { _, _ in nil })
        try expectEqual(groupReader.read(live)?.reasoningEffort, "xhigh")
        let liveReader = SessionGroupModelSettingsReader(threadReader: { _, thread in
            ["id": thread, "cwd": "/project", "model": "gpt-6.1-sol", "reasoningEffort": "ultra"]
        })
        try expectEqual(liveReader.read(live)?.reasoningEffort, "ultra")
        let changed = SessionGroupModelSettingsReader(threadReader: { _, thread in
            ["id": thread, "cwd": "/project", "model": "other-model", "updatedAt": 1.0]
        }).read(live)
        try expectEqual(changed?.model, "other-model")
        try expectNil(changed?.reasoningEffort)
        try expectNil(changed?.serviceTier)
        var footer = SessionGroupModelSettings(model: "gpt-6.1-sol", reasoningEffort: "low",
                                               source: "codex_terminal_footer", recordedAt: .distantFuture)
        footer.serviceTier = "priority"
        try expectEqual(changed?.mergingDisplay(footer), changed)
        try expectEqual(liveReader.read(live)?.mergingDisplay(footer).reasoningEffort, "ultra")
        try expectEqual(groupReader.read(live)?.mergingDisplay(footer).reasoningEffort, "low")
        let inherited = SessionGroupModelSettingsReader(threadReader: { _, thread in
            ["id": thread, "cwd": "/project", "model": "gpt-6.1-sol", "reasoningEffort": NSNull()]
        })
        try expectNil(inherited.read(live)?.reasoningEffort)
        let mismatched = SessionGroupModelSettingsReader(threadReader: { _, _ in
            ["id": foreign, "cwd": "/project", "reasoningEffort": "high"]
        })
        try expectNil(mismatched.read(live))
        var different = row(id, tier: "priority")
        var event = different["payload"] as! JSONObject
        event["thread_settings"] = ["model": "gpt-6.1-sol", "reasoning_effort": "max", "service_tier": "priority"]
        different["payload"] = event
        try write([row(id, tier: nil), different])
        let append = try FileHandle(forWritingTo: log)
        _ = try append.seekToEnd(); try append.write(contentsOf: Data("{".utf8)); try append.close()
        try expectEqual(groupReader.read(live)?.reasoningEffort, "max")
        var legacy = TerminalProfileEntry(title: "fixture", agent: "codex", cwd: "/project", conversationID: id, providerHome: root.path)
        legacy.executionSettings = .init(model: "example", reasoningEffort: "low", serviceTier: "priority")
        let decoded = try JSONDecoder().decode(TerminalProfileEntry.self, from: JSONEncoder().encode(legacy))
        let refreshed = TerminalProfileExecutionSettingsReader.refreshed([decoded])[0]
        try expectEqual(refreshed.executionSettings, .init(model: "example", reasoningEffort: "max", serviceTier: "priority"))
        try expect(try decoded.resumeCommand().contains("model_reasoning_effort=\"max\""))
        legacy.usesProfileReasoningEffort = true
        try expect(try legacy.resumeCommand().contains("model_reasoning_effort=\"low\""))
        legacy.usesProfileReasoningEffort = nil; legacy.conversationID = ""
        try expect(try legacy.resumeCommand().contains("model_reasoning_effort=\"low\""))
        legacy.conversationID = foreign
        try expectFalse(try legacy.resumeCommand().contains("model_reasoning_effort"))
        try write([row(foreign, tier: "ultrafast")]); try expectNil(TerminalProfileExecutionSettingsReader.read(live)?.serviceTier)
    }

    @MainActor func testGroupClearMixedAgentsPreservesRolesAndDoesNotRepeat() async throws {
        for (leader, uncertain) in [(AgentKind.codex, false), (.claude, true)] {
            let fixture = GroupClearFixture(leader: leader, loseFirstReply: uncertain)
            let directory = URL(fileURLWithPath: "/private/tmp/aa-group-clear-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let sessions = fixture.records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
            let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
            let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { records in records.compactMap { record in
                guard record.agent == .claude, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(processID: record.key, kind: "interactive", sessionID: fixture.id(index), status: "idle")
            } }, processReader: { fixture.records }, screenAdapters: [.iterm: adapter], codexGroupReader: { record in
                guard record.agent == .codex, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(threadID: fixture.id(index), database: "/fixture/home/thread_history_1.sqlite")
            }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
            defer { engine.stop() }; engine.groupClearInterval = 0.05
            engine.updateDiscovery(sessions, records: fixture.records); await engine.connectScreenHost(.iterm)
            let live = try await engine.sessionGroupSessions()
            let members = sessions.map { session in live.first { $0.id == session.id }!.member }
            let group = SessionGroup(name: "clear fixture", members: Array(members.prefix(2)), leaderMemberID: members[0].id)
            let store = SessionGroupStore(directory: directory); try store.save([group])
            let profiles = TerminalProfileStore(directory: directory.appendingPathComponent("session-profiles"))
            let candidates = members.map { member in
                TerminalProfileCandidate(id: member.runtimeID!, entry: .init(title: member.title, agent: member.agent.rawValue,
                    cwd: member.cwd, conversationID: member.conversationID, providerHome: member.providerHome, host: .iterm,
                    executionSettings: .init(reasoningEffort: "high")))
            }
            let initial = try profiles.save(.init(name: "Selected", entries: candidates.map(\.entry),
                groups: TerminalProfileGroup.capture([group], candidates: candidates)))
            let other = try profiles.save(.init(name: "Other", entries: initial.entries))
            let otherData = try TerminalProfileStore.read(profiles.file(other.id))
            try profiles.selectAutosaveProfile(initial.id)
            let box = try SessionGroupMailbox(directory: directory)
            _ = try box.enqueue(groupID: group.id, senderID: members[1].id, recipientID: members[0].id, kind: .message, text: "retained")
            var request = UUID().uuidString
            func call(_ tool: String, caller: Int = 0, requestID: String? = nil) async throws -> JSONObject {
                try await engine.mcpAction(["owner": UUID().uuidString, "tool": tool, "groupID": group.id.uuidString, "requestID": requestID ?? request, "sessionID": sessions[caller].id])
            }
            do { _ = try await call("clear_session_group", caller: 2); throw AppError.message("Outside caller reset a group") } catch is RemoteHTTPError { }
            do { _ = try await call("clear_session_group", caller: 1); throw AppError.message("Child reset its leader") } catch is RemoteHTTPError { }
            fixture.draft(1, enabled: true)
            let receipt = try await call("clear_session_group")
            try expectEqual(receipt["accepted"] as? Bool, true); try expectEqual(receipt["done"] as? Bool, false)
            try await Task.sleep(for: .milliseconds(350))
            try expectEqual(fixture.counts(), [0,0,0], "Drafts and unfinished members also hold the caller until last")
            _ = try await call("clear_session_group")
            do { _ = try await call("clear_session_group", requestID: UUID().uuidString); throw AppError.message("Overlapping reset accepted") } catch is RemoteHTTPError { }
            let memberAlias = UUID().uuidString
            let memberReceipt = try await engine.mcpAction(["owner": UUID().uuidString, "tool": "clear_group_member",
                "groupID": group.id.uuidString, "requestID": memberAlias, "waitSeconds": 0, "sessionID": sessions[0].id, "memberID": members[1].id.uuidString])
            try expectEqual(memberReceipt["activeRequestID"] as? String, request)
            try expectEqual(memberReceipt["total"] as? Int, 1)
            try expectEqual(try await call("get_group_clear_status", requestID: memberAlias)["memberID"] as? String, members[1].id.uuidString)
            var changed = group; changed.leaderMemberID = members[1].id; try store.save([changed])
            for _ in 0..<30 {
                if try await call("get_group_clear_status")["done"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(try await call("get_group_clear_status")["status"] as? String,"needs_review")
            try expectEqual(fixture.counts(),[0,0,0],"Revoked authority must stop queued resets")
            try store.save([group]); request = UUID().uuidString
            _ = try await call("clear_session_group")
            fixture.draft(1, enabled: false)
            var result: JSONObject = [:]
            for _ in 0..<180 {
                result = try await call("get_group_clear_status")
                if result["done"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(result["status"] as? String, "completed", String(describing: result))
            let latest = try await engine.mcpAction(["owner":UUID().uuidString,"tool":"get_group_clear_status","groupID":group.id.uuidString,"sessionID":sessions[0].id])
            try expectEqual((latest["requestID"] as? String)?.lowercased(),request.lowercased())
            try expectEqual(fixture.counts(), [1,1,0])
            _ = try await call("clear_session_group"); try expectEqual(fixture.counts(), [1,1,0])
            let saved = try store.load()[0]
            try expectEqual(saved.leaderMemberID, group.leaderMemberID); try expectEqual(saved.members.map(\.id), group.members.map(\.id))
            for index in 0..<2 { try expectEqual(saved.members[index].conversationID.lowercased(), fixture.id(index)) }
            try expectEqual(try box.pendingCount, 1); try expectEqual(try box.list(groupID: group.id, memberID: members[0].id)[0].text, "retained")
            let updated = try await awaitProfileIDs(profiles, initial.id, (0..<3).map(fixture.id))
            try expectEqual(updated.entries.map(\.conversationID), (0..<3).map(fixture.id))
            try expectEqual(updated.groups?.first?.group.members.map(\.conversationID), Array(updated.entries.prefix(2)).map(\.conversationID))
            try expectEqual(updated.entries.map(\.executionSettings), initial.entries.map(\.executionSettings))
            try expectEqual(try TerminalProfileStore.read(profiles.file(other.id)), otherData)
            try expectThrows(try profiles.save(initial, expected: initial))
            try expect(engine.networkIsolated)
        }
    }

    @MainActor func testManualCodexClearAutosavesOnceIdentityArrives() async throws {
        let fixture = GroupClearFixture(leader: .codex)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("autosave-codex-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = fixture.records[0]
        let current = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
            tty: "/dev/" + record.tty, cwd: "/project", terminal: .terminal)
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { fixture.records },
            codexGroupReader: { _ in .init(threadID: fixture.id(0), database: "/fixture/home/state_5.sqlite") },
            profileExecutionSettingsReader: { _ in .init(model: "new-model", reasoningEffort: "low", serviceTier: "priority") },
            isolateByDefault: true)
        defer { engine.stop() }
        engine.updateDiscovery([current], records: fixture.records)
        let original = try await engine.sessionGroupSessions().first { $0.id == current.id }!
        let store = TerminalProfileStore(directory: directory.appendingPathComponent("session-profiles"))
        let entry = TerminalProfileEntry(title: "Original", agent: "codex", cwd: current.cwd, conversationID: original.conversationID!,
            providerHome: original.providerHome, terminalTab: .init(window: UUID(), windowOrder: 0, tabOrder: 3),
            executionSettings: .init(model: "old-model", reasoningEffort: "xhigh"))
        let profile = try store.save(.init(name: "Autosave", entries: [entry]))
        try store.selectAutosaveProfile(profile.id)
        engine.receiveScreen(sessionID: current.id, raw: "• Previous task completed\n› \n ? for shortcuts", generation: "previous")
        engine.receiveScreen(sessionID: current.id, raw: ">_ OpenAI Codex (v0.172.0)\n /project\n› \n ? for shortcuts", generation: "reset")
        let before = try TerminalProfileStore.read(store.file(profile.id))
        _ = try await engine.sessionGroupSessions()
        try expectEqual(try TerminalProfileStore.read(store.file(profile.id)), before)
        fixture.resetIdentity(0)
        let saved = try await awaitProfileIDs(store, profile.id, [fixture.id(0)])
        try expectEqual(saved.entries[0].terminalTab, entry.terminalTab)
        try expectEqual(saved.entries[0].executionSettings, .init(model: "new-model", reasoningEffort: "xhigh", serviceTier: "priority"))
        try expectEqual(fixture.counts(), [0,0,0])
    }

    @MainActor func testManualCodexLeaderClearKeepsModel() async throws {
        let fixture = GroupClearFixture(leader: .codex), record = fixture.records[0]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-manual-leader-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.path
        let session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
                                   tty: "/dev/" + record.tty, cwd: "/project", terminal: .terminal)
        let before = fixture.id(0)
        let member = SessionGroupLiveSession(session: session, conversationID: before, providerHome: home).member
        let group = SessionGroup(name: "manual", members: [member], leaderMemberID: member.id)
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { [record] },
            codexGroupReader: { _ in .init(threadID: fixture.id(0), database: directory.appendingPathComponent("state_5.sqlite").path) },
            profileExecutionSettingsReader: { row in .init(model: row.conversationID == before ? "previous" : "default") }, isolateByDefault: true)
        defer { engine.stop() }
        let groups = SessionGroupStore(directory: directory)
        try groups.save([group])
        let changes = ClearModelFixture()
        engine.applyClearedCodexSettings = { _, target, settings in try await changes.apply(target.threadID, model: settings.model ?? "") }
        engine.groupClearInterval = 0.1
        engine.updateDiscovery([session], records: [record])
        for _ in 0..<100 where engine.snapshot.sessions.first?.sessionGroup?.role != .leader {
            try await Task.sleep(for: .milliseconds(20))
        }
        try expectEqual(engine.snapshot.sessions.first?.sessionGroup?.role, .leader)
        engine.receiveScreen(sessionID: session.id, raw: "• Previous task completed\n› \n ? for shortcuts", generation: "previous")
        engine.receiveScreen(sessionID: session.id, raw: ">_ OpenAI Codex (v0.172.0)\n /project\n› \n ? for shortcuts", generation: "reset")
        fixture.resetIdentity(0)
        _ = try await engine.sessionGroupSessions()
        for _ in 0..<100 {
            if try groups.load().first?.members.first?.conversationID == fixture.id(0) { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        try expectEqual(try groups.load().first?.members.first?.conversationID, fixture.id(0))
        let applied = await changes.requests
        try expectEqual(applied, Array(repeating: fixture.id(0) + "/previous", count: 2))
        try expectEqual(fixture.counts(), [0,0,0])
    }

    @MainActor func testManualClaudeClearPreservesGroupAuthority() async throws {
        let fixture = GroupClearFixture(leader: .claude, loseFirstReply: false)
        let directory = URL(fileURLWithPath: "/private/tmp/aa-manual-clear-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = fixture.records.map {
            AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm)
        }
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { records in
            records.compactMap { record in
                guard record.agent == .claude, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(processID: record.key, kind: "interactive", sessionID: fixture.id(index), status: "idle")
            }
        }, processReader: { fixture.records }, codexGroupReader: { record in
            guard record.agent == .codex, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
            return .init(threadID: fixture.id(index), database: "/fixture/home/thread_history_1.sqlite")
        }, isolateByDefault: true)
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: fixture.records)
        let live = try await engine.sessionGroupSessions()
        let members = sessions.map { session in live.first { $0.id == session.id }!.member }
        let group = SessionGroup(name: "manual clear", members: Array(members.prefix(2)), leaderMemberID: members[0].id)
        let store = SessionGroupStore(directory: directory)
        try store.save([group])
        let profiles = TerminalProfileStore(directory: directory.appendingPathComponent("session-profiles"))
        let profile = try profiles.save(.init(name: "Manual", entries: [.init(title: "Claude", agent: "claude", cwd: members[0].cwd,
            conversationID: members[0].conversationID, providerHome: members[0].providerHome, host: .iterm)]))
        try profiles.selectAutosaveProfile(profile.id)
        fixture.resetIdentity(0)
        let status = try await engine.mcpAction(["owner": UUID().uuidString, "tool": "get_group_status", "sessionID": sessions[0].id])
        let groups = status["groups"] as? [JSONObject]
        let roster = groups?.first?["members"] as? [JSONObject]
        try expectEqual(roster?.first(where: { $0["id"] as? String == members[1].id.uuidString })?["canAssign"] as? Bool, true)
        let saved = try store.load()[0]
        try expectEqual(saved.members.map(\.id), group.members.map(\.id))
        try expectEqual(saved.leaderMemberIDs, group.leaderMemberIDs)
        try expectEqual(saved.parentID(of: members[1].id), members[0].id)
        try expectEqual(saved.members[0].conversationID, fixture.id(0))
        _ = try await awaitProfileIDs(profiles, profile.id, [fixture.id(0)])
        try expectEqual(fixture.counts(), [0,0,0], "Observation sends no /clear")
    }

    @MainActor func testGroupClearReturnsVerifiedThreadToWaitingLeaderAndNewSession() async throws {
        let fixture = GroupClearFixture(leader: .claude)
        let records = fixture.records
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-clear-mcp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) },
            approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { target, _, _, input in
                let result = try fixture.send(target, input)
                if input.text == "/clear" { fixture.draft(1, enabled: true) }
                return result
            })
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { processes in
            processes.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: fixture.id(0), status: "idle") }
        }, processReader: { records }, screenAdapters: [.iterm: adapter], codexGroupReader: { _ in nil },
           codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.groupClearInterval = 0.4
        engine.updateDiscovery(sessions, records: records)
        await engine.connectScreenHost(.iterm)
        let before = fixture.id(1), owner = UUID().uuidString
        func proof(_ id: String) -> JSONObject {
            ["tool": "get_session_groups", "owner": owner, "agentKind": "codex", "conversationID": id,
             "codexCallerConversationID": id, "codexCallerRuntimeID": sessions[1].id,
             "codexCallerHome": "/fixture/home", "codexCallerSource": "codex_mcp_metadata"]
        }
        _ = try await engine.mcpAction(proof(before))
        let live = try await engine.sessionGroupSessions()
        let members = try sessions.prefix(2).map { session -> SessionGroupMember in
            guard let row = live.first(where: { $0.id == session.id }) else { throw AppError.message("Missing fixture terminal") }
            return row.member
        }
        let store = SessionGroupStore(directory: directory)
        let group = SessionGroup(name: "clear response", members: members, leaderMemberID: members[0].id)
        try store.save([group])
        let request = UUID().uuidString
        let args: JSONObject = ["tool": "clear_group_member", "owner": UUID().uuidString, "sessionID": sessions[0].id,
            "groupID": group.id.uuidString, "memberID": members[1].id.uuidString, "requestID": request]
        for invalid: Any in [-1, 21, true, "6"] as [Any] {
            do { _ = try await engine.mcpAction(args.merging(["waitSeconds": invalid]) { _, new in new }); throw AppError.message("Accepted invalid wait") }
            catch let error as RemoteHTTPError { try expectEqual(error.status, 400) }
        }
        let waiting = Task { @MainActor in try await engine.mcpAction(args) }
        defer { waiting.cancel() }
        for _ in 0..<120 where fixture.counts()[1] == 0 { try await Task.sleep(for: .milliseconds(25)) }
        let after = fixture.id(1)
        try expect(before != after)
        var status = proof(after)
        status["tool"] = "get_group_clear_status"; status["requestID"] = request; status["groupID"] = group.id.uuidString
        var unbound = status
        unbound.removeValue(forKey: "codexCallerRuntimeID")
        do { _ = try await engine.mcpAction(unbound); throw AppError.message("Unbound new thread read a transition receipt") }
        catch let error as RemoteHTTPError { try expectEqual(error.status, 403) }
        status["waitSeconds"] = 5
        let fromNew = try await engine.mcpAction(status)
        let fromLeader = try await waiting.value
        for receipt in [fromLeader, fromNew] {
            try expectEqual(receipt["status"] as? String, "completed", String(describing: receipt))
            try expectEqual(receipt["newConversationID"] as? String, after)
            try expectEqual(receipt["requestID"] as? String, request)
        }
        _ = try await engine.mcpAction(proof(before))
        try expectEqual(try await engine.sessionGroupSessions().first { $0.id == sessions[1].id }?.conversationID, after)
        try expectEqual(try store.load().first?.members.last?.conversationID, after)
        try expectEqual(try await engine.mcpAction(args)["newConversationID"] as? String, after)
        try expectEqual(fixture.counts(), [0,1,0])
        try expectEqual(fixture.queries(), 0, "Bound thread evidence on both sides needs no status commands")
    }

    @MainActor func testDelayedGroupClearIdentity() async throws {
        let fixture = GroupClearFixture(leader: .codex, loseFirstReply: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-delayed-clear-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = fixture.records.prefix(2).map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid,
            started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        let adapter = ScreenHostAdapter(screens: { targets in
            .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
        let paths = AppPaths(directory: directory)
        let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { records in
            records.filter { $0.agent == .claude }.map {
                .init(processID: $0.key, kind: "interactive", sessionID: fixture.workerRegistryID(), status: "idle")
            }
        }, processReader: { fixture.records }, screenAdapters: [.iterm: adapter], codexGroupReader: { record in
            guard record.key == sessions[0].id else { return nil }
            return .init(threadID: fixture.id(0), database: "/fixture/home/state.sqlite")
        }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.groupClearInterval = 0.5
        engine.updateDiscovery(sessions, records: fixture.records)
        await engine.connectScreenHost(.iterm)
        let rows = try await engine.sessionGroupSessions()
        let members = sessions.compactMap { s in rows.first { $0.id == s.id }?.member }
        try expectEqual(members.count, 2)
        let store = SessionGroupStore(directory: directory)
        let group = SessionGroup(name: "late registry", members: members, leaderMemberID: members[0].id)
        try store.save([group])
        let request = UUID().uuidString
        func call(_ tool: String, _ wait: Int) async throws -> JSONObject {
            try await engine.mcpAction(["tool": tool, "owner": UUID().uuidString, "sessionID": sessions[0].id,
                "groupID": group.id.uuidString, "memberID": members[1].id.uuidString,
                "requestID": request, "waitSeconds": wait])
        }
        fixture.holdWorkerRegistry(true)
        _ = try await call("clear_group_member", 0)
        for _ in 0..<150 where fixture.counts()[1] == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try expectEqual(fixture.counts(), [0,1,0])
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(try await call("get_group_clear_status", 0)["status"] as? String, "running",
                        "Saving a probe must not spend all three attempts at once")
        try expectEqual(try await call("get_group_clear_status", 5)["status"] as? String, "needs_review")
        try expectEqual(try store.load().first?.members.last?.conversationID, members[1].conversationID)
        fixture.draft(1, enabled: true)
        fixture.holdWorkerRegistry(false)
        let next = fixture.id(1)
        let receipt = try await call("get_group_clear_status", 5)
        try expectEqual(receipt["status"] as? String, "completed", String(describing: receipt))
        try expectEqual(receipt["newConversationID"] as? String, next)
        try expectEqual(try await call("clear_group_member", 0)["newConversationID"] as? String, next)
        try expectEqual(try store.load().first?.members.last?.conversationID, next)
        let verified = try await engine.sessionGroupSessions().first { $0.id == sessions[1].id }
        try expectEqual(verified?.conversationID, next)
        try expectEqual(verified?.session.providerID, next)
        try expectEqual(fixture.counts(), [0,1,0], "Delayed metadata must not repeat the clear")
        try expectEqual(fixture.queries(), 0)
    }

    @MainActor func testGroupClearSelectedMemberOnlyAndRequestScope() async throws {
        for leader in [AgentKind.codex, .claude] {
            let fixture = GroupClearFixture(leader: leader, loseFirstReply: true)
            let directory = URL(fileURLWithPath: "/private/tmp/aa-member-clear-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let sessions = fixture.records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
            let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
            let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { records in records.compactMap { record in
                guard record.agent == .claude, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(processID: record.key, kind: "interactive", sessionID: fixture.id(index), status: "idle")
            } }, processReader: { fixture.records }, screenAdapters: [.iterm: adapter], codexGroupReader: { record in
                guard record.agent == .codex, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
                return .init(threadID: fixture.id(index), database: "/fixture/home/thread_history_1.sqlite")
            }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
            defer { engine.stop() }; engine.groupClearInterval = 0.05
            engine.updateDiscovery(sessions, records: fixture.records); await engine.connectScreenHost(.iterm)
            let members = try await engine.sessionGroupSessions().map(\.member)
            let ordered = sessions.map { session in members.first { $0.runtimeID == session.id }! }
            let group = SessionGroup(name: "selected member", members: Array(ordered.prefix(2)), leaderMemberID: ordered[0].id)
            let store = SessionGroupStore(directory: directory); try store.save([group])
            let request = UUID().uuidString, originalLeaderID = fixture.id(0), originalOutsideID = fixture.id(2)
            func call(_ tool: String = "clear_group_member", member: String? = nil, caller: Int = 0, requestID: String? = nil) async throws -> JSONObject {
                var args: JSONObject = ["owner": UUID().uuidString, "tool": tool, "groupID": group.id.uuidString, "requestID": requestID ?? request, "sessionID": sessions[caller].id]
                if let member { args["memberID"] = member }
                if tool == "clear_group_member" { args["waitSeconds"] = 0 }
                return try await engine.mcpAction(args)
            }
            for member in [nil, "bad-id"] as [String?] {
                do { _ = try await call(member: member); throw AppError.message("Invalid target accepted") } catch let error as RemoteHTTPError { try expectEqual(error.status, 400) }
            }
            do { _ = try await call(member: ordered[2].id.uuidString); throw AppError.message("Outside target accepted") } catch let error as RemoteHTTPError { try expectEqual(error.status, 404) }
            do { _ = try await call(member: ordered[1].id.uuidString, caller: 1); throw AppError.message("Member reset without leader authority") } catch let error as RemoteHTTPError { try expectEqual(error.status, 403) }
            do { _ = try await call(member: ordered[1].id.uuidString, caller: 2); throw AppError.message("Outside caller reset a member") } catch let error as RemoteHTTPError { try expectEqual(error.status, 403) }
            fixture.draft(1, enabled: true)
            fixture.draft(0, enabled: true)
            let receipt = try await call(member: ordered[1].id.uuidString)
            try expectEqual(receipt["accepted"] as? Bool, true); try expectEqual(receipt["total"] as? Int, 1)
            try expectEqual(receipt["scope"] as? String, "member"); try expectEqual(receipt["memberID"] as? String, ordered[1].id.uuidString)
            try await Task.sleep(for: .milliseconds(350)); try expectEqual(fixture.counts(), [0,0,0])
            do { _ = try await call(member: ordered[0].id.uuidString); throw AppError.message("Reused request changed its target") } catch let error as RemoteHTTPError { try expectEqual(error.status, 409) }
            do { _ = try await call("clear_session_group"); throw AppError.message("Member request became whole-group reset") } catch let error as RemoteHTTPError { try expectEqual(error.status, 409) }
            do { _ = try await call("clear_session_group", requestID: UUID().uuidString); throw AppError.message("Overlapping whole-group reset accepted") } catch let error as RemoteHTTPError { try expectEqual(error.status, 409) }
            let alias = UUID().uuidString, selfRequest = UUID().uuidString
            let joined = try await call(member: ordered[1].id.uuidString, requestID: alias)
            try expectEqual(joined["activeRequestID"] as? String, request)
            try expectEqual(joined["requestID"] as? String, alias)
            let independent = try await call(member: ordered[0].id.uuidString, requestID: selfRequest)
            try expectEqual(independent["accepted"] as? Bool, true)
            try expectEqual(independent["requestID"] as? String, selfRequest)
            fixture.draft(1, enabled: false)
            var result: JSONObject = [:]
            for _ in 0..<120 {
                result = try await call("get_group_clear_status")
                if result["done"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(result["status"] as? String, "completed", String(describing: result))
            let aliasStatus = try await call("get_group_clear_status", requestID: alias)
            try expectEqual(aliasStatus["status"] as? String, "completed")
            let retry = try await call(member: ordered[1].id.uuidString, requestID: alias)
            try expectEqual(retry["activeRequestID"] as? String, request)
            _ = try await call(member: ordered[1].id.uuidString)
            try expectEqual(fixture.counts(), [0,1,0], "Only the selected Codex/Claude receives /clear, even after a lost reply")
            try expectEqual(fixture.id(0), originalLeaderID); try expectEqual(fixture.id(2), originalOutsideID)
            let saved = try store.load()[0]
            try expectEqual(saved.leaderMemberID, group.leaderMemberID); try expectEqual(saved.members.map(\.id), group.members.map(\.id))
            try expectEqual(saved.members[0].conversationID, group.members[0].conversationID)
            try expectEqual(saved.members[1].conversationID.lowercased(), fixture.id(1))
            let job = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: ordered[0].id, targets: [], selectedMemberID: ordered[1].id)
            try expectEqual(try JSONDecoder().decode(SessionGroupClearOperation.self, from: JSONEncoder().encode(job)).selectedMemberID, ordered[1].id)
            var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as! JSONObject
            legacy.removeValue(forKey: "selectedMemberID")
            let decoded = try JSONDecoder().decode(SessionGroupClearOperation.self, from: JSONSerialization.data(withJSONObject: legacy))
            try expectNil(decoded.selectedMemberID); try expectEqual(decoded.json["scope"] as? String, "group")
            fixture.draft(1, enabled: true)
            fixture.draft(0, enabled: false)
            for _ in 0..<120 {
                result = try await call("get_group_clear_status", requestID: selfRequest)
                if result["done"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(result["status"] as? String, "completed", String(describing: result))
            try expectEqual(fixture.counts(), [1,1,0])
            try expectEqual(fixture.queries(), 0, "Process-verified identities need no status input during clear")
        }
    }

    @MainActor func testGroupTabLabelUsesExactMemberAndPreservesWork() async throws {
        let fixture = GroupClearFixture(leader: .codex)
        let directory = URL(fileURLWithPath: "/private/tmp/aa-group-tab-label-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var sessions = fixture.records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        sessions[1].terminalTitle="🔴 원래 이름"
        let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) }, setTabLabel: { try fixture.setLabel($0,$1) })
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { records in records.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: fixture.id(1), status: "working") } }, processReader: { fixture.records }, screenAdapters: [.iterm: adapter], codexGroupReader: { record in
            guard record.agent == .codex, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
            return .init(threadID: fixture.id(index), database: "/fixture/home/thread_history_1.sqlite")
        }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: fixture.records); await engine.connectScreenHost(.iterm)
        let live = try await engine.sessionGroupSessions(), members = sessions.map { session in live.first { $0.id == session.id }!.member }
        let group = SessionGroup(name: "tab label", members: Array(members.prefix(2)), leaderMemberID: members[0].id)
        try SessionGroupStore(directory: directory).save([group])
        try engine.setCustomization(sessions[1].id, value: .init(note: "keep note"))
        fixture.draft(1, enabled: true)
        func call(_ tool: String, _ values: JSONObject, caller: Int = 0, member: Int = 1) async throws -> JSONObject {
            var args = values; args["tool"] = tool; args["owner"] = UUID().uuidString; args["groupID"] = group.id.uuidString; args["memberID"] = members[member].id.uuidString; args["sessionID"] = sessions[caller].id
            return try await engine.mcpAction(args)
        }
        let colored = try await call("set_group_member_tab_color", ["color":"blue"])
        try expectEqual(colored["tabTitle"] as? String, "🔵 원래 이름"); try expectEqual(colored["colorMode"] as? String,"title_marker")
        _ = try await call("set_group_member_tab_color", ["color":"blue"])
        let renamed = try await call("set_group_member_title", ["title":"새 이름 'quoted' 🤖"])
        try expectEqual(renamed["tabTitle"] as? String, "🔵 새 이름 'quoted' 🤖")
        let reset = try await call("set_group_member_tab_color", ["color":"default"])
        try expectEqual(reset["tabTitle"] as? String, "새 이름 'quoted' 🤖")
        let customization = engine.snapshot.sessions.first { $0.id == sessions[1].id }?.customization
        try expectEqual(customization?.note,"keep note"); try expectEqual(customization?.title,"새 이름 'quoted' 🤖"); try expectNil(customization?.color)
        try expectEqual(fixture.counts(), [0,0,0]); try expectEqual(fixture.queries(),0,"Display edits must never send /status or CLI input, including during work")
        try expectEqual(fixture.labelCount(),4)
        for (tool,values) in [("set_group_member_tab_color",["color":"bad"]), ("set_group_member_title",["title":"bad\u{1b}input"]), ("set_group_member_title",["title":""])] {
            var rejected = false
            do { _ = try await call(tool, values) } catch { rejected = true }
            try expect(rejected,"Invalid appearance accepted")
        }
        for caller in [1,2] {
            do { _ = try await call("set_group_member_tab_color", ["color":"red"], caller: caller); throw AppError.message("Unauthorized appearance accepted") } catch let error as RemoteHTTPError { try expectEqual(error.status,403) }
        }
        do { _ = try await call("set_group_member_title", ["title":"outside"], member:2); throw AppError.message("Outside member renamed") } catch let error as RemoteHTTPError { try expectEqual(error.status,404) }
        try expectEqual(fixture.labelCount(),4)
        try expectNil(engine.snapshot.sessions.first { $0.id == sessions[0].id }?.customization)
        var named = group; named.members[1].nickname = "새 이름 'quoted' 🤖"
        try expectEqual(try SessionGroupStore(directory: directory).load()[0], named)
        let own = try await call("set_group_member_title", ["title":"본인 역할", "role":"배포 확인"], caller: 1, member: 1)
        try expectEqual(own["title"] as? String, "본인 역할")
        try expectEqual(try SessionGroupStore(directory: directory).load()[0].members[1].role, "배포 확인")
        let peers = group.addingLeader(members[1].id)
        try SessionGroupStore(directory: directory).save([peers])
        _ = try await call("set_group_member_title", ["title":"co-leader"], caller: 1, member: 0)
        let status = try await call("get_group_status", [:], caller: 1)
        let data = (status["groups"] as? [JSONObject])?.first
        try expectEqual(data?["leaderMemberIDs"] as? [String], peers.leaderMemberIDs.map(\.uuidString))
        try expectEqual((data?["members"] as? [JSONObject])?.filter { $0["isLeader"] as? Bool == true }.count, 2)
        try SessionGroupStore(directory: directory).save([peers.removingLeader(members[1].id)])
        do { _ = try await call("set_group_member_title", ["title":"revoked"], caller: 1, member: 0); throw AppError.message("Removed leader retained role") }
        catch let error as RemoteHTTPError { try expectEqual(error.status, 403) }

        let originalCount = fixture.labelCount()
        for (reason, title) in [(AutomationIPC.Failure.busy, "first"), (.open, "second"), (.timeout, "last")] {
            fixture.deferLabels(reason)
            let result = try await call("set_group_member_title", ["title": title, "role": "보류 중"])
            try expectEqual(result["title"] as? String, title)
            try expectEqual(result["groupApplied"] as? Bool, true)
            try expectEqual(result["nativeApplied"] as? Bool, false)
            try expectEqual(result["nativePending"] as? Bool, true)
            try expectEqual(try SessionGroupStore(directory: directory).load()[0].members[1].nickname, title)
        }
        try expectEqual(fixture.labelCount(), originalCount)
        fixture.deferLabels(nil)
        let until = Date().addingTimeInterval(5)
        while fixture.label(on: sessions[1].tty) != "last", Date() < until {
            try await Task.sleep(for: .milliseconds(20))
        }
        try expectEqual(fixture.label(on: sessions[1].tty), "last")
        try expectEqual(fixture.labelCount(), originalCount + 1)

        fixture.deferLabels(.busy)
        _ = try await call("set_group_member_title", ["title": "stale"])
        engine.updateDiscovery([sessions[0]], records: [fixture.records[0]])
        fixture.deferLabels(nil)
        try await Task.sleep(for: .milliseconds(1200))
        try expectEqual(fixture.labelCount(), originalCount + 1, "Do not write a queued title after the target exits")
        try expectEqual(fixture.counts(), [0,0,0])
    }

    func testNativeTitleDescriptorsPreserveIdentity() throws {
        let tty = "/dev/owned", title = "🔵 개발 탭"
        func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
        func field(_ subject: NSAppleEventDescriptor?, _ key: String) -> NSAppleEventDescriptor? {
            subject?.coerce(toDescriptorType: code("reco"))?.forKeyword(code(key))
        }
        func property(_ subject: NSAppleEventDescriptor) throws -> UInt32 {
            let tab = field(subject, "from"), compare = field(tab, "seld")
            try expectEqual(field(tab, "want")?.typeCodeValue, code("ttab"))
            try expectEqual(field(tab, "form")?.enumCodeValue, code("test"))
            try expectEqual(field(compare, "relo")?.enumCodeValue, code("=   "))
            try expectEqual(field(field(compare, "obj1"), "seld")?.typeCodeValue, code("ttty"))
            try expectEqual(field(compare, "obj2")?.stringValue, tty)
            try expectEqual(field(field(tab, "from"), "want")?.typeCodeValue, code("cwin"))
            return field(subject, "seld")?.typeCodeValue ?? 0
        }
        func list(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
            let result = NSAppleEventDescriptor.list()
            for (offset, item) in items.enumerated() { result.insert(item, at: offset + 1) }
            return result
        }
        let enabled = NSAppleEventDescriptor(boolean: true)
        let multiwindow = list([list([]), list([enabled]), list([])])
        let cases: [([String], NSAppleEventDescriptor, Bool)] = [
            ([tty], list([enabled]), true), ([tty], multiwindow, true),
            ([tty], list([list([]), list([])]), false),
            ([tty], list([list([enabled]), list([enabled])]), false),
            ([tty], list([.init(boolean: false)]), false), ([tty], .init(string: "true"), false),
            ([tty, tty], multiwindow, false), (["/dev/neighbor"], multiwindow, false),
        ]
        var reads = [UInt32](), writes = [UInt32]()
        for (rows, displayReply, succeeds) in cases {
            reads.removeAll(); writes.removeAll()
            let reader = TerminalAppleEventReader { subject, _ in
                let name = try property(subject)
                reads.append(name)
                if name == code("titl") { return .init(string: title) }
                if name == code("tdct") { return displayReply }
                let list = NSAppleEventDescriptor.list()
                for (index, text) in rows.enumerated() { list.insert(.init(string: text), at: index + 1) }
                return list
            }
            func apply() throws -> String {
                try reader.applyTitle(title, tty: tty) { subject, value, _ in
                    let name = try property(subject)
                    writes.append(name)
                    if name == code("titl") { try expectEqual(value.stringValue, title) }
                    else { try expectEqual(name, code("tdct")); try expect(value.booleanValue) }
                }
            }
            if succeeds {
                try expectEqual(try apply(), title)
                try expectEqual(reads, ["ttty","tdct","titl","ttty"].map(code))
                try expectEqual(writes, ["titl","tdct"].map(code))
            } else {
                try expectThrows(try apply())
                if rows != [tty] { try expect(writes.isEmpty) }
            }
        }
    }

    func testNativeTabLabelScriptsDoNotWriteInputOrChangeAppearance() throws {
        let title = "QA 'quote' \\\" 🤖"
        for host in [ScreenHost.terminal, .iterm] {
            let context = JSContext()!
            context.evaluateScript("""
            const chosen={tty:()=>'/dev/owned'}, other={tty:()=>'/dev/other'};
            function labelProperty(object,key,initial) { let value=initial; Object.defineProperty(object,key,{get:()=>()=>value,set:next=>{value=next;}}); }
            for(const item of [chosen,other]) {labelProperty(item,'customTitle','original'); labelProperty(item,'name','original');labelProperty(item,'titleDisplaysCustomTitle',false);}
            const nativeTab={sessions:()=>[other,chosen]};labelProperty(nativeTab,'title','original');
            const app={running:()=>true,windows:()=>[{tabs:()=>HOST==='terminal'?[other,chosen]:[nativeTab]}],activate:()=>{throw Error('focus changed')},doScript:()=>{throw Error('input written')}};
            function Application() {return app;}
            """.replacingOccurrences(of: "HOST", with: "'" + host.rawValue + "'"))
            let script = try TerminalTabLabelAdapter.script(host: host, tty:"/dev/owned",label:.init(title:title,color:"purple"))
            let output = context.evaluateScript(script)?.toString() ?? ""
            try expect(context.exception == nil, context.exception?.toString() ?? "Script failed")
            let result = try JSONSerialization.jsonObject(with: Data(output.utf8)) as! JSONObject
            try expectEqual(result["title"] as? String,"🟣 " + title)
            try expectEqual(context.evaluateScript("other.name() + other.customTitle()")?.toString(),"originaloriginal")
            for forbidden in ["doScript(",".write(",".activate(","backgroundColor", "foregroundColor", "currentSettings", "selectedTab ="] { try expectFalse(script.contains(forbidden),forbidden) }
        }
        for title in ["", "bad\nline", "bad\u{2028}line", "bad\u{1b}code", String(repeating:"x",count:81)] { try expectThrows(try TerminalTabLabel(title:title).validated()) }
        try expectThrows(try TerminalTabLabel(title:"owned",color:"#ffffff").validated())
    }

    @MainActor func testGroupClearRecoveryQueriesIdentityWithoutReplayingClear() async throws {
        for (didClear, userDraft, automatic) in [(true, true, false), (true, false, false), (false, false, false), (false, false, true)] {
        let fixture = GroupClearFixture(leader: .claude)
        let directory = URL(fileURLWithPath: "/private/tmp/aa-group-clear-recover-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = fixture.records.map { AgentSession(id: $0.key, agent: $0.agent!, pid: $0.pid, started: $0.started, tty: "/dev/" + $0.tty, cwd: "/project", terminal: .iterm) }
        let members = sessions.enumerated().map { SessionGroupLiveSession(session: $0.element, conversationID: fixture.id($0.offset), providerHome: $0.element.agent == .codex ? "/fixture/home" : nil).member }
        let group = SessionGroup(name: "recovery", members: Array(members.prefix(2)), leaderMemberID: members[0].id)
        let paths = AppPaths(directory: directory); try paths.prepare(); try SessionGroupStore(directory: directory).save([group])
        var target = SessionGroupClearTarget(member: members[1], live: .init(session: sessions[1], conversationID: fixture.id(1), providerHome: "/fixture/home"))
        target.phase = "issued"
        if didClear {
            fixture.resetIdentity(1)
            fixture.draft(1, enabled: userDraft)
        }
        let job = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: members[0].id, targets: [target], selectedMemberID: members[1].id)
        var persisted = try JSONEncoder().encode([job])
        if userDraft {
            // Seed the pre-crash process receipt as it was stored by the clear worker.
            var rows = try JSONSerialization.jsonObject(with: persisted) as! [JSONObject]
            var targets = rows[0]["targets"] as! [JSONObject]
            targets[0]["processVerifiedBefore"] = true
            rows[0]["targets"] = targets
            persisted = try JSONSerialization.data(withJSONObject: rows)
        }
        try AuditStore(path: paths.database).set("sessionGroupClearOperations", String(decoding: persisted, as: UTF8.self))
        let adapter = ScreenHostAdapter(screens: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: fixture.screen($0.tty)) }) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { try fixture.send($0, $3) })
        let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { records in records.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: fixture.id(0), status: "idle") } }, processReader: { fixture.records }, screenAdapters: [.iterm: adapter], codexGroupReader: { record in
            guard record.agent == .codex, let index = fixture.records.firstIndex(where: { $0.key == record.key }) else { return nil }
            return .init(threadID: fixture.id(index), database: "/fixture/home/thread_history_1.sqlite")
        }, codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }; engine.groupClearInterval = 0.05
        await engine.connectScreenHost(.iterm)
        try engine.start(poll: false)
        // The production app starts before its asynchronous discovery returns.
        try await Task.sleep(for: .milliseconds(350))
        let stored = try AuditStore(path: paths.database).value("sessionGroupClearOperations")
        let undiscovered = try JSONDecoder().decode([SessionGroupClearOperation].self, from: Data((stored ?? "").utf8))
        try expectEqual(undiscovered, try JSONDecoder().decode([SessionGroupClearOperation].self, from: persisted), "No expiry or resend before the first successful inventory")
        try expectEqual(fixture.counts(), [0,0,0])
        engine.updateDiscovery(sessions, records: fixture.records)
        var result: JSONObject = [:]
        for _ in 0..<100 {
            result = try await engine.mcpAction(["owner": UUID().uuidString, "tool": "get_group_clear_status", "groupID": group.id.uuidString, "requestID": job.id.uuidString, "sessionID": sessions[0].id])
            if result["done"] as? Bool == true { break }; try await Task.sleep(for: .milliseconds(100))
        }
        try expectEqual(result["status"] as? String, didClear ? "completed" : "needs_review")
        try expectEqual(fixture.counts(), [0,0,0], "An uncertain pre-crash write must never be replayed")
        if userDraft {
            try expectEqual(fixture.queries(), 0, "A verified identity change must be recognized while the user is drafting")
            let refreshed = try SessionGroupStore(directory: directory).load().first { $0.id == group.id }?.members.first { $0.id == members[1].id }?.conversationID
            try expectEqual(refreshed, fixture.id(1))
        }
        let queries = fixture.queries(); try await Task.sleep(for:.milliseconds(250))
        try expectEqual(fixture.queries(), queries, "A finished or uncertain reset must not accumulate status scripts")
        if !didClear {
            let request = UUID().uuidString
            let fields: JSONObject = ["owner": UUID().uuidString, "groupID": group.id.uuidString,
                                      "memberID": members[1].id.uuidString, "sessionID": sessions[0].id, "requestID": request]
            func call(_ tool: String) async throws -> JSONObject {
                try await engine.mcpAction(fields.merging(["tool": tool, "task": "Read the handoff file", "waitSeconds": 0]) { _, new in new })
            }
            if automatic { fixture.resetIdentity(1) }
            let reservation = try await call("assign_group_task")
            try expectEqual(reservation["stage"] as? String, "queued")
            try expectEqual(reservation["clearRequestID"] as? String, job.id.uuidString)
            try expectEqual(try await call("assign_group_task")["alreadyRecorded"] as? Bool, true)
            if automatic {
                let status = fields.merging(["tool":"get_group_clear_status", "requestID":job.id.uuidString]) { _, new in new }
                for _ in 0..<100 {
                    result = try await engine.mcpAction(status)
                    if result["status"] as? String == "completed" { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                try expectEqual(result["status"] as? String, "completed", "Recover the delayed ID without another clear request")
                try expectEqual(fixture.counts(), [0,0,0])
                continue
            }
            try expectFalse(try engine.sessionGroupAssignments().contains { $0.id.uuidString == request })
            let retry = try await call("clear_group_member")
            try expectEqual((retry["members"] as? [JSONObject])?.first?["phase"] as? String, "issued")
            fixture.resetIdentity(1)
            for _ in 0..<100 {
                result = try await call("get_group_clear_status")
                if result["done"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try expectEqual(result["status"] as? String, "completed")
            try expectEqual(fixture.counts(), [0,0,0], "A new request can verify a delayed identity change without another clear")
        }
        }
    }
}
