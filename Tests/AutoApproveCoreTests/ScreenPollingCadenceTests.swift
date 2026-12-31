import Foundation
import AutoApproveCore

extension ApprovalTests {
    func testMonitorConsumesRecentViewerFrameOnceAndHonorsExpiry() async throws {
        let fixture = try await SharedTTYFixture()
        defer { fixture.stop() }
        let first = try await fixture.frame()
        let tty = fixture.sessions[0].tty
        try expectEqual(first.screen, "read-0 " + tty)
        await fixture.engine.refreshScreenHost(.terminal)
        try expectEqual(fixture.gate.reads.count, 1, "Monitoring a just-observed viewer tab must reuse its frame")
        let shared = try await fixture.frame()
        try expectEqual(shared.observedAt, first.observedAt, "Reusing a frame must preserve its observation time")
        try await Task.sleep(for: .milliseconds(225))
        let expired = try await fixture.frame()
        try expectEqual(expired.screen, "read-1 " + tty, "A cached result cannot extend its own lifetime")
        try expect(expired.observedAt > first.observedAt)
        try expectEqual(fixture.gate.reads.count, 2)
    }

    func testManualPermissionReachesGroupInboxOnFirstFrame() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = ProcessDiscovery.parse("993901 1 ttys990 993901 993901 Wed Oct 28 22:00:00 2026 /fixture/claude")[0]
        let leader = SessionGroupMember(agent: .codex, title: "parent", cwd: "/tmp", conversationID: UUID().uuidString)
        var member = SessionGroupMember(agent: .claude, title: "worker", cwd: "/tmp", conversationID: UUID().uuidString)
        member.runtimeID = record.key
        let group = SessionGroup(name: "fixture", members: [leader, member], leaderMemberID: leader.id)
        try SessionGroupStore(directory: directory).save([group])
        let work = SessionGroupAssignment(groupID: group.id, workerMemberID: member.id, parentMemberID: leader.id,
            workerSessionID: record.key, parentSessionID: "fixture-parent", task: "fixture task")
        var state = SessionGroupOrchestration(assignments: [work])
        state.markDelivered(work.id)
        let paths = AppPaths(directory: directory)
        try AuditStore(path: paths.database).set(SessionGroupOrchestration.storeKey, String(decoding: JSONEncoder().encode(state), as: UTF8.self))
        let box = try SessionGroupMailbox(directory: directory)
        let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { [record] }, isolateByDefault: true)
        defer { engine.stop() }
        var session = AgentSession(id: record.key, agent: .claude, pid: record.pid, started: record.started,
            tty: "/dev/" + record.tty, cwd: "/tmp", terminal: .iterm)
        session.channel = .itermScreen
        engine.updateDiscovery([session], records: [record])
        _ = try engine.sessionGroupAssignments()
        let raw = "Do you want to proceed?\n$ echo fixture\n❯ 1. Yes\n  2. No\nEsc to cancel"
        func observe(_ text: String) { engine.receiveScreen(sessionID: record.key, raw: text, generation: "fixture", source: .itermScreen) }
        func inbox() throws -> [SessionGroupMessage] { try box.list(groupID: group.id, memberID: leader.id, includeAcknowledged: true) }
        try engine.setPaused(true)
        observe(raw)
        try expect(try inbox().isEmpty)
        try engine.setPaused(false)
        try engine.setAutomatic(record.key, enabled: true)
        observe(raw.replacingOccurrences(of: "echo fixture", with: "echo automatic"))
        try expect(try inbox().isEmpty)
        try engine.setAutomatic(record.key, enabled: false)
        observe(raw)
        let message = try inbox().first
        try expectEqual(message?.category, .permissionRequest)
        try expectEqual(message?.senderID, member.id)
        try expect(message?.text.contains("echo fixture") == true)
        observe(raw)
        try expectEqual(try inbox().count, 1)
        observe(raw.replacingOccurrences(of: "echo fixture", with: "echo second"))
        try expectEqual(try inbox().count, 2)
    }

    func testCoveredTerminalApprovalRotation() throws {
        let idle = (1...23).map { "tab-\($0)" }
        let ids = idle + ["waiting"]
        var last = Dictionary(uniqueKeysWithValues: idle.enumerated().map { ($1, Double($0)) })
        last["waiting"] = 99.9
        let intervals = ["waiting": 0.5]
        // Even a requested refresh loses to all 23 older deadlines without a hint.
        try expectEqual(RemoteTerminalPolling.monitorBatch(ids, pending: ["waiting"], intervals: intervals,
            lastRead: last, now: 100, limit: 1), ["tab-1"])
        var rotation = RemoteTerminalPolling.MonitorRotation()
        try expectEqual(rotation.next(ids, pending: ["waiting"], approvals: ["waiting"], intervals: intervals,
            lastRead: last, now: 100, limit: 8), ["waiting"])
        // The first read timed out and consumed the one-shot refresh.
        last["waiting"] = 105
        for (index, tab) in idle.enumerated() {
            let now = 105.5 + Double(index)
            let other = rotation.next(ids, pending: [], approvals: ["waiting"], intervals: intervals,
                lastRead: last, now: now, limit: 1)
            try expectEqual(other, [tab])
            last[tab] = now
            try expectEqual(rotation.next(ids, pending: [], approvals: ["waiting"], intervals: intervals,
                lastRead: last, now: now + 0.5, limit: 1), ["waiting"])
            last["waiting"] = now + 0.5
        }
        // One pending prompt must not monopolize other approval slots or cause a busy loop.
        let pair = ["a", "b"]
        let hints = Set(pair)
        let cadence = ["a": 0.5, "b": 0.5]
        try expectEqual(rotation.next(pair, pending: ["a"], approvals: hints, intervals: cadence,
            lastRead: ["a": 9, "b": 8], now: 10, limit: 2), ["b"])
        try expectEqual(rotation.next(pair, pending: [], approvals: hints, intervals: cadence,
            lastRead: ["a": 9, "b": 10], now: 10.1, limit: 2), ["a"])
        try expectEqual(rotation.next(pair, pending: [], approvals: hints, intervals: cadence,
            lastRead: ["a": 10.1, "b": 10], now: 10.2, limit: 2), [])
    }

    func testSlowTerminalYields() throws {
        var rotation = RemoteTerminalPolling.MonitorRotation()
        let tabs = ["slow", "other"]
        rotation.completed(["slow"], started: 5, finished: 10)
        func next(_ now: TimeInterval, lastOther: TimeInterval) -> [String] {
            rotation.next(tabs, pending: ["slow"], approvals: ["slow"], intervals: [:],
                          lastRead: ["slow": 10, "other": lastOther], now: now, limit: 1)
        }
        try expectEqual(next(10.1, lastOther: 3), ["other"])
        try expectEqual(next(10.2, lastOther: 10.1), ["slow"])
        try expectEqual(next(13.5, lastOther: 10.1), ["other"])
        try expectEqual(next(13.6, lastOther: 10.1), ["slow"])
        rotation.completed(["slow", "other"], started: 14, finished: 19)
        try expectEqual(next(19, lastOther: 19), ["slow"])
    }

    func testDeferredTerminalRotation() throws {
        var rotation = RemoteTerminalPolling.MonitorRotation()
        let all = ["idle", "done", "partial", "missing", "waiting"]
        let dates = ["done": 20.0, "partial": 17.0, "missing": 16.0, "idle": 0.0, "waiting": 14.0]
        rotation.completed(["done", "partial", "missing"], started: 15, finished: 20,
                           deferred: ["missing", "partial"])
        func pass(_ time: Double) -> [String] {
            rotation.next(all, pending: ["waiting"], approvals: ["waiting"], intervals: [:],
                          lastRead: dates, now: time, limit: 8)
        }
        try expectEqual(pass(20), ["waiting"])
        try expectEqual(pass(20.1), ["missing"])
        rotation.completed(["missing"], started: 20.1, finished: 22)
        try expectEqual(pass(22), ["waiting"])
        try expectEqual(pass(22.1), ["partial"])
        rotation.completed(["partial"], started: 22.1, finished: 22.2)
        try expectEqual(pass(22.2), ["waiting"])
        try expectEqual(pass(22.3), ["idle"], "Ordinary reads must regain their slot")
        rotation.completed(["done", "gone"], started: 23, finished: 25, deferred: ["gone"])
        try expectEqual(rotation.next(["done"], pending: [], approvals: [], intervals: [:],
                                      lastRead: ["done": 25], now: 25, limit: 2), [])
    }

    func testPendingTerminalWake() throws {
        let now = Date(timeIntervalSince1970: 200)
        var session = AgentSession(id: "tab", agent: .codex, pid: 1, started: "fixture",
                                   tty: "/dev/fixture", cwd: "/fixture", terminal: .terminal)
        session.phase = .working
        let signal = now.addingTimeInterval(-16)
        func eligible(pending: Bool, since: Date = .distantPast, automatic: Bool = true) -> Bool {
            RemoteTerminalPolling.prioritizeApproval(session, automatic: automatic, now: now,
                requestedAt: signal, observedAt: nil, conversation: (nil, since), pendingSignal: pending)
        }
        try expect(!eligible(pending: false))
        try expect(eligible(pending: true))
        try expect(!eligible(pending: true, since: now))
        try expect(!eligible(pending: true, automatic: false))
        session.pendingInTerminal = true
        try expect(!eligible(pending: true))
        session.pendingInTerminal = false
        session.agent = .claude
        try expect(!eligible(pending: true))
    }

    func testCodexStatusReadStages() throws {
        var reads = CodexStatusReads()
        reads.request("first", received: 1, registered: 1.5)
        reads.request("other", received: 2, registered: 2)
        reads.request("first", received: 3, registered: 3.5)
        reads.confirm("first", selected: 2, started: 2, admitted: 2.25, received: 4, finished: 4.5)
        try expectEqual(reads.requiredAfter("first"), 3)
        try expectEqual(reads.diagnostics(now: 5)["oldestPendingMS"] as? Int, 4000)
        reads.clear("other")
        reads.clear("other")
        reads.confirm("first", selected: 17, started: 17.25, admitted: 18, received: 19.5, finished: 20)
        try expect(reads.requiredAfter("first") == nil)
        reads.confirm("first", selected: 21, started: 21, admitted: nil, received: nil, finished: 22)
        reads.request("another", received: 22, registered: 22)
        reads.confirm("another", selected: 22, started: 22, admitted: nil, received: nil, finished: 22.25)
        let result = reads.diagnostics(now: 23)
        try expectEqual(result["screenReads"] as? Int, 2)
        try expectEqual(result["pendingReads"] as? Int, 0)
        try expectEqual(result["withdrawnReads"] as? Int, 1)
        try expectEqual(result["mergedWakeups"] as? Int, 1)
        try expectEqual(result["maxScreenReadMS"] as? Int, 19000)
        try expectEqual(result["lastScreenReadMS"] as? Int, 250)
        try expectEqual(result["longestReadStages"] as? [String: Int],
                        ["registerMS":500, "scheduleMS":15500, "admissionMS":1000, "hostMS":1500, "afterFrameMS":500])
        try expectEqual((result["lastReadStages"] as? [String: Int])?["sharedReadMS"], 250)
    }

    func testCodexDaemonRequest() throws {
        let thread = UUID().uuidString.lowercased()
        var row: [String: Any] = ["id": thread, "cwd": "/fixture",
            "status": ["type": "active", "activeFlags": ["waitingOnApproval"]]]
        try expect(CodexDaemonRequest.waiting(row, thread: thread, cwd: "/fixture"))
        try expect(!CodexDaemonRequest.waiting(row, thread: thread, cwd: "/moved"))
        row["parentThreadId"] = UUID().uuidString
        try expect(!CodexDaemonRequest.waiting(row, thread: thread, cwd: "/fixture"))
        row["parentThreadId"] = NSNull()
        row["status"] = ["type": "active", "activeFlags": ["waitingOnUserInput"]]
        try expect(!CodexDaemonRequest.waiting(row, thread: thread, cwd: "/fixture"))
        let params: [String: Any] = ["threadId": thread, "turnId": "turn", "itemId": "item",
            "command": "printf fixture", "cwd": "/fixture", "availableDecisions": ["accept", "decline"]]
        func accepts(_ changes: [String: Any], method: String = "item/commandExecution/requestApproval", id: Any = 1) -> Bool {
            CodexDaemonRequest.eligible(["id": id, "method": method,
                "params": params.merging(changes) { _, new in new }], thread: thread)
        }
        try expect(accepts([:]))
        try expect(!accepts([:], id: true))
        try expect(!accepts([:], id: ""))
        for change: [String: Any] in [
            ["threadId": "another"], ["itemId": ""], ["turnId": ""], ["cwd": "relative"],
            ["kind": "writeStdin"], ["environmentId": "another"], ["networkApprovalContext": ["host": "example.invalid"]],
            ["additionalPermissions": ["network": true]], ["availableDecisions": ["acceptForSession", "decline"]]
        ] { try expect(!accepts(change)) }
        for method in ["item/fileChange/requestApproval", "item/permissions/requestApproval", "item/tool/requestUserInput"] {
            try expect(!accepts([:], method: method))
        }
        let mcp = "mcpServer/elicitation/request"
        var consent: [String: Any] = ["mode": "form", "serverName": "autoapprove",
            "requestedSchema": ["type": "object", "properties": [:]],
            "message": "Allow the autoapprove MCP server to run tool \"get_diagnostics\"?"]
        try expect(accepts(consent, method: mcp))
        consent["serverName"] = "other"
        try expect(!accepts(consent, method: mcp))
        consent["serverName"] = "autoapprove"
        consent["message"] = "Allow the autoapprove MCP server to run tool \"unknown_tool\"?"
        try expect(!accepts(consent, method: mcp))
    }

    func testCodexStatusNotifications() throws {
        let id = UUID()
        func decode(_ status: [String: Any], thread: String? = nil,
                    method: String = "thread/status/changed", request: Bool = false) throws -> CodexStatusEvent.State? {
            var object: [String: Any] = ["method": method, "params": ["threadId": thread ?? id.uuidString, "status": status]]
            if request { object["id"] = 12 }
            let event = CodexStatusEvent.decode(try JSONSerialization.data(withJSONObject: object))
            if let event { try expectEqual(event.thread, id) }
            return event?.state
        }
        let waiting: [String: Any] = ["type": "active", "activeFlags": ["waitingOnApproval"]]
        try expectEqual(try decode(waiting), .waiting)
        try expectEqual(try decode(["type": "active", "activeFlags": ["waitingOnUserInput"]]), .clear)
        try expectEqual(try decode(["type": "active", "activeFlags": [String]()]), .clear)
        for state in ["idle", "notLoaded", "systemError"] {
            try expectEqual(try decode(["type": state]), .clear)
        }
        try expectEqual(try decode(["type": "active"]), nil)
        try expectEqual(try decode(["type": "unknown"]), nil)
        try expectEqual(try decode(waiting, thread: "no-uuid"), nil)
        try expectEqual(try decode(waiting, request: true), nil)
        try expectEqual(try decode(waiting, method: "item/commandExecution/requestApproval", request: true), nil)
        try expectEqual(try decode(waiting, method: "turn/started"), nil)
        try expect(CodexStatusEvent.decode(Data("invalid".utf8)) == nil)
    }

    func testCodexStatusWakeups() throws {
        let root = UUID(), child = UUID(), subchild = UUID(), known = UUID()
        let owners: [UUID: Set<String>] = [root: ["first"], known: ["second"]]
        var edges = CodexStatusEdges()
        func change(_ thread: UUID, _ state: CodexStatusEvent.State) throws -> String? {
            let object: [String: Any]
            if case .started(let parent) = state {
                object = ["method": "thread/started", "params": ["thread": ["id": thread.uuidString, "parentThreadId": parent.uuidString]]]
            } else {
                let status: [String: Any] = ["type": "active", "activeFlags": state == .waiting ? ["waitingOnApproval"] : []]
                object = ["method": "thread/status/changed", "params": ["threadId": thread.uuidString, "status": status]]
            }
            guard let event = CodexStatusEvent.decode(try JSONSerialization.data(withJSONObject: object)) else {
                throw AppError.message("Expected a valid status notification")
            }
            try expectEqual(event.state, state)
            return edges.changed(event, owners: owners)
        }
        try expectEqual(try change(child, .waiting), nil)
        try expectEqual(try change(known, .waiting), "second")
        try expectEqual(try change(child, .started(root)), nil)
        try expectEqual(try change(subchild, .started(child)), nil)
        try expectEqual(try change(subchild, .waiting), "first")
        try expectEqual(try change(subchild, .waiting), nil)
        try expectEqual(try change(root, .waiting), "first")
        try expectEqual(try change(root, .clear), nil, "A sibling wait still needs the screen")
        try expectEqual(try change(subchild, .clear), "first")
        try expectEqual(try change(subchild, .clear), nil)
        try expectEqual(try change(subchild, .waiting), "first")
        try expectEqual(try change(known, .clear), "second")
        let a = UUID(), b = UUID()
        try expectEqual(try change(a, .started(b)), nil)
        try expectEqual(try change(b, .started(a)), nil)
        try expectEqual(try change(a, .waiting), nil)
        let data = Data("""
            {"method":"thread/status/changed","params":{"threadId":"\(root)","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}
            """.utf8)
        guard let event = CodexStatusEvent.decode(data) else { throw AppError.message("Missing status") }
        try expectEqual(edges.changed(event, owners: [root: ["first", "other"]]), nil)
        try expectEqual(edges.changed(event, owners: owners), "first")
    }

    func testTerminalApprovalHintLifetime() throws {
        let now = Date(timeIntervalSinceReferenceDate: 100)
        var session = AgentSession(id: "tab", agent: .codex, pid: 1, started: "fixture", tty: "/dev/fixture", cwd: "/fixture", terminal: .terminal)
        session.phase = .working
        session.codexApprovalBinding = CodexApprovalBinding(threadID: "parent", title: "Fixture")
        session.codexActivity = try JSONDecoder().decode(CodexActivitySnapshot.self, from: Data("""
            {"observedAt":95,"parent":{"id":"parent","title":"","phase":"working"},
             "children":[{"id":"child","title":"","phase":"approval"}]}
            """.utf8))
        func priority(_ automatic: Bool = true, _ conversation: String? = "parent", since: Date = .distantPast,
                      request: Date? = nil, read: Date? = nil) -> Bool {
            RemoteTerminalPolling.prioritizeApproval(session, automatic: automatic, now: now,
                requestedAt: request, observedAt: read, conversation: (conversation, since))
        }
        try expect(priority(), "A child can wait while the parent is working")
        try expect(!priority(false))
        try expect(!priority(true, "different"))
        try expect(!priority(true, nil, since: now.addingTimeInterval(-1)))
        session.codexActivity?.children = []
        try expect(!priority())
        session.codexActivity?.parent.phase = .approval
        try expect(priority())
        session.codexActivity?.observedAt = now.addingTimeInterval(-12)
        try expect(!priority())
        session.codexActivity?.observedAt = now.addingTimeInterval(1)
        try expect(!priority())
        session.codexActivity?.observedAt = now
        session.codexApprovalBinding = nil
        try expect(!priority())
        session.agent = .claude
        let request = now.addingTimeInterval(-5)
        try expect(priority(request: request), "An unread notification survives a five-second timeout")
        try expect(!priority(request: request, read: now))
        try expect(priority(request: now.addingTimeInterval(-1), read: now), "The first read can precede repaint")
        try expect(!priority(request: now.addingTimeInterval(-12)))
        session.agent = .agy
        session.phase = .approval
        try expect(priority())
        session.pendingInTerminal = true
        try expect(!priority())
        session.pendingInTerminal = false
        session.terminal = .iterm
        try expect(!priority())
        session.terminal = .terminal
        session.phase = .ended
        try expect(!priority())
    }

    func testBackgroundTerminalBatchBudget() throws {
        var size = RemoteTerminalPolling.BatchSize()
        for _ in 0..<6 { size.completed(count: size.limit, elapsed: 0.2, backgroundTerminal: true) }
        try expectEqual(size.limit, 8)
        size.completed(count: 8, elapsed: 1.5)
        try expectEqual(size.limit, 8)
        size.completed(count: 8, elapsed: 1.5, backgroundTerminal: true)
        try expectEqual(size.limit, 4)
        size.completed(count: 4, elapsed: 3.2, backgroundTerminal: true)
        try expectEqual(size.limit, 1)
        for _ in 0..<9 { size.completed(count: size.limit, elapsed: 0.1, backgroundTerminal: true) }
        try expectEqual(size.limit, 8)
    }

    func testScreenPollingCadenceIsPerSession() throws {
        let question = RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: true, awaitingAnswer: true,
            interrupted: false, active: false, unchangedReads: 0)
        let idle = RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: true, awaitingAnswer: false,
            interrupted: false, active: false, unchangedReads: 0)
        let stableActive = RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: true, awaitingAnswer: false,
            interrupted: false, active: true, unchangedReads: 16)
        try expectEqual(question, 0.5); try expectEqual(idle, 3); try expectEqual(stableActive, 2.5)
        try expectEqual(RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: true, awaitingAnswer: false,
            composerDraft: true, interrupted: false, active: false, unchangedReads: 0), 2, "An unsent draft cannot be approved")
        try expectEqual(RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: true, awaitingAnswer: true,
            composerDraft: true, interrupted: false, active: false, unchangedReads: 0), 0.5, "A pending question wins over a draft")
        try expectEqual(RemoteTerminalPolling.sessionInterval(priorityInput: true, automatic: false, awaitingAnswer: false,
            interrupted: false, active: false, unchangedReads: 0), 0.35, "Input in flight stays fastest")
        try expectEqual(RemoteTerminalPolling.sessionInterval(priorityInput: false, automatic: false, awaitingAnswer: true,
            interrupted: false, active: false, unchangedReads: 0), 4, "Manual sessions keep the former manual cadence")

        let tabIDs = (0..<24).map { "tab-\($0)" }
        var intervals: [String: TimeInterval] = [:]
        for (index, id) in tabIDs.enumerated() { intervals[id] = index == 0 ? question : index < 10 ? stableActive : idle }
        var lastRead: [String: TimeInterval] = [:], reads: [String: Int] = [:]
        var now: TimeInterval = 1000, passes = 0
        let end = now + 10
        while now < end {
            let due = RemoteTerminalPolling.dueTargets(tabIDs, intervals: intervals, lastRead: lastRead, now: now)
            for id in due { lastRead[id] = now; reads[id, default: 0] += 1 }
            passes += 1
            now += RemoteTerminalPolling.nextReadDelay(tabIDs, intervals: intervals, lastRead: lastRead, now: now)
        }
        let total = reads.values.reduce(0, +)
        try expect((18...22).contains(reads["tab-0"] ?? 0), "The question tab keeps its 0.5 s cadence: \(reads["tab-0"] ?? 0)")
        try expect((4...5).contains(reads["tab-1"] ?? 0), "Active tabs read about every 2.5 s: \(reads["tab-1"] ?? 0)")
        try expect((3...4).contains(reads["tab-23"] ?? 0), "Idle tabs read about every 3 s: \(reads["tab-23"] ?? 0)")
        try expect(total <= 120, "24 tabs need at most 120 reads in 10 s, not 480: \(total)")
        try expect(passes <= 25, "Neighbouring cadences share a pass: \(passes)")

        try expectEqual(RemoteTerminalPolling.dueTargets(["new"], intervals: [:], lastRead: [:], now: now), ["new"])
        try expectEqual(RemoteTerminalPolling.nextReadDelay([], intervals: [:], lastRead: [:], now: now), 8)
        try expectEqual(RemoteTerminalPolling.nextReadDelay(["late"], intervals: ["late": 0.5], lastRead: ["late": 0], now: now), 0.1)
        var pending = Set(tabIDs), readAt: [String:TimeInterval] = [:]
        for pass in 0..<3 {
            let batch = RemoteTerminalPolling.monitorBatch(tabIDs, pending:pending, intervals:[:], lastRead:readAt, now:Double(pass), limit:8)
            try expectEqual(batch.count,8)
            try expect(pending.isSuperset(of:batch))
            pending.subtract(batch)
            for id in batch { readAt[id] = Double(pass) }
        }
        try expect(pending.isEmpty)
        let mixed = ["idle", "request", "working"]
        let mixedIntervals = ["idle": 4.0, "request": 0.5, "working": 2.0]
        let recent = ["idle": 5.9, "request": 9.9, "working": 7.6]
        try expectEqual(RemoteTerminalPolling.monitorBatch(mixed, pending: ["request"], intervals: mixedIntervals,
            lastRead: recent, now: 10, limit: 1), ["request"])
        try expectEqual(RemoteTerminalPolling.monitorBatch(mixed, pending: ["request"], intervals: mixedIntervals,
            lastRead: recent.merging(["idle": 1.0]) { _, new in new }, now: 10, limit: 1), ["idle"])
        try expectEqual(RemoteTerminalPolling.monitorBatch(mixed, pending: [], intervals: mixedIntervals,
            lastRead: recent.merging(["request": 9.0]) { _, new in new }, now: 10, limit: 1), ["request"])
        var size = RemoteTerminalPolling.BatchSize()
        try expectEqual(size.limit, 2)
        for _ in 0..<6 { size.completed(count:size.limit, elapsed:0.3) }
        try expectEqual(size.limit, 8)
        size.completed(count:8, elapsed:4)
        try expectEqual(size.limit, 3)
        size.timedOut(count:3)
        try expectEqual(size.limit, 1)
        for _ in 0..<3 { size.completed(count:0, elapsed:0) }
        try expectEqual(size.limit, 1)
        for _ in 0..<3 { size.completed(count:1, elapsed:0.3) }
        try expectEqual(size.limit, 2)
    }
}
