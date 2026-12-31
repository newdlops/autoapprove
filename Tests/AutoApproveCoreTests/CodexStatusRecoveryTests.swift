#if DEBUG
import Foundation
import TerminalInputSupport
@testable import AutoApproveCore

private final class StatusTabFixture: @unchecked Sendable {
    enum Race { case none, repaint, resumed, differentID, uncertain, navigationDenied, busyThenWorking, busyThenUncertain }
    let records = ProcessDiscovery.parse("""
    106011 1 fixture611 106011 106011 Wed Oct 28 12:00:00 2026 /fixture/claude
    106012 1 fixture612 106012 106012 Wed Oct 28 12:00:00 2026 /fixture/codex
    """)
    let ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static let idle = "Codex\n› \n ? for shortcuts"
    static let welcome = """
    >_ OpenAI Codex (v0.180.0)
    ~
    Tip: Use /help.
    ────────────────────────────────────
    › Ask Codex to do anything
    ────────────────────────────────────
    fixture-model default · ~
    ← for agents · ? for shortcuts
    """
    private var composer = idle
    static let working = "Codex\n• Working (3s • esc to interrupt)\n› \n ? for shortcuts"
    private let lock = NSLock()
    private var screen = idle
    private var race: Race = .none
    private var unavailableReads = 0
    private var trace = [String]()
    var writes: [String] { lock.withLock { trace } }
    var visible: String { lock.withLock { screen } }
    func modal(_ uuid: String) -> String {
        ">_ Session status    v0.180.0\nOverview   Configuration   Session\nThread name: Test\nSession: \(uuid)\n←/→ tabs · ↑/↓/j/k select · c copy all · u usage settings · esc close"
    }
    func overview(_ fields: String) -> String {
        ">_ Session status    v0.180.0\nOverview   Configuration   Session\n\(fields)\n←/→ tabs · ↑/↓/j/k select · c copy all · u usage settings · esc close"
    }
    func show(_ value: String, race: Race = .none, unavailableReads: Int = 0) {
        lock.withLock { screen = value; self.race = race; self.unavailableReads = unavailableReads; trace = [] }
    }
    private func read() throws -> String {
        try lock.withLock {
            if unavailableReads > 0, trace.last == "/status" {
                unavailableReads -= 1
                throw AutomationIPC.ReadNotStarted(.open)
            }
            return screen
        }
    }
    private func write(_ target: ScreenTarget, _ raw: String, _ input: RemoteTerminalInput, status: Bool) throws -> TerminalDelivery {
        try lock.withLock {
            guard target.tty == "/dev/" + records[1].tty, target.sourceIdentity?.pid == records[1].pid,
                  raw == screen else { throw AppError.message("Wrong tab or frame") }
            if !status, screen == Self.idle, input.text.contains("resume-fixture-message") {
                trace.append("queued message")
                screen = Self.working
                return .sent
            }
            if !status, input.text == "/status", screen == Self.idle || screen == Self.welcome {
                composer = screen
                trace.append(input.text)
                screen = race == .navigationDenied || composer == Self.welcome ? overview("Server: remote\nModel: fixture\nWeekly limit: 80%") : modal(ids[1])
                return .sent
            }
            if status, input.kind == .left, race == .navigationDenied {
                race = .none
                trace.append("left refused")
                throw RemoteHTTPError(409, "Navigation unavailable", diagnostics: ["delivery": "not_started"])
            }
            if status, input.kind == .left, CodexStatusIdentity.modalPage(screen) == .overview {
                trace.append("left")
                screen = modal(ids[1])
                return .sent
            }
            guard status, input.kind == .escape, input.text.isEmpty, CodexStatusIdentity.modalPage(screen) != nil else {
                trace.append("unexpected input")
                return .screenChanged
            }
            let action = race
            race = .none
            switch action {
            case .none:
                trace.append("escape")
                screen = composer
                return .sent
            case .repaint:
                screen = screen.replacingOccurrences(of: "Test", with: "Test updated")
            case .resumed: screen = Self.working
            case .differentID: screen = modal(UUID().uuidString)
            case .uncertain:
                trace.append("unknown")
                throw RemoteHTTPError(409, "No acknowledgement", diagnostics: ["delivery": "unknown"])
            case .busyThenWorking, .busyThenUncertain:
                trace.append("not started")
                if action == .busyThenWorking { screen = Self.working } else { race = .uncertain }
                throw AutomationIPC.InputNotStarted(.busy)
            case .navigationDenied:
                throw AppError.message("Skipped the new conversation's Overview")
            }
            trace.append("screenChanged")
            return .screenChanged
        }
    }

