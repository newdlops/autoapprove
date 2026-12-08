import Foundation
import JavaScriptCore
import AutoApproveCore

extension ApprovalTests {
    static let agyCommandScreen = """
    ● Ran (git status --short) (ctrl+o to expand)

    Command
    ────────────────────────────────────────────────────────────────────────────────

    Requesting permission for:
       git status --short

    Run this command?
    > 1. Yes, run command
      2. Yes, and always allow in this conversation for commands that start with
    'git status'
      3. Yes, and always allow for commands that start with 'git status' (Persist to
    settings.json)
      4. No, cancel

      ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command
    esc to cancel                                             accept-edits · fixture
    """

    static let agySandboxBypassScreen = """
    ● Ran (/usr/bin/swift build --disable-sandbox...) (ctrl+o to expand)

    Command
    ────────────────────────────────────────────────────────────────────────

    Requesting permission for:
       /usr/bin/swift build --disable-sandbox --cache-path
    .build/cache --product AutoApproveApp

    🔓 Allow sandbox bypass for command execution?
    ⚠️ Confirm the command is safe to run outside of the sandbox with full ne

    > 1. Yes, run command
      2. Yes, and always allow in this conversation for commands that start
    with '/usr/bin/swift'
      3. Yes, and always allow for commands that start with '/usr/bin/swift'
    (Persist to settings.json)
      4. No, cancel

      ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command
    esc to cancel                                                    fixture
    """

    static let agyHiddenLinesScreen = """
    ● Ran (echo line_1 echo line_2 echo line_3 echo line_4...) (ctrl+o to expand)

    Command
    ────────────────────────────────────────────────────────────────────────────────

    Requesting permission for:
       echo line_1
       echo line_2
       echo line_3
       echo line_4
       ⋯ (7 lines hidden)

    Run this command?
    > 1. Yes, run command
      2. Yes, and always allow in this conversation for commands that start with
    'echo'
      3. Yes, and always allow for commands that start with 'echo' (Persist to
    settings.json)
      4. No, cancel

      ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command
    esc to cancel                                             accept-edits · fixture
    """

