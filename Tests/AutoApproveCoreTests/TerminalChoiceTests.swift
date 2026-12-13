import Foundation
import AutoApproveCore
import TerminalInputSupport

private let choiceMenu = "어떤 화면을 테스트할까요?\n\n› 1. 휴대폰 세로 화면\n  2. 데스크톱 화면\n  3. 두 화면 모두\n\nPress enter to confirm or esc to cancel"
private let codexInputMenu = "Question 1/2 (2 unanswered)\n\n어떤 화면을 점검할까요?\n\n› 1. 휴대폰 화면\n     휴대폰의 세로 화면을 확인합니다.\n  2. 데스크톱 화면\n     넓은 화면을 확인합니다.\n  3. None of the above\n     Optionally, add details in notes (tab)\n\ntab to add notes | enter to submit answer | ←/→ to navigate questions | esc to interrupt"

private func choiceValue<T>(_ value: T?) throws -> T {
    guard let value else { throw AppError.message("Expected a current terminal question") }
    return value
}

@MainActor private func expectChoiceRejection(_ operation: () async throws -> JSONObject) async throws {
    var rejected = false
    do { _ = try await operation() } catch { rejected = true }
    try expect(rejected, "A stale or repeated choice must be rejected")
}

private final class ChoiceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = choiceMenu
    private var inputs: [RemoteTerminalInput] = []
    var nextScreen: String?
    var uncertain = false
    var screen: String { get { lock.lock(); defer { lock.unlock() }; return value } set { lock.lock(); defer { lock.unlock() }; value = newValue } }
    var sent: [RemoteTerminalInput] { lock.lock(); defer { lock.unlock() }; return inputs }
    func write(_ input: RemoteTerminalInput) throws -> TerminalDelivery {
        lock.lock(); defer { lock.unlock() }
        inputs.append(input)
        if uncertain { throw AppError.message("합성 부분 입력 결과 미확인") }
        if let nextScreen { value = nextScreen; self.nextScreen = nil }
        return .sent
    }
}