    @MainActor func setup(known: Bool, predecessor: String? = nil, tabID: UUID? = nil) async throws -> (ApprovalEngine, SessionGroup, AgentSession) {
        let title = predecessor.map { _ in "Previous | project" }
        let sessions = records.map { row in
            var item = AgentSession(id: row.key, agent: row.agent!, pid: row.pid, started: row.started,
                                    tty: "/dev/" + row.tty, cwd: "/project", terminal: .terminal)
            item.phase = .idle
            if item.agent == .codex { item.terminalTitle = title }
            return item
        }
        let processes: [ProcessRecord] = {
            guard tabID != nil else { return records }
            var rows = records
            rows[1].parent = 106013
            return rows + ProcessDiscovery.parse("106013 1 fixture612 106013 106012 Wed Oct 28 11:59:00 2026 /bin/zsh")
        }()
        let worker = records[1], formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let identity = TTYInputIdentity(pid: worker.pid, processGroup: worker.pid, uid: getuid(), effectiveUID: geteuid(),
            device: UInt32(worker.pid), startSeconds: UInt64(formatter.date(from: worker.started)!.timeIntervalSince1970), startMicroseconds: 1)
        var adapter = ScreenHostAdapter(screens: { [self] targets in
            .init(screens: try targets.map { .init(tty: $0.tty, contents: $0.tty == sessions[1].tty ? try read() : "Claude\n❯ \n ? for shortcuts") })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in throw AppError.message("Unexpected focus") },
           input: { _,_,_,_ in throw AppError.message("Unexpected native input") })
        adapter.canNavigateStatusModal = { _ in false }
        adapter.backgroundInput = { [self] target, raw, _, input in try write(target, raw, input, status: false) }
        adapter.backgroundStatusInput = { [self] target, raw, _, input in try write(target, raw, input, status: true) }
        adapter.profileTitles = { _ in title.map { [sessions[1].tty: $0] } ?? [:] }
        let transport = CodexReplyTransport(prepare: { _,_ in throw CancellationError() }, send: { _,_ in throw CancellationError() },
            queueHome: { _ in .init(executable: "", home: "/fixture/home", threadID: "") })
        let queue = CodexQueueTransport(list: { _ in [] }, delete: { _,_ in .init(removed: []) }, conversations: { _,_ in
            predecessor.map { [.init(id: $0, title: "Previous", name: "Previous")] } ?? []
        })
        let engine = try ApprovalEngine(paths: .init(directory: directory), questionTransport: transport, claudeRegistryReader: { [self] rows in
            rows.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: ids[0], status: "idle") }
        }, processReader: { processes }, screenAdapters: [.terminal: adapter], terminalInputAvailable: { false },
            terminalInputIdentity: { $0 == worker.pid ? identity : nil }, codexQueue: queue,
            codexGroupReader: { [self] row in
                if let predecessor, row.pid == worker.pid { return .init(threadID: predecessor, database: "/fixture/home/thread_history_1.sqlite") }
                guard known, row.pid == worker.pid else { return nil }
                return .init(threadID: ids[1], database: "/fixture/home/thread_history_1.sqlite")
            }, codexGroupEnvironment: { _ in
                var environment = ["CODEX_HOME": "/fixture/home"]
                environment["TERM_SESSION_ID"] = tabID?.uuidString
                return environment
            },
            isolateByDefault: true, nativeKeyboardActivity: .inactive, terminalProfileLayoutReader: { ttys in
                ttys.enumerated().map { index, tty in .init(tty: tty, windowID: 42, windowOrder: 0, tabOrder: index,
                    customTitle: tty == sessions[1].tty ? title : nil) }
            })
        engine.updateDiscovery(sessions, records: processes)
        await engine.connectScreenHost(.terminal)
        let members = sessions.enumerated().map { index, session in
            SessionGroupLiveSession(session: session, conversationID: ids[index], providerHome: index == 1 ? "/fixture/home" : nil).member
        }
        let group = SessionGroup(name: "Status", members: members, leaderMemberID: members[0].id)
        try SessionGroupStore(directory: directory).save([group])
        return (engine, group, sessions[1])
    }
}

