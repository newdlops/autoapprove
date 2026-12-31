#if DEBUG
import Foundation
import os
@testable import AutoApproveCore

extension ApprovalTests {
    func testIsolatedConversationTransitions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("96731 1 ttys931 96731 96731 Wed Oct 28 22:00:00 2026 /fixture/codex")
        let record = records[0]
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { records },
            terminalInputAvailable: { false }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        let home = directory.appendingPathComponent("server").path
        let id = record.key, before = UUID(), next = UUID()
        var session = AgentSession(id: id, agent: .codex, pid: record.pid, started: record.started,
                                   tty: "/dev/" + record.tty, cwd: "/project", terminal: .terminal)
        session.automatic = true
        session.codexApprovalBinding = .init(threadID: before.uuidString.lowercased(), title: "Pinned")
        engine.records = records
        engine.sessions[id] = session
        let live = SessionGroupLiveSession(session: session, conversationID: before.uuidString, providerHome: home)
        var member = live.member
        member.runtimeID = id
        var target = SessionGroupClearTarget(member: member, live: live)
        target.verifiedAt = Date()
        target.phase = "failed"
        engine.groupClearOperations = [.init(id: UUID(), groupID: UUID(), callerMemberID: member.id, targets: [target])]
        try expect(engine.canRetainCodexConnection(live, home: home, id: before))
        target.phase = "issued"
        target.issuedAt = Date()
        session.cwd = "/moved"
        try expect(target.identifies(session))
        var replaced = session
        replaced.tty = "/dev/ttys932"
        try expectFalse(target.identifies(replaced))
        engine.sessions[id] = session
        engine.rememberCodexDirectories([live])
        target.phase = "completed"
        target.afterID = next.uuidString
        member.conversationID = next.uuidString
        engine.screenConnections[.terminal] = .init(enabled: true)
        guard let updated = engine.recordClearedConversation(target, member: member, at: Date()),
              let route = engine.statusTarget(updated.session) else { throw AppError.message("Missing passive observation") }
        try expectEqual(route.thread, next)
        try expectEqual(updated.session.codexApprovalBinding?.threadID, before.uuidString.lowercased())
        try expectNil(engine.daemonTarget(route))
        // A restart drops the in-memory status receipt. Verified directory
        // evidence can restore observation, but the pin remains authoritative.
        engine.groupStatusIdentities[id] = nil
        engine.groupConversationStarts[id] = nil
        try expectEqual(engine.statusTarget(updated.session)?.thread, next)
        try expectNil(engine.daemonTarget(route))
        engine.publish()
        try expect(engine.snapshot.sessions.first(where: { $0.id == id })?.codexApprovalConflict == true)
        // Restart during the next clear. Only B's retired record and the
        // much older A selection remain, with no in-memory transition.
        let confirmed = engine.codexDirectories
        engine.retireCodexDirectory(id)
        engine.groupStatusIdentities[id] = nil
        engine.groupConversationStarts[id] = nil
        engine.questionThreadBySession[id] = nil
        engine.invalidatedGroupConversationIDs[id] = nil
        var oldSelection = updated.session
        oldSelection.channel = .terminalScreen
        oldSelection.codexApprovalBinding?.discovered = nil
        engine.sessions[id] = oldSelection
        engine.publish()
        try expectNil(engine.codexHistorySession(oldSelection))
        try expectNil(engine.statusTarget(oldSelection))
        try expectNil(engine.daemonTarget(route))
        try expect(engine.snapshot.sessions.first?.automaticWaitingForConnection == true)
        engine.sessions[id]?.codexApprovalBinding = nil
        engine.publish()
        try expectFalse(engine.snapshot.sessions.first?.canApprove == true)
        engine.sessions[id] = oldSelection
        engine.saveCodexDirectories(confirmed)
        engine.sessions[id]?.codexApprovalBinding?.discovered = true
        engine.transitionCodexConversation(id, to: next, at: Date())
        try expectEqual(engine.sessions[id]?.codexApprovalBinding?.threadID, next.uuidString.lowercased())
        try expectNotNil(engine.daemonTarget(route))
        try engine.store.set("codexApprovalBinding:" + id, "")
        try expectNil(engine.daemonTarget(route))
    }

    func testCodexSwitchReconnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        96732 1 ttys932 96732 96733 Wed Oct 28 22:00:00 2026 /bin/zsh
        96733 96732 ttys932 96733 96733 Wed Oct 28 22:01:00 2026 /fixture/codex
        """)
        let home = directory.appendingPathComponent("server").path, tab = UUID()
        let previous = UUID().uuidString.lowercased(), next = UUID(), thread = next.uuidString.lowercased()
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { records },
            codexGroupReader: { _ in nil }, codexGroupEnvironment: { _ in ["CODEX_HOME": home, "TERM_SESSION_ID": tab.uuidString] },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        let record = records[1], id = record.key
        var session = AgentSession(id: id, agent: .codex, pid: record.pid, started: record.started,
                                   tty: "/dev/" + record.tty, cwd: "/launch", terminal: .terminal)
        session.terminalTitle = "Alpha | moved"
        session.channel = .terminalScreen
        session.phase = .idle
        session.codexApprovalBinding = .init(threadID: previous, title: "Previous")
        session.codexQuestionsError = "old thread"
        session.completionError = "old thread"
        let key = "codexApprovalBinding:" + id
        let saved = CodexSessionDirectory(tty: session.tty, terminal: .terminal, tab: tab, home: home, id: next, cwd: "/moved")
        engine.records = records
        engine.screenConnections[.terminal] = .init(enabled: true)
        engine.sessions[id] = session
        engine.saveCodexDirectories([id: saved])
        func reader(_ ids: [String]) {
            engine.codexDirectoryReader = {
                .init(connected: { pid, path in pid == record.pid && path == home }, read: { _, uuid in
                    ["id": uuid, "source": "cli", "cwd": "/moved", "name": "Alpha", "status": ["type": "idle"]]
                }, loaded: { _ in ids }, names: { _ in
                    var names = CodexGroupNamedConversation.Names()
                    names.full["Alpha"] = [next]
                    names.abbreviated["Alpha"] = [next]
                    return names
                })
            }
        }
        func checkHeld(_ reason: String) async throws {
            var refused = false
            do { try await engine.requestAutomatic(id, enabled: true) } catch { refused = true }
            try expect(refused, reason)
            try expectFalse(engine.sessions[id]?.automatic == true)
            try expectEqual(engine.sessions[id]?.codexApprovalBinding?.threadID, previous)
        }
        reader([thread])
        engine.publish()
        try expectFalse(engine.snapshot.sessions.first?.canEnableAutomatic == true)
        try await checkHeld("Explicit manual pin")
        session.codexApprovalBinding?.discovered = nil
        engine.sessions[id] = session
        let legacy = String(decoding: try JSONEncoder().encode(session.codexApprovalBinding), as: UTF8.self)
        try engine.store.set(key, legacy)
        engine.publish()
        try expect(engine.snapshot.sessions.first?.canEnableAutomatic == true)
        try expectFalse(engine.snapshot.sessions.first?.canApprove == true)
        try expectNil(engine.codexHistorySession(session))
        try engine.store.set(key, "")
        try await checkHeld("Explicit disconnect")
        try engine.store.set(key, legacy)
        reader([thread, previous])
        try await checkHeld("Both conversations are loaded")
        reader([thread])
        engine.saveCodexDirectories([id: .init(tty: session.tty, terminal: .terminal, tab: UUID(), home: home,
                                                 id: next, cwd: "/moved")])
        try await checkHeld("Wrong terminal tab")
        engine.saveCodexDirectories([id: saved])
        try expectEqual(engine.store.value(key), legacy)
        try await engine.requestAutomatic(id, enabled: true)
        guard let current = engine.sessions[id], let route = engine.statusTarget(current),
              let stored = engine.store.value(key) else { throw AppError.message("missing replacement") }
        try expect(current.automatic)
        try expectEqual(engine.store.value("automatic:" + id), "true")
        try expectEqual(try JSONDecoder().decode(CodexApprovalBinding.self, from: Data(stored.utf8)).threadID, thread)
        try expect(current.codexApprovalBinding?.discovered == true)
        try expectEqual(engine.daemonTarget(route)?.thread, thread)
        try expectEqual(engine.codexHistorySession(current)?.cwd, "/moved")
        try expectEqual(current.cwd, "/launch")
        try expectNil(current.codexQuestionsError)
        try expectNil(current.completionError)
        try engine.setAutomatic(id, enabled: false)
        try expectFalse(engine.sessions[id]?.automatic == true)
    }

    func testApprovalContinuityAndOwnership() throws {
        let first = UUID(), second = UUID()
        var edges = CodexStatusEdges()
        let ownership: [UUID: Set<String>] = [first: ["one"], second: ["one"]]
        try expectEqual(edges.changed(.init(thread: first, state: .waiting), owners: ownership), "one")
        try expectEqual(edges.changed(.init(thread: second, state: .waiting), owners: ownership), "one")
        try expectNil(edges.changed(.init(thread: first, state: .clear), owners: [:]))
        try expectEqual(edges.changed(.init(thread: second, state: .clear), owners: [second: ["two"]]), "one")
        try expectNil(edges.changed(.init(thread: second, state: .clear), owners: ownership))
        let approval = CodexServerApproval(id: 1, key: "request", threadID: first.uuidString,
            summary: "test", request: "test", risk: nil, result: [:], commandCheck: ("npm test", "/tmp", "/tmp", []))
        func dialog(_ command: String) throws -> ApprovalPrompt {
            let screen = """
            Would you like to run the following command?

              $ \(command)

            › 1. Yes, proceed (y)
              2. No, and tell Codex what to do differently (esc)

            Press enter to confirm or esc to cancel
            """
            guard let prompt = PromptDetector.detect(screen, agent: .codex) else { throw AppError.message("No test prompt") }
            return prompt
        }
        var history = CodexApprovalDaemonClient.AnswerHistory()
        history.record(approval, confirmed: true)
        try expect(history.holds(try dialog("npm test")))
        try expectFalse(history.holds(try dialog("pwd")))
        history.record(approval, confirmed: false)
        try expect(history.holds(try dialog("pwd")))
    }

    func testBackgroundIDWithoutTitle() throws {
        let session = AgentSession(id: "process:42:start", agent: .codex, pid: 42, started: "start",
                                   tty: "/dev/ttys042", cwd: "/fixture", terminal: .terminal)
        let home = "/fixture/home", id = UUID(), key = id.uuidString.lowercased()
        var loaded = [key]
        let reader = CodexSessionDirectoryReader(connected: { pid, _ in pid == 42 }, read: { _, value in
            ["id": value, "source": "cli", "cwd": "/moved", "status": ["type": "idle"]]
        }, loaded: { _ in loaded }, names: { _ in nil })
        func read(_ proof: UUID?) -> CodexSessionDirectory? {
            reader.resolve(session, home: home, tab: nil, observed: proof, saved: nil, resume: id)
        }
        try expectNil(read(nil))
        try expectEqual(read(id)?.cwd, "/moved")
        loaded = []
        try expectNil(read(id))

        let old = UUID(), tab = UUID(), other = UUID()
        var pinned = session
        pinned.terminalTitle = "Alpha | moved"
        pinned.codexApprovalBinding = .init(threadID: old.uuidString, title: "Previous")
        let source = CodexSessionDirectoryReader(connected: { _, _ in true }, read: { _, value in
            ["id": value, "source": "cli", "cwd": "/moved", "name": "Alpha", "status": ["type": "idle"]]
        }, loaded: { _ in loaded }, names: { _ in
            var names = CodexGroupNamedConversation.Names()
            names.full["Alpha"] = [id, other]
            names.abbreviated["Alpha"] = [id, other]
            return names
        })
        let saved = CodexSessionDirectory(tty: session.tty, terminal: .terminal, tab: tab, home: home, id: id, cwd: "/moved")
        func recover(_ actualTab: UUID?) -> UUID? {
            source.resolve(pinned, home: home, tab: actualTab, observed: nil, saved: saved, resume: nil)?.id
        }
        try expectNil(recover(tab))
        loaded = [key]
        try expectEqual(recover(tab), id)
        try expectNil(recover(nil))
        try expectNil(recover(UUID()))
        loaded = [key, other.uuidString]
        try expectNil(recover(tab))
        loaded = [key, old.uuidString]
        try expectNil(recover(tab))
        loaded = [key]
        pinned.terminalTitle = "Beta | moved"
        try expectNil(recover(tab))
        try expectEqual(pinned.codexApprovalBinding?.threadID, old.uuidString)
    }

    func testAuditClassificationAndSeek() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        let store = try AuditStore(path: paths.database)
        let date = Date()
        var expected: [String: AuditResult] = [:]
        for (name, result) in AuditResult.byOutcome.merging(["서버 응답 결과 미확인": .review], uniquingKeysWith: { a, _ in a }) {
            var event = AuditEvent(sessionID: "test", summary: "record", outcome: name, source: "test")
            event.date = date
            expected[event.id] = result
            try store.append(event)
        }
        for category in AuditResult.allCases {
            let matches = try store.history(search: "record", result: category)
            try expectEqual(Set(matches.events.map(\.id)), Set(expected.filter { $0.value == category }.keys))
        }
        try expectEqual(AuditResult.byOutcome["서버 승인 확인"], .delivered)
        var cursor: AuditCursor?
        var seen = Set<String>()
        while true {
            let page = try store.history(search: "record", offset: seen.count, limit: 2, before: cursor, countTotal: false)
            for row in page.events { try expect(seen.insert(row.id).inserted) }
            if page.totalIsExact { try expectEqual(page.total, expected.count); break }
            guard let last = page.last else { throw AppError.message("Missing page cursor") }
            cursor = last
        }
        try expectEqual(seen.count, expected.count)
    }

    func testRetiredProviderHooks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        96732 1 ttys933 96732 96732 Wed Oct 28 21:59:00 2026 claude
        96733 1 ttys934 96733 96733 Wed Oct 28 21:59:00 2026 agy
        """)
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { records }, terminalInputAvailable: { false }, isolateByDefault: true,
            singleProcessReader: { _ in records }, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.records = records
        for process in records {
            engine.sessions[process.key] = AgentSession(id: process.key, agent: process.agent!, pid: process.pid,
                started: process.started, tty: "/dev/" + process.tty, cwd: "/fixture", terminal: .terminal)
        }
        let claude = records[0], agy = records[1]
        let old = UUID().uuidString.lowercased(), next = UUID().uuidString.lowercased()
        func notify(_ id: String, _ event: String) throws {
            _ = try engine.handleClaudeHook([
                "autoapproveProtocol": 1, "requestID": UUID().uuidString,
                "autoapproveExpiresAt": Date().addingTimeInterval(300).timeIntervalSince1970,
                "agentPID": claude.pid, "agentStarted": claude.started, "tty": "/dev/" + claude.tty,
                "cwd": "/fixture", "hook_event_name": event, "session_id": id,
                "notification_type": "permission_prompt", "source": "clear"
            ])
        }
        func post(_ id: String, _ event: String) throws {
            let data = try JSONSerialization.data(withJSONObject: ["hookEventName": event, "conversationId": id, "fullyIdle": true])
            _ = engine.handleAgyHook(try JSONDecoder().decode(AgyHookRequest.self, from: data), from: agy)
        }
        for id in [old, next] { try notify(id, "SessionStart"); try post(id, "SessionStart") }
        try notify(old, "Notification")
        try expectFalse(engine.sessions[claude.key]?.pendingInTerminal == true)
        try notify(old, "SessionEnd")
        try expectEqual(engine.sessions[claude.key]?.providerID, next)
        try expectFalse(engine.sessions[claude.key]?.phase == .ended)
        try post(next, "PreInvocation")
        try post(old, "Stop")
        try expectEqual(engine.sessions[agy.key]?.providerID, next)
        try expectEqual(engine.sessions[agy.key]?.phase, .working)
        try post(old, "SessionStart")
        try expectEqual(engine.sessions[agy.key]?.providerID, old)
    }

    func testWakeSkipsOldFlight() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        96732 1 ttys933 96732 96732 Wed Oct 28 21:59:00 2026 codex
        96733 1 ttys934 96733 96733 Wed Oct 28 21:59:00 2026 codex
        """)
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { records },
                                       terminalInputAvailable: { false }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.records = records
        let sessions = records.map { AgentSession(id: $0.key, agent: .codex, pid: $0.pid, started: $0.started,
                                                  tty: "/dev/" + $0.tty, cwd: "/fixture", terminal: .terminal) }
        for session in sessions { engine.sessions[session.id] = session }
        engine.nativeWindowCaptures.removeAll()
        engine.screenConnections[.terminal] = .init(enabled: true)
        let first = sessions[0], gate = DispatchSemaphore(value: 0)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let adapter = ScreenHostAdapter(screens: { targets in
            if targets.contains(where: { $0.tty == first.tty }) {
                entered.withLock { $0 = true }
                _ = gate.wait(timeout: .now() + 10)
                throw AppError.message("Delayed terminal read")
            }
            return TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: "ok") })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        let old = Task { try await engine.observeTerminalText([first], host: .terminal, adapter: adapter, source: .group) }
        defer { gate.signal(); old.cancel() }
        for _ in 0..<200 where !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        try expect(entered.withLock { $0 })
        let result = try await engine.observeTerminalText(sessions, host: .terminal, adapter: adapter, source: .monitor,
                                                         requiredAfter: [first.id: ProcessInfo.processInfo.systemUptime])
        try expectEqual(result.deferred, [first.tty])
        try expectEqual(result.snapshot.screens.map(\.tty), [sessions[1].tty])
        try expectNotNil(engine.textObservationFlights[first.id])
        gate.signal()
        _ = try? await old.value
    }

    func testMetadataBudgetAndCancellation() async throws {
        let queue = SessionMetadataReads()
        let counter = OSAllocatedUnfairLock(initialState: (busy: 0, peak: 0, unwanted: 0))
        let gate = DispatchSemaphore(value: 0)
        let jobs = (0..<3).map { _ in Task {
            try await queue.mapAsync([1, 2, 3, 4], priority: .utility) { value in
                counter.withLock { state in state.busy += 1; state.peak = max(state.busy, state.peak) }
                defer { counter.withLock { $0.busy -= 1 } }
                try await Task.sleep(for: .milliseconds(30))
                return value
            }
        } }
        for job in jobs { try expectEqual(try await job.value, [1, 2, 3, 4]) }
        try expectEqual(counter.withLock { $0.peak }, SessionMetadataReads.limit)
        let busy = Task {
            try await queue.map([1, 2, 3, 4], priority: .utility) { value in
                counter.withLock { $0.busy += 1 }
                _ = gate.wait(timeout: .now() + 10)
                return value
            }
        }
        for _ in 0..<200 where counter.withLock({ $0.busy }) < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let queued = Task {
            try await queue.map([1, 2, 3, 4], priority: .utility) { value in
                counter.withLock { $0.unwanted += 1 }
                return value
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        queued.cancel()
        for _ in 0..<4 { gate.signal() }
        _ = try await busy.value
        do { _ = try await queued.value; throw AppError.message("Cancelled metadata executed") }
        catch is CancellationError {}
        try expectEqual(counter.withLock { $0.unwanted }, 0)
    }
}
#endif