extension ApprovalTests {
    @MainActor func testTerminalChoiceFocusCollisionStopsAtFive() async throws {
        let identity = TTYInputIdentity(pid: 43, processGroup: 43, uid: getuid(), effectiveUID: geteuid(),
            device: 43, startSeconds: 1700000000, startMicroseconds: 1)
        let record = ProcessDiscovery.parse("43 1 ttys098 43 43 " + identity.processStart + " codex")[0]
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
            tty: "/dev/ttys098", cwd: "/tmp", terminal: .terminal)
        session.channel = .terminalScreen
        let probe = ChoiceProbe()
        let raw = "Question 1/1 (1 unanswered)\nShow the test result?\n  1. Yes\n     Display the result.\n› 2. No\n     Skip this time.\n  3. None of the above\n     Optionally, add details in notes (tab)\n\ntab to add notes | enter to submit answer | esc to interrupt"
        probe.screen = raw
        var adapter = ScreenHostAdapter(screens: { _ in .init(screens: [.init(tty: "/dev/ttys098", contents: probe.screen)]) },
            approve: { _,_,_ in throw AppError.message("Unexpected permission") }, reveal: { _ in nil },
            input: { _,_,_,_ in throw AppError.message("Unexpected foreground input") })
        adapter.backgroundInput = { _, expected, _, input in
            _ = try probe.write(input)
            if expected == raw { throw RemoteHTTPError(409, "Typing", diagnostics: ["delivery": "not_started", "reason": "terminal_focus"]) }
            return .sent
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { [record] },
            screenAdapters: [.terminal: adapter], terminalInputAvailable: { false },
            terminalInputIdentity: { _ in identity }, nativeKeyboardActivity: .inactive)
        defer { engine.stop(); try? FileManager.default.removeItem(at: root) }
        engine.automaticConfirmationDelay = 0
        engine.updateDiscovery([session], records: [record])
        try engine.setAutomatic(session.id, enabled: true)
        let start = Date()
        await engine.connectScreenHost(.terminal)
        let deadline = start.addingTimeInterval(25)
        while probe.sent.count < 5 && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        try expectEqual(probe.sent.count, 5)
        try expect(Date().timeIntervalSince(start) >= 14.9, "A zero confirmation delay must not create a tight retry loop")
        for _ in 0..<4 { await engine.refreshScreenHost(.terminal) }
        try await Task.sleep(for: .milliseconds(200))
        try expectEqual(probe.sent.count, 5, "Duplicate frames cannot renew the retry budget")
        probe.screen = raw.replacingOccurrences(of: "Show the test result?", with: "Display the next report?")
        await engine.refreshScreenHost(.terminal)
        let next = Date().addingTimeInterval(3)
        while probe.sent.count == 5 && Date() < next { try await Task.sleep(for: .milliseconds(50)) }
        try expectEqual(probe.sent.count, 6, "A new question can be answered independently")
    }

    @MainActor func testBackgroundScreenOnlyConfirmation() async throws {
        let identity = TTYInputIdentity(pid: 42, processGroup: 42, uid: getuid(), effectiveUID: geteuid(),
            device: 42, startSeconds: 1700000000, startMicroseconds: 1)
        let record = ProcessDiscovery.parse("42 1 ttys099 42 42 " + identity.processStart + " codex")[0]
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
            tty: "/dev/ttys099", cwd: "/tmp", terminal: .terminal)
        session.channel = .terminalScreen
        let probe = ChoiceProbe()
        let raw = "Question 1/1 (1 unanswered)\nShow the test result?\n  1. Yes\n     Display the result.\n› 2. No\n     Skip this time.\n  3. None of the above\n     Optionally, add details in notes (tab)\n\ntab to add notes | enter to submit answer | esc to interrupt"
        probe.screen = raw
        var adapter = ScreenHostAdapter(screens: { _ in .init(screens: [.init(tty: "/dev/ttys099", contents: probe.screen)]) },
            approve: { _,_,_ in throw AppError.message("Question entered the permission path") },
            reveal: { _ in throw AppError.message("Unexpected focus change") },
            input: { _,_,_,_ in throw AppError.message("Background question entered the foreground path") })
        adapter.backgroundInput = { target, expected, _, input in
            guard target.tty == "/dev/ttys099", expected == probe.screen else { return .screenChanged }
            return try probe.write(input)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = AutomaticReplyProbe()
        let transport = CodexReplyTransport(prepare: { _, q in await history.prepare(q, hold: true) }, send: { target, message in
            await history.send(target, message)
        })
        let engine = try ApprovalEngine(paths: .init(directory: root), questionTransport: transport, processReader: { [record] }, screenAdapters: [.terminal:adapter], terminalInputAvailable: { false },
            terminalInputIdentity: { _ in identity }, nativeKeyboardActivity: .init(idleSeconds: { 0 }, frontmostBundle: { "com.apple.Terminal" }, inputTargetTTY: { _ in "/dev/other" }))
        defer { engine.stop(); try? FileManager.default.removeItem(at:root) }
        engine.automaticConfirmationDelay = 0.05
        engine.updateDiscovery([session], records:[record])
        try engine.setAutomatic(session.id, enabled:true)
        let queued = QueuedQuestion(id: "async-choice", threadID: "fixture", title: "Which output?", options: ["JSON", "CSV"])
        engine.updateCodexQuestions([.init(sessionID: session.id, questions: [queued])])
        let sending = Task { try await engine.replyToQuestion(sessionID: session.id, questionID: queued.id, answer: "CSV") }
        let deadline = Date().addingTimeInterval(3)
        while await history.preparations == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await engine.connectScreenHost(.terminal)
        try await Task.sleep(for: .milliseconds(160))
        let contended = probe.sent
        await history.release()
        try await sending.value
        try expect(contended.isEmpty, "A visible modal must wait for this session's history writer")
        let until = Date().addingTimeInterval(4)
        while probe.sent.isEmpty && Date() < until { try await Task.sleep(for:.milliseconds(60)) }
        try expectEqual(probe.sent.map(\.text), ["digit:1"], "The blocking native question must submit its one-time answer without a queue item")
        await engine.refreshScreenHost(.terminal)
        try await Task.sleep(for:.milliseconds(150))
        try expectEqual(probe.sent.count, 1)
        for other in [raw.replacingOccurrences(of:"1/1 (1 unanswered)",with:"1/2 (2 unanswered)"),
                      raw.replacingOccurrences(of:"1. Yes",with:"1. Use staging"),
                      raw.replacingOccurrences(of:"Show the test result?",with:"Which model should we use?")] {
            try expectNil(TerminalChoiceQuestion.detect(other, agent: .codex)?.automaticIndex())
        }
    }

    func testClaudeFeedbackDismissalAndClippedPermissionFrames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = ProcessDiscovery.parse("993901 1 ttys990 993901 993901 Wed Oct 28 22:00:00 2026 /fixture/claude")[0]
        var session = AgentSession(id: record.key, agent: .claude, pid: record.pid, started: record.started,
            tty: "/dev/ttys990", cwd: "/fixture", terminal: .iterm)
        session.channel = .itermScreen
        let probe = ChoiceProbe(), tty = session.tty
        let idle = "─────────────────\n❯\n─────────────────"
        let survey = "● How is Claude doing this session? (optional)\n1: Bad  2: Fine  3: Good  0: Dismiss\n" + idle
        let draft = idle + "\n1 to review · 2 to send · 0 to dismiss\n⏵⏵ auto mode on · 1 feedback draft"
        probe.screen = idle
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot(screens: [TerminalScreen(tty: tty, contents: probe.screen)]) },
            approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { _,expected,_,input in
                guard probe.screen == expected else { return .screenChanged }
                return try probe.write(input)
            })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { [record] },
            screenAdapters: [.iterm: adapter], isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.updateDiscovery([session], records: [record])
        await engine.connectScreenHost(.iterm)
        try engine.setAutomatic(session.id, enabled: false)
        func observe(_ value: String) {
            engine.receiveScreen(sessionID: session.id, raw: value, generation: "fixture", source: .itermScreen)
        }
        try engine.setPaused(true)
        probe.screen = survey
        observe(survey)
        try expectEqual(engine.snapshot.sessions.first?.phase, .input)
        try expectFalse(ClaudeComposerReadiness.isEmpty(survey))
        try engine.setPaused(false)
        probe.screen = idle
        observe(survey)
        try await Task.sleep(nanoseconds: 60_000_000)
        try expect(probe.sent.isEmpty, "A stale rating must never insert a zero in the normal composer")
        for (index, frame) in [survey, draft].enumerated() {
            probe.screen = idle
            observe(idle)
            probe.screen = frame
            let deadline = Date().addingTimeInterval(4)
            repeat {
                observe(frame)
                try await Task.sleep(nanoseconds: 30_000_000)
            } while probe.sent.count <= index && Date() < deadline
            try expectEqual(probe.sent.map(\.bytes), Array(repeating: "0", count: index + 1))
            observe(frame)
            try await Task.sleep(nanoseconds: 40_000_000)
            try expectEqual(probe.sent.count, index + 1)
        }
        for value in [survey.replacingOccurrences(of: "How is Claude doing this session?", with: "Which environment?"),
                      survey.replacingOccurrences(of: "0: Dismiss", with: "0: Submit"),
                      survey.replacingOccurrences(of: "❯\n", with: "❯ writing\n"), draft + "\nEnter to select", survey + "\nnew output",
                      "```\n" + String(repeating: "quoted output\n", count: 50) + survey] {
            probe.screen = value
            observe(value)
            try expect(engine.snapshot.sessions.first?.pendingSummary != "Claude 피드백 요청")
        }
        let menu = "❯ 1. Yes\n  2. Yes, and don't ask again for this command\n  3. No\nEsc to cancel"
        for history in ["", String(repeating: "long command output\n", count: 500)] {
            let clipped = history + menu
            probe.screen = clipped
            observe(clipped)
            try expectEqual(engine.snapshot.sessions.first?.phase, .approval)
            try expectNil(PromptDetector.detect(clipped, agent: .claude))
        }
        for stale in [menu + "\n" + idle, "```\n" + menu, menu.replacingOccurrences(of: "  2.", with: "  4.")] {
            probe.screen = stale
            observe(stale)
            try expect(engine.snapshot.sessions.first?.phase != .approval)
        }
        let codex = ProcessDiscovery.parse("993902 1 ttys991 993902 993902 Wed Oct 28 22:00:00 2026 /fixture/codex")[0]
        var other = AgentSession(id: codex.key, agent: .codex, pid: codex.pid, started: codex.started,
            tty: "/dev/ttys991", cwd: "/fixture", terminal: .iterm)
        other.channel = .itermScreen
        engine.updateDiscovery([session, other], records: [record, codex])
        let codexMenu = "› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\nPress enter to confirm or esc to cancel"
        let clipped = try OriginalTerminalScreen.render(ansi: "Would you like to run the following command?\r\n" +
            String(repeating: "long command argument\r\n", count: 50) + codexMenu.replacingOccurrences(of: "\n", with: "\r\n"),
            columns: 90, rows: 4, tty: other.tty).contents
        try expectFalse(clipped.contains("Would you like"))
        engine.receiveScreen(sessionID: other.id, raw: clipped, generation: "codex", source: .itermScreen)
        try expectEqual(engine.snapshot.sessions.first(where: { $0.id == other.id })?.phase, .approval)
        try expectNil(PromptDetector.detect(clipped, agent: .codex))
        engine.receiveScreen(sessionID: other.id, raw: survey, generation: "codex", source: .itermScreen)
        try expect(engine.snapshot.sessions.first(where: { $0.id == other.id })?.pendingSummary != "Claude 피드백 요청")
        try expectEqual(probe.sent.map(\.bytes), ["0", "0"])
    }

    func testTerminalChoicePreflightKeepsUnicodeSpacingAndTrailingBlankRows() throws {
        for agent in [AgentKind.codex, .claude] {
            for separator in ["\n", "\r\n", "\r"] {
                for space in [" ", "\t", "\u{0085}", "\u{00a0}", "\u{2001}", "\u{202f}", "\u{3000}"] {
                    let history = String(repeating: "Earlier e\u{301} output" + separator, count: 350)
                    let menu = ["Which result?", "› 1." + space + "First", "  2." + space + "Second", "Enter to select"].joined(separator: separator)
                    for count in [0, 301, 1500] {
                        let text = history + menu + separator + String(repeating: " \t\u{2000}\u{2001}" + separator, count: count)
                        let expected = TerminalChoiceQuestion.detect(text, agent: agent)
                        try expectEqual(expected?.options, ["First", "Second"])
                        try expectEqual(expected?.selected, 0)
                        let cocoa = NSAppleEventDescriptor(string: text).stringValue!
                        let bytes = Array(cocoa.utf8), storage = cocoa.isContiguousUTF8
                        try expectEqual(TerminalChoiceQuestion.detect(cocoa, agent: agent), expected)
                        try expect(cocoa.utf8.elementsEqual(bytes) && cocoa.isContiguousUTF8 == storage)
                    }
                }
            }
            let historical = choiceMenu + "\n" + String(repeating: "Ordinary output\n", count: 600) + "Working (esc to interrupt)"
            try expectNil(TerminalChoiceQuestion.detect(historical, agent: agent))
            try expectNil(TerminalChoiceQuestion.detect(NSAppleEventDescriptor(string: historical).stringValue!, agent: agent))
        }
        let notes = "Question 1/2 (1 unanswered)\n한국어 메모\ntab or esc to clear notes | enter to submit answer"
        try expect(TerminalChoiceQuestion.hasCodexOverlay(notes), "Freeform overlays still block conversational input without numbered options")
        try expectNil(TerminalChoiceQuestion.detect(notes, agent: .codex))
    }

    func testTerminalChoiceDetectionAndBounds() throws {
        let question = try choiceValue(TerminalChoiceQuestion.detect(choiceMenu, agent: .codex))
        try expectEqual(question.question, "어떤 화면을 테스트할까요?")
        try expectEqual(question.options, ["휴대폰 세로 화면", "데스크톱 화면", "두 화면 모두"])
        try expectEqual(question.selected, 0)
        let moved = choiceMenu.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  3.", with: "› 3.")
        try expectEqual(TerminalChoiceQuestion.detect(moved, agent: .codex)?.id, question.id)
        try expectEqual(TerminalChoiceQuestion.detect(moved, agent: .codex)?.selected, 2)
        let wrapped = choiceMenu.replacingOccurrences(of: "휴대폰 세로 화면", with: "휴대폰 세로\n     화면")
        try expectEqual(TerminalChoiceQuestion.detect(wrapped, agent: .codex)?.id, question.id)
        try expectEqual(TerminalChoiceQuestion.detect(wrapped, agent: .codex)?.options, question.options)
        try expect(TerminalChoiceQuestion.detect(choiceMenu.replacingOccurrences(of: "?", with: "."), agent: .claude) != nil)
        let numberInLabel = choiceMenu.replacingOccurrences(of: "데스크톱 화면", with: "데스크톱 화면\n     3. 줄의 내용을 확인")
        try expectEqual(TerminalChoiceQuestion.detect(numberInLabel, agent: .codex)?.options.count, 3)
        for invalid in ["```\n" + choiceMenu + "\n```", choiceMenu + "\n› 새 메시지", choiceMenu.replacingOccurrences(of: "  2.", with: "  7."), choiceMenu.replacingOccurrences(of: "Press enter to confirm or esc to cancel", with: "진행 중…")] {
            try expectNil(TerminalChoiceQuestion.detect(invalid, agent: .codex))
        }
        let oldOpenFence = String(repeating: "completed transcript row\n", count: 350) + "```\n" + choiceMenu
        try expectNil(QuestionDetector.detect(oldOpenFence, agent: .codex))
        try expectNil(TerminalChoiceQuestion.detect(oldOpenFence, agent: .codex))
        try expectNil(TerminalChoiceQuestion.detect("Would you like to run this command?\n\n$ test\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel", agent: .codex))
        for delta in [-19, -1, 0, 1, 19] { let input = RemoteTerminalInput(kind: .choice, text: String(delta)); try input.validate(); try expectEqual(input.bytes.filter { $0 == "\r" }.count, 1) }
        for invalid in ["20", "-20", "01", "-0", "", "1\n", "\u{1b}", String(Int.min)] { try expectThrows(try RemoteTerminalInput(kind: .choice, text: invalid).validate()) }
    }

    @MainActor func testTerminalChoiceExactFrameSingleUseAndRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-choice-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = ProcessDiscovery.parse("42 1 ttys099 42 42 Mon Oct 5 09:00:00 2026 codex")[0]
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started, tty: "/dev/ttys099", cwd: "/fixture", terminal: .iterm)
        session.channel = .itermScreen
        let probe = ChoiceProbe(), tty = session.tty
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot(screens: [TerminalScreen(tty: tty, contents: probe.screen)]) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { _,_,_,input in try probe.write(input) })
        let paths = AppPaths(directory: directory)
        let engine = try ApprovalEngine(paths: paths, processReader: { [record] }, screenAdapters: [.iterm: adapter])
        defer { engine.stop() }
        engine.updateDiscovery([session], records: [record]); await engine.connectScreenHost(.iterm); try engine.setAutomatic(session.id, enabled: true); try engine.setPaused(true)
        let frame = try await engine.remoteTerminal(sessionID: session.id, realtime: true), question = try choiceValue(frame.question)
        try expect(probe.sent.isEmpty, "General choices must not be auto-approved")
        let payload: JSONObject = ["action": "replyTerminalQuestion", "sessionID": session.id, "questionID": question.id, "revision": frame.revision, "choice": 2]
        _ = try await engine.remoteAction(payload)
        try expectEqual(probe.sent.map(\.bytes), ["\u{1b}[B\u{1b}[B\r"])
        let after = try await engine.remoteTerminal(sessionID: session.id, realtime: true)
        try expectEqual(after.question?.reply?.phase, .queued)
        try await expectChoiceRejection { try await engine.remoteAction(payload) }
        engine.stop()
        let reopened = try ApprovalEngine(paths: paths, processReader: { [record] }, screenAdapters: [.iterm: adapter])
        defer { reopened.stop() }
        reopened.updateDiscovery([session], records: [record]); await reopened.connectScreenHost(.iterm)
        let fresh = try await reopened.remoteTerminal(sessionID: session.id, realtime: true)
        var repeatPayload = payload; repeatPayload["revision"] = fresh.revision
        try await expectChoiceRejection { try await reopened.remoteAction(repeatPayload) }
        try expectEqual(probe.sent.count, 1)
        probe.screen = choiceMenu.replacingOccurrences(of: "테스트", with: "점검")
        _ = try await reopened.remoteTerminal(sessionID: session.id, realtime: true)
        try await expectChoiceRejection { try await reopened.remoteAction(repeatPayload) }
        try expectEqual(probe.sent.count, 1)
        try expect(reopened.managedPTY.inventory.isEmpty)
    }

    @MainActor func testTerminalChoiceUncertainWriteCannotRepeat() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-choice-unknown-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = ProcessDiscovery.parse("43 1 ttys098 43 43 Mon Oct 5 09:00:00 2026 codex")[0], probe = ChoiceProbe(); probe.uncertain = true
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started, tty: "/dev/ttys098", cwd: "/fixture", terminal: .iterm); session.channel = .itermScreen
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot(screens: [TerminalScreen(tty: "/dev/ttys098", contents: probe.screen)]) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { _,_,_,input in try probe.write(input) })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { [record] }, screenAdapters: [.iterm: adapter]); defer { engine.stop() }
        engine.updateDiscovery([session], records: [record]); await engine.connectScreenHost(.iterm)
        let frame = try await engine.remoteTerminal(sessionID: session.id), question = try choiceValue(frame.question)
        var payload: JSONObject = ["action": "replyTerminalQuestion", "sessionID": session.id, "questionID": question.id, "revision": frame.revision, "choice": 1]
        do { _ = try await engine.remoteAction(payload); throw AppError.message("Uncertain write accepted") } catch let error as RemoteHTTPError { try expectEqual(error.diagnostics?["delivery"], "unknown") }
        let next = try await engine.remoteTerminal(sessionID: session.id, realtime: true); payload["revision"] = next.revision
        try expectEqual(next.question?.reply?.phase, .uncertain)
        try await expectChoiceRejection { try await engine.remoteAction(payload) }; try expectEqual(probe.sent.count, 1)
    }

    @MainActor func testCodexInteractiveChoiceAdvancesWithoutExtraEnter() async throws {
        let first = try choiceValue(TerminalChoiceQuestion.detect(codexInputMenu, agent: .codex))
        try expectEqual(first.numericSubmission, true); try expectEqual(first.command(for: 1), "digit:2")
        try expectEqual(TerminalChoiceQuestion.detect(codexInputMenu.replacingOccurrences(of: " | ", with: "\n"), agent: .codex)?.id, first.id)
        let notes = codexInputMenu.components(separatedBy: "\ntab to add notes")[0] + "\n\n› Add notes\n\ntab or esc to clear notes | enter to submit answer"
        try expectNil(TerminalChoiceQuestion.detect(notes, agent: .codex)); try expect(TerminalChoiceQuestion.hasCodexOverlay(notes))
        try expectNil(TerminalChoiceQuestion.detect(codexInputMenu.replacingOccurrences(of: "enter to submit", with: "ctrl+j to submit"), agent: .codex))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-codex-input-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = ProcessDiscovery.parse("44 1 ttys097 44 44 Mon Oct 5 09:00:00 2026 codex")[0], probe = ChoiceProbe()
        probe.screen = codexInputMenu
        let second = codexInputMenu.replacingOccurrences(of: "Question 1/2 (2 unanswered)", with: "Question 2/2 (1 unanswered)").replacingOccurrences(of: "enter to submit answer", with: "enter to submit all")
        probe.nextScreen = second
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started, tty: "/dev/ttys097", cwd: "/fixture", terminal: .iterm); session.channel = .itermScreen
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot(screens: [TerminalScreen(tty: "/dev/ttys097", contents: probe.screen)]) }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil }, input: { _,_,_,input in try probe.write(input) })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { [record] }, screenAdapters: [.iterm: adapter]); defer { engine.stop() }
        engine.updateDiscovery([session], records: [record]); await engine.connectScreenHost(.iterm)
        let frame = try await engine.remoteTerminal(sessionID: session.id), menu = try choiceValue(frame.question)
        try expectEqual(engine.snapshot.sessions.first?.phase, .input)
        try await expectChoiceRejection { try await engine.remoteAction(["action":"sendMessage","transport":"terminal","sessionID":session.id,"revision":frame.revision,"text":"현재 질문에 새 대화 입력을 보내지 않습니다."]) }
        try expect(probe.sent.isEmpty)
        _ = try await engine.remoteAction(["action":"replyTerminalQuestion","sessionID":session.id,"questionID":menu.id,"revision":frame.revision,"choice":1])
        try expectEqual(probe.sent.map(\.bytes), ["2"])
        let next = try await engine.remoteTerminal(sessionID: session.id, realtime: true), nextMenu = try choiceValue(next.question)
        try expect(nextMenu.id != menu.id); try expectEqual(nextMenu.numericSubmission, true)
        try expectEqual(probe.sent.count, 1, "The next question must wait for the user's next choice")
        _ = try await engine.remoteAction(["action":"replyTerminalQuestion","sessionID":session.id,"questionID":nextMenu.id,"revision":next.revision,"choice":0])
        try expectEqual(probe.sent.map(\.bytes), ["2", "1"])
    }
}
