import Foundation
import JavaScriptCore
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

@MainActor struct ApprovalTests {
    private let codex = """
    Would you like to run the following command?

      $ npm test

    › 1. Yes, proceed (y)
      2. Yes, and don't ask again for commands that start with `npm test` (p)
      3. No, and tell Codex what to do differently (esc)

    Press enter to confirm or esc to cancel
    """
    func testCompletePromptAndFalsePositives() throws {
        try expectEqual(PromptDetector.detect(codex, agent: .codex)?.answer, "1")
        try expectNotNil(PromptDetector.detect(codex + String(repeating: "\n", count: 50), agent: .codex), "Blank terminal rows must not hide a short dialog")
        try expectNil(PromptDetector.detect("Build logs: yes, proceed", agent: .codex))
        try expectNil(PromptDetector.detect("```text\n" + codex + "\n```", agent: .codex))
        try expectNil(PromptDetector.detect(codex + "\n› Explain this codebase", agent: .codex))
        try expectNil(PromptDetector.detect(codex.replacingOccurrences(of: "› 1.", with: "  1."), agent: .codex))
        try expectNil(PromptDetector.detect(codex, agent: .claude))
    }
#if DEBUG
    func testOrdinaryScrollbackDoesNotMaterializeTrimmedRows() throws {
        let history = String(repeating: "completed build step /fixture/output.swift\n", count: 45_000)
        let ordinary = history + "Working\nesc to interrupt"
        let prepared = DetectionLines(ordinary)
        try expectNil(PromptDetector.detect(ordinary, agent: .codex, prepared: prepared))
        try expectFalse(prepared.debugHasMaterializedRawRows,
            "Ordinary screen analysis must leave its 45,000-row transcript unmaterialized")
        try expectFalse(prepared.debugHasMaterializedTrimmedRows,
            "Ordinary screen analysis must avoid a second full array of 45,000 trimmed rows")
        try expectNil(QuestionDetector.detect(agent: .codex, prepared: prepared))
        try expectFalse(prepared.debugHasMaterializedRawRows,
            "A missing menu should only read the bounded screen tail")
        try expectFalse(prepared.debugHasMaterializedTrimmedRows,
            "Menu inspection should trim only its bounded visible tail")

        let permissionLines = DetectionLines(codex)
        try expectEqual(PromptDetector.detect(codex, agent: .codex, prepared: permissionLines)?.dialog, codex,
            "The native scanner must retain the exact real dialog without requiring a full row-array allocation")
    }

