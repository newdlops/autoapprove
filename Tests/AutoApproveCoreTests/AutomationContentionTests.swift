import Foundation
import AppKit
import CSQLite
import os
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

extension ApprovalTests {
#if DEBUG
    func testTerminalDirectoryRouting() throws {
        typealias AE = NSAppleEventDescriptor
        let tty = "/dev/ttys111"
        var row = TerminalProfileTabSnapshot(tty: tty, windowID: 42, windowOrder: 0, tabOrder: 1)
        row.windowTitle = "Visible"
        var sibling = row
        sibling.tty = "/dev/ttys112"; sibling.tabOrder = 0; sibling.tabLabel = "Other"
        let directory = TerminalTabDirectory([row, sibling])
        try expectNil(directory.titles[tty])
        try expectEqual(directory.titles[sibling.tty], "Other")
        try expectEqual(TerminalTabDirectory([row]).titles[tty], "Visible")
        try expectNil(TerminalTabDirectory([row, row]).windows[tty])

        func code(_ name: String) -> OSType { name.utf8.reduce(0) { $0 << 8 | OSType($1) } }
        func property(_ subject: AE?, _ key: String) -> AE? {
            subject?.coerce(toDescriptorType: code("reco"))?.forKeyword(code(key))
        }
        var calls = 0
        func read(_ first: () throws -> AE) throws -> TerminalSnapshot {
            calls = 0
            return try withoutActuallyEscaping(first) { reply in
                var reader = TerminalAppleEventReader { subject, _ in
                    calls += 1
                    let tab = property(subject, "from"), window = property(tab, "from")
                    try expectEqual(property(subject, "seld")?.typeCodeValue, code("pcnt"))
                    try expectEqual(property(tab, "form")?.enumCodeValue, code("test"))
                    try expectEqual(property(property(tab, "seld"), "obj2")?.stringValue, tty)
                    if calls == 1 {
                        try expectEqual(property(window, "form")?.enumCodeValue, code("ID  "))
                        try expectEqual(property(window, "seld")?.int32Value, 42)
                        return try reply()
                    }
                    try expectEqual(property(window, "form")?.enumCodeValue, code("indx"))
                    return AE(string: "moved")
                }
                reader.windowHints = directory.windows
                return try reader.screens(ttys: [tty], includeTitles: false)
            }
        }
        try expectEqual(try read { AE(string: "hidden") }.screens.first?.contents, "hidden")
        try expectEqual(calls, 1)
        try expectEqual(try read { AE.list() }.screens.first?.contents, "moved")
        try expectEqual(calls, 2)
        try expectEqual(try read { throw NSError(domain: NSOSStatusErrorDomain, code: -1728) }.screens.first?.contents, "moved")
        for status in [-1743, -1712] {
            try expectThrows(try read { throw NSError(domain: NSOSStatusErrorDomain, code: status) })
            try expectEqual(calls, 1)
        }
        let ambiguous = AE.list()
        ambiguous.insert(AE(string: "one"), at: 1); ambiguous.insert(AE(string: "two"), at: 2)
        try expect(try read { ambiguous }.screens.isEmpty)
        try expectEqual(calls, 1)
    }

