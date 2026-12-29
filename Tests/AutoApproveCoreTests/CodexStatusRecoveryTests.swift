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
            if !status, input.text == "/status", screen == Self.idle {
                trace.append(input.text)
                screen = race == .navigationDenied ? overview("Server: remote\nModel: fixture\nWeekly limit: 80%") : modal(ids[1])
                return .sent
            }
            if status, input.kind == .left, race == .navigationDenied {
                race = .none
                trace.append("left refused")
                throw RemoteHTTPError(409, "Navigation unavailable", diagnostics: ["delivery": "not_started"])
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
                screen = Self.idle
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

    @MainActor func setup(known: Bool) async throws -> (ApprovalEngine, SessionGroup, AgentSession) {
        let sessions = records.map { row in
            var item = AgentSession(id: row.key, agent: row.agent!, pid: row.pid, started: row.started,
                                    tty: "/dev/" + row.tty, cwd: "/project", terminal: .terminal)
            item.phase = .idle
            return item
        }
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
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { [self] rows in
            rows.filter { $0.agent == .claude }.map { .init(processID: $0.key, kind: "interactive", sessionID: ids[0], status: "idle") }
        }, processReader: { [self] in records }, screenAdapters: [.terminal: adapter], terminalInputAvailable: { false },
            terminalInputIdentity: { $0 == worker.pid ? identity : nil },
            codexGroupReader: { [self] row in
                guard known, row.pid == worker.pid else { return nil }
                return .init(threadID: ids[1], database: "/fixture/home/thread_history_1.sqlite")
            }, codexGroupEnvironment: { _ in ["CODEX_HOME": "/fixture/home"] },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        engine.updateDiscovery(sessions, records: records)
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