    func testScreenAnalysisPreservesSourceUTF8ByteCountAcrossLinePreparation() throws {
        let ordinary = String(repeating: "한글 작업 기록 ──────────\n", count: 300)
        try expect(!DetectionLines(ordinary).mayContainInteractiveRows(agent: .codex))
        for space in ["\u{00a0}", "\u{2003}", "\u{3000}"] {
            for marker in ["›", "❯", "»", ">"] {
                try expect(DetectionLines(ordinary + space + marker + " 1. Yes").mayContainInteractiveRows(agent: .codex))
            }
            try expect(DetectionLines(ordinary + space + "Question").mayContainInteractiveRows(agent: .codex))
        }
        let samples = [
            "ASCII\r\ntrailing spaces  \n",
            "e\u{301}\r\n🙂\u{2028}text\r",
            "한글\n\t \n",
            String(repeating: "old output 🙂 e\u{301}\r\n", count: 256)
        ]
        for sample in samples {
            let bridged = String(NSString(string: sample))
            let prepared = PromptDetector.normalizedLinesAndUTF8ByteCount(bridged)
            try expectEqual(prepared.lines, PromptDetector.normalizedLines(bridged),
                "Counted normalization preserves the existing CR/LF and canonical row output")
            try expectEqual(prepared.byteCount, bridged.utf8.count,
                "Source bytes count original decomposed scalars, CRLF and trailing whitespace")
            let analysis = ScreenAnalysis(raw: bridged, agent: .shell)
            try expectEqual(analysis.sourceByteCount, bridged.utf8.count,
                "Screen cache budgeting uses the exact original UTF-8 size")
        }

        let contiguous = DetectionLines(samples[0])
        try expectEqual(contiguous.sourceByteCount, samples[0].utf8.count)
        try expectFalse(contiguous.debugHasMaterializedRawRows,
            "Reading the byte budget alone must not materialize normalized line arrays")
    }
#endif
    func testClaudePromptAndDifferentSelection() throws {
        let prompt = "Do you want to proceed?\n❯ 1. Yes\n  2. Yes, and don't ask again\n  3. No\nEsc to cancel"
        try expectNotNil(PromptDetector.detect(prompt, agent: .claude))
        try expectNil(PromptDetector.detect(prompt.replacingOccurrences(of: "❯ 1. Yes", with: "  1. Yes"), agent: .claude))
    }
    func testBothAgentsRecognizeRepeatedPermissionVariants() throws {
        for agent in [AgentKind.claude, .codex] {
            let heading = agent == .claude ? "Do you want to proceed?" : "Would you like to run the following command?"
            for repeated in ["Yes, don't ask again", "Yes, don't ask again (a)", "Yes, don’t ask again (a)",
                             "Yes, and don't ask again for commands that start with `npm test` (p)",
                             "Yes, don't ask\n     again for this session (a)",
                             "Yes, allow all edits during this session", "예, 이 세션에서는 항상 허용",
                             "Yes, and don’t ask again for: npm run *", "Yes, allow reading from src/ from this project",
                             "Yes, and switch to accept edits (auto-approve file edits and\n     common file commands) for this session (shift+tab)",
                             "Yes, and switch to auto mode · auto mode handles these prompts for you"] {
                let screen = heading + "\n› 1. Yes, proceed (y)\n  2. \(repeated)\n  3. No (esc)\nPress enter to confirm or esc to cancel"
                let prompt = PromptDetector.detect(screen, agent: agent)
                try expectEqual(prompt?.answer, "1", "\(agent): \(repeated)")
                try expectEqual(prompt?.dialog, screen, "Validation must retain original wrapping and scope")
                try expectNil(PromptDetector.detect(screen.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2."), agent: agent))
                try expectNil(PromptDetector.detect(screen.replacingOccurrences(of: "  2.", with: "› 2."), agent: agent))
                try expectNil(PromptDetector.detect(screen + "\n› New input", agent: agent))
            }
            for alternate in ["Yes, use production", "Yes, also deploy", "Yes", "Pick another task", "Yes, and switch to the production branch for this session"] {
                let screen = heading + "\n› 1. Yes\n  2. \(alternate)\n  3. No\nEsc to cancel"
                try expectNil(PromptDetector.detect(screen, agent: agent))
            }
            let four = heading + "\n› 1. Yes\n  2. Yes, don't ask again\n  3. Yes, always allow\n  4. No\nEsc to cancel"
            try expectEqual(PromptDetector.detect(four, agent: agent)?.answer, "1")
            try expectNil(PromptDetector.detect(four.replacingOccurrences(of: "  3.", with: "  5."), agent: agent))
            let shortcuts = heading + "\n› 1. Yes [y]\n  2. Yes, don't ask again [a]\n  3. No [esc]\nPress enter to confirm or esc to cancel"
            try expectEqual(PromptDetector.detect(shortcuts, agent: agent)?.answer, "1")
        }
    }
    func testDiscoveryKeepsIdentityAndFiltersSubprocesses() throws {
        let records = ProcessDiscovery.parse("""
        1 0 ?? 1 0 Mon Sep 21 09:00:00 2026 /sbin/launchd
        10 1 ?? 10 0 Mon Sep 21 09:00:01 2026 /Applications/Visual Studio Code.app/Contents/MacOS/Code
        11 10 ttys001 11 12 Mon Sep 21 09:00:02 2026 /bin/zsh
        12 11 ttys001 12 12 Mon Sep 21 09:00:03 2026 /usr/local/bin/codex
        13 12 ttys001 12 12 Mon Sep 21 09:00:04 2026 /usr/local/bin/codex-code-mode-host
        14 12 ttys001 12 12 Mon Sep 21 09:00:05 2026 /usr/local/bin/codex
        15 1 ?? 15 0 Mon Sep 21 09:00:06 2026 /usr/local/bin/claude
        """)
        let sessions = ProcessDiscovery.sessions(records)
        try expectEqual(sessions.count, 1)
        try expectEqual(sessions.first?.terminal, .vscode)
        try expectEqual(sessions.first?.tty, "/dev/ttys001")
        try expect(sessions.first?.id.contains("09:00:03") == true)
        try expect(records.first(where: { $0.pid == 12 })?.isForeground == true)
        try expect(records.first(where: { $0.pid == 11 })?.isForeground == false)
    }
    func testPaddedBareProcessNamesAndNestedPTYs() throws {
        let records = ProcessDiscovery.parse("""
            1     0 ??           1     0 Sat Sep 19 16:00:00 2026     /sbin/launchd
           10     1 ??          10     0 Sat Sep 19 16:00:01 2026     /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
           11    10 ttys001     11    12 Sat Sep 19 16:00:02 2026     -zsh
           12    11 ttys001     12    12 Sat Sep 19 16:00:03 2026     claude
           13    12 ??          13     0 Sat Sep 19 16:00:04 2026     claude bg-pty-host
           14    13 ttys009     14    14 Sat Sep 19 16:00:05 2026     /Users/test/.local/share/claude/versions/2.1.278
           20     1 ??          20     0 Sat Sep 19 16:00:06 2026     /Applications/Visual Studio Code.app/Contents/MacOS/Code
           21    20 ttys002     21    22 Sat Sep 19 16:00:07 2026     /bin/zsh
           22    21 ttys002     22    22 Sat Sep 19 16:00:08 2026     codex
           23    22 ttys002     22    22 Sat Sep 19 16:00:09 2026     /usr/local/bin/codex-code-mode-host
        """)
        let sessions = ProcessDiscovery.sessions(records)
        try expectEqual(Set(sessions.map(\.pid)), Set<Int32>([12, 14, 22]))
        try expectEqual(records.first(where: { $0.pid == 12 })?.executable, "claude")
        try expectEqual(sessions.first(where: { $0.pid == 12 })?.terminal, .terminal)
        try expectEqual(sessions.first(where: { $0.pid == 22 })?.terminal, .vscode)
        try expectEqual(sessions.first(where: { $0.pid == 14 })?.terminal, .claudeBackground, "A background PTY is not the ancestor's Terminal tab")
    }
    func testTerminalScriptingContractAndPartialFailure() throws {
        let context = JSContext()!
        context.evaluateScript("""
        function Application(identifier) {
          return {
            running: () => true,
            windows: () => [
              {tabs: () => { throw Error('closed window (-1728)'); }},
              {id:()=>7, name:()=>'Original', bounds:()=>({x:1,y:2,width:800,height:600}), tabs: () => [
                {tty: () => { throw Error('closed tab (-1728)'); }},
                {tty: () => '/dev/ttys001', selected:()=>true, contents: () => 'approval dialog'},
                {tty: () => '/dev/ttys002', contents: () => { throw Error('must not read unrelated tab'); }}
              ]}
            ]
          };
        }
        """)
        let value = context.evaluateScript(try TerminalAdapter.screenScript(ttys: ["/dev/ttys001"]))
        try expectNil(context.exception)
        let result = try JSONDecoder().decode(TerminalSnapshot.self, from: Data(value!.toString().utf8))
        try expectEqual(result.screens.count, 1)
        try expectEqual(result.screens.first?.tty, "/dev/ttys001")
        try expectEqual(result.screens.first?.contents, "approval dialog")
        try expectEqual(result.failures.count, 2)
        let metadata = try JSONSerialization.jsonObject(with: Data(value!.toString().utf8)) as! JSONObject
        try expectEqual(((metadata["screens"] as! [JSONObject])[0]["cursorWindow"] as? JSONObject)?["windowID"] as? Int, 7)
        let rawValue = context.evaluateScript("{\n" + (try TerminalAdapter.screenScript(ttys: ["/dev/ttys001"], includeCursor: false)) + "\n}")!
        try expectNil(context.exception)
        let rawMetadata = try JSONSerialization.jsonObject(with: Data(rawValue.toString().utf8)) as! JSONObject
        try expect((rawMetadata["screens"] as! [JSONObject])[0]["cursorWindow"] is NSNull, "Background approval reads must skip native window/cursor metadata")
    }
    func testOrdinaryTerminalsAreExcluded() throws {
        let records = ProcessDiscovery.parse("""
        1 0 ?? 1 0 Mon Sep 21 09:00:00 2026 /sbin/launchd
        10 1 ?? 10 0 Mon Sep 21 09:00:01 2026 /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
        11 10 ttys001 11 11 Mon Sep 21 09:00:02 2026 -zsh
        20 1 ?? 20 0 Mon Sep 21 09:00:03 2026 /Applications/Visual Studio Code.app/Contents/MacOS/Code
        21 20 ttys002 21 21 Mon Sep 21 09:00:04 2026 /bin/zsh
        31 10 ttys003 31 32 Mon Sep 21 09:00:05 2026 /bin/bash
        32 31 ttys003 32 32 Mon Sep 21 09:00:06 2026 /usr/bin/sleep
        41 10 ttys004 41 41 Mon Sep 21 09:00:07 2026 /bin/zsh
        42 41 ?? 42 0 Mon Sep 21 09:00:08 2026 /usr/local/bin/server
        51 10 ttys005 51 52 Mon Sep 21 09:00:09 2026 /bin/zsh
        52 51 ttys005 52 52 Mon Sep 21 09:00:10 2026 /bin/bash
        61 1 ?? 61 0 Mon Sep 21 09:00:11 2026 /bin/zsh
        71 1 ttys009 71 71 Mon Sep 21 09:00:12 2026 /bin/zsh
        """)
        let sessions = ProcessDiscovery.sessions(records)
        try expect(sessions.isEmpty, "Idle shells, foreground commands and background jobs are outside the inventory")
        let agents = ProcessDiscovery.parse("""
        12 11 ttys001 12 12 Mon Sep 21 09:01:01 2026 codex
        22 21 ttys002 22 22 Mon Sep 21 09:01:02 2026 claude
        """)
        let managed = ProcessDiscovery.sessions(records + agents)
        try expectEqual(Set(managed.map(\.pid)), Set<Int32>([12, 22]))
        try expectEqual(managed.first { $0.agent == .codex }?.terminal, .terminal)
        try expectEqual(managed.first { $0.agent == .claude }?.terminal, .vscode)
    }
    func testAgentExitDoesNotExposeShellOrCountItAsIdle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        let base = """
        10 1 ?? 10 0 Mon Sep 21 09:00:01 2026 /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
        11 10 ttys001 11 11 Mon Sep 21 09:00:02 2026 -zsh
        """
        let records = ProcessDiscovery.parse(base)
        var shell = AgentSession(id: "process:11:shell", agent: .shell, pid: 11, started: "shell", tty: "/dev/ttys001", cwd: "/tmp", terminal: .terminal)
        shell.setPhase(.idle, detail: "legacy shell")
        engine.updateDiscovery([shell], records: records)
        try expect(engine.snapshot.sessions.isEmpty, "The engine must also reject ordinary terminals")
        try expectEqual(engine.snapshot.idleCount, 0)
        try expectThrows(try engine.setAutomatic(shell.id, enabled: true))
        engine.receiveScreen(sessionID: shell.id, raw: codex, generation: "forged")
        try expect(engine.snapshot.sessions.isEmpty)
        try expectNil(PromptDetector.detect(codex, agent: .shell))
        try expectThrows(try TerminalAdapter.approvalScript(tty: shell.tty, expectedScreen: codex, agent: .shell))
        let running = ProcessDiscovery.parse(base + "\n12 11 ttys001 12 12 Mon Sep 21 09:00:03 2026 codex")
        engine.updateDiscovery(ProcessDiscovery.sessions(running), records: running)
        try expectEqual(engine.snapshot.sessions.filter { $0.phase != .ended }.map(\.agent), [.codex])
        engine.updateDiscovery(ProcessDiscovery.sessions(records), records: records)
        try expect(engine.snapshot.sessions.filter { $0.phase != .ended }.isEmpty)
        try expectEqual(engine.snapshot.idleCount, 0)
        try expectFalse(engine.snapshot.sessions.contains { $0.agent == .shell })
    }
    func testActivityNeedsAReadyComposerNotSilence() throws {
        let idle = "Done.\n›\n? for shortcuts\n"
        let claudeIdle = "Done.\n────────\n❯\n────────\n⏵⏵ accept edits on (shift+tab to cycle)"
        try expectEqual(ActivityDetector.detect(idle, agent: .codex).phase, .idle)
        try expectEqual(ActivityDetector.detect(claudeIdle, agent: .claude).phase, .idle)
        try expectEqual(ActivityDetector.detect("» Ask Codex to do anything\ngpt-6 · ~/project", agent: .codex).phase, .idle)
        for screen in ["", "Build running…", "›", "Done.\n›\nunknown footer", idle + "Downloading…", "```\n" + idle + "```"] {
            try expectEqual(ActivityDetector.detect(screen, agent: .codex).phase, .unknown)
        }
        for screen in ["• Working (0s • esc to interrupt)\n" + idle, idle + "tab to queue"] {
            try expectEqual(ActivityDetector.detect(screen, agent: screen.contains("❯") ? .claude : .codex).phase, .working)
        }
        try expectEqual(ActivityDetector.detect(codex, agent: .codex).phase, .approval)
        try expectEqual(ActivityDetector.detect("› Please fix this\n? for shortcuts", agent: .codex).phase, .input)
        let history = String(repeating: "Old output\n", count: 2000)
        for newline in ["\n", "\r\n", "\r", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"] {
            let screen = history + idle.replacingOccurrences(of: "\n", with: newline)
            try expectEqual(ActivityDetector.detect(screen, agent: .codex).phase, .idle)
            var tracker = ActivityTracker()
            let now = Date(timeIntervalSince1970: 10_000)
            try expectEqual(tracker.observe(screen, agent: .codex, generation: "same", at: now).phase, .unknown)
            try expectEqual(tracker.observe(screen, agent: .codex, generation: "same", at: now.addingTimeInterval(2)).phase, .idle,
                "Prepared-tail activity detection and readiness fingerprinting preserve every supported newline form")
        }
        try expectEqual(ActivityDetector.detect("esc to interrupt\n" + history + idle, agent: .codex).phase, .idle, "Old working hints outside the visible tail cannot change the phase")
    }
    func testPromptLineNormalizationPreservesNewlinesAndCanonicalText() throws {
        for (screen, expected) in [
            ("", []),
            ("a\r\nb\rc\n", ["a", "b", "c"]),
            ("\r\r\n", []),
            ("row\n   \n\t", ["row"]),
            ("e\u{301}\u{2028}x\r\n", ["é\u{2028}x"]),
        ] {
            try expectEqual(PromptDetector.normalizedLines(screen), expected)
        }
    }
    func testActivityHintsPreserveUnicodeWordsAndRealDrafts() throws {
        let composer = "\n›\n? for shortcuts"
        for prefix in ["X", "흺\u{301}", "é", "e\u{301}", "١"] {
            let result = ActivityDetector.detect(prefix + "1 background tasks" + composer, agent: .codex)
            try expectEqual(result.phase, .idle)
            try expectFalse(result.monitoring, "Digits attached to a Unicode word are not a background task count")
        }
        for prefix in ["", "• ", "✓ ", "🙂 "] {
            let result = ActivityDetector.detect(prefix + "1 background task" + composer, agent: .codex)
            try expectEqual(result.phase, .idle)
            try expect(result.monitoring)
        }
        for hint in ["ESC TO INTERRUPT", "ctrl+c to STOP", "TAB TO QUEUE"] {
            try expectEqual(ActivityDetector.detect(hint + composer, agent: .codex).phase, .working, "Working hint \(hint.debugDescription)")
        }
        try expectEqual(ActivityDetector.detect("❯ Try “한글 e\u{301} 👨‍👩‍👧‍👦”\n? for shortcuts", agent: .claude).phase, .idle)
        try expectEqual(ActivityDetector.detect("❯ Try “task”\0\n? for shortcuts", agent: .claude).phase, .input)
        try expectEqual(ActivityDetector.detect("› 1. Choice\n? for shortcuts", agent: .codex).phase, .unknown)
    }
    func testIdleConfirmationAndGenerationChange() throws {
        let idle = "Done.\n›\n? for shortcuts"
        let time = Date(timeIntervalSince1970: 1_000)
        var tracker = ActivityTracker()
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "one", at: time).phase, .unknown)
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "one", at: time.addingTimeInterval(1)).phase, .unknown)
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "one", at: time.addingTimeInterval(2)).phase, .idle)
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "two", at: time.addingTimeInterval(3)).phase, .unknown)
        try expectEqual(tracker.observe("• Working (esc to interrupt)\n" + idle, agent: .codex, generation: "two", at: time.addingTimeInterval(4)).phase, .working)
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "two", at: time.addingTimeInterval(5)).phase, .unknown)
        try expectEqual(tracker.observe(idle, agent: .codex, generation: "two", at: time.addingTimeInterval(7)).phase, .idle)
    }
    func testEngineClearsIdleOnWorkAndDisconnection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        var session = AgentSession(id: "process:42:start", agent: .codex, pid: 42, started: "start", tty: "/dev/ttys001", cwd: "/tmp", terminal: .terminal)
        session.channel = .terminalScreen
        engine.updateDiscovery([session], records: [])
        let idle = "›\n? for shortcuts", now = Date()
        engine.receiveScreen(sessionID: session.id, raw: idle, generation: "one", at: now)
        engine.receiveScreen(sessionID: session.id, raw: idle, generation: "one", at: now.addingTimeInterval(2))
        try expectEqual(engine.snapshot.idleCount, 1)
        let since = engine.snapshot.sessions[0].idleSince
        engine.receiveScreen(sessionID: session.id, raw: idle, generation: "one", at: now.addingTimeInterval(3))
        try expectEqual(engine.snapshot.sessions[0].idleSince, since)
        engine.receiveScreen(sessionID: session.id, raw: "• Working (esc to interrupt)\n" + idle, generation: "one")
        try expectEqual(engine.snapshot.sessions[0].phase, .working)
        try expectNil(engine.snapshot.sessions[0].idleSince)
        engine.receiveScreen(sessionID: session.id, raw: idle, generation: "one", at: now.addingTimeInterval(4))
        engine.receiveScreen(sessionID: session.id, raw: idle, generation: "one", at: now.addingTimeInterval(6))
        engine.disconnectTerminal()
        try expectEqual(engine.snapshot.idleCount, 0)
        try expectEqual(engine.snapshot.sessions[0].phase, .unknown)
        try expectNil(engine.snapshot.sessions[0].idleSince)
    }
    func testHookIdleResetsOnNewInput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        let send: (String) -> Void = { event in
            _ = engine.handleHook(["session_id": "idle-test", "requestID": UUID().uuidString, "hook_event_name": event])
        }
        send("Stop")
        try expectEqual(engine.snapshot.idleCount, 1)
        let since = engine.snapshot.sessions[0].idleSince
        send("Stop")
        try expectEqual(engine.snapshot.sessions[0].idleSince, since)
        send("UserPromptSubmit")
        try expectEqual(engine.snapshot.sessions[0].phase, .working)
        try expectNil(engine.snapshot.sessions[0].idleSince)
        send("Stop"); send("SessionEnd")
        try expectEqual(engine.snapshot.idleCount, 0)
    }
    func testHookBeforeDiscoveryRestoresEnrollment() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        try AuditStore(path: paths.database).set("automatic:process:42:start", "true")
        let engine = try ApprovalEngine(paths: paths)
        _ = engine.handleHook(["session_id": "early", "agentPID": 42, "agentStarted": "start", "requestID": "early", "hook_event_name": "UserPromptSubmit"])
        try expect(engine.snapshot.sessions[0].automatic, "An early hook must restore the persisted setting")
        let session = AgentSession(id: "process:42:start", agent: .claude, pid: 42, started: "start", tty: "/dev/ttys001", cwd: "/tmp", terminal: .terminal)
        engine.updateDiscovery([session], records: [])
        try expect(engine.snapshot.sessions[0].automatic)
        try expectEqual(engine.snapshot.sessions[0].channel, .hook)
        try engine.setAutomatic(session.id, enabled: false)
        _ = engine.handleHook(["session_id": "early", "agentPID": 42, "agentStarted": "start", "requestID": "later", "hook_event_name": "Stop"])
        try expectFalse(engine.snapshot.sessions[0].automatic, "Subsequent hooks must respect a changed setting")
    }
    func testTerminalPermissionFailureIsNotHidden() throws {
        let context = JSContext()!
        context.evaluateScript("""
        function Application(identifier) {
          return {running: () => true, windows: () => [{tabs: () => [{
            tty: () => '/dev/ttys001',
            contents: () => { const error = Error('denied'); error.errorNumber = -1743; throw error; }
          }]}]};
        }
        """)
        context.evaluateScript(try TerminalAdapter.screenScript(ttys: ["/dev/ttys001"]))
        try expectNotNil(context.exception, "Permission failures must not be reported as a successful empty connection")
    }
    @MainActor func testHookRequiresEnrollmentHonorsPauseAndDoesNotReplay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        let base: JSONObject = ["session_id": "first", "cwd": "/tmp/project", "hook_event_name": "SessionStart", "requestID": "start"]
        try expect(engine.handleHook(base).isEmpty)
        var request: JSONObject = ["session_id": "first", "hook_event_name": "PermissionRequest", "requestID": "one", "tool_name": "Bash", "tool_input": ["command": "npm test"]]
        try expect(engine.handleHook(request).isEmpty)
        try expect(engine.snapshot.sessions[0].pendingInTerminal, "A returned hook request requires terminal interaction")
        try engine.setAutomatic("claude:first", enabled: true)
        try expect(engine.snapshot.sessions[0].pendingInTerminal, "Enabling cannot retrieve an already-returned hook request")
        request["requestID"] = "two"
        try expectNotNil(engine.handleHook(request)["hookSpecificOutput"])
        try expectFalse(engine.snapshot.sessions[0].pendingInTerminal)
        try expect(engine.handleHook(request).isEmpty, "Duplicate request must not approve twice")
        request["requestID"] = "three"
        try expectNotNil(engine.handleHook(request)["hookSpecificOutput"], "A new request for the same command is independent")
        try engine.setPaused(true)
        request["requestID"] = "paused"
        try expect(engine.handleHook(request).isEmpty)
        try engine.setPaused(false)
        request["requestID"] = "question"; request["tool_name"] = "AskUserQuestion"
        try expect(engine.handleHook(request).isEmpty)
        request["requestID"] = "other"; request["tool_name"] = "Bash"; request["session_id"] = "second"
        try expect(engine.handleHook(request).isEmpty, "Enabling one session must not enable another")
        try expectEqual(engine.snapshot.events.filter { $0.outcome == "승인 전달" }.count, 2)
    }
    @MainActor func testDiscoveryDoesNotClaimControlAndEndsMissingSessions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        let session = AgentSession(id: "process:42:start", agent: .codex, pid: 42, started: "start", tty: "/dev/ttys001", cwd: "/tmp", terminal: .vscode)
        engine.updateDiscovery([session], records: [])
        try expectThrows(try engine.setAutomatic(session.id, enabled: true))
        try expectFalse(engine.snapshot.sessions[0].canApprove)
        engine.updateDiscovery([], records: [])
        try expectEqual(engine.snapshot.sessions[0].phase, .ended)
    }
    func testHookInstallPreservesOtherSettingsAndIsIdempotent() throws {
        let original: JSONObject = ["permissions": ["deny": ["Bash(secret *)"]], "hooks": ["PermissionRequest": [["matcher": "Bash", "hooks": [["type": "command", "command": "existing-helper"]]]]]]
        let once = HookInstaller.merged(original, executable: "/tmp/space name/autoapprove")
        let twice = HookInstaller.merged(once, executable: "/tmp/space name/autoapprove")
        try expectEqual(try JSONSerialization.data(withJSONObject: once, options: .sortedKeys), try JSONSerialization.data(withJSONObject: twice, options: .sortedKeys))
        let removed = HookInstaller.merged(twice, executable: nil)
        try expectEqual(try JSONSerialization.data(withJSONObject: original, options: .sortedKeys), try JSONSerialization.data(withJSONObject: removed, options: .sortedKeys))
        try expectEqual(HookInstaller.quote("a'b"), "'a'\\''b'")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-upgrade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("settings.json")
        var old = once, oldHooks = once["hooks"] as! [String: [JSONObject]]
        for event in HookInstaller.events {
            oldHooks[event] = oldHooks[event]!.map { original in
                var group = original
                group["hooks"] = (group["hooks"] as! [JSONObject]).map { original in
                    var handler = original
                    if (handler["command"] as? String)?.hasSuffix(" hook --autoapprove-managed") == true { handler["timeout"] = 4 }
                    return handler
                }
                return group
            }
        }
        old["hooks"] = oldHooks
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        try expectNil(try HookInstaller.upgradeTimeouts(executable: "/tmp/other-app/autoapprove", url: url))
        try expectNotNil(try HookInstaller.upgradeTimeouts(executable: "/tmp/space name/autoapprove", url: url))
        let upgraded = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        try expectEqual(try JSONSerialization.data(withJSONObject: upgraded, options: .sortedKeys), try JSONSerialization.data(withJSONObject: once, options: .sortedKeys))
        try expectNil(try HookInstaller.upgradeTimeouts(executable: "/tmp/space name/autoapprove", url: url))
        old["disableAllHooks"] = true
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        try expectNil(try HookInstaller.upgradeTimeouts(executable: "/tmp/space name/autoapprove", url: url))
        try JSONSerialization.data(withJSONObject: original).write(to: url)
        try expectNil(try HookInstaller.upgradeTimeouts(executable: "/tmp/space name/autoapprove", url: url))
    }
    func testAuditPersistsSettingsAndEvents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("test.sqlite").path
        do {
            let store = try AuditStore(path: path)
            try store.set("paused", "true")
            let event = AuditEvent(sessionID: "test", summary: "명령 'quoted'", outcome: "승인 전달", source: "test")
            try store.append(event); try store.append(event)
        }
        let reopened = try AuditStore(path: path)
        try expectEqual(reopened.value("paused"), "true")
        try expectEqual(reopened.recent().count, 1)
        try expectEqual(reopened.recent()[0].summary, "명령 'quoted'")
    }
    @MainActor func testDisconnectedEnrollmentCanBeDisabled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        try AuditStore(path: paths.database).set("automatic:process:42:start", "true")
        let engine = try ApprovalEngine(paths: paths)
        var session = AgentSession(id: "process:42:start", agent: .codex, pid: 42, started: "start", tty: "/dev/ttys001", cwd: "/tmp", terminal: .vscode)
        session.automatic = true
        engine.updateDiscovery([session], records: [])
        try expect(engine.snapshot.sessions[0].automatic)
        try expectFalse(engine.snapshot.sessions[0].canReveal, "A detected VS Code process has no reveal route yet")
        try engine.setAutomatic(session.id, enabled: false)
        try expectFalse(engine.snapshot.sessions[0].automatic)
        session.bridgeID = "bridge"; session.terminalID = "terminal"
        try expect(session.canReveal)
        session.phase = .ended
        try expectFalse(session.canReveal)
    }
}