extension ApprovalTests {
    @MainActor func testAutomaticTabConversationDelivery() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, original, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        let store = SessionGroupStore(directory: tab.directory)
        var group = original
        group.members[1].conversationID = UUID().uuidString.lowercased()
        try store.save([group], expected: [original])
        let mailbox = try engine.groupMailbox(), message = UUID()
        _ = try mailbox.enqueue(id: message, groupID: group.id, senderID: group.members[0].id,
                                recipientID: group.members[1].id, kind: .message, text: "resume-fixture-message")
        try mailbox.noteAttempt(message, result: "not_started", retryAt: .distantFuture)
        let gap = try await engine.sessionGroupSessions()
        engine.scheduleTabConversationRecovery(gap, groups: [group])
        await engine.tabConversationTask?.value
        let sent = try await waitForGroup(10) { (try? mailbox.message(message)?.lastResult) == "direct_submitted" }
        try expect(sent, "Unsent work was not resumed: \(try mailbox.message(message)?.lastError ?? "no error")")
        let updated = try store.load()
        try expectEqual(updated[0].members[1].conversationID, tab.ids[1])
        let live = try await engine.sessionGroupSessions()
        engine.scheduleTabConversationRecovery(live, groups: updated)
        try expectNil(engine.tabConversationTask)
        engine.wakeGroupMailbox(worker.id)
        try await Task.sleep(for: .milliseconds(200))
        try expectEqual(tab.writes, ["/status", "escape", "queued message"])
        try expectEqual(try mailbox.message(message)?.lastResult, "direct_submitted")
    }

    @MainActor func testCodexRecheckAfterInconclusiveClear() async throws {
        try await checkReviewedTab(changed: false)
        try await checkReviewedTab(changed: true)
    }

    @MainActor private func checkReviewedTab(changed: Bool) async throws {
        let tab = StatusTabFixture(), tabID = UUID(), home = "/fixture/home"
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, original, worker) = try await tab.setup(known: false, tabID: tabID)
        defer { engine.stop() }
        let runtime = worker.id, id = UUID(uuidString: tab.ids[1])!, legacyID = UUID().uuidString.lowercased()
        let bindingKey = "codexApprovalBinding:" + runtime
        var binding = CodexApprovalBinding(threadID: legacyID, title: "Legacy")
        binding.discovered = nil
        engine.sessions[runtime]?.channel = .terminalScreen
        engine.sessions[runtime]?.codexApprovalBinding = binding
        engine.sessions[runtime]?.automatic = true
        let legacy = String(decoding: try JSONEncoder().encode(binding), as: UTF8.self)
        try engine.store.set(bindingKey, legacy)
        try engine.store.set("automatic:" + runtime, "true")
        let prior = changed ? UUID() : id
        var saved = CodexSessionDirectory(tty: worker.tty, terminal: .terminal, tab: tabID, home: home, id: prior, cwd: worker.cwd)
        saved.retired = true
        engine.saveCodexDirectories([runtime: saved])
        func serve(_ ids: [String]) {
            engine.codexDirectoryReader = {
                .init(connected: { pid, path in pid == worker.pid && path == home },
                      read: { _, uuid in ["id": uuid, "source": "cli", "cwd": worker.cwd, "status": ["type": "idle"]] },
                      loaded: { _ in ids })
            }
        }
        serve([tab.ids[1]])
        let live = try await engine.readSessionGroupSessions(reconcile: false, useStatusCache: false)
        guard let row = live.first(where: { $0.id == runtime }), let leader = live.first(where: { $0.id != runtime }) else {
            throw AppError.message("Missing original tab")
        }
        try expectEqual(row.tabShell?.terminalSessionID, tabID)
        var group = original
        group.members[1].tabShell = row.tabShell
        group.members[1].conversationID = prior.uuidString.lowercased()
        try SessionGroupStore(directory: tab.directory).save([group], expected: [original])
        var target = SessionGroupClearTarget(member: group.members[1], live: row)
        target.phase = "needs_review"
        target.processVerifiedBefore = true
        target.issuedAt = Date().addingTimeInterval(-120)
        let waiting = SessionGroupClearTarget(member: group.members[0], live: leader)
        let job = SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: waiting.memberID,
                                             targets: [target, waiting])
        let retries = (1...2).map { offset -> SessionGroupClearOperation in
            var earlier = target
            earlier.issuedAt = target.issuedAt?.addingTimeInterval(-120 * Double(offset))
            return SessionGroupClearOperation(id: UUID(), groupID: group.id, callerMemberID: waiting.memberID, targets: [earlier])
        }
        try engine.saveGroupClears(retries + [job])
        engine.transitionCodexConversation(runtime, to: nil, at: target.issuedAt!)
        try expect(engine.groupClearActive(group.id))
        try expectFalse(engine.canRetainCodexConnection(row, home: home, id: prior))
        try expectNil(engine.statusTarget(engine.sessions[runtime]!))
        try expectNil(row.conversationID)
        engine.scheduleTabConversationRecovery(live, groups: [group])
        try expectNil(engine.tabConversationTask)
        try expect(tab.writes.isEmpty)

        func held(_ reason: String, writes: [String] = []) async throws {
            var failure: Error?
            do { try await engine.requestAutomatic(runtime, enabled: true) } catch { failure = error }
            try expectNotNil(failure, reason)
            try expectEqual(tab.writes, writes, reason + " " + (failure?.localizedDescription ?? ""))
            try expectEqual(engine.codexDirectories[runtime], saved)
            try expectEqual(engine.store.value(bindingKey), legacy)
            try expectNil(engine.statusTarget(engine.sessions[runtime]!))
            if !writes.isEmpty { try await engine.waitForGroupStatusInput(worker, backgroundOnly: true) }
        }
        tab.show("Codex\n› draft\n ? for shortcuts")
        try await held("Draft")
        tab.show(tab.modal(tab.ids[1]))
        try await held("User opened status")
        tab.show(StatusTabFixture.idle)
        engine.sessions[runtime]?.codexApprovalBinding?.discovered = false
        try await held("Manual pin")
        engine.sessions[runtime]?.codexApprovalBinding = binding
        var pending = job
        pending.targets[0].phase = "issued"
        try engine.saveGroupClears(retries + [pending])
        try await held("This tab is still clearing")
        try engine.saveGroupClears(retries + [job])
        serve([])
        try await held("Not loaded", writes: ["/status", "escape"])
        tab.show(StatusTabFixture.idle)
        serve([tab.ids[1], legacyID])
        try await held("Competing approval root", writes: ["/status", "escape"])
        tab.show(StatusTabFixture.idle)
        serve([tab.ids[1]])
        engine.invalidatedGroupConversationIDs[runtime] = [id]
        try await held("A separate manual reset", writes: ["/status", "escape"])
        engine.invalidatedGroupConversationIDs[runtime] = nil
        tab.show(StatusTabFixture.idle, unavailableReads: 2)
        let inFlight = Task { try await engine.requestAutomatic(runtime, enabled: true) }
        for _ in 0..<500 where tab.writes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try expectEqual(tab.writes, ["/status"])
        try engine.setAutomatic(runtime, enabled: false)
        if case .success = await inFlight.result { throw AppError.message("Stale enable won a race with disable") }
        try expectEqual(tab.writes, ["/status", "escape"])
        try expectEqual(engine.codexDirectories[runtime], saved)
        try expectEqual(engine.store.value("automatic:" + runtime), "false")
        try await engine.waitForGroupStatusInput(worker, backgroundOnly: true)
        tab.show(StatusTabFixture.idle)
        try await engine.requestAutomatic(runtime, enabled: true)
        try expectEqual(tab.writes, ["/status", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.idle)
        guard let active = engine.sessions[runtime], let route = engine.statusTarget(active) else {
            throw AppError.message("No live monitoring target")
        }
        try expectEqual(engine.daemonTarget(route)?.thread, tab.ids[1])
        try expectEqual(active.codexApprovalBinding?.threadID, tab.ids[1])
        try expect(active.automatic && active.codexApprovalBinding?.discovered == true)
        try expectFalse(engine.codexDirectories[runtime]?.retired == true)
        engine.groupClearOperations = nil
        let history = try engine.loadGroupClears()
        try expectEqual(history.count, 3)
        for (previous, stored) in zip(retries, history) {
            try expectEqual(stored.targets[0].excludesPreviousConversation, changed)
            try expectEqual(stored.targets[0].issuedAt, previous.targets[0].issuedAt)
            try expectEqual(stored.targets[0].phase, "needs_review")
        }
        let persisted = history[2]
        try expectEqual(persisted.targets[1], waiting)
        let reviewed = persisted.targets[0]
        try expect(reviewed.dispatched)
        try expectEqual(reviewed.excludesPreviousConversation, changed)
        try expectEqual(engine.canRetainCodexConnection(row, home: home, id: prior), !changed)
        try expectEqual(reviewed.phase, "needs_review")
        try expectNil(reviewed.afterID)
        try expectEqual(reviewed.issuedAt, target.issuedAt)
        try expect(engine.assignmentHold(groupID: group.id, member: group.members[1], task: nil) != nil)
        try expect(engine.canRetainCodexConnection(row, home: home, id: id))
        try expectEqual(try SessionGroupStore(directory: tab.directory).load(), [group])
        // Losing the in-memory status receipt must not lose the verified binding.
        guard let settings = engine.store.value(CodexSessionDirectory.key),
              let selection = engine.store.value(bindingKey) else { throw AppError.message("Missing saved tab") }
        engine.groupStatusIdentities[runtime] = nil
        engine.groupConversationStarts[runtime] = nil
        engine.codexDirectories = try JSONDecoder().decode([String: CodexSessionDirectory].self, from: Data(settings.utf8))
        engine.sessions[runtime]?.codexApprovalBinding = try JSONDecoder().decode(CodexApprovalBinding.self, from: Data(selection.utf8))
        guard let restored = engine.sessions[runtime], let restoredRoute = engine.statusTarget(restored) else {
            throw AppError.message("Lost the verified connection after a restart")
        }
        try expectEqual(engine.daemonTarget(restoredRoute)?.thread, tab.ids[1])
        var later = reviewed
        later.issuedAt = Date().addingTimeInterval(10)
        try expect(later.excludesPreviousConversation, "A previous confirmation must never release a later clear")
    }

    func testCodexSpacedModelStatus() throws {
        let line = "GPT-6.3 Astra high · ~/project · main · Ready · Context 62% left"
        try expectEqual(CodexComposerStatusLine(line)?.model, "gpt-6.3-astra")
        try expectEqual(CodexComposerStatusLine(line)?.effort, "high")
        try expectEqual(CodexComposerStatusLine(line)?.status, "Ready")
        let fast = line.replacingOccurrences(of: "Astra high", with: "Sol xhigh fast")
        try expectEqual(CodexComposerStatusLine(fast)?.speed, "priority")
        try expectEqual(CodexComposerStatusLine(fast)?.model, "gpt-6.3-sol")
        try expectNil(CodexComposerStatusLine(line.replacingOccurrences(of: "Astra", with: "unknown")))
        try expectNil(CodexComposerStatusLine(line.replacingOccurrences(of: "high", with: "running")))
        let screen = "› Ask Codex to do anything\n" + line + "\n← for agents · ? for shortcuts"
        try expectEqual(ActivityDetector.detect(screen, agent: .codex).phase, .idle)
        try expectEqual(ActivityDetector.detect(screen.replacingOccurrences(of: "Ready", with: "Working"), agent: .codex).phase, .working)
        try expectEqual(ActivityDetector.detect(screen.replacingOccurrences(of: "Ask Codex to do anything", with: "draft"), agent: .codex).phase, .input)
    }

    @MainActor func testAutomaticTabConversationRecovery() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, original, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        let store = SessionGroupStore(directory: tab.directory)
        let previous = UUID().uuidString.lowercased()
        var group = original
        group.members[1].conversationID = previous
        try store.save([group], expected: [original])
        engine.rememberCodexDirectories([SessionGroupLiveSession(session: worker, conversationID: previous, providerHome: "/fixture/home")])
        engine.retireCodexDirectory(worker.id)
        engine.mailboxIdentityRetryAfter[worker.id] = .distantFuture
        tab.show(StatusTabFixture.welcome)
        let gap = try await engine.sessionGroupSessions()
        try expectNil(SessionGroupMatching.match(group.members[1], in: gap))
        engine.scheduleTabConversationRecovery(gap, groups: [group])
        guard let job = engine.tabConversationTask else { throw AppError.message("Missing original-tab recovery") }
        engine.scheduleTabConversationRecovery(gap, groups: [group])
        await job.value
        try expectEqual(tab.writes, ["/status", "left", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.welcome)
        guard let updated = try store.load().first else { throw AppError.message("Missing saved group") }
        try expectEqual(updated.members[1].conversationID, tab.ids[1])
        try expectEqual(updated.members[1].runtimeID, worker.id)
        try expectEqual(updated.members.map(\.id), original.members.map(\.id))
        try expectEqual(updated.leaderMemberIDs, original.leaderMemberIDs)
        try expectEqual(engine.codexDirectories[worker.id]?.id, UUID(uuidString: tab.ids[1]))
        try expectEqual(engine.groupConversationStarts[worker.id]?.id, tab.ids[1])
        try expectNil(engine.mailboxIdentityRetryAfter[worker.id])
        let live = try await engine.sessionGroupSessions()
        try expectEqual(SessionGroupMatching.match(updated.members[1], in: live)?.id, worker.id)
        try expectNil(SessionGroupMatching.match(group.members[1], in: live))
        engine.scheduleTabConversationRecovery(live, groups: [updated])
        try expectNil(engine.tabConversationTask)
        try expectEqual(tab.writes, ["/status", "left", "escape"])
    }

    @MainActor func testAutomaticTabConversationLimits() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, original, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        let store = SessionGroupStore(directory: tab.directory)
        var group = original
        group.members[1].conversationID = UUID().uuidString.lowercased()
        var other = SessionGroupMember(agent: .codex, title: "other", cwd: worker.cwd, conversationID: tab.ids[1], providerHome: "/fixture/home")
        other.runtimeID = "another-process"
        group.members.append(other)
        try store.save([group], expected: [original])
        let live = try await engine.sessionGroupSessions()
        guard let row = live.first(where: { $0.id == worker.id }) else { throw AppError.message("Missing terminal") }
        var ambiguous = row
        ambiguous.providerIdentityAmbiguous = true
        engine.scheduleTabConversationRecovery([ambiguous], groups: [group])
        try expectNil(engine.tabConversationTask)
        for frame in [StatusTabFixture.working, "Codex\n› draft\n ? for shortcuts", tab.modal(tab.ids[1])] {
            tab.show(frame)
            _ = try? await engine.followTabConversation(row, groups: [group])
            try expectEqual(tab.writes, [])
            try expectEqual(tab.visible, frame)
        }
        tab.show(StatusTabFixture.idle)
        try await engine.followTabConversation(row, groups: [group])
        try expectEqual(tab.writes, ["/status", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.idle)
        try expectEqual(try store.load(), [group])
        try expectNil(engine.groupStatusIdentities[worker.id])
        try expectNil(engine.codexDirectories[worker.id])
    }

    @MainActor func testProfileBackgroundStatusLifecycle() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, _, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        tab.show(StatusTabFixture.welcome)
        let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout: false)
        guard let candidate = rows.first(where: { $0.id == worker.id && $0.pendingConversationLookup }) else {
            throw AppError.message("Expected an unresolved background profile tab")
        }
        let resolved = try await engine.resolveProfileConversation(candidate)
        try expectEqual(resolved.entry.conversationID, tab.ids[1])
        try expect(!resolved.pendingConversationLookup)
        try expectEqual(tab.writes, ["/status", "left", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.welcome)
        tab.show(StatusTabFixture.welcome, race: .navigationDenied)
        var failed = false
        do { _ = try await engine.resolveProfileConversation(candidate) } catch { failed = true }
        try expect(failed)
        try expectEqual(tab.writes, ["/status", "left refused", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.welcome)
        tab.show(tab.modal(tab.ids[1]))
        try expectEqual(try await engine.resolveProfileConversation(candidate).entry.conversationID, tab.ids[1])
        try expectEqual(tab.writes, [], "The user's status sheet must remain open")
        tab.show("Codex\n› unfinished draft\n ? for shortcuts")
        _ = try? await engine.resolveProfileConversation(candidate)
        try expectEqual(tab.writes, [], "Never append /status to user input")
    }

    @MainActor func testProfileCancellationRestoresWelcome() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, _, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        tab.show(StatusTabFixture.welcome)
        let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout: false)
        guard let candidate = rows.first(where: { $0.id == worker.id }) else { throw AppError.message("Missing tab") }
        let query = Task { try await engine.resolveProfileConversation(candidate) }
        for _ in 0..<500 where !tab.writes.contains("left") { try await Task.sleep(for: .milliseconds(10)) }
        query.cancel()
        do {
            _ = try await query.value
            throw AppError.message("Cancelled profile published a result")
        } catch is CancellationError {}
        try expectEqual(tab.writes, ["/status", "left", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.welcome)
    }

    @MainActor func testProfileClearRetiredTitle() async throws {
        try expect(CodexStatusIdentity.isWelcomeReset(StatusTabFixture.welcome))
        try expect(!CodexStatusIdentity.isWelcomeReset(StatusTabFixture.welcome.replacingOccurrences(of: "\n~\n", with: "\n~ archived answer\n")))
        let tab = StatusTabFixture(), old = UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, _, worker) = try await tab.setup(known: false, predecessor: old)
        defer { engine.stop() }
        let live = try await engine.sessionGroupSessions()
        try expectEqual(live.first { $0.id == worker.id }?.conversationID, old)
        engine.receiveScreen(sessionID: worker.id, raw: StatusTabFixture.idle, generation: "chat")
        tab.show(StatusTabFixture.welcome)
        engine.receiveScreen(sessionID: worker.id, raw: tab.visible, generation: "reset")
        for layout in [false, true] {
            let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout: layout)
            guard let row = rows.first(where: { $0.id == worker.id }), row.pendingConversationLookup,
                  row.entry.conversationID.isEmpty, row.captureIssue == nil else {
                throw AppError.message("A retired title prevented a fresh profile lookup (layout \(layout))")
            }
            if !layout { continue }
            try expectEqual(tab.writes, [], "Listing a draft must not send commands")
            let resolved = try await engine.resolveProfileConversation(row)
            try expectEqual(tab.writes, ["/status", "left", "escape"])
            try expectEqual(tab.visible, StatusTabFixture.welcome)
            try expectEqual(resolved.entry.conversationID, tab.ids[1])
            try expectEqual(resolved.entry.terminalTab, row.entry.terminalTab)
            let store = TerminalProfileStore(directory: tab.directory.appendingPathComponent("saved"))
            let saved = try store.save(TerminalSessionProfile(name: "Clear", entries: [resolved.entry]).validatedForSaving(newCLIIDs: []))
            let loaded = try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id)))
            try expectEqual(loaded.entries.first?.conversationID, tab.ids[1])
            // The screen monitor can deliver the query frames after the
            // explicit lookup has already verified the return to the composer.
            for frame in [tab.overview("Server: remote\nModel: fixture"), tab.modal(tab.ids[1]), tab.visible] {
                engine.receiveScreen(sessionID: worker.id, raw: frame, generation: "reset")
            }
            let fresh = try await engine.terminalProfileSaveCandidates(readWindowLayout: true, sessionIDs: [worker.id])
            try expectEqual(fresh.first?.entry.conversationID, tab.ids[1])
            try expectEqual(tab.writes.count, 3)
            engine.receiveScreen(sessionID: worker.id, raw: StatusTabFixture.working, generation: "reset")
            engine.receiveScreen(sessionID: worker.id, raw: tab.visible, generation: "reset")
            let next = try await engine.terminalProfileSaveCandidates(readWindowLayout: false)
            try expect(next.first { $0.id == worker.id }?.pendingConversationLookup == true, "A later clear must retire the verified ID")
        }
    }

    @MainActor func testClearStatusRestorationAfterRefusedInput() async throws {
        // Reproduce a several-minute Apple Event outage without blocking the test on a real Mac.
        try expectNil(ApprovalEngine.groupFrameReadDelay(retry: 4, elapsed: 3, restoringStatus: false, cooldown: 12))
        try expectEqual(ApprovalEngine.groupFrameReadDelay(retry: 2, elapsed: 1, restoringStatus: true, cooldown: 12), 12)
        try expectEqual(ApprovalEngine.groupFrameReadDelay(retry: 30, elapsed: 320, restoringStatus: true, cooldown: 0), 12.8)
        try expectEqual(ApprovalEngine.groupFrameReadDelay(retry: 54, elapsed: 599, restoringStatus: true, cooldown: 15), 1)
        try expectNil(ApprovalEngine.groupFrameReadDelay(retry: 55, elapsed: 600, restoringStatus: true, cooldown: 0))
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, _, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        tab.show(StatusTabFixture.idle, unavailableReads: 5)
        try expectEqual(try await engine.statusConversationID(worker, backgroundOnly: true, forGroupClear: true), tab.ids[1])
        try expectEqual(tab.writes, ["/status", "escape"], "A long outage must not restart the query")
        try expectEqual(tab.visible, StatusTabFixture.idle)
        for fields in ["Server: remote\nModel: fixture", "Model: fixture\nWeekly limit: 80%", "Model: fixture\n5h limit: 40%"] {
            try expectEqual(CodexStatusIdentity.modalPage(tab.overview(fields)), .overview)
        }
        try expectEqual(CodexStatusIdentity.modalPage(tab.overview("Model: fixture")), .other)
        for race in [StatusTabFixture.Race.navigationDenied, .busyThenWorking, .busyThenUncertain] {
            tab.show(StatusTabFixture.idle, race: race)
            var rejected = false
            do { _ = try await engine.statusConversationID(worker, backgroundOnly: true, forGroupClear: true) }
            catch { rejected = true }
            try expect(rejected, "A partial query must not supply an ID")
            switch race {
            case .navigationDenied:
                try expectEqual(tab.writes, ["/status", "left refused", "escape"])
                try expectEqual(tab.visible, StatusTabFixture.idle)
            case .busyThenWorking:
                try expectEqual(tab.writes, ["/status", "not started"])
                try expectEqual(tab.visible, StatusTabFixture.working)
            default:
                try expectEqual(tab.writes, ["/status", "not started", "unknown"])
            }
        }
        let existing = tab.overview("Server: remote\nModel: fixture\nWeekly limit: 80%")
        tab.show(existing)
        _ = try? await engine.statusConversationID(worker, backgroundOnly: true, forGroupClear: true)
        try expectEqual(tab.writes, [], "Do not take ownership of a status window opened before the clear")
        try expectEqual(tab.visible, existing)
    }

    @MainActor func testMailboxDoesNotOpenStatus() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, group, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        let notice = SessionGroupMessage(sequence: 1, id: UUID(), groupID: group.id, senderID: group.members[0].id,
            recipientID: group.members[1].id, kind: .message, text: "review", createdAt: Date(), acknowledgedAt: nil,
            attempts: 0, nextAttemptAt: Date(), lastResult: nil, lastError: nil, sourceKey: nil)
        let observed = try await engine.sessionGroupSessions()
        try expectNil(observed.first { $0.id == worker.id }?.conversationID)
        do {
            try await engine.sendGroupMailboxNotice(notice, observed: observed, manualQuestion: false)
            throw AppError.message("Unverified recipient accepted")
        } catch let error as RemoteHTTPError {
            try expectEqual(error.diagnostics?["delivery"], "not_started")
            try expect(error.message.contains("대화 ID가 확인되면"), error.message)
        }
        try expectEqual(tab.writes, [])
        try expectEqual(tab.visible, StatusTabFixture.idle)
    }

    @MainActor func testStatusRepaintDuringDismissal() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, _, worker) = try await tab.setup(known: false)
        defer { engine.stop() }
        tab.show(StatusTabFixture.idle, race: .repaint)
        try expectEqual(try await engine.statusConversationID(worker, backgroundOnly: true), tab.ids[1])
        try expectEqual(tab.writes, ["/status", "screenChanged", "escape"])
        try expectEqual(tab.visible, StatusTabFixture.idle)
        for race in [StatusTabFixture.Race.resumed, .differentID, .uncertain] {
            tab.show(StatusTabFixture.idle, race: race)
            var rejected = false
            do { _ = try await engine.statusConversationID(worker, backgroundOnly: true) } catch { rejected = true }
            try expect(rejected)
            try expectEqual(tab.writes, ["/status", race == .uncertain ? "unknown" : "screenChanged"])
        }
        tab.show(tab.modal(tab.ids[1]))
        try expectEqual(try await engine.statusConversationID(worker, backgroundOnly: true), tab.ids[1])
        try expectEqual(tab.writes, [], "A pre-existing modal belongs to the user")
    }

    @MainActor func testLeaderDismissesOnlyVisibleStatus() async throws {
        let tab = StatusTabFixture()
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let (engine, group, _) = try await tab.setup(known: true)
        defer { engine.stop() }
        var args: JSONObject = ["tool": "interrupt_group_member", "sessionID": tab.records[0].key, "owner": UUID().uuidString,
            "memberID": group.members[1].id.uuidString, "groupID": group.id.uuidString, "requestID": UUID().uuidString,
            "expectedConversationID": tab.ids[1], "dismissStatusOnly": true]
        for screen in [StatusTabFixture.idle, StatusTabFixture.working, tab.modal(UUID().uuidString),
                       tab.modal(tab.ids[1]) + "\n" + StatusTabFixture.working] {
            tab.show(screen)
            do { _ = try await engine.mcpAction(args); throw AppError.message("Unrelated screen accepted") }
            catch let error as RemoteHTTPError { try expectEqual(error.status, 409, error.message) }
            try expectEqual(tab.writes, [])
        }
        tab.show(tab.modal(tab.ids[1]))
        let result = try await engine.mcpAction(args)
        try expectEqual(result["stage"] as? String, "statusCloseRequested")
        try expectEqual(try await engine.mcpAction(args)["alreadyRequested"] as? Bool, true)
        args["dismissStatusOnly"] = false
        do { _ = try await engine.mcpAction(args); throw AppError.message("Request ID reused for a different action") }
        catch let error as RemoteHTTPError { try expectEqual(error.status, 409) }
        try expectEqual(tab.writes, ["escape"])
        try expectEqual(tab.visible, StatusTabFixture.idle)
    }
}
#endif