    func testAgyFourChoiceCommandPanel() throws {
        let raw = Self.agyCommandScreen
        try expectEqual(AgyCommandDialog.command(in: raw), "git status --short")
        let compactStatus = raw.replacingOccurrences(of: "esc to cancel                                             accept-edits · fixture", with: "esc to cancel")
        try expectEqual(AgyCommandDialog.command(in: compactStatus), "git status --short")
        let wide = raw.replacingOccurrences(of: "with\n'", with: "with '")
            .replacingOccurrences(of: "Persist to\nsettings", with: "Persist to settings")
        try expectEqual(AgyCommandDialog.command(in: wide), "git status --short")
        let padded = raw.split(separator: "\n", omittingEmptySubsequences: false).map { $0 + "   " }.joined(separator: "\n")
        try expectEqual(AgyCommandDialog.command(in: padded), "git status --short")

        // Chained commands where agy suggests an inner command prefix (`echo`) still parse cleanly.
        let chained = """
        Command
        ────────────────────────────────────────────────────────────────────────────────

        Requesting permission for:
           cd /tmp && echo ok && pwd

        Run this command?
        > 1. Yes, run command
          2. Yes, and always allow in this conversation for commands that start with
        'echo'
          3. Yes, and always allow for commands that start with 'echo' (Persist to
        settings.json)
          4. No, cancel

          ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command
        esc to cancel                                             accept-edits · fixture
        """
        try expectEqual(AgyCommandDialog.command(in: chained), "cd /tmp && echo ok && pwd")

        // Sandbox bypass 4-choice panel with wrapped command and truncated warning line.
        guard let bypass = AgyCommandDialog.parse(Self.agySandboxBypassScreen) else {
            throw AppError.message("Expected parsed sandbox bypass dialog")
        }
        try expectEqual(bypass.scope, "/usr/bin/swift")
        try expectEqual(bypass.visibleLogicalLines, [["/usr/bin/swift build --disable-sandbox --cache-path", ".build/cache --product AutoApproveApp"]])
        try expectEqual(bypass.hiddenLineCount, 0)
        try expect(bypass.sandboxBypass)
        let fullBypassCmd = "/usr/bin/swift build --disable-sandbox --cache-path .build/cache --product AutoApproveApp"
        try expect(AgyTranscript.commandMatchesDialog(fullBypassCmd, visibleLogicalLines: bypass.visibleLogicalLines, hiddenLineCount: 0))
        try expectFalse(AgyTranscript.commandMatchesDialog(fullBypassCmd + " && rm -rf /", visibleLogicalLines: bypass.visibleLogicalLines, hiddenLineCount: 0))

        // Logical newline boundaries must be preserved strictly (never flatten newlines into spaces).
        try expectFalse(AgyTranscript.commandMatchesDialog("echo a\necho b", visibleLogicalLines: [["echo a echo b"]], hiddenLineCount: 0))
        try expectFalse(AgyTranscript.commandMatchesDialog("echo a echo b", visibleLogicalLines: [["echo a"], ["echo b"]], hiddenLineCount: 0))
        try expect(AgyTranscript.commandMatchesDialog("echo a\necho b", visibleLogicalLines: [["echo a"], ["echo b"]], hiddenLineCount: 0))

        // Long 11-line command with hidden lines marker and overflow safety.
        guard let hiddenParsed = AgyCommandDialog.parse(Self.agyHiddenLinesScreen) else {
            throw AppError.message("Expected parsed hidden-lines dialog")
        }
        try expectNil(AgyCommandDialog.command(in: Self.agyHiddenLinesScreen), "Truncated commands require transcript corroboration")
        try expectEqual(hiddenParsed.visibleLogicalLines.count, 4)
        try expectEqual(hiddenParsed.hiddenLineCount, 7)
        try expectFalse(hiddenParsed.sandboxBypass)
        let elevenLines = (1...11).map { "echo line_\($0)" }.joined(separator: "\n")
        let tenLines = (1...10).map { "echo line_\($0)" }.joined(separator: "\n")
        try expect(AgyTranscript.commandMatchesDialog(elevenLines, visibleLogicalLines: hiddenParsed.visibleLogicalLines, hiddenLineCount: 7))
        try expectFalse(AgyTranscript.commandMatchesDialog(tenLines, visibleLogicalLines: hiddenParsed.visibleLogicalLines, hiddenLineCount: 7))
        try expectFalse(AgyTranscript.commandMatchesDialog(elevenLines, visibleLogicalLines: hiddenParsed.visibleLogicalLines, hiddenLineCount: Int.max))
        let overflowHidden = Self.agyHiddenLinesScreen.replacingOccurrences(of: "7 lines hidden", with: "99999999999999999999 lines hidden")
        try expectNil(AgyCommandDialog.parse(overflowHidden))

        // CommonMark §4.5 fence state machine: 0..3 leading spaces open/close fences; 4+ spaces do not.
        let bigScrollback = String(repeating: "history line\n", count: 12_000) + "````markdown\n```\n~~~\n````\n" + raw
        try expect(bigScrollback.utf8.count > 128 * 1024)
        try expectEqual(AgyCommandDialog.command(in: bigScrollback), "git status --short")
        for closedOrIndented in [
            "```text\n   ```\n" + raw,
            "   ```text\n   ```   \n" + raw,
            "~~~text\n   ~~~\t\n" + raw,
            "    ```text\n" + raw
        ] {
            try expectEqual(AgyCommandDialog.command(in: closedOrIndented), "git status --short")
        }
        for openFenced in [
            "````markdown\n```\n" + raw,
            "~~~~text\n~~~\n" + raw,
            "```text\n~~~\n" + raw,
            "```text\n```notclosing\n" + raw,
            "```text\n    ```\n" + raw,
            "~~~text\n    ~~~\n" + raw
        ] {
            try expectNil(AgyCommandDialog.parse(openFenced))
        }

        // Native approval entry points MUST reject agy without a valid lease and single-use permit.
        try expectThrows(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .agy))
        try expectEqual(try TerminalAdapter.approve(tty: "/dev/fixture", expectedScreen: raw, agent: .agy), .screenChanged)
        try expectThrows(try ITermAdapter.approvalScript(target: ScreenTarget(tty: "/dev/fixture"), expectedScreen: raw, agent: .agy))
        try expectEqual(try ITermAdapter.approve(target: ScreenTarget(tty: "/dev/fixture"), expectedScreen: raw, agent: .agy), .screenChanged)