func expect(_ value: Bool, _ message: String = "Expected true", file: StaticString = #filePath, line: UInt = #line) throws {
    if !value { throw AppError.message("\(file):\(line): \(message)") }
}
func expectFalse(_ value: Bool, _ message: String = "Expected false") throws { try expect(!value, message) }
func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String = "Values differ") throws { try expect(lhs == rhs, "\(message): \(lhs) != \(rhs)") }
func expectNil<T>(_ value: T?, _ message: String = "Expected nil") throws { try expect(value == nil, message) }
func expectNotNil<T>(_ value: T?, _ message: String = "Expected a value") throws { try expect(value != nil, message) }
func expectThrows<T>(_ operation: @autoclosure () throws -> T) throws {
    do { _ = try operation() } catch { return }
    throw AppError.message("Expected an error")
}

@main struct CheckRunner {
    @MainActor static func main() async {
#if DEBUG
        if await BundledRuntimeProbe.runIfRequested() { return }
#endif
        let tests = ApprovalTests()
        var cases: [(String, () async throws -> Void)] = [
            ("Concurrent observation: a newly registered Claude hook survives an older discovery read", tests.testHookDiscoveryProtectsNewClaudeSessionDuringRefresh),
            ("Automatic questions: writers serialize and an edited delivered request is not replayed", tests.testQuestionWritersSerializeAndEditedDeliveredIDIsNotReplayed),
            ("Approval recovery: repeated unsent approvals request review after five mismatches", tests.testRepeatedUnsentApprovalRequestsReviewAfterFiveMismatches),
            ("Approval recovery: missing observation after delivery requests review", tests.testMissingObservationAfterDeliveryRequestsReview),
            ("Automatic questions: terminal fallback protects drafts and observes pause during process lookup", tests.testQuestionFallbackProtectsDraftAndPauseDuringProcessRead),
            ("Automation IPC: cooldown read probes, async input priority and typed refusal", tests.testGatewayRecoveryProbeAndAsyncInput),
            ("Presentation heartbeat: raw freshness, real changes and question lifecycle", tests.testPresentationHeartbeatPreservesStateAndNotificationTransitions),
            ("Presentation heartbeat: group identity and connection changes", tests.testGroupPresentationKeepsFreshIdentitiesAndConnectionChanges),
            ("App updates: GitHub checks, persisted opt-out and isolation", tests.testGitHubAppUpdatePreferencesAndChecks),
            ("Monitoring: screen polling cadence is per session",tests.testScreenPollingCadenceIsPerSession),
            ("Monitoring: covered Terminal retries a waiting tab ahead of overdue neighbours", tests.testCoveredTerminalApprovalRotation),
            ("Monitoring: slow Terminal reads yield to other tabs for a bounded time", tests.testSlowTerminalYields),
            ("Monitoring: partial batches retry only the missed tabs in fair rotation", tests.testDeferredTerminalRotation),
            ("Monitoring: a pending signal survives cooldown without reviving stale hints", tests.testPendingTerminalWake),
            ("Monitoring: overlapping signals require a fresh frame and report stage costs", tests.testCodexStatusReadStages),
            ("Monitoring: daemon accepts only a matching live root and supported one-time callback", tests.testCodexDaemonRequest),
            ("Monitoring: Codex status notifications never interpret requests as signals", tests.testCodexStatusNotifications),
            ("Monitoring: Codex waits rearm and only wake the matching parent", tests.testCodexStatusWakeups),
            ("Monitoring: approval hints expire and stay with their conversation", tests.testTerminalApprovalHintLifetime),
            ("Monitoring: slow background batches shrink and recover", tests.testBackgroundTerminalBatchBudget),
            ("Claude feedback dismissal and clipped permission frames",tests.testClaudeFeedbackDismissalAndClippedPermissionFrames),
            ("Approval recognition: manual permission reaches the group inbox on the first frame",tests.testManualPermissionReachesGroupInboxOnFirstFrame),
            ("Approval recognition: main thread overlay and consecutive worker requests",tests.testMainApprovalOverlayAndConsecutiveWorkerRequests),
            ("Session groups: offline reconnect uses original terminal",tests.testGroupOfflineReconnectUsesOriginalTerminal),
            ("Session groups: offline self reconnect preserves drafts",tests.testGroupOfflineSelfReconnectProtectsDrafts),
            ("Session groups: offline bidirectional peer messages stay local",tests.testGroupOfflinePeerMessagesUseLocalTerminals),
            ("Session groups: durable cross-agent inbox survives collisions, restart and ACK",tests.testGroupDialogueAcrossAgentsAndHierarchy),
            ("Session groups: mixed-agent clear updates IDs once and preserves roles/inbox",tests.testGroupClearMixedAgentsPreservesRolesAndDoesNotRepeat),
            ("Codex speed: live and future settings have independent scopes", tests.testCodexSpeedSettingsScopes),
            ("Codex profile recovery: empty clears, transient errors and durable replacements", tests.testCodexProfileRecoversEmptyClearedThread),
            ("Profiles: a manual Codex clear saves once the delayed ID is visible",tests.testManualCodexClearAutosavesOnceIdentityArrives),
            ("Session groups: manual Claude clear preserves authority",tests.testManualClaudeClearPreservesGroupAuthority),
            ("Session groups: selected-member clear preserves other sessions and request scope",tests.testGroupClearSelectedMemberOnlyAndRequestScope),
            ("Session groups: background window clear protects only the active input target",tests.testGroupClearBackgroundWindowsPreserveActiveInput),
            ("Session groups: native keyboard focus rejects changed or ambiguous targets",tests.testKeyboardTargetReadRejectsChangingAndAmbiguousFocus),
            ("Session groups: tab labels target exact members and preserve active work",tests.testGroupTabLabelUsesExactMemberAndPreservesWork),
            ("Session groups: native title descriptors address only the exact TTY",tests.testNativeTitleDescriptorsPreserveIdentity),
            ("Session groups: native tab label scripts never type input or change body colors",tests.testNativeTabLabelScriptsDoNotWriteInputOrChangeAppearance),
            ("Session groups: waiting leader and new MCP session receive the verified clear ID",tests.testGroupClearReturnsVerifiedThreadToWaitingLeaderAndNewSession),
            ("Session groups: clear recovery queries identity without replaying clear",tests.testGroupClearRecoveryQueriesIdentityWithoutReplayingClear),
            ("Session groups: delayed clear ID completes the original receipt without further input", tests.testDelayedGroupClearIdentity),
            ("Session groups: bulk refresh atomically follows swapped terminals", tests.testBulkRefreshSwappedTerminals),
            ("Session groups: bulk ID refresh during and after clear", tests.testBulkRefreshDuringAndAfterClear),
            ("Session groups: manual Codex leader clear keeps its model without profile autosave", tests.testManualCodexLeaderClearKeepsModel),
            ("Codex: clear restores only the chosen model on the verified root thread", tests.testRestoreClearedThreadModel),
            ("Codex: clear restores effort and speed even when the model matches", tests.testClearedCodexExecutionSettings),
            ("Session groups: MCP clear retains each Codex member's settings and profile", tests.testGroupClearKeepsPerMemberSettings),
            ("Session groups: MCP member clear resumes settings after restart without a second clear", tests.testMCPMemberClearSettingsAfterRestart),
            ("Session groups: leader self clear verifies retry and hands off the goal", tests.testLeaderSelfClearRetryAndHandoff),
            ("Session groups: all agents follow the current terminal conversation",tests.testGroupRefreshFollowsCurrentTerminal),
            ("Session directory changes: follow a verified runtime across projects for all three agents", tests.testDirectoryChangeFollowsOnlyOriginalRuntime),
            ("Session directory changes: refresh and save a moved Codex tab without using stale IDs", tests.testDirectoryChangeDuringProfileEditing),
            ("Session directory changes: keep profile hierarchy and autosave only the prior conversation", tests.testDirectoryChangeProfileLinks),
            ("Session directory changes: a visible Codex UUID survives server path drift without relaxing queue checks", tests.testDirectoryChangeVerifiedStatus),
            ("Session directory changes: keep the live Codex ID and project for profiles, groups and restart", tests.testCodexDirectoryRecordRoundTrip),
            ("Session directory changes: reject stale, ambiguous and unrelated Codex records", tests.testCodexDirectoryRecordConflicts),
            ("Session groups: duplicate name leader repair",tests.testLeaderDuplicateNameRepair),
            ("Session groups: current phase after report",tests.testGroupCurrentPhaseAfterReport),
            ("Session groups: Antigravity model recovery",tests.testAgyTranscriptModelRecovery),
            ("Session groups: Claude and Antigravity current model labels",tests.testCurrentTerminalModels),
            ("Session groups: model settings match the exact conversation and refresh",tests.testGroupModelSettingsUseExactConversationAndFreshMetadata),
            ("Session groups: Claude metadata and final turns stay conversation-bound",tests.testClaudeGroupMetadataAndCompletionStayConversationBound),
            ("Session groups: metadata parent directs Claude and recovers a missing Stop report",tests.testCrossAgentMetadataParentAndMissingClaudeStopRecovery),
            ("Session groups: clear graph message queues across scoped groups",tests.testClearGraphMessageQueues),
            ("Session groups: mailbox persistence, deduplication and atomic receipts",tests.testGroupMailboxDurabilityReceiptsAndOrdering),
            ("Session groups: unconfirmed messages expire without removing history",tests.testUnconfirmedGroupMessagesExpireWithoutRemovingHistory),
            ("Session groups: dependency cycles, alternatives, callbacks and durable deadlines",tests.testGroupDependencyWaits),
            ("Session groups: a late result after an expired wait is still delivered",tests.testGroupLateResultAfterExpiredWaitIsDelivered),
            ("Session groups: Claude registry fills an unreadable screen with idle or busy only",tests.testClaudeRegistryStatusFillsUnreadableScreen),
            ("Session groups: nickname request goes once to the leader or each member",tests.testGroupNicknameRequestIsSentOncePerMember),
            ("Session groups: mailbox data version detects another connection's commit",tests.testMailboxDataVersionChangesOnlyAfterAnotherConnectionCommits),
            ("Session groups: graph node state uses one shape per state for every agent",tests.testGraphNodeStatusUsesShapeForEveryAgent),
            ("Session groups: graph names prefer nicknames and mark provisional names",tests.testGraphNamesPreferNicknamesAndKeepProvisionalNamesDistinct),
            ("Session groups: graph lines split recent, waiting and older records",tests.testGraphEdgesSplitRecentPendingAndOlderRecords),
            ("Session groups: graph records read the mailbox page without notices",tests.testGraphRecordsReadTheMailboxPageWithoutNotices),
            ("Session groups: graph tree and circle layouts follow tree order",tests.testGraphTreeAndCircleLayoutsFollowTreeOrder),
            ("Session groups: graph line geometry avoids false connections",tests.testGraphLineGeometryAvoidsFalseConnections),
            ("Session groups: graph lines bend around unrelated nodes",tests.testGraphLinesBendAroundUnrelatedNodes),
            ("Session groups: graph accessibility value describes relations",tests.testGraphAccessibilityValueDescribesRelations),
            ("Session groups: graph screen and graph coordinates convert both ways",tests.testGraphScreenAndGraphCoordinatesConvertBothWays),
            ("Session groups: graph zoom keeps the point under the pointer",tests.testGraphZoomKeepsThePointUnderThePointer),
            ("Session groups: graph fit keeps the whole graph or the leader in view",tests.testGraphFitKeepsTheWholeGraphOrTheLeaderInView),
            ("Session groups: graph pan keeps part of the graph in view",tests.testGraphPanKeepsPartOfTheGraphInView),
            ("Session groups: graph node size follows message steps",tests.testGraphNodeSizeFollowsMessageSteps),
            ("Session groups: graph layout makes room for large nodes",tests.testGraphLayoutMakesRoomForLargeNodes),
            ("Session groups: graph radial layout keeps subtrees in sectors without overlap",tests.testGraphRadialLayoutKeepsSubtreesInSectorsWithoutOverlap),
            ("Session groups: graph matrix counts sent and received records",tests.testGraphMatrixCountsSentAndReceivedRecords),
            ("Session groups: graph matrix keyboard moves between cells and headers",tests.testGraphMatrixKeyboardMovesBetweenCellsAndHeaders),
            ("Session groups: a stalled message notifies its sender once",tests.testStalledGroupMessageNotifiesItsSenderOnce),
            ("Session groups: messages for a removed member are kept and reported",tests.testMessagesForRemovedMemberAreKeptAndReported),
            ("Session groups: Claude original reply without MCP",tests.testGroupClaudeReplyWithoutMCP),
            ("Session subgroups: verified leadership and isolated dissolution",tests.testManagedSubgroupLifecycle),
            ("File protection: project configuration edits use operation targets",tests.testProjectSettingsEditsUseOperationTargets),
            ("File protection: Codex command screen deletion targets and incomplete rows", tests.testCodexCommandScreenDeletionTargets),
            ("File protection: delete requests and original permission review",tests.testFileDeletionAndOriginalReview),
            ("Deletion guard table", tests.checkDeletionGuardTable),
            ("Deletion guard session context: actual filesystem symlink leaves and parents", tests.testGuardFilesystemWorktreeAliases),
            ("Deletion guard session context: hooks and screen use live neighbors", tests.testGuardSessionConsumers),
            ("Deletion guard audit: screen occurrences and previous safety state", tests.testDeletionGuardAuditScreenOccurrencesAndLegacyState),
            ("Deletion guard audit: Claude replay and older receipts", tests.testDeletionGuardAuditHookIdentityAndLegacyReceipt),
            ("Deletion guard audit: restored policy follows the recorded rule", tests.testDeletionGuardAuditDecodesPolicyFromRule),
            ("Deletion guard audit: agy tool call identities", tests.testDeletionGuardAuditAgyToolIdentifiers),
            ("Session groups: inbox migration and concurrent delivery claims",tests.testInboxMigrationAndConcurrentClaims),
            ("Session groups: leader unblocks a member inbox in delivery order",tests.testLeaderUnblocksMemberInbox),
            ("Session groups: summary mailbox pages and receipts",tests.testSummaryMailboxPagesAndReceipts),
            ("Session groups: completion reports require recipient ACK",tests.testGroupReportRequiresRecipientAcknowledgement),
            ("Session groups: corrupt mailbox never accepts or deletes messages",tests.testGroupMailboxRefusesCorruptStorage),
            ("Session groups: Claude composer separates custom status from drafts",tests.testClaudeMailboxComposerSeparatesCustomStatusFromDrafts),
            ("Session groups: transient terminal reads recheck the original member and return live output", tests.testGroupTerminalReadRecoversWithoutChangingTarget),
            ("Session groups: Claude mailbox retries after busy with custom status",tests.testGroupClaudeMailboxCustomStatus),
            ("Session groups: mailbox retries admission and preserves idle across draft and IPC recovery", tests.testGroupMailboxAdmissionAndRecovery),
            ("Session groups: held message waits for recipient idle without a hook",tests.testGroupMailboxWaitsForRecipientIdleWithoutHook),
            ("Session groups: rename button types the user's request with a receipt",tests.testGroupRenameButtonTypesUserRequestWithReceipt),
            ("Session groups: exact conversation identity validation",tests.testSessionGroupIdentityValidation),
            ("Session groups: Codex leader delegates MCP to verified subagents", tests.testCodexGroupDelegatedMCP),
            ("Session groups: Codex MCP metadata instead of shared PID",tests.testCodexGroupMCPMetadata),
            ("MCP: process language follows UTF-8 environment or macOS preference",tests.testMCPProcessLanguageEnvironment),
            ("Session groups: Codex membership follows conversation across endpoints",tests.testCodexMembershipFollowsConversationAcrossEndpoints),
            ("Session groups: clipped and repeated Codex status requires fresh history",tests.testCodexGroupStatusUsesFreshHistoryWhenFrameClips),
            ("Terminal commands: slash execution requires a CLI receipt",tests.testSlashCommandExecutionReceipt),
            ("Live session settings: validated model variants and commands", tests.testLiveSettingsPlan),
            ("Live session settings: Claude streaming results and exact switch confirmation", tests.testClaudeSettingConfirmation),
            ("Live session settings: only fresh matching results confirm a command", tests.testLiveSettingsReceipts),
            ("Live session settings: original tab, partial results and draft protection", tests.testLiveSettingsInOriginalTab),
            ("Session groups: Codex status used by clear honors input priority",tests.testCodexGroupStatusWaitsForInputCooldownWithoutBypass),
            ("Session groups: rebinding preserves hierarchy",tests.testSessionGroupRebindingPreservesHierarchy),
            ("Session groups: restored leader repairs itself from its original tab",tests.testRestoredLeaderRecoversFromCallingTab),
            ("Session groups: restarted Codex keeps original group membership",tests.testCodexReplacementPreservesGroupRoleAndValidatesTabLifetime),
            ("Session groups: named Codex tabs and repeated status cards",tests.testCodexNamedGroupRefreshAndRepeatedCard),
            ("Session groups: Codex status modal refresh and profile save",tests.testCodexStatusModalRefreshAndSave),
            ("Session groups: Codex ID refresh prefers local history and uses only bound MCP calls",tests.testCodexGroupRefreshPrefersLocalHistoryAndUsesBoundMCP),
            ("Session groups: historical welcome preserves MCP identity and a real reset clears it",tests.testCodexMCPIdentitySurvivesHistoricalWelcomeWithoutLosingResetSafety),
            ("Session groups: Codex status refresh preserves uncertain recovery",tests.testCodexGroupStatusRefreshDuringRecoveryReview),
            ("Session groups: Codex recovery review never bypasses real input",tests.testCodexGroupStatusReviewDoesNotBypassRealInput),
            ("Session groups: Codex discovery preserves work and unfinished input",tests.testCodexGroupDiscoveryPreservesBusyScreensAndDrafts),
            ("Session groups: Codex refresh preserves Claude and rejects ambiguity",tests.testCodexGroupRefreshIsolatedFromClaude),
            ("Session groups: Codex shared MCP identifies group without inventing terminal",tests.testCodexSharedMCPFindsSavedGroupWithoutTerminalGuess),
            ("Session groups: Codex metadata parent directs only its confirmed worker",tests.testCodexMetadataParentCanDirectConfirmedWorker),
            ("Session groups: Codex rejects stale approval binding",tests.testCodexGroupRejectsStaleApprovalBinding),
            ("Session groups: terminal status refresh rejects historical IDs",tests.testSessionGroupTerminalStatusRequiresFreshCard),
            ("Session groups: storage and malformed data preservation",tests.testSessionGroupStoragePreservesInvalidData),
            ("Session groups: live conversation identity and ambiguity",tests.testSessionGroupMatchingRejectsAmbiguousAndChangedConversations),
            ("Session groups: MCP caller isolation and same-agent members",tests.testSessionGroupMCPOnlyReturnsCallersGroupsAndSameAgent),
            ("Session groups: exact binding without thread discovery",tests.testSessionGroupObservationsUseExactBindingWithoutThreadList),
            ("Session groups: stale process revalidation",tests.testSessionGroupObservationRejectsExitedProcess),
            ("Session groups: leader tree validation, moves and legacy files",tests.testSessionGroupTreeValidationAndEdits),
            ("Session groups: reports only the assigned turn, one line",tests.testSessionGroupOrchestrationReportsOnlyTheAssignedTurn),
            ("Session groups: Claude leader resume then clear", tests.testClaudeLeaderResumeThenClear),
            ("Antigravity: four-choice command panel", tests.testAgyFourChoiceCommandPanel),
            ("Antigravity: hook status and tool classification", tests.testAgyHookStatusAndToolClassification),
            ("Background desktop: terminals, developer and security apps are blocked",tests.testBackgroundDesktopPolicyBlocksTerminalsAndSecurityApps),
            ("Background desktop: key names and text strokes",tests.testBackgroundDesktopKeysAndStrokes),
            ("Background desktop: Claude computer use denies only focus-taking actions",tests.testClaudeComputerUseRedirectDeniesOnlyFocusTakingActions),
            ("Background desktop: Codex computer use redirect honors its guard",tests.testCodexDesktopHookDeniesDesktopActionsWithoutAffectingOtherTools),
            ("Background desktop: Codex hook preserves other hooks and trust data",tests.testCodexDesktopHookInstallationPreservesOtherHooks),
            ("Background desktop: MCP returns window captures as image content",tests.testMCPReturnsDesktopCaptureAsImageContent),
            ("Background desktop: Claude hook redirects computer use to background tools",tests.testClaudeComputerUseIsRedirectedToBackgroundTools),
            ("Background desktop live: real apps stay behind (AUTOAPPROVE_LIVE_DESKTOP=1)",tests.testBackgroundDesktopLiveControlKeepsFocus),
            ("Session groups: worker question returns and completion becomes a report",tests.testGroupWorkerQuestionReturnsAndCompletionBecomesReport),
            ("Session groups: eleven-member overview payload", tests.testLargeGroupOverviewPayload),
            ("Session groups: overdue report notice survives restart", tests.testOverdueGroupAssignmentNotifiesOnce),
            ("Session groups: background job oversight",tests.testBackgroundJobOversight),
            ("Session groups: a task turns on worker automatic approval",tests.testGroupTaskTurnsOnWorkerAutomaticApproval),
            ("Session groups: member interrupt only sends Escape to a direct worker with a running turn", tests.testGroupMemberInterrupt),
            ("Session groups: a worker choice question reaches the parent and is answered",tests.testGroupWorkerChoiceQuestionReachesParentAndIsAnswered),
            ("Session groups: deletion review binds one decision to original request", tests.testDeletionReviewBindsOneDecisionToOriginalRequest),
            ("Session groups: scoped deletion reaches the parent and writes once", tests.testGroupDeletionReviewRoutesTheOriginalHookAndWritesOnce),
            ("Session groups: ambiguous Codex execution reports a local approval route", tests.testAmbiguousCodexExecutionReportsLocalApprovalRoute),
            ("Group recovery: urgent permission and priority reply preserve a running Codex Goal",tests.testActiveGoalReceivesUrgentPermissionsWithoutInterrupt),
            ("Session groups: list badges tell leaders from members",tests.testSessionGroupBadgesForSessionLists),
            ("Session groups: session list tree nests members and keeps order",tests.testSessionListTreeNestsGroupsAndKeepsOrder),
            ("Session groups: a task reaches a background Claude without focus and proves submission",tests.testGroupTaskReachesBackgroundClaudeWithoutFocus),
            ("Session restart: Claude and agy model menus use CLI IDs",tests.testRestartModelChoices),
            ("Session restart: command keeps known options only",tests.testSessionRestartCommandKeepsKnownOptionsOnly),
            ("Session restart: process arguments parse only argv",tests.testProcessArgumentsParseOnlyArgv),
            ("Claude registry keeps the conversation for an unknown status",tests.testClaudeRegistryKeepsConversationForUnknownStatus),
            ("MCP recovery: only the reopened session handshake confirms recovery",tests.testMCPRecoveryRequiresInitializationFromReopenedSession),
            ("Session restart: Terminal tabs return to their own shells concurrently",tests.testTerminalRestartsDoNotHoldOtherShells),
            ("Session restart: independent tabs receive Escape before their own shell relaunches",tests.testMultipleRestartsLaunchIndependentShells),
            ("Session restart: exits and reopens the same conversation",tests.testSessionRestartExitsAndReopensTheSameConversation),
            ("Session restart: explicit Codex login interrupts every active conversation before waiting",tests.testExplicitCodexLoginRequestsStopsBeforeWaitingForAnyTurn),
            ("Session restart: a finished Codex switch reports why a later login is not applied",tests.testCompletedCodexTransitionReportsWhyALaterLoginIsNotApplied),
            ("Session restart: a shell-less CLI is left untouched",tests.testSessionRestartLeavesShelllessCLIUntouched),
            ("Session restart: unsupported terminals are refused",tests.testSessionRestartRefusesUnsupportedTerminals),
            ("Session profiles: unrelated TTY aliases preserve restore and ambiguous targets are held", tests.testRestoreAllowsAliasesOnlyOutsideItsTarget),
            ("Session profiles: shell settling, delivery and CLI confirmation", tests.testProfileSettlingDeliveryAndCLIConfirmation),
            ("Session profiles: multiple private files, explicit update, import and restart",tests.testTerminalProfilesMultiplePrivateFilesAndRestart),
            ("Session profiles: model effort and speed round-trip and quoted restoration",tests.testProfileExecutionSettingsRoundTripAndQuotedRestore),
            ("Session profiles: owned settings checkpoint without global guesses",tests.testProfileSettingsReadOwnedCheckpointWithoutGlobalGuessing),
            ("Session profiles: portable group hierarchy, selection and legacy files",tests.testTerminalProfileGroupsSavePortableHierarchyAndSelection),
            ("Session profiles: group receipts reconnect without claiming conversation identity",tests.testTerminalProfileGroupsReconnectReceiptsWithoutClaimingConversation),
            ("Session profiles: stable layout survives stale approval routing and status titles",tests.testProfileLayoutIgnoresHistoricalApprovalRouteAndActivityDecoration),
            ("Session profiles: saved window and tab locate current conversation and settings",tests.testSavedProfileSlotUsesCurrentConversationAndSettings),
            ("Session profiles: fresh native titles repair startup capture and active duplicate detection",tests.testTerminalProfileFreshTabTitleRepairsStartupCaptureAndActiveDeduplication),
            ("Session profiles: unresolved conversations require an explicit new CLI choice",tests.testTerminalProfileSavingRequiresExplicitNewCLISelection),
            ("Session profiles: validated explicit binding and preserved identity failures",tests.testTerminalProfileCaptureUsesValidatedExplicitBindingAndPreservesFailures),
            ("Session profiles: malformed, future, duplicate and unsafe files",tests.testTerminalProfilesRejectMalformedUnsafeAndDuplicateFiles),
            ("Session profiles: restore geometry once and invalidate reused TTYs after a Terminal restart",tests.testProfileRestoresGeometryOnceAndDiscardsPreviousTerminalReceipts),
            ("Session profiles: fixed resume grammar and native host contracts",tests.testTerminalProfileFixedCommandsAndNativeHostContracts),
            ("Session profiles: optional conversation starts CLI and saves separate entries",tests.testTerminalProfileFreshCLICommandsAndPrivateFiles),
            ("Session profiles: passive layout and foreground focus preservation",tests.testTerminalProfileFocusPreservation),
            ("Session profiles: save conversations without requiring Terminal tab positions",tests.testProfileSavingWithUnavailableLayout),
            ("Session profiles: fresh CLI tabs and bounded duplicate launch receipts",tests.testTerminalProfileFreshCLIRestoreKeepsTabsAndReceipts),
            ("Session profiles: duplicate prevention, missing folder and uncertain delivery",tests.testTerminalProfileRestoreDeduplicationAndPartialFailure),
            ("Session profiles: unavailable SSD skips only its own tabs and retries without duplicates",tests.testProfileVolumeReconnect),
            ("Session profiles: recover only the exact Codex root directory and preserve the saved profile",tests.testProfileMovedRootDirectory),
            ("Session profiles: disconnect during preparation and slow disks leave other sessions usable",tests.testProfileVolumeDisconnect),
            ("Account login: independent providers, duplicate rejection and cancellation before private PTY launch", tests.testAccountLoginIsolationAndCancellationDuringPreparation),
            ("Account login: a pending Codex login that cannot be applied is explained beside the finished switch", tests.testPendingCodexLoginFailureIsShownBesideFinishedSwitch),
            ("Session restart: scoped process reads include same-terminal jobs and a moved original PID", tests.testRestartSnapshotIncludesOtherJobsOnTheSameTTY),
            ("Session profiles: targeted background shell consumes the quoted conversation once",tests.testProfileLauncherDeliversToBackgroundShell),
            ("Session profiles: tab confirmation failure never creates a fallback window",tests.testTerminalProfileTabFailureNeverCreatesWindow),
            ("Session profiles: saved slot works without the tab bar and retries stay in its window",tests.testRestoreSavedSlotInOriginalWindow),
            ("Session profiles: uncertain first window preserves siblings and independent windows",tests.testTerminalProfileUncertainWindowDoesNotSplitSiblings),
            ("Session profiles: unconfirmed tab stops only its saved window",tests.testTerminalProfileUnconfirmedTabStopsOnlyItsWindow),
            ("Session profiles: exact identity, explicit daemon picker and stale process",tests.testTerminalProfileCaptureBindsExactConversationsAndRejectsStalePID),
            ("Session profiles: restore skips AX/pickers and save shares fresh conversation lists",tests.testTerminalProfileRestorationSkipsLayoutAndPickersAndSaveSharesLists),
            ("Session profiles: conversation lookup bounds independent reads and shares overlapping requests", tests.testSharedConversationReads),
            ("Session profiles: full named Codex binding excludes ambiguous and preview matches",tests.testCodexProfileNameBindingRequiresUniqueFullNamedConversation),
            ("Session profiles: named daemon conversations persist and resume automatically",tests.testTerminalProfileAutomaticallySavesNamedDaemonConversationsAndResumesThem),
            ("Session profiles: changed native title rejects a stale Codex conversation",tests.testTerminalProfileNamedConversationRejectsChangedNativeTitle),
            ("OS permissions: signed identity and unambiguous requester headlines",tests.testOSPermissionPolicyIdentityAndPromptAttribution),
            ("OS permissions: manual response with AUTO off and durable replay protection",tests.testOSPermissionManualResponseWithoutAutomaticPolicyAndDurableReplayGuard),
            ("OS permissions: manual stale, protected, pause and source validation",tests.testOSPermissionManualResponseRejectsStaleProtectedPausedAndChangedSource),
            ("OS permissions: uncertain manual response cannot retry or auto allow",tests.testOSPermissionManualUncertainResponseCannotBeRetriedOrAutoAllowed),
            ("OS permissions: explicit kinds, app enrollment and session isolation",tests.testOSPermissionDefaultsAndSessionIsolation),
            ("OS permissions: route launched disk requests and recheck before approval",tests.testOSPermissionLaunchedDiskRequestsStayWithOriginalSession),
            ("Group recovery: missing provider ID requires both original process and tab",tests.testGroupPolicyUsesCorroboratedTerminal),
            ("Group recovery: observation grace requires measured IPC delay", tests.testGroupObservationGraceRequiresIPCDelay),
            ("Session groups: unknown mailbox identity requires fresh idle composer", tests.testMailboxUnknownIdentityRequiresIdleCodexComposer),
            ("Group recovery: scoped profile reads share one bounded pool",tests.testSelectedProfileUsesBoundedMetadataReads),
            ("Group recovery: restore checks all receipts in one snapshot",tests.testRestoreChecksAllReceiptsWithOneSnapshot),
            ("Group recovery: nested blocked Goal notifies leader across restart",tests.testGroupGoalNotifiesAncestorBeforeResume),
            ("Group recovery: independent leader resumes after its required wait clears",tests.testRootGoalRecoversAfterDependencyClears),
            ("Group recovery: legacy Goal self-notices leave the pending inbox",tests.testLegacyGoalSelfNoticesLeavePendingInbox),
            ("Goal recovery: native pauses and budget limits are held",tests.testBlockedGoalWithoutAPIErrorIsRecoverable),
            ("Goal recovery: backoff cancellation and restart",tests.testBlockedGoalRecoveryBackoffCancellationAndRestart),
            ("Goal recovery: pending questions pause and opt-out",tests.testConcurrentBlockedRecoveryRespectsQuestionsPauseAndOptOut),
            ("Concurrent observation: overlapping refresh waits for the same discovery",tests.testOverlappingRefreshWaitsForDiscovery),
            ("Concurrent observation: independent hosts and queued selected tabs",tests.testSelectedRefreshRunsAcrossHostsAndKeepsQueuedTabs),
            ("Shared TTY observation: four viewers join an in-flight monitor", tests.testConcurrentMonitorAndViewersShareOneTTYRead),
            ("Shared TTY observation: overlapping group batches read each tab once", tests.testGroupBatchesShareOnlyOverlappingTTYReads),
            ("Shared TTY observation: viewer to monitor reuse and original expiry", tests.testMonitorConsumesRecentViewerFrameOnceAndHonorsExpiry),
            ("Read-only diagnostics: missing historical homes and live recovery shells", tests.testDiagnosticHomesKeepLiveProcessesAndRecoveryShells),
            ("Read-only diagnostics: process-bound threads reject stale clear and journal evidence", tests.testDiagnosticsThreadIdentityRejectsPriorClearAndJournal),
            ("Shared TTY observation: input validation bypasses pending and completed frames", tests.testInputValidationBypassesPendingAndCompletedTTYReads),
            ("Shared TTY observation: recycled PID and TTY reject the previous process", tests.testReusedTTYAndPIDRejectPreviousProcessObservation),
            ("Concurrent observation: reconnect discards the previous read",tests.testReconnectDiscardsOldGenerationAndCompletes),
            ("Concurrent observation: later successful settings win per member and kind",tests.testGroupPolicyEditsRespectSubmissionOrder),
            ("OS permissions: group policy priority during discovery",tests.testGroupPolicyHasPriorityDuringDiscovery),
            ("OS permissions: revoke during approval preparation without consuming request",tests.testPolicyRevocationDuringAutomaticPreparationKeepsRequestPending),
            ("OS permissions: group policy edits preserve session scope and handle offline members",tests.testGroupOSPermissionEditsOnlySelectedKindsAndMembers),
            ("OS permissions: shared controllers are current-request only",tests.testOSPermissionSharedControllersAreOneRequestOnly),
            ("OS permissions: manager setup stays manual without blocking CLI work",tests.testOSPermissionManagerSetupIsManualAndIndependent),
            ("OS permissions: pause, OFF, revocation, typing and original process races",tests.testOSPermissionPauseOffRevocationAndProcessChange),
            ("OS permissions: durable receipts prevent replay after restart",tests.testOSPermissionReceiptsSurviveRestartAndUncertainInput),
            ("OS permissions: settings transition and direct user authentication",tests.testOSPermissionSettingsTransitionAndManualAuthentication),
            ("OS permissions: permission waiting suspends progress and terminal approval",tests.testOSPermissionWaitingStopsProgressInterruptAndTerminalApproval),
            ("OS permissions: last-moment revocation and reused CLI identity",tests.testOSPermissionLastMomentRevocationAndReusedSessionIdentity),
            ("OS permissions: one-request settings scope ends on withdrawal",tests.testOSPermissionOneShotSettingsAndPolicyWithdrawal),
            ("Permission footer: hard wrap, complete dialog and trailing output rejection",tests.testHardWrappedPermissionFooterRetainsWholeDialogAndRejections),
            ("Codex approval reflow: late validation respects pause, OFF and newer question",tests.testApprovalReflowLateValidationCannotOverridePauseDisableOrNewQuestion),
            ("Codex file edits: project configuration diff uses its destination",tests.testBoundCodexProjectConfigDiffApproval),
            ("Codex file edits: connected session uses one visible approval",tests.testBoundCodexFileEditsUseOneVisibleScreenApproval),
            ("Codex file edits: other and uncertain inputs remain guarded",tests.testBoundCodexScreenApprovalRejectsOtherAndUncertainRequests),
            ("Codex file edits: pause, disabled, selection and system guard",tests.testBoundCodexFileEditScreenRespectsPauseSelectionAndSafety),
            ("Codex approval reflow: unknown delivery never refreshes or retries",tests.testApprovalReflowUnknownDeliveryNeverStartsRefreshOrRetry),
            ("Codex approval reflow: cell-wrapped choices and subagent keep one-time scope",tests.testCodexApprovalCellWrappedChoicesAndSubagentPreserveOneTimeScope),
            ("Codex approval reflow: scrolling menu requires one matching live command", tests.testScrollingCodexApprovalRequiresLiveMatchingCommand),
            ("Codex approval reflow: scrolling menu fits three rows without an arrow", tests.testScrollingCodexApprovalWithThreePickerRows),
            ("Codex approval reflow: scrolling view-all command requires the full server argument", tests.testScrollingCodexApprovalWithClippedCommand),
            ("Codex approval reflow: scrolling command accepts adjacent quoted spans only in one argument", tests.testScrollingCodexApprovalDecodesOneQuotedArgument),
            ("Codex approval reflow: scrolling menu and final screen must stay unchanged", tests.testScrollingCodexApprovalChecksVisibleMenuAndFinalFrame),
            ("Codex approval reflow: scrolling approval dispatches only once and respects risk guards", tests.testScrollingCodexApprovalDelivery),
            ("Codex approval reflow: scrolling hidden tail checks risk and revalidates before input", tests.testScrollingCodexApprovalHiddenTail),
            ("Codex approval reflow: Allow reason keeps enclosing command heading",tests.testCodexAllowReasonCannotReplaceTheEnclosingCommandHeading),
            ("Codex approval reflow: clipped, unknown and task choices remain manual",tests.testCodexReflowNeverCompletesClippedUnknownOrTaskChoices),
            ("Codex approval reflow: final validator binds exact command and question",tests.testCodexReflowFinalValidatorStillChecksExactCommandAndQuestion),
            ("Codex approval reflow: fresh original follows a definitive mismatch without an event",tests.testApprovalReflowDefinitiveMismatchReadsFreshOriginalWithoutAnotherEvent),
            ("Codex approval reflow: fresh task question retires a stale permission",tests.testApprovalReflowFreshQuestionRetiresOldPermissionWithoutAnAnswer),
            ("Native typing: answered permission survives composer repaint",tests.testAnsweredPermissionSurvivesManualComposerRepaints),
            ("Native typing: host isolation and physical idle",tests.testNativeTypingActivitySeparatesHostsAndPhysicalIdle),
            ("Native typing: uncertain child permission preserves the saved preference and the next request",tests.testChildApprovalUncertaintyPreservesPreferenceAcrossRestart),
            ("Native typing: foreground and background subagents confirm once in the original native tab",tests.testNativeSubagentApprovalsUseOriginalTab),
            ("Native typing: background child approvals retry unsent input and advance to the named sibling",tests.testBackgroundChildOverlayRetriesOnlyBeforeInput),
            ("Native typing: hidden Terminal confirms the selected Codex child approval without opening its thread",tests.testTerminalChildOverlayConfirmsSelectedOptionWithoutFocus),
            ("Native typing: local input yields without disabling automation",tests.testNativeTypingYieldsApprovalWithoutDisablingAutomation),
            ("Native typing: a bundle-less emulator releases a covered approval without a repaint", tests.testUnbundledForegroundAppReleasesCoveredApproval),
            ("Native typing: input during process validation cancels dispatch",tests.testNativeTypingCancelsApprovalDuringProcessValidation),
            ("Native typing: new work and stable idle release the old receipt",tests.testAnsweredPermissionRetiresOnlyAfterRealResolution),
            ("Local socket: fragmented Unicode, large lines, buffered order and permissions", tests.testLocalSocketFragmentedUnicodeAndBufferedOrdering),
            ("Local socket: malformed and oversized peers, bounded connections and single disconnect", tests.testLocalSocketMalformedOversizedAndBoundedPeers),
            ("Local socket: restart descriptor lifetime and path ownership", tests.testLocalSocketRestartAndPathOwnership),
            ("Screen parsing: Cocoa preparation preserves prompt identity and quoted questions", tests.testCocoaLinePreparationPreservesPromptIdentityAndQuotedQuestions),
            ("Screen parsing: bounded Cocoa suffix retains current and quoted menus", tests.testCocoaBoundedSuffixPreservesCurrentAndQuotedMenus),
            ("Screen parsing: fused Cocoa suffix preserves long trailing blanks and old fence context", tests.testCocoaFusedTrailingBlanksKeepCurrentRequestsAndFenceContext),
            ("Screen parsing: large Cocoa menus preserve normalized fence semantics", tests.testLargeCocoaMenuKeepsNormalizedFenceSemantics),
            ("System safety: mutations, escaped paths and readonly boundaries", tests.testSystemRiskMutationsAndReadOnlyBoundaries),
            ("Claude Bash distinguishes sudo mentions from administrator commands", tests.testClaudeBashSudoMentions),
            ("System safety: candidate search preserves Unicode case folding and barriers", tests.testSystemRiskCandidateSearchPreservesCaseFoldingAndUnicodeBarriers),
            ("System safety: byte compaction preserves control paths and late candidates", tests.testSystemRiskByteCompactionKeepsControlPathsAndLateCandidates),
            ("System safety: local installers are bounded and never executed", tests.testSystemRiskLocalInstallerIsBoundedAndNeverExecuted),
            ("System safety: original composer ownership and submission", tests.testSystemSafetyComposerOwnershipAndSubmission),
            ("System safety: Claude denies without interruption and durably replays", tests.testSystemSafetyClaudeDeniesAndContinuesWithDurableReplay),
            ("System safety: Claude pause, safe manual action and readonly approval", tests.testSystemSafetyClaudePauseManualAndReadOnlyApproval),
            ("System safety: screen redirection, newline and no approval bytes", tests.testSystemSafetyScreenRedirectHandlesNewlineWithoutApproval),
            ("System safety: screen pause and original user drafts", tests.testSystemSafetyScreenPauseAndUserDraftArePreserved),
            ("System safety: uncertain writes never replay after restart", tests.testSystemSafetyScreenUncertainWriteNeverReplaysAfterRestart),
            ("System safety: original PID start and foreground recheck", tests.testSystemSafetyScreenRechecksProcessAndForegroundBeforeGuidance),
            ("System safety: concurrent Claude acknowledgements are request-bound", tests.testSystemSafetyConcurrentClaudeReceiptsMatchTheirOwnRequest),
            ("Codex MCP tool permission: two-choice Allow/Cancel, colors and wrapping", tests.testCodexMCPToolPermissionWithTwoChoices),
            ("Codex MCP tool permission: escaped payloads, JSON and exact Terminal/iTerm delivery", tests.testCodexMCPToolPermissionEscapesAndExactDelivery),
            ("Codex MCP tool permission: concurrent isolation and single use", tests.testCodexMCPToolPermissionConcurrentAndSingleUse),
            ("Codex MCP tool permission: identical AutoApprove calls require separate server items", tests.testIdenticalAutoApproveToolCallsRequireSeparateItems),
            ("Codex MCP tool permission: one Allow per verified AutoApprove call", tests.testIdenticalAutoApproveMenusDispatchOncePerVerifiedCall),
            ("Codex MCP tool permission: Computer Use callbacks and app consent stay scoped", tests.testComputerUseConsent),
            ("Codex MCP tool permission: independent calls in the same turn drain without answering questions", tests.testConcurrentMCPConsent),
            ("Codex one-time Allow: tool scope variants and exact host delivery", tests.testCodexToolPermissionOneTimeAllowVariants),
            ("Codex one-time Allow: Unicode heading whitespace and lookalike rejection", tests.testCodexToolPermissionHeadingWhitespace),
            ("Codex one-time Allow: OFF, pause and single-use automation", tests.testCodexOneTimeAllowAutomationPreservesPolicyAndSingleUse),
            ("Codex terminal input permission: literal escapes survive screen JSON, cells and delivery", tests.testCodexTerminalInputEscapesSurviveScreenAndDelivery),
            ("Codex terminal input permission: complete title, wrapping and literal payload", tests.testCodexTerminalInputPermissionAndWrapping),
            ("Codex terminal input permission: inactive, incomplete and changed requests", tests.testCodexTerminalInputPermissionBoundsAndIdentity),
            ("Codex terminal input permission: concurrent isolation and single use", tests.testCodexTerminalInputApprovalIsolatedAndSingleUse),
            ("OS permissions: web revision rejects revoked, ABA and exited policies",tests.testOSPermissionWebRevisionRejectsStalePolicyAndABARestore),
            ("Web interaction: explicit single/multiple/free-text answers and bounds", tests.testWebQuestionAnswersAreExplicitAndBounded),
            ("Web interaction: MCP ownership, expiry and no default answer", tests.testWebQuestionOwnershipExpiryAndNoDefaultAnswer),
            ("Codex approval: fenced terminal requests explain manual review", tests.testCodexFenceHoldsPreserveReasonAndAudit),
            ("Codex approval: server-verified fenced dialogs approve safely and keep risk guards", tests.testServerVerifiedFencedCodexApprovalAndRiskGuards),
            ("Screen scheduler: transient guard failure and non-Terminal hosts reschedule approval", tests.testTransientGuardFailureAndNonTerminalHostRescheduleApproval),
            ("Approval recovery: static screen after partial process snapshot", tests.testStaticApprovalRecoversPartialProcessSnapshot),
            ("Approval recovery: busy followup reads retain the work transition", tests.testApprovalFollowupRecoversFromBusyRead),
            ("Approval recovery: unconfirmed delivery is audited once without replay", tests.testApprovalFollowupAuditsUnconfirmedDeliveryOnce),
            ("Terminal typing guard: minimized and non-document front windows preserve background approval", tests.testTerminalTypingGuardHandlesNonDocumentAndMinimizedWindows),
            ("Automation IPC: background monitoring covers engine lifetime and wake",tests.testMonitoringActivityFollowsEngineLifetime),
            ("Native typing: cold input worker obtains fresh focus and modifier state",tests.testColdKeyboardSampleOnInputWorker),
            ("Automation IPC: background Terminal process survives registry gaps and rejects stale PIDs",tests.testBackgroundTerminalOwnerFollowsProcessLifetime),
            ("Automation IPC: background Terminal recovery counts only revalidated tabs",tests.testTerminalRecoveryCountsOnlyRevalidatedTabs),
            ("Automation IPC: verified connection recovers after a monitor timeout",tests.testMonitorRecoversVerifiedConnectionAfterTimeout),
            ("Automation IPC: refused monitor preserves approval and delayed monitor preserves viewer",tests.testUnsentMonitorKeepsScheduledApprovalAndDelayedMonitorKeepsViewer),
            ("Automation IPC: session off withdraws its held permission and preserves siblings",tests.testDisablingOneSessionWithdrawsOnlyItsPendingApprovalPermit),
            ("Session profiles: monitor titles follow the original process and expire",tests.testTerminalMonitorTitleOwnershipAndExpiry),
            ("Automation IPC: window refresh preserves another tab input",tests.testWindowRefreshPreservesHostInput),
            ("Automation IPC: layout and complete keyboard sequences take turns",tests.testLayoutAndKeyboardTakeTurns),
            ("Automation IPC: submitted and deferred inputs stay distinct",tests.testInteractiveReadAndInputAdmissionRecover),
            ("Automation IPC: blocked approval resumes without a new screen event",tests.testApprovalRecoversWithoutAnotherScreenEvent),
            ("Automation IPC: permission coalescing and independent cancelled hosts",tests.testPermissionAndCancelledFlights),
            ("Automation IPC: six independent hosts and bounded nested transport deadlines",tests.testIndependentAutomationHostsAndBudgets),
            ("Automation IPC: recovery and input take priority, peers stay FIFO, cancellation drains waiters",tests.testAutomationWaiterPriorityAndCancellation),
            ("Automation IPC: revoked permission invalidates in-flight results and new PIDs recheck",tests.testPermissionInvalidationDuringProbe),
            ("Automation IPC: expired keyboard sample retains user priority",tests.testStaleKeyboardSampleRetainsPriority),
            ("Automation IPC: target-specific keyboard hold diagnostics",tests.testTargetHoldDiagnostics),
            ("Background Codex: confirmed hidden terminals keep working without keyboard timing", tests.testBackgroundTerminalPreservesAutomationWithoutKeyboardTiming),
            ("Background Codex: a reserved answer resumes after focus leaves the original tab", tests.testReservedQuestionResumesWhenUserLeavesTerminal),
            ("Automation IPC: blocked target isolation and late replies",tests.testBlockedAutomationIsolation),
            ("Session profiles: offline history choices and shared list failure",tests.testProfilePickerRecoversSavedRootsAfterListFailure),
            ("Session profiles: save and revalidate original named tabs without window layout",tests.testProfileSaveResolvesOriginalTabsWithoutWindowLayout),
            ("Session profiles: save completes during an occupied Terminal transaction",tests.testProfileSaveCompletesWhileTerminalIsOccupied),
            ("Goal resume: revalidate the owned draft after status footer changes", tests.testBlockedGoalScriptsVerifyTheLifecycleFooter),
            ("Mailbox priority: urgent permission routing and durable interrupt reservations", tests.testMailboxPriorityRoutingAndInterruptReservation),
            ("Group Goal permission: background screen refresh during sibling typing", tests.testGroupGoalPermissionRefreshWhileTypingInAnotherTab),
            ("Group Goal permission: MCP writes respect the worker keyboard target", tests.testCodexGroupGoalPermissionUsesWorkerKeyboardTarget),
            ("Group Goals: native CLI commands and user Goal evidence", tests.testNativeGroupGoalCommandsAndEvidence),
            ("Web interaction: MCP stdio initialization, tool list and errors", tests.testMCPStdioProtocolAndToolErrors),
            ("Web interaction: explicit screen capture, cache, permission and stop", tests.testTestScreenCaptureIsExplicitAndStops),
            ("Discovery: passive neighbor cache filtering and nearby address order", tests.testDiscoveryNeighborHintsAndNearbyOrder),
            ("Web interaction: Claude multiple questions and editing hold", tests.testClaudeWebAnswersMultipleQuestionsAndEditingHold),
            ("Approval recovery: wrapped headings retain identity and active selection", tests.testWrappedPermissionHeadingsKeepRequestIdentity),
            ("Approval recovery: next permission resumes after input completion without another frame", tests.testNextPermissionResumesWhenPreviousInputCompletes),
            ("Approval recovery: consecutive Claude panels tolerate history and reflow", tests.testClaudeConsecutivePanelsAndHistoryReflow),
            ("Approval recovery: confirmed non-write retries without another output event", tests.testConfirmedNonWriteRecoversWithoutAnotherOutputEvent),
            ("Background Codex: only the original Terminal tab is queried",tests.testCodexApprovalFindsOnlyTheOriginalBackgroundTab),
            ("Background Codex: slow title metadata preserves observed permission",tests.testMonitorKeepsContentsWhenOptionalTerminalTitleTimesOut),
            ("Background Codex: a sibling timeout keeps verified command, MCP and question frames", tests.testBackgroundMonitorDeliversCompleteFramesBeforeSiblingTimeout),
            ("Background Codex: a late script cannot write after a proven pre-input timeout", tests.testTerminalTimeoutRetriesOnlyBeforeDispatch),
            ("Background Codex: screen-only Yes/No is answered once while a different tab receives typing", tests.testBackgroundScreenOnlyConfirmation),
            ("Background Codex: the requested answer submits once without focus", tests.testBackgroundBinaryChoiceSubmitsOnlyRequestedAnswer),
            ("Approval recovery: exact Terminal tab works without frontmost app or focus", tests.testApprovalTargetsTabWithoutFrontmostAppOrKeyboardFocus),
            ("Approval recovery: typing in a sibling Terminal tab holds only its own approval", tests.testBackgroundApprovalWhileTypingInAnotherTerminalTab),
            ("Approval recovery: uncertain input is not retried after reflow or resume", tests.testUncertainApprovalDoesNotRetryAfterReflow),
            ("Approval recovery: real terminal cells across widths and clipped heights", tests.testPermissionDetectionAcrossTerminalGridSizes),
            ("Native processes: fresh metadata and original terminal host parity", tests.testNativeProcessMetadataAndOriginalHostParity),
            ("Native processes: agent name prefilter preserves Foundation classification", tests.testProcessAgentNamePrefilterKeepsFoundationClassification),
            ("Native processes: concurrent target and missing-PID reads keep independent values", tests.testConcurrentNativeTargetReadsKeepIndependentValues),
            ("Native processes: start formatting follows process-local timezone changes", tests.testNativeProcessStartFormattingFollowsCurrentTimeZone),
            ("Native processes: filtered ancestor lookup revalidates the complete chain", tests.testFilteredAgentAncestryRevalidatesTheCompleteParentChain),
            ("Native processes: input ancestor chain is bounded fresh and fails closed", tests.testInputAncestorChainIsBoundedFreshAndFailsClosed),
            ("Native processes: input ancestor chain matches fresh kernel records", tests.testNativeInputAncestorChainMatchesFreshProcessRecords),
            ("Native processes: current open files prepare questions without input", tests.testNativeQuestionPreparationUsesCurrentProcessAndOpenFiles),
            ("Native processes: cancellation and missing identity", tests.testNativeProcessCancellationAndMissingIdentity),
            ("Background screen analysis preserves questions, errors, drafts and system safety", tests.testBackgroundScreenAnalysisPreservesQuestionsErrorsAndSafety),
            ("Claude task choices stay manual while confirmations and system safety continue", tests.testClaudeTaskChoicesStayManualWhileConfirmationsContinue),
            ("Claude app approval continues through thirty separately timed requests", tests.testClaudeAppApprovalThenThirtySequentialQuestions),
            ("Automatic Claude questions stay quiet while manual fallback still alerts", tests.testClaudeAutomaticAttentionAndManualFallback),
            ("Claude hook restart, lost response replay and exact identity", tests.testClaudeHookRestartAndExactResponseReplay),
            ("Claude saved responses retain full envelope and acknowledgement validation", tests.testClaudeSavedResponseValidatesWholePayloadAndAcknowledgement),
            ("Claude undecided hooks recheck changed local installer source", tests.testPendingClaudeHookRechecksChangedInstallerSource),
            ("Claude prepared hooks preserve effective session directory safety", tests.testClaudeHookPreparationRespectsEffectiveSessionDirectory),
            ("Claude hook pause, manual response and concurrent isolation", tests.testClaudeHookPauseManualAndConcurrentIsolation),
            ("Claude hook terminal handoff, expiry and PID reuse", tests.testClaudeHookHandoffExpiryAndPIDReuse),
            ("Claude decision and audit rollback together before retry", tests.testClaudeHookDurableSaveFailureAndRetry),
            ("Claude general permission and unsupported question fallback", tests.testClaudeHookGeneralPermissionAndUnsupportedQuestion),
            ("Live Claude hook excludes screen input and rechecks parent exit", tests.testClaudeLiveHookOwnsScreenAndRechecksParent),
            ("Released Claude question takes only its choice screen", tests.testReleasedClaudeQuestionTakesOnlyItsChoiceScreen),
            ("Claude registry verifies process identity and exact background parent", tests.testClaudeRegistryIdentityAndExactParent),
            ("Claude registry: fresh metadata, replacement races and nonfile rejection", tests.testClaudeRegistryPathsKeepFreshMetadataAndRejectNonfiles),
            ("Claude registry: batch timezones and malformed sibling isolation", tests.testClaudeRegistryBatchTimezonesAndMalformedSiblings),
            ("Claude restores existing background questions without replaying old hooks", tests.testClaudeRestoresWaitingBackgroundWithoutAHook),
            ("Claude recovered waiting transitions and unavailable metadata", tests.testClaudeRecoveredWaitingTransitionsAndUnavailableMetadata),
            ("Claude recovered question metadata identity and staleness", tests.testClaudeRecoveryMetadataIdentityAndStaleness),
            ("Background hooks inherit main policy and retain original audit context", tests.testBackgroundHookInheritsMainAndAuditsOrigin),
            ("Grouped concurrent questions, notifications, completions and read persistence", tests.testGroupedQuestionsNoticesAndReadPersistence),
            ("Background first hook, restart, orphan and PID reuse", tests.testBackgroundFirstHookRestartAndParentExit),
            ("Main screen cannot duplicate a background hook response", tests.testParentScreenCannotDuplicateChildHook),
            ("Claude disconnection persists disabled approval and stops on save failure", tests.testClaudeDisconnectionPersistsOffAndRejectsFailedSave),
            ("Exact Korean JSON, independent badges, early-hook preferences and opt-in answer", tests.testKoreanSampleAndPerSessionReadPersistence),
            ("Codex request identity separates commands from wrapping, history and shortcuts", tests.testCodexRequestIdentitySeparatesCommandsFromRendering),
            ("Wrapped final permission options and keyboard hints retain active-dialog validation", tests.testWrappedPermissionOptionsAndFooter),
            ("Wrapped label text that starts with a redirect, arrow or number stays in its option", tests.testWrappedLabelTextMayLookLikeACursorOrAnOption),
            ("Claude Code 2.1.28x prefix, mode and directory choices with the Tab to amend hint", tests.testClaudeCode2128PermissionMenus),
            ("Soft-wrapped terminal composers retain idle and protect drafts at six widths", tests.testSoftWrappedTerminalComposers),
            ("Claude and Codex ready composers with background monitoring", tests.testMonitoringRequiresReadyComposer),
            ("Claude background stop, reminders, new work and final completion", tests.testClaudeMonitoringHookLifecycle),
            ("Session order, identity, discovery and restart persistence", tests.testSessionOrderPersistsAcrossDiscoveryAndRestart),
            ("Session names, notes and colors persist without crossing session identities", tests.testCustomizationPersistsAndStaysInItsSession),
            ("Session customization: native title edits survive late reads on Terminal and iTerm2", tests.testSessionTabTitleTargetsOnlyTheOriginalTab),
            ("Session customization: native title edits reject stale or unconfirmed writes", tests.testSessionTabTitleRejectsStaleOrUnconfirmedEdits),
            ("Session customization reset and original/name/note search", tests.testCustomizationResetAndSearch),
            ("Session customization validation and old snapshot compatibility", tests.testCustomizationValidationAndCompatibility),
            ("Claude final response, duplicate Stop, new work and pause", tests.testClaudeCompletionLifecycle),
            ("Claude background work, scheduled follow-ups and unanswered questions", tests.testClaudeIncompleteStopDoesNotNotify),
            ("Codex completion baseline, short turns and failed or interrupted outcomes", tests.testCodexCompletionBaselineAndOutcomes),
            ("Codex completion read-only history and exact group prompt", tests.testCodexCompletionReadOnlyHistory),
            ("completion lifecycle, question isolation and history recovery", tests.testCodexCompletionEngineAndRecovery),
            ("question reply text, shell literals and exact receipt", tests.testReplyMessageAndReceipt),
            ("Codex questions without server: selected reply reaches the same original terminal", tests.testCodexQuestionReplyWithoutServerUsesOriginal),
            ("Codex questions without server: proven rejection versus uncertain write", tests.testCodexOriginalQuestionReplyFailureAndUnknownReceipt),
            ("Codex questions without server: legacy missing socket is a proven non-write", tests.testLegacyMissingServerReplyIsProvenNonWrite),
            ("Codex questions without server: unavailable queue remains separate from questions", tests.testUnavailableCodexQueueDoesNotBlockQuestionsOrReadServer),
            ("Terminal choices: current menus, wrapping, permission exclusion and bounds", tests.testTerminalChoiceDetectionAndBounds),
            ("Terminal choices: native preflight preserves Unicode spaces and long blank tails", tests.testTerminalChoicePreflightKeepsUnicodeSpacingAndTrailingBlankRows),
            ("Terminal choices: exact frame, manual pause, single use and restart", tests.testTerminalChoiceExactFrameSingleUseAndRestart),
            ("Terminal choices: uncertain writes cannot repeat", tests.testTerminalChoiceUncertainWriteCannotRepeat),
            ("Terminal choices: repeated focus collisions stop even with no confirmation delay", tests.testTerminalChoiceFocusCollisionStopsAtFive),
            ("Terminal choices: Codex question tabs submit digits without an extra Enter", tests.testCodexInteractiveChoiceAdvancesWithoutExtraEnter),
            ("explicit question response, durable audit and duplicate prevention", tests.testQuestionReplyAuditAndDuplicateProtection),
            ("uncertain question response and restart reservation", tests.testQuestionReplyUncertainAndPreflightFailure),
            ("question response requires correct thread and saved audit", tests.testQuestionReplyRequiresCorrectThreadAndSavedAudit),
            ("automatic Yes waits five seconds per question and survives repeated reads without resending", tests.testAutomaticQuestionReplyWaitsFiveSecondsPerQuestion),
            ("automatic English/Korean Allow preserves the one-time label after five seconds", tests.testAutomaticAllowQuestionReply),
            ("automatic question response cancellation, manual answer, new content and resume", tests.testAutomaticQuestionReplyCancellationAndResume),
            ("automatic question responses revalidate authorization and content after preflight", tests.testAutomaticQuestionReplyRevalidatesAfterPreparation),
            ("automatic question response failures, durable audit and restart protection", tests.testAutomaticQuestionReplyFailuresAreNotRetried),
            ("editing and individual cancellation stop automation across polling, resume and restart", tests.testQuestionDraftAndIndividualCancellationPersist),
            ("restored history, duplicate titles, unquoted answers and root changes remain manual", tests.testQuestionHistoryGuardsAutomaticResponses),
            ("fresh transport history blocks automatic answers while preserving manual responses", tests.testAutomaticReplyHonorsFreshTransportHistory),
            ("Codex async queue and exact, partial, ambiguous answer resolution", tests.testCodexQuestionResolution),
            ("Codex queued questions: exact structured reply identity", tests.testCodexStructuredQuestionRepliesMatchExactItemAndIndex),
            ("Bound Codex questions: healthy sessions return despite a slow original server", tests.testBoundCodexQuestionCollectionIsolatesSlowSessions),
            ("Bound Codex questions: cancelled calls keep the physical socket limit", tests.testBoundCodexQuestionCollectionBoundsCancelledWork),
            ("Bound Codex questions: writer timeout and cancellation preserve the active owner", tests.testCodexQuestionWriterWaitExpiresWithoutStealingOwner),
            ("Codex queued questions: bound server history without rollout", tests.testCodexServerBoundQuestionsWithoutOpenRollout),
            ("Process identity: cached start-time formatting preserves concurrent results", tests.testTTYProcessStartFormattingIsStableUnderConcurrentReads),
            ("Codex root-thread binding excludes children and ambiguous processes", tests.testCodexThreadBinding),
            ("concurrent question alerts, errors, dismissal and session exit", tests.testConcurrentCodexAttentionAndDismissal),
            ("varied yes/no questions, exact labels and ambiguous alternatives", tests.testYesNoConfirmationSelection),
            ("confirmation menus never choose tasks or multiple answers", tests.testConfirmationMenusNeverChooseTasksOrMultipleAnswers),
            ("Permission cleanup: ASCII identities preserve hint order and task rejection", tests.testPermissionCleanupKeepsASCIIHintOrderAndTaskRejection),
            ("Allow, Deny and Don't allow labels preserve one-time scope", tests.testAllowConfirmationLabels),
            ("Codex tool permission columns, Cancel, wrapping and active-dialog guards", tests.testCodexToolPermissionColumnsAndCancellation),
            ("Korean Allow, Always Allow and Deny retain one-time scope and exact labels", tests.testKoreanPermissionLabels),
            ("Korean permission question hook responses, opt-in, deduplication and audit", tests.testKoreanPermissionHookResponseAndAudit),
            ("repeated permission variants preserve the current-request answer", tests.testRepeatedPermissionChoicesPreferCurrentRequest),
            ("repeated permissions never select different tasks or ambiguous answers", tests.testRepeatedPermissionChoicesRejectDifferentDecisions),
            ("Claude and Codex permission variants, wrapped labels and active selection", tests.testBothAgentsRecognizeRepeatedPermissionVariants),
            ("Claude question hook output, cross-event deduplication and saved answer", tests.testYesNoConfirmationHookAndAudit),
            ("question responses require enrollment, resume and the correct session", tests.testYesNoConfirmationOptInAndPause),
            ("question response requires a durable audit", tests.testYesNoConfirmationRequiresSavedAudit),
            ("manual attention, duplicate polling, resolution and repeated questions", tests.testAttentionLifecycle),
            ("Attention counts and existence preserve safety, exact keys, grouping and lifecycle", tests.testAttentionCountsAndExistencePreserveCandidateLifecycle),
            ("Deletion hold and block each project one attention request in Codex and Claude", tests.testDeletionHoldAndBlockShowOneAttentionRequest),
            ("Attention terminal fallback keeps exact keys and canonical queued-title deduplication", tests.testAttentionTerminalFallbackKeepsExactKeysAndCanonicalDeduplication),
            ("notification opens exact live session only", tests.testAttentionTarget),
            ("three-choice question survives Claude reminders and notifies once", tests.testThreeChoiceAttention),
            ("durable audit history, filtering, pagination and result updates", tests.testAuditHistoryQueries),
            ("full hook request and project survive session exit and restart", tests.testAuditContextSurvivesSession),
            ("reveal exact Terminal tab, minimized restoration and closed-tab isolation", tests.testTerminalRevealTarget),
            ("iTerm2, Orca, multiplexers, forks and nested PTYs identify their host", tests.testTerminalHostIdentification),
            ("iTerm2 visible rows, foreground job check, reveal and permission errors", tests.testITermScriptingContract),
            ("Codex sub-agent approvals in the parent overlay and clipped long requests", tests.testCodexSubAgentAndClippedApprovals),
            ("long commands and canonical Unicode dialogs", tests.testLongPermissionAndCanonicalUnicode),
            ("interactive question menus versus approval and stale text", tests.testQuestionMenus),
            ("CLI errors: all error kinds, unknown provider wording and history keep retrying beyond backoff", tests.testAllCLIErrorCellsKeepRetrying),
            ("CLI errors: transport recovery preserves the current question until later user progress", tests.testTransportRetryPreservesCurrentQuestion),
            ("CLI errors: definite non-writes retry beyond three failures and recover when input returns", tests.testRecoveryKeepsRetryingDefiniteNonWrites),
            ("CLI errors: proven rejected writes retry while ambiguous delivery remains single-use", tests.testRecoveryRetriesRejectedWritesButPreservesUnknownResults),
            ("CLI errors: a new failed root turn retries an identical viewport across app restart", tests.testIdenticalErrorUsesNewFailedRootTurnAcrossRestart),
            ("CLI errors: authoritative new failure resolves an uncertain previous delivery without replay", tests.testUncertainRecoveryContinuesAfterAuthoritativeNewFailure),
            ("CLI interruption detection rejects drafts, busy frames and historical errors", tests.testSessionInterruptionDetection),
            ("CLI recovery recognizes varied errors and preserves explicit account failures", tests.testRecoverableErrorVariantsAndAccountFailurePrecedence),
            ("CLI failures notify once and remain visible after process exit", tests.testInterruptionNotificationKeepsEndedFailureAndDeduplicates),
            ("Codex and Claude recover in the original CLI without replaying uncertain writes after restart", tests.testTransientRecoverySupportsClaudeAndPersistsUncertainWrites),
            ("Exited CLI recovery requires exact conversation, idle shell and original process identity", tests.testExitedRecoveryRequiresExactConversationAndIdleOriginalShell),
            ("Exited Codex without saved home never borrows another login",tests.testExitedCodexWithoutHomeDoesNotBorrowAnotherLogin),
            ("Exited Claude resumes in its original shell and app restart cannot replay the launch", tests.testExitedRecoveryRestoresExactConversationAndNeverReplays),
            ("CLI errors: exited recovery retries past three definite non-writes in the original shell", tests.testExitedRecoveryRetriesPastThreeNonWrites),
            ("Claude StopFailure migration preserves enabled hooks and user removals", tests.testStopFailureHookMigrationPreservesUserHooks),
            ("Claude StopFailure reports an API failure and clears only after real user progress", tests.testClaudeStopFailurePublishesAnErrorAndClearsOnUserProgress),
            ("Claude question content and permission screen fallback", tests.testHookQuestionAndScreenFallback),
            ("permission dialogs and false positives", tests.testCompletePromptAndFalsePositives),
            ("Claude dialog selection", tests.testClaudePromptAndDifferentSelection),
            ("process identity and child filtering", tests.testDiscoveryKeepsIdentityAndFiltersSubprocesses),
            ("only Claude/Codex terminals enter the inventory", tests.testOrdinaryTerminalsAreExcluded),
            ("agent exit excludes ordinary shells and idle counts", tests.testAgentExitDoesNotExposeShellOrCountItAsIdle),
            ("ready composer versus quiet work and unknown screens", tests.testActivityNeedsAReadyComposerNotSilence),
            ("activity hints preserve Unicode words and real drafts", tests.testActivityHintsPreserveUnicodeWordsAndRealDrafts),
            ("stable idle confirmation and new screen generations", tests.testIdleConfirmationAndGenerationChange),
            ("idle duration, work transition, connection loss", tests.testEngineClearsIdleOnWorkAndDisconnection),
            ("Claude idle events and new input", tests.testHookIdleResetsOnNewInput),
            ("early hook preserves enrollment after restart", tests.testHookBeforeDiscoveryRestoresEnrollment),
            ("enrollment, pause, duplicate requests, isolation", tests.testHookRequiresEnrollmentHonorsPauseAndDoesNotReplay),
            ("discovery capability and process exit", tests.testDiscoveryDoesNotClaimControlAndEndsMissingSessions),
            ("hook installation preserves settings", tests.testHookInstallPreservesOtherSettingsAndIsIdempotent),
            ("Hook relocation: same home, existing or missing build, backup and idempotence",tests.testHookRelocationMovesSameHomeWithBackupAndIdempotence),
            ("Hook relocation: foreign, disabled and noncanonical commands remain untouched",tests.testHookRelocationKeepsForeignDisabledAndNoncanonicalCommands),
            ("Hook relocation: startup scopes repair to engine home",tests.testHookRelocationStartupScopesToEngineHome),
            ("SQLite persistence", tests.testAuditPersistsSettingsAndEvents),
            ("disconnected controls and reveal capability", tests.testDisconnectedEnrollmentCanBeDisabled),
            ("Approval recovery: bound Codex command uses visible screen approval", tests.testBoundCodexCommandUsesVisibleScreenApproval),
            ("Approval recovery: computer use field submission uses return without text paste", tests.testComputerUseFieldSubmissionUsesReturnWithoutTextPaste),
            ("Approval recovery: computer use followup discards paused or disabled read", tests.testComputerUseFollowupDiscardsPausedOrDisabledRead),
            ("Approval recovery: computer use followup never replays without resolution", tests.testComputerUseFollowupNeverReplaysWithoutResolution),
            ("Approval recovery: computer use same permission after fast confirmed transition", tests.testComputerUseSamePermissionAfterFastConfirmedTransition),
            ("Terminal and discovery: padded bare process names and nested PT ys", tests.testPaddedBareProcessNamesAndNestedPTYs),
            ("Terminal and discovery: prompt line normalization preserves newlines and canonical text", tests.testPromptLineNormalizationPreservesNewlinesAndCanonicalText),
            ("Terminal and discovery: Terminal permission failure is not hidden", tests.testTerminalPermissionFailureIsNotHidden),
            ("Terminal and discovery: Terminal scripting contract and partial failure", tests.testTerminalScriptingContractAndPartialFailure),
            ("Attention: attention notification deadlines avoid polling and preserve elapsed delay", tests.testAttentionNotificationDeadlinesAvoidPollingAndPreserveElapsedDelay),
            ("Attention: question notification delay persistence and validation", tests.testQuestionNotificationDelayPersistenceAndValidation),
            ("Automatic questions: automatic model question retains original label", tests.testAutomaticModelQuestionRetainsOriginalLabel),
            ("Capacity recovery: capacity cell prefix preserves Goal and error fields", tests.testCapacityCellPrefixPreservesGoalAndErrorFields),
            ("Capacity recovery: capacity retry continues beyond backoff schedule", tests.testCapacityRetryContinuesBeyondBackoffSchedule),
            ("Capacity recovery: capacity retry with historical questions", tests.testCapacityRetryWithHistoricalQuestions),
            ("Capacity recovery: Codex capacity resume runs", tests.testCodexCapacityResumeRuns),
            ("Capacity recovery: Codex capacity stop detection", tests.testCodexCapacityStopDetection),
            ("Capacity recovery: Codex resume scripts type then submit", tests.testCodexResumeScriptsTypeThenSubmit),
            ("Claude parent: parent grouping and read save failures", tests.testParentGroupingAndReadSaveFailures),
            ("Screen parsing: Cocoa normalization retains Unicode boundaries and current dialogs", tests.testCocoaNormalizationRetainsUnicodeBoundariesAndCurrentDialogs),
            ("Codex history: Codex history contention and recovery", tests.testCodexHistoryContentionAndRecovery),
            ("Codex history: Codex history failure classification", tests.testCodexHistoryFailureClassification),
            ("Codex history: Codex progress history token is bound to exact thread", tests.testCodexProgressHistoryTokenIsBoundToExactThread),
            ("Codex history: Codex question and completion errors stay independent", tests.testCodexQuestionAndCompletionErrorsStayIndependent),
            ("Codex questions: Codex history compact cache matches raw decisions and old edits", tests.testCodexHistoryCompactCacheMatchesRawDecisionsAndOldEdits),
            ("Codex questions: Codex history read only and incremental", tests.testCodexHistoryReadOnlyAndIncremental),
            ("Codex questions: Terminal title contract", tests.testTerminalTitleContract),
            ("Goal recovery: plain recovery can transition to Goal resume without replaying either", tests.testPlainRecoveryCanTransitionToGoalResumeWithoutReplayingEither),
            ("Monitoring: idle readiness ignores changes outside visible tail", tests.testIdleReadinessIgnoresChangesOutsideVisibleTail),
            ("Monitoring: monitoring session lifecycle and compatibility", tests.testMonitoringSessionLifecycleAndCompatibility),
            ("Monitoring: monitoring tracks readiness across output changes", tests.testMonitoringTracksReadinessAcrossOutputChanges),
            ("Performance: background parent lookup avoids unrelated session walk", tests.testBackgroundParentLookupAvoidsUnrelatedSessionWalk),
            ("Performance: background screen results reject changed targets disconnect and cancellation", tests.testBackgroundScreenResultsRejectChangedTargetsDisconnectAndCancellation),
            ("Performance: large screen poll keeps UI responsive and publishes together", tests.testLargeScreenPollKeepsUIResponsiveAndPublishesTogether),
            ("Performance: question duplicate index preserves canonical and thread identity", tests.testQuestionDuplicateIndexPreservesCanonicalAndThreadIdentity),
            ("Performance: repeated screens preserve time generation and changed requests", tests.testRepeatedScreensPreserveTimeGenerationAndChangedRequests),
            ("Performance: repeated web frames bound parsing and keep changed questions", tests.testRepeatedWebFramesBoundParsingAndKeepChangedQuestions),
            ("Performance: screen polls publish together and keep immediate updates", tests.testScreenPollsPublishTogetherAndKeepImmediateUpdates),
            ("Performance: unchanged observations do not publish snapshots", tests.testUnchangedObservationsDoNotPublishSnapshots),
            ("Performance: working directory reads keep valid paths with duplicate and missing PI ds", tests.testWorkingDirectoryReadsKeepValidPathsWithDuplicateAndMissingPIDs),
            ("Remote terminal: cold initial Terminal reads fresh text before presentation", tests.testColdInitialTerminalReadsFreshTextBeforePresentation),
            ("Remote terminal: command runner exit timeout and concurrent pipes", tests.testCommandRunnerExitTimeoutAndConcurrentPipes),
            ("Remote terminal: foreign screen frames keep exact Unicode and cache native UTF8", tests.testForeignScreenFramesKeepExactUnicodeAndCacheNativeUTF8),
            ("Remote terminal: initial Terminal honors every injected identity field", tests.testInitialTerminalHonorsEveryInjectedIdentityField),
            ("Remote terminal: initial Terminal rejects changed original process", tests.testInitialTerminalRejectsChangedOriginalProcess),
            ("Remote terminal: initial Terminal reuses only verified recent monitor", tests.testInitialTerminalReusesOnlyVerifiedRecentMonitor),
            ("Remote terminal: native presentation and cursor preserve original input", tests.testNativePresentationAndCursorPreserveOriginalInput),
            ("Remote terminal: native text snapshot keeps Codex cursor on same viewport", tests.testNativeTextSnapshotKeepsCodexCursorOnSameViewport),
            ("Remote terminal: Orca read pruning preserves original incarnation and cached observation", tests.testOrcaReadPruningPreservesOriginalIncarnationAndCachedObservation),
            ("Remote terminal: remote frame character budget preserves foreign and Unicode output", tests.testRemoteFrameCharacterBudgetPreservesForeignAndUnicodeOutput),
            ("Remote terminal: remote HTTP bounds origin and private addresses", tests.testRemoteHTTPBoundsOriginAndPrivateAddresses),
            ("Remote terminal: remote input serializes native approval", tests.testRemoteInputSerializesNativeApproval),
            ("Remote terminal: remote original Terminal attributes and color only frames", tests.testRemoteOriginalTerminalAttributesAndColorOnlyFrames),
            ("Remote terminal: remote preferred peer address keeps shared wi fi route", tests.testRemotePreferredPeerAddressKeepsSharedWiFiRoute),
            ("Remote terminal: remote read pruning preserves pending consumers and fresh cache", tests.testRemoteReadPruningPreservesPendingConsumersAndFreshCache),
            ("Remote terminal: remote relay with automatic approval and changed output", tests.testRemoteRelayWithAutomaticApprovalAndChangedOutput),
            ("Remote terminal: remote Terminal coalescing expiry and conditional payload", tests.testRemoteTerminalCoalescingExpiryAndConditionalPayload),
            ("Remote terminal: remote Terminal exact target stale frame and durable receipt", tests.testRemoteTerminalExactTargetStaleFrameAndDurableReceipt),
            ("Remote terminal: remote Terminal read stops at exact target", tests.testRemoteTerminalReadStopsAtExactTarget),
            ("Remote terminal: remote Terminal script validation and keys", tests.testRemoteTerminalScriptValidationAndKeys),
            ("Codex diagnostics: a slow home cannot block healthy servers", tests.testSlowDiagnosticHomeCannotBlockHealthyServer),
            ("Codex diagnostics: kernel identity must match the discovered process", tests.testDiagnosticExecutableRequiresSameKernelProcess),
            ("Remote terminal: targeted original process read matches discovery", tests.testTargetedOriginalProcessReadMatchesDiscovery),
            ("Remote terminal: text Terminal checks only required permissions", tests.testTextTerminalChecksOnlyRequiredPermissions),
            ("Approval recognition: Terminal approval validation", tests.testTerminalApprovalValidation),
            ("Approval recognition: Terminal connection lifecycle", tests.testTerminalConnectionLifecycle),
            ("Session customization: customization failure does not publish or revive sessions", tests.testCustomizationFailureDoesNotPublishOrReviveSessions),
            ("Session inbox: Claude daemon PTY has distinct host", tests.testClaudeDaemonPTYHasDistinctHost),
            ("Session inbox: inbox debounce read and new occurrences", tests.testInboxDebounceReadAndNewOccurrences),
            ("Session inbox: inbox read failure preserves badge", tests.testInboxReadFailurePreservesBadge),
            ("Session inbox: inbox restores read receipts before observation", tests.testInboxRestoresReadReceiptsBeforeObservation),
            ("Session inbox: interruption read failure does not hide the error", tests.testInterruptionReadFailureDoesNotHideTheError),
            ("Session inbox: interruption read survives stale exit cache and rejects new errors", tests.testInterruptionReadSurvivesStaleExitCacheAndRejectsNewErrors),
            ("Session inbox: legacy interruption receipt restores only the exact episode", tests.testLegacyInterruptionReceiptRestoresOnlyTheExactEpisode),
            ("Session recovery: compact inventory defers audit without losing exact history", tests.testCompactInventoryDefersAuditWithoutLosingExactHistory),
            ("Session recovery: discovery recovery uses latest snapshot and exact original", tests.testDiscoveryRecoveryUsesLatestSnapshotAndExactOriginal),
            ("Session recovery: Goal failure recovery uses lifecycle command", tests.testGoalFailureRecoveryUsesLifecycleCommand),
            ("Session recovery: Goal recovery retires numeric approval and audits actual command", tests.testGoalRecoveryRetiresNumericApprovalAndAuditsActualCommand),
            ("Session recovery: normal exit does not restart and empty recovery schedule is safe", tests.testNormalExitDoesNotRestartAndEmptyRecoveryScheduleIsSafe),
            ("Session order: filtered and multiple session moves", tests.testFilteredAndMultipleSessionMoves),
            ("Session order: session move rejects stale and invalid rows", tests.testSessionMoveRejectsStaleAndInvalidRows),
            ("Session order: session order save failure and damaged preference", tests.testSessionOrderSaveFailureAndDamagedPreference),
            ("Terminal hosts: launch environment keeps only Terminal identity", tests.testLaunchEnvironmentKeepsOnlyTerminalIdentity),
            ("Terminal hosts: Orca command contract", tests.testOrcaCommandContract),
            ("Terminal hosts: screen host connections are independent", tests.testScreenHostConnectionsAreIndependent),
            ("Terminal reveal: Terminal highlight coordinates", tests.testTerminalHighlightCoordinates),
            ("Terminal metadata: native window selection and layout reject moving tabs", tests.testNativeWindowMetadataFollowsStableLayout),
            ("Terminal reveal: Terminal metadata never measures or changes windows", tests.testTerminalMetadataNeverMeasuresOrChangesWindows),
        ]
#if DEBUG
        cases.insert(contentsOf: [
            ("Session reliability: passive observation, pinned and automatic roots", tests.testIsolatedConversationTransitions),
            ("Session reliability: explicit switch reconnects only the verified replacement tab", tests.testCodexSwitchReconnection),
            ("Session reliability: consecutive approvals and original waiting owner", tests.testApprovalContinuityAndOwnership),
            ("Session reliability: loaded process evidence without a title", tests.testBackgroundIDWithoutTitle),
            ("Session reliability: chronological audit cursor and matching filters", tests.testAuditClassificationAndSeek),
            ("Session reliability: late Claude and Antigravity callbacks remain retired", tests.testRetiredProviderHooks),
            ("Session reliability: a fresh wake skips older flights", tests.testWakeSkipsOldFlight),
            ("Session reliability: shared budget and cancellation", tests.testMetadataBudgetAndCancellation),
            ("Automation IPC: hidden Terminal tabs keep exact routing when moved or closed", tests.testTerminalDirectoryRouting),
            ("Session profiles: grouped identity reads proceed during a delayed tab inventory", tests.testHiddenTabObservation),
            ("Session directory changes: overlap, independent cancellation and fresh verification", tests.testSharedMetadataReads),
            ("Session groups: indexed overdue receipts and absent senders", tests.testIndexedDeliveryQueries),
            ("Session directory changes: share the index and bound parallel reads within a single home", tests.testParallelDirectoryObservation),
            ("Session groups: status recovery mailbox identity never opens a modal", tests.testMailboxDoesNotOpenStatus),
            ("Session groups: automatic tab recovery rechecks a failed clear without another write", tests.testCodexRecheckAfterInconclusiveClear),
            ("Session groups: automatic tab recovery reads spaced Codex model names", tests.testCodexSpacedModelStatus),
            ("Session groups: automatic tab recovery follows a new conversation and restores the composer", tests.testAutomaticTabConversationRecovery),
            ("Session groups: automatic tab recovery resumes unsent messages exactly once", tests.testAutomaticTabConversationDelivery),
            ("Session groups: automatic tab recovery protects input, duplicate identities and ambiguous reads", tests.testAutomaticTabConversationLimits),
            ("Session profiles: background status opens and restores only its own Codex modal", tests.testProfileBackgroundStatusLifecycle),
            ("Session profiles: background status restores the composer after profile cancellation", tests.testProfileCancellationRestoresWelcome),
            ("Session profiles: background status after clear ignores retired title and rollout", tests.testProfileClearRetiredTitle),
            ("Session groups: status recovery rechecks repaint, process and delivery", tests.testStatusRepaintDuringDismissal),
            ("Session groups: status recovery after clear rechecks refused navigation and Escape", tests.testClearStatusRestorationAfterRefusedInput),
            ("Session groups: status recovery leader dismisses only visible Codex status", tests.testLeaderDismissesOnlyVisibleStatus),
            ("Session groups: member interrupt protects Codex and Antigravity composers and targets one tab", tests.testGroupInterruptInput),
            ("Session groups: background member clear verifies both Codex status modals without focus", tests.testMCPMemberClearBackgroundStatusModal),
            ("Session groups: resumed Codex clear keeps the parent shell and verified tab without status input", tests.testResumedCodexClearKeepsTabProof),
            ("Session groups: background member clear keys require an exact modal and original tab", tests.testBackgroundStatusKeysRequireOriginalModal),
            ("Session groups: background member clear recognizes compact Codex warnings without accepting drafts", tests.testGroupClearCompactWarningFooter),
            ("Session groups: completed clear restores only matching queued assignments after restart", tests.testCompletedGroupClearRestoresQueue),
            ("Session groups: delayed clear requires fresh unambiguous evidence on the original tab", tests.testDelayedGroupClearProof),
            ("Antigravity: single-use screen delivery", tests.testAgySingleUseScreenDelivery),
            ("Antigravity: unclean crash recovery and DB startup", tests.testAgyUncleanCrashRecoveryAndDatabaseStartup),
            ("Screen scheduler: cancellation releases only the owned reservation", tests.testCancelledScreenReservationReleasesOnlyItsToken),
            ("Screen scheduler: system wake reschedules parked approvals", tests.testWakeReschedulesParkedScreenApproval),
            ("Native typing: Terminal yields across repaints and resumes once after idle", tests.testTerminalTypingParksUntilQuietAcrossRepaints),
            ("Native typing: Terminal eventually notices a tab switch during continuous typing", tests.testTerminalSelectionChangesDuringContinuousTyping),
            ("Native typing: Terminal dispatch refusals stop at five across draft repaints", tests.testTerminalRefusedDispatchesStopAtFive),
            ("Automation IPC: focus read waits for a monitor and reuses the input slot", tests.testKeyboardTargetReadWaitsForMonitor),
            ("Optimization follow-up: 302 response preserves Location", tests.testRelayRedirectHeaders),
            ("Optimization follow-up: WAL replacement wakes an existing watcher", tests.testMailboxWALReplacement),
            ("Optimization follow-up: paced stream emits consecutive confirmed heartbeats", tests.testPacedHeartbeatDelivery),
            ("Optimization follow-up: session hold publishes independently", tests.testCodexHoldPublication),
            ("Optimization follow-up: one permission probe has no joined waiter", tests.testPermissionObservationStartsQuiet),
            ("Optimization follow-up: legacy receipts recover and survive replay", tests.testLegacyReceiptRecovery),
            ("Optimization follow-up: wrapper identity cache invalidates on replacement", tests.testParentContextValidatesWrappers),
            ("Screen parsing: Cocoa normalization keeps exact rows and source budget", tests.testCocoaNormalizationKeepsExactRowsAndSourceBudget),
            ("Session groups: concurrent identity reads share one fresh observation",tests.testGroupIdentityObservationsCoalesceConcurrentReaders),
            ("Session groups: connection indicator survives idle reads without authorizing delivery", tests.testCodexConnectionIndicatorContinuity),
            ("Session groups: connection indicator forgets conflicts, replacements and clears", tests.testCodexConnectionIndicatorInvalidation),
            ("Session groups: connection indicator separates recent activity from identity", tests.testCodexConnectionIndicatorDiagnostics),
            ("Session groups: Codex mailbox batches preserve order and priority",tests.testCodexMailboxBatchLimits),
            ("Session groups: Codex mailbox submits one verified follow-up without typing",tests.testCodexMailboxWorkingDelivery),
            ("Session groups: Codex mailbox protects drafts and uncertain receipts",tests.testCodexMailboxWorkingHolds),
            ("Session groups: Codex mailbox recovers earlier turns with exact receipts",tests.testCodexMailboxHistoryReceipts),
            ("Session groups: live Codex identity retries missing headers without guessing",tests.testCodexLiveIdentityRetriesOnlyMissingHeaders),
            ("PTY creation: pending admission and stop keep inventory responsive",tests.testPTYCreationAdmissionAndStopDoNotBlockReaders),
            ("PTY creation: cancellation keeps the main actor responsive",tests.testPTYCreationCancellationLeavesMainActorResponsive),
            ("Official Goal: stable identity, live accounting and replacement races",tests.testOfficialGoalIdentityPreservesAccountingAndRejectsReplacement),
            ("Official Goal: recovery intent survives restart without adopting legacy receipts",tests.testGoalIntentSurvivesRestartWithoutReplayingLegacyReceipts),
            ("Official Goal: engine reconciles cold intents and rejects replacements or supersession",tests.testEngineGoalRecoveryReconcilesColdIntentsAndRejectsSupersededGoals),
            ("Codex cohort restart: selected home and portable group roles survive cold capture",tests.testCohortRestartMovesOnlySelectedHomeAndPreservesGroupRoles),
            ("Codex cohort restart: owned helpers survive parent exit without adopting reused PIDs",tests.testCohortProcessFencePreservesAncestryAcrossParentExitAndPIDReuse),
            ("Codex group identity: live conversation parent preserves Claude permissions",tests.testCodexMetadataUsesConversationMatchedLiveParentForClaudePermissions),
            ("Official support: unsupported moves and inventories have no session effects",tests.testOfficialUnsupportedOperationsDoNotContactSessionsOrServers),
            ("Official navigation: pending approval and resolved dialog preserve parent",tests.testOfficialChildNavigationPendingAndResolved),
            ("Official navigation: engine serializes frames and persists uncertain replay stop",tests.testOfficialChildNavigationEngineReservationAndUncertainReplay),
            ("Official navigation: uncertain input and changed source stop further writes",tests.testOfficialChildNavigationStopsOnUncertainAndChangedSource),
            ("Official navigation: exact active request, child composer and picker identity",tests.testOfficialChildNavigationScreenIdentity),
            ("Account login: distinguish signed out, malformed responses and missing proof",tests.testCodexStatusSeparatesSignedOutFromMissing),
            ("Account login: read saved email and workspace once without exporting account identifiers",tests.testCodexSavedLoginUsesOneScopedRead),
            ("Account login: reject conflicting login metadata and notice home changes",tests.testCodexLoginRejectsConflictingAccountMetadata),
            ("Official runtime: native npm resolution preserves environment without wrapper execution",tests.testOfficialNpmResolutionKeepsEnvironmentAndNeverRunsWrapper),
            ("Official runtime: fork replacement preserves home and cannot execute unverified candidates",tests.testOfficialSelectionRejectsForkAndPreservesChosenHome),
            ("Official runtime: account home binding excludes inherited credentials",tests.testAccountRuntimeBindsHomeAndExcludesInheritedAuthentication),
            ("Official runtime: account commands follow the release the daemon runs",tests.testAccountRuntimeFollowsTheReleaseTheDaemonRuns),
            ("Official runtime: a version difference names the server, managed and command versions",tests.testAccountVersionDifferenceNamesTheVersions),
            ("Official runtime: exit launch persistence keeps home without secrets and reads legacy plans",tests.testExitLaunchPersistenceOmitsSecretsAndPreservesLegacyPlans),
            ("Official runtime: pinned digest and launch identity reject self-published replacements",tests.testBundledCodexRuntimeChecksOfficialDigestAndLaunchIdentity),
            ("Official runtime: invalid catalog, links, missing code and changed package metadata",tests.testBundledCodexRuntimeRejectsUnpinnedMetadataLinksAndMissingCode),
            ("Official runtime: profile server identity and literal launch command",tests.testBundledCodexProfileLaunchRequiresMatchingServerAndLiteralCommand),
            ("Official runtime: version spoof cannot execute before signature verification",tests.testProfileLaunchRejectsUnsignedVersionSpoofBeforeExecution),
            ("Codex managed diagnostic: file identity, coalescing and invalidation",tests.testManagedInspectionCoalescesAndRejectsChangedIdentity),
            ("Codex managed diagnostic: running daemon version and effective home feature",tests.testRunningDaemonReportsVersionAndEffectiveHomeFeature),
            ("Session profiles: shell reads the complete one-shot command or dispatch is withdrawn",tests.testProfileShellReadsLongCommandOnce),
            ("Session profiles: batch reuse requires the same attested server process",tests.testProfileBatchReuseRequiresSameServer),
            ("Session profiles: matching official client replaces the bundled preference",tests.testProfileLaunchSelectsMatchingOfficialClient),
            ("Session profiles: official installed CLI works without a bundled runtime",tests.testProfileLaunchWithoutBundleUsesVerifiedInstalledCLI),
            ("Session profiles: only new official conversations bypass unavailable servers",tests.testNewProfileLaunchCanBypassUnavailableServerWithoutResuming),
            ("Session profiles: newly started newer server uses the same attestation",tests.testProfileLaunchAttestsNewerServerAfterStart),
            ("Session profiles: matching bundled server preserves auto-start settings",tests.testProfileLaunchUsesMatchingBundledServerWithoutChangingAutoStart),
            ("Screen parsing: ordinary scrollback stays on its bounded suffix", tests.testOrdinaryScrollbackDoesNotMaterializeTrimmedRows),
            ("Screen parsing: source byte counting reuses bridged line normalization", tests.testScreenAnalysisPreservesSourceUTF8ByteCountAcrossLinePreparation),
            ("Screen parsing: Cocoa UTF-16 chunk boundaries preserve rows and source budgets", tests.testCocoaLinePreparationPreservesUTF16ChunkBoundariesAndSourceBudget),
        ], at: 0)
#endif
        let filterIndex = CommandLine.arguments.firstIndex(of: "--filter")
        let filter = filterIndex.flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil }
        let selected = cases.filter { filter == nil || $0.0.localizedCaseInsensitiveContains(filter!) }
        if selected.isEmpty { print("No matching checks"); exit(1) }
        setvbuf(stdout,nil,_IOLBF,0)
        var failures = 0
        for (name, run) in selected {
            print("CHECK \(name)")
            do { try await run(); print("PASS \(name)") }
            catch { failures += 1; print("FAIL \(name): \(error.localizedDescription)") }
        }
        print("\(selected.count - failures)/\(selected.count) checks passed")
        if failures > 0 { exit(1) }
    }
}