    @MainActor func testHiddenTabObservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = ProcessDiscovery.parse((0..<6).map { i in
            "\(95500+i) 1 ttys\(700+i) \(95500+i) \(95500+i) Wed Oct 28 22:01:00 2026 /fixture/codex"
        }.joined(separator: "\n"))
        let tabs = records.map { AgentSession(id: $0.key, agent: .codex, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/fixture", terminal: .terminal) }
        try expectEqual(tabs.count, 6)
        let entered = OSAllocatedUnfairLock(initialState: false), resume = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var adapter = ScreenHostAdapter(screens: { _ in throw AppError.message("Unexpected screen read") },
            approve: { _,_,_ in .missingTarget }, reveal: { _ in throw AppError.message("Unexpected tab selection") })
        adapter.terminalIsInBackground = { true }
        adapter.monitorDirectory = {
            entered.withLock { $0 = true }
            guard resume.wait(timeout: .now() + 8) == .success else { throw AutomationIPC.Failure.timeout }
            return TerminalTabDirectory(tabs.enumerated().map { i, session in
                var row = TerminalProfileTabSnapshot(tty: session.tty, windowID: UInt32(i+1), windowOrder: i, tabOrder: 0)
                row.tabLabel = "Updated"
                return row
            })
        }
        adapter.identityScreens = { targets in
            let n = calls.withLock { $0 += 1; return $0 }
            if n > 1 { throw AutomationIPC.Failure.timeout }
            var screens = targets.reversed().map { TerminalScreen(tty: $0.tty, contents: $0.tty) }
            screens.append(screens[0])
            return .init(screens: screens, failures: [.init(tty: tabs[0].tty, message: "missing")])
        }
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { records },
            screenAdapters: [.terminal: adapter], isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { resume.signal(); engine.stop() }
        engine.updateDiscovery(tabs, records: records)
        engine.screenConnections[.terminal] = .init(enabled: true)
        engine.requestTerminalDirectory(tabs)
        for _ in 0..<400 where !entered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expect(entered.withLock { $0 })
        let frames = await engine.conversationFrames(tabs)
        try expectEqual(frames.count, 4)
        for tab in tabs.dropFirst().dropLast() { try expectEqual(frames[tab.id]?.contents, tab.tty) }
        try expect(try await engine.profileTabNames(tabs).isEmpty)
        try expectEqual(calls.withLock { $0 }, 2)
        engine.sessions[tabs[0].id]?.terminalTitle = "Renamed"
        resume.signal()
        for _ in 0..<200 where engine.sessions[tabs[1].id]?.terminalTitle != "Updated" {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expectEqual(engine.sessions[tabs[0].id]?.terminalTitle, "Renamed")
        try expectEqual(engine.sessions[tabs[1].id]?.terminalTitle, "Updated")
    }

    @MainActor func testSharedMetadataReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = ProcessDiscovery.parse((0..<4).map { i in
            "\(96100+i) 1 ttys\(600+i) \(96100+i) \(96100+i) Wed Oct 28 22:01:00 2026 /fixture/codex"
        }.joined(separator: "\n"))
        try expectEqual(records.count, 4)
        let tabs = records.map { AgentSession(id: $0.key, agent: .codex, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/fixture", terminal: .terminal) }
        let calls = OSAllocatedUnfairLock(initialState: [Int32: Int]())
        let release = DispatchSemaphore(value: 0)
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { records },
            codexGroupReader: { process in
                let n = calls.withLock { state in
                    state[process.pid, default: 0] += 1
                    return state[process.pid]!
                }
                if process.pid == records[0].pid && n == 1 {
                    _ = release.wait(timeout: .now() + 15)
                }
                return nil
            }, codexGroupEnvironment: { _ in ["CODEX_HOME": root.path] },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { release.signal(); engine.stop() }
        let inputs = Array(zip(tabs, records))
        func waitForRead(_ index: Int) async throws {
            let pid = records[index].pid
            for _ in 0..<1000 {
                if calls.withLock({ $0[pid] != nil }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw AppError.message("Metadata reader did not start")
        }
        // Different sets and order, including a diagnostics-style environment.
        let first = Task { try await engine.collectGroupMetadata([inputs[0], inputs[1]], agySnapshot: [:], priority: .utility, shared: true) }
        try await waitForRead(0)
        let environment = Dictionary(uniqueKeysWithValues: records.map { ($0.pid, ["CODEX_HOME": root.path]) })
        let second = Task { try await engine.collectGroupMetadata([inputs[1], inputs[0], inputs[2]], agySnapshot: [:],
            priority: .userInitiated, environments: environment, shared: true) }
        try await waitForRead(2)
        first.cancel()
        let third = Task { try await engine.collectGroupMetadata([inputs[0], inputs[3]], agySnapshot: [:], priority: .utility, shared: true) }
        try await waitForRead(3)
        try expectEqual(calls.withLock { $0 }, Dictionary(uniqueKeysWithValues: records.map { ($0.pid, 1) }))
        // A new verification cannot inherit the passive read even on the same tab.
        let fresh = try await engine.collectGroupMetadata([inputs[0]], agySnapshot: [:], priority: .utility)
        try expectEqual(fresh.count, 1)
        try expectEqual(calls.withLock { $0[records[0].pid] }, 2)
        release.signal()
        do { _ = try await first.value; throw AppError.message("Cancelled waiter returned rows") }
        catch is CancellationError {}
        try expectEqual(try await second.value.map { $0.0.id }, [tabs[1].id, tabs[0].id, tabs[2].id])
        try expectEqual(try await third.value.map { $0.0.id }, [tabs[0].id, tabs[3].id])
        _ = try await engine.collectGroupMetadata([inputs[0]], agySnapshot: [:], priority: .utility, shared: true)
        try expectEqual(calls.withLock { $0[records[0].pid] }, 3, "Empty results must not survive the observation")
    }

    func testIndexedDeliveryQueries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let box = try SessionGroupMailbox(directory: root)
        let group = UUID(), sender = UUID(), target = UUID(), deadline = Date(timeIntervalSince1970: 12345.25)
        let messages = try (0..<5).map { i in
            try box.enqueue(groupID: group, senderID: sender, recipientID: target, kind: .message, text: "fixture \(i)")
        }
        for (i, state) in ["direct_submitted", "direct_unknown", "direct_attempting", "sender_absent", "direct_submitted"].enumerated() {
            try box.noteAttempt(messages[i].id, result: state, retryAt: deadline.addingTimeInterval([0,-1,1,0,0][i]))
        }
        try box.acknowledge([messages[4].id], groupID: group, recipientID: target)
        func plan(_ query: String, _ values: [String]) throws -> String {
            let statement = try box.statement("EXPLAIN QUERY PLAN " + query, values)
            defer { sqlite3_finalize(statement) }
            var result = ""
            while sqlite3_step(statement) == SQLITE_ROW {
                if let entry = sqlite3_column_text(statement, 3) { result += String(cString: entry) + "\n" }
            }
            return result
        }
        for analyzed in [false, true] {
            if analyzed { try box.update("ANALYZE", []) }
            let due = try plan(SessionGroupMailbox.overdueReceiptsQuery, [String(deadline.timeIntervalSince1970)])
            let absent = try plan(SessionGroupMailbox.absentSendersQuery, [])
            try expect(due.contains("message_receipt_due"), due)
            try expect(absent.contains("message_pending_age"), absent)
            try expectEqual(try box.overdueReceipts(at: deadline).map(\.id), [messages[0].id, messages[1].id])
            try expect(try box.hasAbsentSenders)
        }
        try box.acknowledge([messages[3].id], groupID: group, recipientID: target)
        try expect(!(try box.hasAbsentSenders))
    }

    @MainActor func testParallelDirectoryObservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.resolvingSymlinksInPath().path
        let records = ProcessDiscovery.parse((0..<12).map { i in
            "\(96500+i) 1 ttys\(600+i) \(96500+i) \(96500+i) Wed Oct 28 22:01:00 2026 /fixture/codex"
        }.joined(separator: "\n"))
        try expectEqual(records.count, 12)
        let labels = Dictionary(uniqueKeysWithValues: records.map { ("Test-\($0.pid)", UUID()) })
        let names = labels.mapValues { Set([$0]) }
        let rows = records.map { process -> (SessionGroupLiveSession, [String: String]?) in
            var session = AgentSession(id: process.key, agent: .codex, pid: process.pid, started: process.started,
                tty: "/dev/" + process.tty, cwd: "/project", terminal: .terminal)
            let label = "Test-\(process.pid)"
            session.terminalTitle = label + " | project"
            return (.init(session: session, conversationID: labels[label]?.uuidString.lowercased(), providerHome: home),
                    ["CODEX_HOME": home])
        }
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { records },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        let counts = OSAllocatedUnfairLock(initialState: (active: 0, high: 0, reads: 0, index: 0))
        engine.codexDirectoryReader = {
            .init(connected: { _, path in path == home }, read: { _, id in
                counts.withLock { state in
                    state.active += 1; state.reads += 1
                    state.high = max(state.high, state.active)
                }
                defer { counts.withLock { $0.active -= 1 } }
                Thread.sleep(forTimeInterval: 0.08)
                guard let name = labels.first(where: { $0.value == UUID(uuidString: id) })?.key else { return nil }
                return ["id": id, "source": "cli", "cwd": "/project", "name": name, "status": ["type": "idle"],
                        "model": "gpt-5", "reasoningEffort": "high", "serviceTier": "priority"]
            }, loaded: { _ in [] }, names: { _ in
                counts.withLock { $0.index += 1 }
                return .init(full: names, abbreviated: names)
            })
        }
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await engine.readCodexDirectories(rows, records: ProcessDiscovery.index(records), priority: .userInitiated)
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let state = counts.withLock { $0 }
        print("Same-home observation: \(state.reads) reads, peak \(state.high), \(state.index) index, \(elapsed) ms")
        try expectEqual(result.count, rows.count)
        try expectEqual(state.reads, rows.count)
        try expectEqual(state.index, 1)
        try expect((2...4).contains(state.high))
        for (var live, _) in rows {
            guard let observed = result[live.id] else { throw AppError.message("Lost a tab") }
            live.codexDirectory = observed.directory
            live.codexObservation = observed
            try expectEqual(TerminalProfileExecutionSettingsReader.read(live),
                .init(model: "gpt-5", reasoningEffort: "high", serviceTier: "priority"))
            live.conversationID = UUID().uuidString
            try expectNil(observed.profileSettings(for: live))
        }
    }
#endif

    func testBackgroundTerminalOwnerFollowsProcessLifetime() throws {
        let resolver = TerminalProcessLookup.AutomationOwner()
        let first = TerminalProcessIdentity(pid: 91, startedSeconds: 100, startedMicroseconds: 1)
        let reused = TerminalProcessIdentity(pid: 91, startedSeconds: 100, startedMicroseconds: 2)
        let other = TerminalProcessIdentity(pid: 92, startedSeconds: 101, startedMicroseconds: 1)
        var live = [first.pid: first], scans = 0, checks = 0
        let source = TerminalProcessLookup.Source(candidates: {
            scans += 1
            return Array(live.keys) + [0, 99]
        }, identity: { pid in
            if pid == first.pid { checks += 1 }
            return live[pid]
        })
        // No running-app registry or frontmost window is needed, even at cold start.
        for _ in 0..<24 { try expectEqual(try resolver.resolve(source: source), first) }
        try expectEqual(scans, 1)
        try expectEqual(checks, 24, "The cached PID is revalidated on every poll")
        live[first.pid] = reused
        try expectEqual(try resolver.resolve(source: source), reused)
        try expectEqual(scans, 2, "Reusing a PID requires fresh process discovery")
        live.removeAll()
        do {
            _ = try resolver.resolve(source: source)
            throw AppError.message("An exited Terminal must not remain connected")
        } catch TerminalProfileAccessError.terminalNotRunning {}
        live = [first.pid: first, other.pid: other]
        try expectThrows(try resolver.resolve(source: source))
        live.removeValue(forKey: first.pid)
        try expectEqual(try resolver.resolve(source: source), other)
        live.removeAll()
        let unavailable = TerminalProcessLookup.Source(candidates: { throw AutomationIPC.Failure.invalidated }, identity: { _ in nil })
        try expectThrows(try resolver.resolve(source: unavailable))
    }

    @MainActor func testTerminalRecoveryCountsOnlyRevalidatedTabs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = ProcessDiscovery.parse((0..<24).map { index in
            let pid = 95400 + index
            return "\(pid) 1 ttys\(800 + index) \(pid) \(pid) Wed Oct 28 22:01:00 2026 /fixture/claude"
        }.joined(separator: "\n"))
        let tabs = records.map { AgentSession(id: $0.key, agent: .claude, pid: $0.pid, started: $0.started,
            tty: "/dev/" + $0.tty, cwd: "/fixture", terminal: .terminal) }
        try expectEqual(tabs.count, 24)
        enum Mode { case available, denied, busy }
        let mode = OSAllocatedUnfairLock(initialState: Mode.available)
        let adapter = ScreenHostAdapter(screens: { targets in
            switch mode.withLock({ $0 }) {
            case .denied: throw TerminalAdapterError.permissionDenied
            case .busy: throw AutomationIPC.ReadNotStarted(.busy)
            case .available:
                return .init(screens: targets.map { .init(tty: $0.tty, contents: "Working\nesc to interrupt") })
            }
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        let engine = try ApprovalEngine(paths: .init(directory: root), claudeRegistryReader: { _ in [] },
            processReader: { records }, screenAdapters: [.terminal: adapter], isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.updateDiscovery(tabs, records: records, claudeRegistrations: [])
        await engine.connectTerminal()
        try expectEqual(engine.snapshot.sessions.filter { $0.channel == .terminalScreen }.count, 24)
        try engine.setAutomatic(tabs[0].id, enabled: true)
        mode.withLock { $0 = .denied }
        await engine.refresh(sessionIDs: [tabs[0].id])
        try expect(!engine.snapshot.health.terminalConnected)
        try expect(engine.snapshot.sessions.allSatisfy { $0.channel == .none })
        try expectEqual(engine.snapshot.sessions.filter(\.automaticWaitingForConnection).count, 1)
        // Reconnect admission is initially busy. Only the first eight tabs have
        // fresh observations when the first available refresh finishes.
        mode.withLock { $0 = .busy }
        await engine.connectTerminal()
        mode.withLock { $0 = .available }
        // Honor the connection's admission backoff before simulating the next poll.
        try await Task.sleep(for: .milliseconds(350))
        await engine.refresh(sessionIDs: Set(tabs.prefix(8).map(\.id)))
        try expectEqual(engine.snapshot.sessions.filter { $0.channel == .terminalScreen }.count, 8)
        try expectEqual(engine.snapshot.health.terminal, "연결됨 · 8개 세션 · 16개 탭 확인 필요")
        try expect(engine.snapshot.sessions.first { $0.id == tabs[0].id }?.automatic == true)
        await engine.refreshTerminal()
        try expectEqual(engine.snapshot.health.terminal, "연결됨 · 24개 세션")
        try expect(engine.snapshot.sessions.allSatisfy { $0.channel == .terminalScreen })
    }

    func testProfileSaveCompletesWhileTerminalIsOccupied() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let gate = AutomationIPC(), entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
        let occupied = Task.detached {
            try gate.runInput(host:"Terminal",budget:8) {
                entered.signal()
                return release.wait(timeout:.now()+7) == .success
            }
        }
        defer { release.signal() }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(1)) }
        let records = ProcessDiscovery.parse("""
        991111 1 ttys930 991111 991111 Wed Oct 28 12:00:00 2026 /fixture/codex
        991112 1 ttys931 991112 991112 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let thread = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        let transport = CodexReplyTransport(prepare:{_,_ in throw AppError.message("Unexpected input")},send:{_,_ in throw AppError.message("Unexpected input")},
            queueHome:{_ in .init(executable:"",home:root.path,threadID:"")})
        let queue = CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},
            conversations:{_,_ in [.init(id:other,title:"Other",name:"Other")]})
        let layoutBusy = OSAllocatedUnfairLock(initialState:0)
        let adapter = ScreenHostAdapter(screens:{_ in .init()},approve:{_,_,_ in .missingTarget},reveal:{_ in nil})
        let engine = try ApprovalEngine(paths:.init(directory:root),questionTransport:transport,processReader:{records},screenAdapters:[.terminal:adapter],codexQueue:queue,
            codexGroupReader:{ record in record.pid == records[0].pid ? .init(threadID:thread,database:root.appendingPathComponent("state_5.sqlite").path) : nil },
            profileExecutionSettingsReader:{ _ in .init(model:"model",reasoningEffort:"high") },isolateByDefault:true,terminalProfileLayoutReader:{ _ in
                do {
                    return try gate.run(host:"Terminal",readOnly:true,budget:1) { throw AppError.message("Unexpected layout read") }
                } catch AutomationIPC.Failure.busy {
                    layoutBusy.withLock { $0 += 1 }
                    throw AutomationIPC.Failure.busy
                }
            })
        defer { engine.stop() }
        let sessions = records.map { record in
            var session = AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:root.path,terminal:.terminal)
            session.terminalTitle="Other | "+root.lastPathComponent
            return session
        }
        engine.updateDiscovery(sessions,records:records)
        let withLayout = try await engine.terminalProfileSaveCandidates(readWindowLayout:true)
        try expectEqual(layoutBusy.withLock { $0 },1)
        try expectEqual(withLayout.count,2)
        try expectEqual(withLayout.first(where:{ $0.id == records[0].key })?.entry.conversationID,thread)
        try expect(withLayout.allSatisfy { $0.entry.terminalTab == nil && $0.captureIssue == nil })
        let candidates = try await engine.terminalProfileSaveCandidates(readWindowLayout:false)
        try expectEqual(layoutBusy.withLock { $0 },1)
        guard let unknown = candidates.first(where: { $0.id == records[1].key }) else { throw AppError.message("Missing unresolved session") }
        try expectEqual(unknown.conversations.map(\.id),[other])
        try expectEqual(unknown.entry.conversationID,"")
        let selected = try await engine.terminalProfileSaveCandidates(readWindowLayout:false,sessionIDs:[records[0].key])
        let store = TerminalProfileStore(directory:root.appendingPathComponent("profiles"))
        let saved = try store.save(.init(name:"Concurrent",entries:selected.map(\.entry)))
        let persisted = try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id)))
        try expectEqual(persisted.entries.map(\.conversationID),[thread])
        try expectEqual(persisted.entries.first?.executionSettings?.reasoningEffort,"high")
        try expectNil(persisted.entries.first?.terminalTab)
        try expectEqual(gate.snapshot().inFlight,1)
        release.signal()
        try expect(try await occupied.value)
    }

    @MainActor func testWindowRefreshPreservesHostInput() async throws {
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        defer { finish.signal() }
        let host = ScreenHost.terminal
        let pending = Task.detached {
            try AutomationIPC.shared.runInput(host: host.title, budget: 3) {
                started.signal()
                return finish.wait(timeout: .now() + 2) == .success
            }
        }
        let entered = await Task.detached { started.wait(timeout: .now() + 1) == .success }.value
        try expect(entered)
        let capture = TerminalWindowCapture(host: host, requestPermissions: {})
        capture.requestPermissions()
        capture.invalidate()
        finish.signal()
        try expect(try await pending.value)
    }

    func testInteractiveReadAndInputAdmissionRecover() async throws {
        let gate = AutomationIPC(cooldown:0.02)
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
        defer { release.signal() }
        let monitor = Task { try await gate.read(host:"Terminal") { entered.signal(); release.wait(); return 1 } }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(1)) }
        let validation = Task { try await gate.read(host:"Terminal",waitForSlot:true) { 2 } }
        do {
            _ = try gate.runInput(host:"Terminal",budget:1) { fatalError("Input ran while occupied") }
            throw AppError.message("Expected an admission refusal")
        } catch is AutomationIPC.InputNotStarted {}
        try await Task.sleep(for:.milliseconds(50))
        release.signal()
        try expectEqual(try await monitor.value,1)
        try expectEqual(try await validation.value,2)
        let sent = try gate.runInput(host:"Terminal",budget:1) {
            try gate.run(host:"Terminal",readOnly:false,budget:0.2) { 3 }
        }
        try expectEqual(sent,3)
        do {
            _ = try gate.runInput(host:"Terminal",budget:1) { throw AutomationIPC.Failure.busy }
            throw AppError.message("Expected transport failure")
        } catch AutomationIPC.Failure.busy {}
    }

    func testLayoutAndKeyboardTakeTurns() async throws {
        let gate = AutomationIPC()
        let entered = DispatchSemaphore(value:0), finish = DispatchSemaphore(value:0)
        defer { finish.signal() }
        let layout = Task.detached {
            try gate.run(host:"Terminal",readOnly:false,budget:3) {
                entered.signal()
                return finish.wait(timeout:.now()+2) == .success
            }
        }
        while entered.wait(timeout:.now()) != .success {try await Task.sleep(for:.milliseconds(1))}
        let keyboard = Task.detached {
            try gate.runInput(host:"Terminal",budget:1,admissionWait:2) {
                try gate.runInput(host:"Terminal",budget:1) { 42 }
            }
        }
        try expectEqual(try await gate.read(host:"iTerm2") { 7 },7)
        finish.signal()
        try expect(try await layout.value)
        try expectEqual(try await keyboard.value,42)
        // Build the actual live dispatch configuration and inject only the macOS side effects.
        let adapter = ScreenHostAdapter.live(.terminal)
        let records = ProcessDiscovery.parse("""
        7100 1 ?? 7100 0 Mon Oct 5 09:00:00 2026 /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
        7101 7100 ttys071 7101 7101 Mon Oct 5 09:00:01 2026 /fixture/codex
        """)
        let target = ScreenTarget(tty: "/dev/ttys071", jobPIDs: [7101], sourcePID: 7101, sourceStarted: records[1].started)
        let window = TerminalWindowMetadata(tty: target.tty, windowID: 42, ownerPID: 7100, ownerBundleID: "com.apple.Terminal",
                                            selected: true, minimized: false)
        let result = try await adapter.dispatchKeyboardInput(.terminal) {
            var environment = TerminalKeyboard.Environment.live
            environment.trusted = { true }; environment.postingAllowed = { true }; environment.frontmost = { true }
            environment.focused = { _ in true }; environment.ownerBundle = { _ in window.ownerBundleID }
            environment.metadata = { _ in window }; environment.processes = { records }
            environment.nativePreparation = { _, _, _, _, _ in .sent }
            environment.preparePasteboard = { _ in .init(isCurrent: { true }, restore: {}) }
            environment.pasteReady = { _, _, _ in
                try expectEqual(AutomationIPC.shared.snapshot().inFlight, 0, "Paste confirmation occupied the Terminal slot")
                return true
            }
            environment.postPair = { _, _, _ in
                try expectEqual(AutomationIPC.shared.snapshot().inFlight, 0, "Posting a CGEvent occupied the Terminal slot")
            }
            return try TerminalKeyboard.deliver(target: target, expected: "screen", agent: .codex,
                                               input: .init(kind: .submit, text: "owned fixture"), environment: environment)
        }
        try expectEqual(result, .sent)
        try expectEqual(try await gate.read(host:"Terminal") {
            do {
                _ = try gate.runInput(host:"Terminal",budget:1) { throw AppError.message("Unexpected keyboard dispatch") }
                return false
            } catch is AutomationIPC.InputNotStarted {return true}
        },true)
    }

    @MainActor func testMonitoringActivityFollowsEngineLifetime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root)
        try paths.prepare()
        let store = try AuditStore(path: paths.database)
        try store.set("terminalEnabled","true")
        try store.set("screenHost.iterm.enabled","true")
        let adapter = ScreenHostAdapter(screens:{ _ in .init() }, approve:{ _,_,_ in .missingTarget }, reveal:{ _ in nil })
        let engine = try ApprovalEngine(paths: paths, processReader: { [] }, screenAdapters:[.terminal:adapter,.iterm:adapter])
        defer { engine.stop() }
        try engine.start()
        // The managed-server watcher starts even with no visible windows, sessions or sleep hold.
        guard let activity = engine.sessionMonitoringActivity else { throw AppError.message("Missing engine activity") }
        var session = AgentSession(id:"process:fixture",agent:.codex,pid:42,started:"fixture",tty:"/dev/ttys621",cwd:root.path,terminal:.terminal)
        engine.updateDiscovery([session],records:[])
        engine.disconnectScreenHost(.terminal)
        session.terminal = .iterm
        engine.updateDiscovery([session],records:[])
        session.terminal = .tmux
        engine.updateDiscovery([session],records:[])
        try expect(engine.sessionMonitoringActivity === activity)
        engine.updateDiscovery([],records:[])
        try expect(engine.sessionMonitoringActivity === activity)

        let monitor = MonitoringActivity()
        defer { monitor.stop() }
        monitor.start()
        guard let engineToken = monitor.token else { throw AppError.message("Missing activity with zero sources") }
        try expectEqual(MonitoringActivity.options, [.userInitiatedAllowingIdleSystemSleep, .latencyCritical])
        let rootDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let packaging = try String(contentsOf: rootDirectory.appendingPathComponent("scripts/package-app.mjs"), encoding: .utf8)
        guard let start = packaging.range(of: "<?xml version="), let end = packaging.range(of: "</plist>", range: start.lowerBound..<packaging.endIndex) else {
            throw AppError.message("Missing application property list template")
        }
        let plist = Data(packaging[start.lowerBound..<end.upperBound].utf8)
        let properties = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        try expectEqual(properties?["NSAppNapDisabled"] as? Bool, true)
        for source in MonitoringActivity.Source.allCases {
            monitor.set(source, active: true)
            try expectEqual(monitor.diagnostics["sources"] as? [String], [source.rawValue])
            try expectEqual(monitor.diagnostics["assertionActive"] as? Bool, true)
            guard let token = monitor.token else { throw AppError.message("Missing activity for \(source)") }
            monitor.set(source, active: true)
            try expect(monitor.token === token)
            if source != .screen {
                monitor.set(.screen, active: true)
                monitor.set(.screen, active: false)
                try expect(monitor.token === token)
            }
            monitor.set(source, active: false)
            try expect(monitor.token === engineToken)
            try expectEqual(monitor.diagnostics["assertionActive"] as? Bool, true)
        }
#if DEBUG
        let signal = RemoteTerminalChangeSignal()
        engine.claudeHookSignals["wake-fixture"] = signal
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let before = signal.revision
            center.post(name: name, object: nil)
            try expectEqual(signal.revision, before + 1)
        }
#endif
        engine.stop()
        try expect(engine.sessionMonitoringActivity == nil)
    }

    func testColdKeyboardSampleOnInputWorker() async throws {
        let tty = "/dev/fixture"
        for (idle, flags, held): (TimeInterval, CGEventFlags, Bool) in [(4, [], false), (0.2, [], true), (4, .maskCommand, true)] {
            let sampler = KeyboardActivitySampler { .init(idle: idle, flags: flags, bundle: "com.apple.Terminal") }
            let keyboard = NativeKeyboardActivity(sampler: sampler, inputTargetTTY: { _ in tty })
            let result = await Task.detached { keyboard.hasPriority(terminal: .terminal, tty: tty) }.value
            try expectEqual(result, held)
            try expectNil(keyboard.holdCounts.snapshot["sampler_nil"])
        }
    }

#if DEBUG
    func testKeyboardTargetReadWaitsForMonitor() async throws {
        let gate = AutomationIPC()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let monitor = Task {
            try await gate.read(host: "Terminal", purpose: .monitor) {
                entered.signal()
                return release.wait(timeout: .now() + 2) == .success
            }
        }
        try expect(await Task.detached { entered.wait(timeout: .now() + 1) == .success }.value)
        let read = Task.detached { try TerminalAppleEvents.keyboardTargetTTY(gate: gate) { "/dev/fixture" } }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.4
        while gate.snapshot().waitingByHost?["Terminal"] != 1 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw AppError.message("Focus read did not wait for monitor") }
            try await Task.sleep(for: .milliseconds(2))
        }
        release.signal()
        try expect(try await monitor.value)
        try expectEqual(try await read.value, "/dev/fixture")
        let nested = try await gate.input(host: "Terminal", budget: 1) {
            try TerminalAppleEvents.keyboardTargetTTY(gate: gate) { "/dev/nested" }
        }
        try expectEqual(nested, "/dev/nested")
    }
#endif

    @MainActor func testMonitorRecoversVerifiedConnectionAfterTimeout() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
            func read(_ targets: [ScreenTarget]) throws -> TerminalSnapshot {
                let count = lock.withLock { calls += 1; return calls }
                if count == 2 || count == 3 { throw AutomationIPC.Failure.timeout }
                return TerminalSnapshot(screens:targets.map { TerminalScreen(tty:$0.tty, contents:"Working\nesc to interrupt") })
            }
        }
        let probe = Probe(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let adapter = ScreenHostAdapter(screens:{ try probe.read($0) }, approve:{ _,_,_ in .missingTarget }, reveal:{ _ in nil })
        let engine = try ApprovalEngine(paths:AppPaths(directory:root), screenAdapters:[.terminal:adapter], nativeKeyboardActivity:.inactive)
        defer { engine.stop() }
        let session = AgentSession(id:"fixture",agent:.codex,pid:42,started:"fixture",tty:"/dev/ttys621",cwd:root.path,terminal:.terminal)
        engine.updateDiscovery([session],records:[])
        await engine.connectScreenHost(.terminal)
        // A background scheduling gap puts the previous frame outside the freshness window.
        try await Task.sleep(for:.milliseconds(20100))
        await engine.refreshScreenHost(.terminal)
        try expect(engine.snapshot.health.terminalConnected && engine.snapshot.health.terminal.contains("재확인"))
        try expectEqual(engine.snapshot.sessions.first?.channel, .terminalScreen)
        try await Task.sleep(for:.milliseconds(1100))
        await engine.refreshScreenHost(.terminal)
        try expect(!engine.snapshot.health.terminalConnected)
        try expectEqual(engine.snapshot.sessions.first?.channel, ApprovalChannel.none)
        try await Task.sleep(for:.milliseconds(1100))
        await engine.refreshScreenHost(.terminal)
        try expect(engine.snapshot.health.terminalConnected && engine.snapshot.health.terminal.contains("연결됨"))
        try expectEqual(probe.lock.withLock { probe.calls },4)
    }

    func testBlockedAutomationIsolation() async throws {
        let host = "Terminal"
        let probe = DispatchSemaphore(value: 0)
        let recovery = AutomationIPC(cooldown: 2, healthProbe: { _ in probe.signal() })
        func timeout() throws -> Int { throw NSError(domain: NSOSStatusErrorDomain, code: -1712) }

        for _ in 0..<4 {
            try expectThrows(try recovery.run(host: host, readOnly: true, budget: 1, tripsBreaker: false, body: timeout))
        }
        try expectEqual(recovery.cooldownRemaining(host), 0)
        for _ in 0..<2 {
            try expectThrows(try recovery.run(host: host, readOnly: true, budget: 1, body: timeout))
            try expectEqual(recovery.cooldownRemaining(host), 0)
        }
        try expectEqual(try recovery.runInput(host: host, budget: 1) { 1 }, 1)
        try expectEqual(probe.wait(timeout: .now()), .timedOut)
        for count in 1...3 {
            try expectThrows(try recovery.run(host: host, readOnly: true, budget: 1, body: timeout))
            try expectEqual(recovery.cooldownRemaining(host) > 0, count == 3)
            if count < 3 {
                try expectEqual(try recovery.run(host: host, readOnly: true, budget: 1, tripsBreaker: false) { 1 }, 1)
            }
        }
        do {
            _ = try await recovery.read(host: host, purpose: .monitor) { 0 }
            throw AppError.message("Monitor started during recovery backoff")
        } catch let refusal as AutomationIPC.ReadNotStarted { try expectEqual(refusal.reason, .open) }
        try expectEqual(try await recovery.input(host: host, budget: 1) { 2 }, 2)
        try expectEqual(probe.wait(timeout: .now()), .success)
        try expectEqual(recovery.cooldownRemaining(host), 0)
        try expectEqual(try await recovery.read(host: host, purpose: .monitor) { 3 }, 3)
        try expectThrows(try recovery.runInput(host: host, budget: 1, body: timeout))
        do {
            _ = try await recovery.input(host: host, budget: 1) { 0 }
            throw AppError.message("Input started during the uncertain-write cooldown")
        } catch let refusal as AutomationIPC.InputNotStarted { try expectEqual(refusal.reason, .open) }
        try expectEqual(probe.wait(timeout: .now()), .timedOut)

        let gate = AutomationIPC(cooldown:0.04)
        let release = DispatchSemaphore(value:0), entered = DispatchSemaphore(value:0)
        defer { release.signal() }
        let slow = Task.detached {
            try gate.run(host:"Terminal",readOnly:true,budget:0.1) {
                entered.signal()
                release.wait()
                return 17
            }
        }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(2)) }
        try expectEqual(try gate.permission(host: "Terminal", key: "pid/1", cacheOnly: false) { 0 }, 0)
        let other = try await Task.detached { try gate.run(host:"iTerm2",readOnly:true,budget:0.2) { 42 } }.value
        try expectEqual(other,42)
        do { _ = try await slow.value; throw AppError.message("Late result accepted") } catch is AutomationIPC.Failure {}
        try expectEqual(try gate.permission(host: "Terminal", key: "pid/2", cacheOnly: false) { -1743 }, -1743)
        for _ in 0..<20 {
            try expectThrows(try gate.run(host:"Terminal",readOnly:true,budget:0.05) { 0 })
        }
        try expectEqual(gate.snapshot().inFlight,1)
        release.signal()
        while gate.snapshot().inFlight != 0 { try await Task.sleep(for:.milliseconds(5)) }
        try expectEqual(try gate.run(host:"Terminal",readOnly:false,budget:0.2) { 0 }, 0)
        let result = try await Task.detached { try gate.run(host:"Terminal",readOnly:true,budget:0.2) { 23 } }.value
        try expectEqual(result,23)
        try expectEqual(gate.snapshot().late,1)
    }
}

extension ApprovalTests {
    func testPermissionInvalidationDuringProbe() async throws {
        let gate = AutomationIPC()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let first = Task.detached { try gate.permission(host: "Terminal", key: "pid1/get", cacheOnly: false) {
            entered.signal(); release.wait(); return 0
        } }
        while entered.wait(timeout: .now()) != .success { try await Task.sleep(for: .milliseconds(2)) }
        let result = try gate.run(host: "Terminal", readOnly: true, budget: 1) { 42 }
        try expectEqual(result, 42, "A running TCC query never occupies the Terminal host slot")

        // A host denial while the old grant is still in flight invalidates
        // that result and wakes its caller, even before tccd replies.
        do {
            _ = try gate.run(host: "Terminal", readOnly: true, budget: 1) { () throws -> Int in
                throw NSError(domain: NSOSStatusErrorDomain, code: -1744)
            }
            throw AppError.message("Expected an AppleEvent permission error")
        } catch let error as NSError { try expectEqual(error.code, -1744) }
        do {
            _ = try await first.value
            throw AppError.message("A revoked TCC result reached its caller")
        } catch AutomationIPC.Failure.invalidated {}
        release.signal()
        try expectEqual(try gate.permission(host: "Terminal", key: "pid1/get", cacheOnly: false) { -1743 }, -1743)
        try expectEqual(try gate.permission(host: "Terminal", key: "pid1/get", cacheOnly: true) { 0 }, -1743)
        try expectEqual(try gate.permission(host: "Terminal", key: "pid2/get", cacheOnly: false) { 0 }, 0)
        let slow = Task.detached { try gate.permission(host: "Terminal", key: "slow", cacheOnly: false) {
            entered.signal(); release.wait(); return 0
        } }
        while entered.wait(timeout: .now()) != .success { try await Task.sleep(for: .milliseconds(2)) }
        do {
            _ = try await slow.value
            throw AppError.message("The permission caller exceeded its deadline")
        } catch AutomationIPC.Failure.timeout {}
        try expectEqual(gate.snapshot().inFlight, 0)
        release.signal()
        _ = try gate.permission(host: "Terminal", key: "barrier", cacheOnly: false) { 0 }
        try expectEqual(try gate.permission(host: "Terminal", key: "slow", cacheOnly: false) { -1743 }, -1743,
                        "An expired TCC probe must not cache a late grant")
    }

    func testPermissionAndCancelledFlights() async throws {
        let gate = AutomationIPC(cooldown:0.05)
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
        defer { release.signal() }
        let first = Task.detached { try gate.permission(host:"A",key:"process-1/get",cacheOnly:false) {
            entered.signal(); release.wait(); return 0
        } }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(2)) }
        for _ in 0..<20 {
            let joined = try gate.permission(host:"A",key:"process-1/get",cacheOnly:true) { fatalError("Duplicate permission IPC") }
            try expect(joined == nil)
        }
        release.signal()
        try expectEqual(try await first.value,0)
        try expectEqual(try gate.permission(host:"A",key:"process-1/get",cacheOnly:true) { fatalError("Missed TTL") },0)
        try expectEqual(try gate.permission(host:"A",key:"process-2/get",cacheOnly:false) { -1743 },-1743)
        gate.invalidate("A")
        let blocked = Task { try await gate.read(host:"A") { entered.signal(); release.wait(); return true } }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(2)) }
        blocked.cancel()
        do { _ = try await blocked.value; throw AppError.message("Cancelled read succeeded") } catch is CancellationError {}
        try expectEqual(gate.snapshot().inFlight,1)
        let other = Task { try await gate.read(host:"B") { entered.signal(); release.wait(); return true } }
        while entered.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(2)) }
        try expectEqual(try gate.run(host:"C",readOnly:true,budget:0.5) { 3 },3)
        release.signal(); release.signal()
        try expect(try await other.value)
    }

    func testIndependentAutomationHostsAndBudgets() async throws {
        let gate = AutomationIPC()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hosts = ["Terminal", "iTerm2", "Orca", "fixture-4", "fixture-5", "fixture-6"]
        defer { for _ in hosts { release.signal() } }
        let tasks = hosts.map { host in Task {
            try await gate.read(host: host, budget: 5) {
                entered.signal()
                return release.wait(timeout: .now() + 4) == .success
            }
        } }
        let allEntered = await Task.detached {
            let deadline = DispatchTime.now() + 2
            return hosts.allSatisfy { _ in entered.wait(timeout: deadline) == .success }
        }.value
        try expect(allEntered, "Each host must have an independent worker")
        try expectEqual(gate.snapshot().inFlight, 6)
        for host in ["Terminal", "fixture-7"] {
            do {
                _ = try gate.run(host: host, readOnly: true, budget: 1) { 0 }
                throw AppError.message("Admitted beyond the per-host or worker limit")
            } catch AutomationIPC.Failure.busy {}
        }
        for _ in hosts { release.signal() }
        for task in tasks { try expect(try await task.value) }
        let limits = try gate.run(host: "Terminal", readOnly: true, budget: 1) {
            let child = try gate.run(host: "Terminal", readOnly: true, budget: 0.2) {
                try gate.remainingBudget(upTo: 40)
            }
            return (child, try gate.remainingBudget(upTo: 25))
        }
        try expect(limits.0 > 0 && limits.0 <= 0.2)
        try expect(limits.1 > limits.0 && limits.1 <= 1)
    }

    func testAutomationWaiterPriorityAndCancellation() async throws {
        final class Order: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [String] = []
            func append(_ name: String) { lock.withLock { entries.append(name) } }
            var observed: [String] { lock.withLock { entries } }
        }
        let gate = AutomationIPC(), order = Order()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocker = Task { try await gate.read(host: "Terminal", budget: 4) {
            entered.signal()
            return release.wait(timeout: .now() + 3) == .success
        } }
        try expect(await Task.detached { entered.wait(timeout: .now() + 1) == .success }.value)
        func waitForDepth(_ expected: Int) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.6
            while (gate.snapshot().waitingByHost?["Terminal"] ?? 0) != expected {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw AppError.message("Did not observe \(expected) waiting requests")
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let requests: [(AutomationIPC.Purpose, String)] = [
            (.monitor, "monitor-1"), (.validation, "validation-1"), (.input, "input-1"),
            (.monitor, "monitor-2"), (.monitor, "signalled"), (.validation, "validation-2"),
            (.input, "input-2"), (.recovery, "recovery")
        ]
        var tasks: [Task<Void, Error>] = []
        for (purpose, name) in requests {
            tasks.append(Task {
                if purpose == .input {
                    try await gate.input(host: "Terminal", budget: 1) { order.append(name) }
                } else {
                    let responsive = name == "signalled"
                    try await gate.read(host: "Terminal", budget: 1, waitForSlot: purpose != .monitor || responsive,
                                        purpose: purpose, responsiveMonitor: responsive) { order.append(name) }
                }
            })
            try await waitForDepth(tasks.count)
        }
        let cancelled = Task { try await gate.read(host: "Terminal", budget: 1, waitForSlot: true) { order.append("cancelled") } }
        try await waitForDepth(tasks.count + 1)
        cancelled.cancel()
        do { try await cancelled.value; throw AppError.message("Cancelled admission succeeded") } catch is CancellationError {}
        try await waitForDepth(tasks.count)
        release.signal()
        try expect(try await blocker.value)
        for task in tasks { try await task.value }
        try expectEqual(order.observed, ["recovery", "input-1", "input-2", "validation-1", "signalled", "validation-2", "monitor-1", "monitor-2"])
        try await waitForDepth(0)
    }

    func testStaleKeyboardSampleRetainsPriority() async throws {
        final class Clock: @unchecked Sendable {
            let lock = NSLock()
            var time = 100.0
            func now() -> Double { lock.withLock { time } }
            func advance() { lock.withLock { time += 0.2 } }
        }
        let clock = Clock(), first = DispatchSemaphore(value:0), block = DispatchSemaphore(value:0)
        defer { block.signal() }
        let provider = KeyboardActivitySampler(clock:clock.now) {
            if first.wait(timeout:.now()) != .success { block.wait() }
            return .init(idle:8,flags:[],bundle:"com.apple.Terminal")
        }
        first.signal()
        try expect(provider.sample() == nil)
        for _ in 0..<30 {
            if provider.sample() != nil { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        try expect(provider.sample() != nil)
        clock.advance()
        try expect(provider.sample() == nil)
        let keyboard = NativeKeyboardActivity(sampler: provider, inputTargetTTY: { _ in nil })
        try expect(keyboard.hasPriority(terminal: .terminal, tty: "/dev/fixture"))
        try expectEqual(keyboard.holdCounts.snapshot, ["sampler_nil": 1])
        try await Task.sleep(for:.milliseconds(50))
        try expect(provider.sample() == nil)
        clock.lock.withLock { clock.time += 11 }
    }

    func testTargetHoldDiagnostics() async throws {
        let sampler = KeyboardActivitySampler {
            .init(idle: 0.1, flags: [], bundle: "com.apple.Terminal")
        }
        var keyboard = NativeKeyboardActivity(sampler: sampler) { _ in throw AutomationIPC.Failure.busy }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while sampler.sample() == nil && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(sampler.sample() != nil)
        let target = "/dev/fixture"
        try expect(keyboard.hasPriority(terminal: .terminal, tty: target))
        keyboard.inputTargetTTY = { _ in nil }
        try expect(keyboard.hasPriority(terminal: .terminal, tty: target))
        keyboard.inputTargetTTY = { _ in target }
        try expect(keyboard.hasPriority(terminal: .terminal, tty: target))
        try expectFalse(keyboard.hasPriority(terminal: .terminal, tty: "/dev/other"))
        try expectEqual(keyboard.holdCounts.snapshot, ["target_tty_busy": 1, "target_tty_unavailable": 1, "active_target": 1])
    }

    func testBackgroundTerminalPreservesAutomationWithoutKeyboardTiming() throws {
        let finder = KeyboardActivitySampler.Sample(idle: .nan, flags: [.maskCommand], bundle: "com.apple.finder")
        let hidden = KeyboardActivitySampler.Sample(idle: .infinity, flags: [], bundle: nil,
            backgroundBundles: [ScreenHost.terminal.bundleID, ScreenHost.iterm.bundleID])
        let uncertain = KeyboardActivitySampler.Sample(idle: .nan, flags: [], bundle: nil)
        for host in [ScreenHost.terminal, .iterm] {
            try expectFalse(NativeKeyboardActivity.hasPriority(sample: finder, terminal: host.kind))
            try expectFalse(NativeKeyboardActivity.hasPriority(sample: hidden, terminal: host.kind))
            try expect(NativeKeyboardActivity.hasPriority(sample: uncertain, terminal: host.kind))
            try expect(NativeKeyboardActivity.hasPriority(sample: .init(idle: .nan, flags: [], bundle: host.bundleID), terminal: host.kind))
        }
        func priority(_ front: pid_t?, _ apps: [(pid: pid_t, active: Bool, hidden: Bool)]) -> Bool {
            let sample = KeyboardActivitySampler.Sample.withoutBundle(frontPID: front) { id in
                id == ScreenHost.terminal.bundleID ? apps : []
            }
            return NativeKeyboardActivity.hasPriority(sample: sample, terminal: .terminal)
        }
        try expectFalse(priority(99, [(12, false, false), (13, false, false)]))
        try expect(priority(12, [(12, false, false)]))
        try expect(priority(99, [(12, false, true), (13, true, false)]))
        try expect(priority(nil, [(12, false, false)]))
        try expectFalse(priority(nil, [(12, false, true)]))
        try expect(priority(99, []))
    }
}

extension ApprovalTests {
    func testGatewayRecoveryProbeAndAsyncInput() async throws {
        let host = "Terminal"
        let gate = AutomationIPC(cooldown: 0.05, healthProbe: { _ in })
        let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        defer { finish.signal() }
        let monitoring = Task { try await gate.read(host: host, purpose: .monitor) {
            entered.signal()
            guard finish.wait(timeout: .now() + 4) == .success else { throw AppError.message("Monitor fixture did not finish") }
        } }
        while entered.wait(timeout: .now()) != .success { try await Task.sleep(for: .milliseconds(2)) }
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let writes = Task {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for i in 0..<16 { group.addTask { try await gate.input(host: host, budget: 1) { i } } }
                var results = Set<Int>()
                for try await value in group { results.insert(value) }
                return results
            }
        }
        try await Task.sleep(for: .milliseconds(70))
        try expectEqual(try await gate.read(host:"iTerm2") { 1 }, 1)
        try expect(ProcessInfo.processInfo.systemUptime - queuedAt < 1, "Queued writes must leave the cooperative executor available")
        try await Task.sleep(for: .seconds(2))
        finish.signal()
        try await monitoring.value
        try expectEqual(try await writes.value, Set(0..<16))
        let response = gate.snapshot().byHost[host]?["input"]
        try expectEqual(response?.admitted,16)
        try expectEqual(response?.rejected,0)
        try expect((response?.p95MS ?? 0) >= 1800)
        try expectThrows(try gate.runInput(host:host,budget:1) {
            try gate.run(host:host,readOnly:false,budget:0.01) { Thread.sleep(forTimeInterval:0.03) }
        })
        do {
            _ = try await gate.read(host:host) { true }
            throw AppError.message("Monitor unexpectedly passed an open circuit")
        } catch let refusal as AutomationIPC.ReadNotStarted { try expectEqual(refusal.reason,.open) }
        try await Task.sleep(for:.milliseconds(65))
        try expectEqual(try await gate.input(host:host,budget:1) { 42 },42)
        try expectEqual(gate.snapshot().byHost[host]?["recovery"]?.admitted,1)

        let unresponsive = AutomationIPC(cooldown:0.05,healthProbe:{ _ in throw AutomationIPC.Failure.timeout })
        try expectThrows(try unresponsive.runInput(host:host,budget:1) { throw NSError(domain:NSOSStatusErrorDomain,code:-1712) })
        try await Task.sleep(for:.milliseconds(65))
        do {
            _ = try await unresponsive.input(host:host,budget:1) { throw AppError.message("Input sent without a successful recovery read") }
            throw AppError.message("Failed recovery read accepted")
        } catch is AutomationIPC.InputNotStarted {}
        try expectEqual(unresponsive.snapshot().byHost[host]?["recovery"]?.timeouts,1)
        try expectEqual(unresponsive.snapshot().byHost[host]?["input"]?.rejected,1)
        try expectEqual(unresponsive.snapshot().byHost[host]?["input"]?.admitted,1)
        try expect(unresponsive.cooldownRemaining(host)>0)

        for expired in [false,true] {
            let cancelGate = AutomationIPC(cooldown: 3)
            let started = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
            defer { release.signal() }
            let read = Task { try await cancelGate.read(host:host,budget:expired ? 0.15 : 3,purpose:.monitor) {
                started.signal(); _ = release.wait(timeout:.now()+2)
            } }
            while started.wait(timeout:.now()) != .success { try await Task.sleep(for:.milliseconds(2)) }
            let queued = Task { try await cancelGate.input(host:host,budget:1) { throw AppError.message("A cancelled queued input started") } }
            try await Task.sleep(for:.milliseconds(25))
            queued.cancel()
            do { try await queued.value; throw AppError.message("A cancelled queued input returned") }
            catch let refusal as AutomationIPC.InputNotStarted { try expectEqual(refusal.reason,.invalidated) }
            read.cancel()
            do { try await read.value; throw AppError.message("A cancelled read returned") } catch is CancellationError {}
            try expectEqual(cancelGate.cooldownRemaining(host),0)
            if expired { try await Task.sleep(for:.milliseconds(175)) }
            release.signal()
            while cancelGate.snapshot().inFlight > 0 { try await Task.sleep(for:.milliseconds(2)) }
            if expired {
                try expectEqual(cancelGate.cooldownRemaining(host), 0)
                try expectEqual(cancelGate.snapshot().byHost[host]?["monitor"]?.timeouts,1)
            } else {
                try expectEqual(try await cancelGate.input(host:host,budget:1) { 1 },1)
            }
        }
    }
}

extension ApprovalTests {
    @MainActor func testUnsentMonitorKeepsScheduledApprovalAndDelayedMonitorKeepsViewer() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var writes = 0, admissions = 0
            var withheld: AutomationIPC.Failure?
            let raw = "Would you like to run the following command?\n\n  $ pwd\n\n› 1. Yes\n  2. No\n\nEnter to confirm or esc to cancel"
            func monitor(_ targets: [ScreenTarget]) throws -> TerminalSnapshot {
                let failure = lock.withLock { admissions += 1; return withheld }
                if let failure {
                    if failure == .open { throw AutomationIPC.ReadNotStarted(failure) }
                    throw failure
                }
                return frames(targets)
            }
            func frames(_ targets: [ScreenTarget]) -> TerminalSnapshot {
                .init(screens: targets.map { .init(tty: $0.tty, contents: raw) })
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = ProcessDiscovery.parse("997111 1 ttys833 997111 997111 Wed Oct 28 12:00:00 2026 codex")[0]
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
            tty: "/dev/" + record.tty, cwd: root.path, terminal: .terminal)
        session.channel = .terminalScreen
        let probe = Probe()
        var adapter = ScreenHostAdapter(screens: { probe.frames($0) }, approve: { _,_,_ in
            probe.lock.withLock { probe.writes += 1 }
            return .sent
        }, reveal: { _ in nil })
        adapter.monitorScreens = { targets, _ in try probe.monitor(targets) }
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { [record] },
            screenAdapters: [.terminal: adapter], nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.automaticConfirmationDelay = 0.4
        engine.updateDiscovery([session], records: [record])
        try engine.setAutomatic(session.id, enabled: true)
        await engine.connectScreenHost(.terminal)
        let requestID = engine.snapshot.sessions.first?.pendingRequestID
        probe.lock.withLock { probe.withheld = .open }
        await engine.refreshScreenHost(.terminal)
        try expect(engine.snapshot.health.terminalConnected)
        try expectEqual(engine.snapshot.sessions.first?.pendingRequestID, requestID)
        let deadline = Date().addingTimeInterval(5)
        while probe.lock.withLock({ probe.writes == 0 }), Date() < deadline { try await Task.sleep(for: .milliseconds(40)) }
        try expectEqual(probe.lock.withLock { probe.writes }, 1, "Refusing an unsent poll must leave the existing approval armed")
        engine.receiveHostScreen(sessionID: session.id, raw: probe.raw, host: .terminal)
        try expectEqual(engine.snapshot.sessions.first?.pendingRequestID, requestID, "Cohort restoration must retain the monitor's original request")
        let first = try await engine.remoteTerminal(sessionID: session.id, realtime: true, textOnly: true)
        try await Task.sleep(for: .milliseconds(280))
        probe.lock.withLock { probe.withheld = .timeout }
        await engine.refreshScreenHost(.terminal)
        try expect(engine.snapshot.health.terminal.contains("재확인"))
        let next = try await engine.remoteTerminal(sessionID: session.id, realtime: true, textOnly: true)
        try expectEqual(first.revision, next.revision, "A delayed monitor must preserve the independent viewer frame")
        try expectEqual(probe.lock.withLock { probe.writes }, 1, "The same prompt from a restored cohort cannot dispatch again")
    }

    func testTerminalMonitorTitleOwnershipAndExpiry() throws {
        let tty = "/dev/ttys721", a = ["/dev/ttys721": "21:first"], b = ["/dev/ttys721": "21:reused"]
        var titles = TerminalMonitorTitles()
        try expectEqual(titles.plan(ttys: [tty], sources: a, fresh: false, deferred: true, now: 1).read, [tty])
        titles.record(tty: tty, source: a[tty]!, value: "First", now: 2)
        let cached = titles.plan(ttys: [tty], sources: a, fresh: false, deferred: true, now: 3)
        try expectEqual(cached.cached[tty], "First")
        try expect(cached.read.isEmpty)
        let new = titles.plan(ttys: [tty], sources: b, fresh: false, deferred: true, now: 4)
        try expectEqual(new.read, [tty]); try expect(new.cached.isEmpty)
        titles.record(tty: tty, source: b[tty]!, value: nil, now: 5)
        try expect(titles.plan(ttys: [tty], sources: b, fresh: false, deferred: false, now: 6).cached.isEmpty)
        titles.record(tty: tty, source: b[tty]!, value: "Second", now: 7)
        let expired = titles.plan(ttys: [tty], sources: b, fresh: false, deferred: true, now: 308)
        try expect(expired.cached.isEmpty && expired.read.isEmpty)
        try expectEqual(titles.plan(ttys: [tty], sources: b, fresh: true, deferred: true, now: 308).read, [tty])
        let sibling = "/dev/ttys722"
        titles.record(tty: tty, source: b[tty]!, value: "Old title", now: 309)
        titles.record(tty: sibling, source: "22:other", value: "Other", now: 309)
        titles.invalidate(tty: tty)
        let renamed = titles.plan(ttys: [tty, sibling], sources: [tty: b[tty]!, sibling: "22:other"],
                                  fresh: false, deferred: true, now: 310)
        try expectEqual(renamed.read, [tty])
        try expectEqual(renamed.cached, [sibling: "Other"])
    }
}