        // Terminal.app JXA validation: compares complete normalized screen (including preceding context),
        // verifies live foreground PID/TTY/lstart/comm, consumes a single-use permit, and sends one Return.
        let permit = try TerminalApprovalPermit()
        defer { _ = permit.revoke() }
        let activeLease = AgyApprovalLease(expiresAt: Date().addingTimeInterval(30))
        let fixtureStarted = "Mon Jun 2 10:00:00 2025"
        try expectThrows(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .agy, permit: permit, agyLease: activeLease))
        let js = JSContext()!
        js.evaluateScript("""
            var writes = [];
            var permits = {};
            var psOutput = '42 fixture 42 42 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy\\n';
            var psStatus = 0;
            var ObjC = {
                bindFunction: function() {},
                import: function() {},
                unwrap: function(v) { return v; }
            };
            var $ = {
                unlink: function(p) { if (permits[p]) { delete permits[p]; return 0; } return -1; },
                NSUTF8StringEncoding: 4,
                NSPipe: { pipe: { fileHandleForReading: { get readDataToEndOfFile() { return psOutput; } } } },
                NSString: { alloc: { initWithDataEncoding: function(d) { return d; } } },
                NSTask: { alloc: { get init() {
                    return {
                        launchPath: '', arguments: [], environment: {}, standardOutput: null, standardError: null,
                        get launch() { return true; },
                        get waitUntilExit() { return true; },
                        get terminationStatus() { return psStatus; }
                    };
                } } }
            };
            const tab = { tty: () => '/dev/fixture', contents: () => current, processes: () => ['agy'] };
            function Application() { return { frontmost: () => false, running: () => true,
                windows: () => [{tabs: () => [tab]}], doScript: value => writes.push(value) }; }
            """)
        js.setObject(permit.path, forKeyedSubscript: "fixturePermit" as NSString)
        js.evaluateScript("permits[fixturePermit] = true;")
        let script = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .agy, permit: permit, agyLease: activeLease, sourcePID: 42, sourceStarted: fixtureStarted)
        for changed in [
            raw + "\n> draft",
            "```text\n" + raw,
            "new output\n" + raw,
            raw.replacingOccurrences(of: "> 1.", with: "  1."),
            raw.replacingOccurrences(of: "> 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "> 2."),
            raw.replacingOccurrences(of: "git status --short", with: "rm -rf /tmp/x")
        ] {
            js.setObject(changed, forKeyedSubscript: "current" as NSString)
            try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "screenChanged")
        }
        // R19 P1-3: Backgrounded agy (pgid != tpgid), wrong lstart, wrong tty, or non-agy comm MUST return agentMissing
        // without consuming the permit or emitting Return even while tab.processes() still lists 'agy'.
        js.setObject(raw, forKeyedSubscript: "current" as NSString)
        for badPS in [
            "42 fixture 42 999 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy\n",
            "42 fixture 42 42 Mon Jun 2 10:00:01 2025 /opt/homebrew/bin/agy\n",
            "42 other 42 42 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy\n",
            "42 fixture 42 42 Mon Jun 2 10:00:00 2025 /bin/zsh\n",
            ""
        ] {
            js.setObject(badPS, forKeyedSubscript: "psOutput" as NSString)
            try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "agentMissing", "Terminal.app agy must reject mismatched/background foreground job")
            try expectEqual(js.evaluateScript("Boolean(permits[fixturePermit])")?.toBool(), true, "Terminal.app agy must preserve permit on agentMissing")
        }
        try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 0)
        js.setObject("42 fixture 42 42 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy\n", forKeyedSubscript: "psOutput" as NSString)
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        try expectEqual(js.evaluateScript("JSON.stringify(writes)")?.toString(), #"[""]"#, "Terminal adds exactly one Return")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "missingTarget", "Consumed single-use permit cannot write again")
        try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 1)

        // Expired AgyApprovalLease rejects before emitting Return in JXA even with a permit.
        let expiredLease = AgyApprovalLease(expiresAt: Date(timeIntervalSinceNow: -1))
        try expectThrows(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .agy, permit: permit, agyLease: expiredLease, sourcePID: 42, sourceStarted: fixtureStarted))

        // R7 P1-3: Terminal.app and iTerm2 JXA consumers MUST reject at exact expiry (`now === agyExpiresAt`)
        // AND if expiry crosses during `ObjC.bindFunction`, without consuming the permit or emitting Return.
        let boundarySec = Double(Int64(Date().timeIntervalSince1970) + 60)
        let boundaryMs = boundarySec * 1000
        let boundaryLease = AgyApprovalLease(expiresAt: Date(timeIntervalSince1970: boundarySec))
        let boundaryPermit = try TerminalApprovalPermit()
        defer { _ = boundaryPermit.revoke() }
        let terminalBoundaryScript = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .agy, permit: boundaryPermit, agyLease: boundaryLease, sourcePID: 42, sourceStarted: fixtureStarted)
        var itermTarget = ScreenTarget(tty: "/dev/fixture", jobPIDs: [42])
        itermTarget.agyApprovalLease = boundaryLease
        let itermBoundaryScript = try ITermAdapter.approvalScript(target: itermTarget, expectedScreen: raw, agent: .agy, permit: boundaryPermit)
        for (label, candidateScript, isITerm) in [
            ("Terminal.app", terminalBoundaryScript, false),
            ("iTerm2", itermBoundaryScript, true)
        ] {
            let bjs = JSContext()!
            bjs.setObject(raw, forKeyedSubscript: "current" as NSString)
            bjs.setObject(boundaryPermit.path, forKeyedSubscript: "fixturePermit" as NSString)
            bjs.setObject(boundaryMs, forKeyedSubscript: "boundaryMs" as NSString)
            bjs.evaluateScript("""
                var writes = [];
                var permits = {}; permits[fixturePermit] = true;
                var fakeNow = boundaryMs;
                var advanceOnBind = false;
                Date.now = function() { return fakeNow; };
                var ObjC = {
                    bindFunction: function() { if (advanceOnBind) fakeNow = boundaryMs; },
                    import: function() {},
                    unwrap: function(v) { return v; }
                };
                var $ = {
                    unlink: function(p) { if (permits[p]) { delete permits[p]; return 0; } return -1; },
                    NSUTF8StringEncoding: 4,
                    NSPipe: { pipe: { fileHandleForReading: { get readDataToEndOfFile() { return '42 fixture 42 42 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy\\n'; } } } },
                    NSString: { alloc: { initWithDataEncoding: function(d) { return d; } } },
                    NSTask: { alloc: { get init() {
                        return {
                            launchPath: '', arguments: [], environment: {}, standardOutput: null, standardError: null,
                            get launch() { return true; },
                            get waitUntilExit() { return true; },
                            get terminationStatus() { return 0; }
                        };
                    } } }
                };
                """)
            if isITerm {
                bjs.evaluateScript("""
                    var jobPidBehavior = 'valid';
                    const session = { tty: () => '/dev/fixture', contents: () => current, rows: () => 0, variable: () => {
                        if (jobPidBehavior === 'throw') throw new Error('jobPid unavailable');
                        if (jobPidBehavior === 'zero') return 0;
                        if (jobPidBehavior === 'empty') return '';
                        if (jobPidBehavior === 'null') return null;
                        if (jobPidBehavior === 'wrong') return 999;
                        return 42;
                    }, write: v => writes.push(v.text) };
                    function Application() { return { frontmost: () => false, running: () => true,
                        windows: () => [{ tabs: () => [{ sessions: () => [session] }] }] }; }
                    """)
            } else {
                bjs.evaluateScript("""
                    const tab = { tty: () => '/dev/fixture', contents: () => current, processes: () => ['agy'] };
                    function Application() { return { frontmost: () => false, running: () => true,
                        windows: () => [{ tabs: () => [tab] }], doScript: v => writes.push(v) }; }
                    """)
            }
            // Exact expiry boundary (`now === agyExpiresAt`): reject without consuming permit.
            try expectEqual(bjs.evaluateTerminalFixture(candidateScript)?.toString(), "screenChanged", "\(label) must reject at exact expiry")
            try expectEqual(bjs.evaluateScript("Boolean(permits[fixturePermit])")?.toBool(), true, "\(label) must preserve permit on exact expiry")
            try expectEqual(bjs.evaluateScript("writes.length")?.toInt32(), 0)
            // Expiry crossing during ObjC.bindFunction: reject before unlink, preserving permit.
            bjs.evaluateScript("fakeNow = boundaryMs - 1; advanceOnBind = true;")
            try expectEqual(bjs.evaluateTerminalFixture(candidateScript)?.toString(), "screenChanged", "\(label) must reject when expiry passes during bindFunction")
            try expectEqual(bjs.evaluateScript("Boolean(permits[fixturePermit])")?.toBool(), true, "\(label) must preserve permit when expiry passes during bindFunction")
            try expectEqual(bjs.evaluateScript("writes.length")?.toInt32(), 0)
            if isITerm {
                // R8 P1-2: iTerm2 agy approval MUST reject when jobPid lookup throws, is empty/0/null, or mismatches.
                bjs.evaluateScript("fakeNow = boundaryMs - 1; advanceOnBind = false;")
                for mode in ["throw", "zero", "empty", "null", "wrong"] {
                    bjs.setObject(mode, forKeyedSubscript: "jobPidBehavior" as NSString)
                    try expectEqual(bjs.evaluateTerminalFixture(candidateScript)?.toString(), "agentMissing", "iTerm2 agy must reject when jobPid is \(mode)")
                    try expectEqual(bjs.evaluateScript("Boolean(permits[fixturePermit])")?.toBool(), true, "iTerm2 agy must preserve permit when jobPid is \(mode)")
                    try expectEqual(bjs.evaluateScript("writes.length")?.toInt32(), 0)
                }
                bjs.setObject("valid", forKeyedSubscript: "jobPidBehavior" as NSString)
            }
            // Strictly before expiry (`now < agyExpiresAt`): consume permit and emit exactly one Return.
            bjs.evaluateScript("fakeNow = boundaryMs - 1; advanceOnBind = false;")
            try expectEqual(bjs.evaluateTerminalFixture(candidateScript)?.toString(), "sent", "\(label) must approve strictly before expiry")
            try expectEqual(bjs.evaluateScript("Boolean(permits[fixturePermit])")?.toBool(), false, "\(label) must consume permit on send")
            try expectEqual(bjs.evaluateScript("JSON.stringify(writes)")?.toString(), #"[""]"#)
        }

        // Moving cursor to conversation/permanent/cancel choices must fail closed.
        for index in 2...4 {
            let moved = raw.replacingOccurrences(of: "> 1.", with: "  1.")
                .replacingOccurrences(of: "  \(index).", with: "> \(index).")
            try expectNil(AgyCommandDialog.parse(moved))
        }

        // Non-command panels (3-choice File access, generic/MCP/elevation) and malformed/overlapping scope strings must fail closed.
        let threeChoiceFileAccess = """
        File access
        ────────────────────────────────────────────────────────────────────────────────

        Read: /private/etc/hosts
        Reason: outside workspace

        Allow access to this file?
        > 1. Yes, allow access
          2. Yes, and always allow non-workspace access
          3. No, deny access

          ↑/↓ Navigate
        esc to cancel                                                            fixture
        """
        let elevationPanel = """
        Approval Required
        ────────────────────────────────────────────────────────────────────────────────

        Privilege request

        Allow administrator elevation?
        > 1. Yes, grant permission
          2. Yes, and always grant permission for 'sudo' in this conversation
          3. Yes, and always grant permission for 'sudo' (Persist to settings.json)
          4. No, deny permission

          ↑/↓ Navigate
        esc to cancel                                                            fixture
        """
        let genericUnknownPanel = """
        Approval Required
        ────────────────────────────────────────────────────────────────────────────────

        Unknown privileged operation

        Proceed with elevated host action?
        > 1. Yes, grant permission
          2. Yes, and always grant permission for 'host' in this conversation
          3. Yes, and always grant permission for 'host' (Persist to settings.json)
          4. No, deny permission

          ↑/↓ Navigate
        esc to cancel                                                            fixture
        """
        let overlappingPersist = raw.replacingOccurrences(
            of: "  3. Yes, and always allow for commands that start with 'git status' (Persist to\nsettings.json)",
            with: "  3. Yes, and always allow for commands that start with '' (Persist to settings.json)"
        )
        for invalid in [
            threeChoiceFileAccess,
            elevationPanel,
            genericUnknownPanel,
            overlappingPersist,
            raw.replacingOccurrences(of: "> 1.", with: "  1."),
            raw.replacingOccurrences(of: "1. Yes, run command", with: "1. Yes, always allow"),
            raw.replacingOccurrences(of: "in this conversation ", with: ""),
            raw.replacingOccurrences(of: "start with 'git status' (Persist", with: "start with 'other' (Persist"),
            raw.replacingOccurrences(of: "  4. No, cancel", with: "  5. No, cancel"),
            raw.replacingOccurrences(of: "↑/↓ Navigate", with: "Enter to proceed"),
            raw + "\n> draft", raw + "\nordinary output", "```console\n" + raw,
            raw.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n"),
            "Run this command?\n> 1. Yes, run command"
        ] { try expectNil(AgyCommandDialog.parse(invalid)) }
    }

    func testAgyHookStatusAndToolClassification() throws {
        let presence = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/presence").path
        let first = UUID().uuidString, next = UUID().uuidString
        let active = presence + "/" + first + ".lock"
        let switched = presence + "/" + next + ".lock"
        try expectEqual(ProcessOpenFiles.agyConversation(paths: [active, active]), first.lowercased())
        try expectEqual(ProcessOpenFiles.agyConversation(paths: [switched]), next.lowercased())
        try expectNil(ProcessOpenFiles.agyConversation(paths: [active, switched]))
        try expectNil(ProcessOpenFiles.agyConversation(paths: [presence, "/tmp/" + first + ".lock", presence + "/invalid.lock"]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("hooks.json")
        try AgyHookInstaller.update(executable: "/fixture/autoapprove", home: "/tmp/fixture", url: config)
        try expect(AgyHookInstaller.isInstalled(url: config))
        let original = try Data(contentsOf: config)
        try AgyHookInstaller.update(executable: "/fixture/autoapprove", home: "/tmp/fixture", url: config)
        try expectEqual(try Data(contentsOf: config), original)
        var doc = try JSONSerialization.jsonObject(with: original) as! JSONObject
        doc["other"] = ["note": "keep"]
        try (Data([0xef, 0xbb, 0xbf]) + JSONSerialization.data(withJSONObject: doc)).write(to: config)
        try AgyHookInstaller.update(executable: nil, home: "/tmp/fixture", url: config)
        let removed = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! JSONObject
        try expectEqual(Set(removed.keys), ["other"])
        let records = ProcessDiscovery.parse("""
        10 1 ttys001 10 10 Tue Sep 22 09:00:00 2026 /Users/example/.local/bin/agy
        11 1 ttys002 11 11 Tue Sep 22 09:00:00 2026 agy
        12 1 ttys003 12 12 Tue Sep 22 09:00:00 2026 /tmp/agency
        """)
        try expectEqual(records.map(\.agent), [.agy, .agy, nil])
        try expectNil(CodexCapacityStop.detect(CodexCapacityStop.message, agent: .agy))
        let empty = "──────────\n> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n──────────\nGemini | /tmp | Ctx"
        try expect(AgyComposerReadiness.isEmpty(empty))
        try expectFalse(AgyComposerReadiness.isEmpty(empty.replacingOccurrences(of: "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", with: "> draft")))
        func decode(_ event: String, _ fields: JSONObject = [:]) throws -> AgyHookRequest {
            var payload = fields
            payload["conversationId"] = "test-conversation"
            payload["hookEventName"] = event
            return try JSONDecoder().decode(AgyHookRequest.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        try expect(try decode("SessionStart").isIdle)
        for event in ["PreInvocation", "PreToolUse", "PostToolUse", "Stop"] {
            try expectFalse(try decode(event).isIdle)
        }
        let stopped = try decode("Stop", ["fullyIdle": true, "terminationReason": "NO_TOOL_CALL"])
        try expect(stopped.isIdle)
        try expectEqual(stopped.terminationReason, "NO_TOOL_CALL")
        func decision(_ tool: String, _ args: JSONObject, enabled: Bool = true) throws -> String? {
            let event = try decode("PreToolUse", ["toolCall": ["name": tool, "args": args]])
            return event.permission(automatic: enabled, cwd: directory.path)["decision"] as? String
        }
        try expectEqual(try decision("view_file", ["AbsolutePath": config.path]), "auto_approve")
        try expectEqual(try decision("read_file", ["Path": config.path]), "auto_approve")
        try expectEqual(try decision("read_file", ["Path": config.path, "AbsolutePath": "/outside"]), "ask")
        try expectEqual(try decision("read_file", ["Path": "/outside"]), "ask")
        try expectEqual(try decision("list_dir", ["DirectoryPath": directory.path]), "auto_approve")
        try expectEqual(try decision("view_file", ["AbsolutePath": config.path], enabled: false), "ask")
        try expectEqual(try decision("view_file", ["AbsolutePath": "/outside"]), "ask")
        try expectEqual(try decision("run_command", ["CommandLine": "/bin/pwd"]), "auto_approve")
        try expectEqual(try decision("run_command", ["CommandLine": "/bin/pwd && whoami"]), "ask")
        for tool in ["run_command", "call_mcp_tool", "read_file"] {
            let request = try decode("PreToolUse", ["toolCall": ["name": tool, "args": ["CommandLine": "pwd"]]])
            try expectEqual(request.toolCall?.commandLine, tool == "run_command" ? "pwd" : nil)
        }
    }
}
