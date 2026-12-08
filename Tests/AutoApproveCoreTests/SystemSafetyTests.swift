import Foundation
import AutoApproveCore

private let safetyRecords = ProcessDiscovery.parse("""
1 0 ?? 1 0 Tue Oct 13 09:00:00 2026 /sbin/launchd
20 1 ?? 20 0 Tue Oct 13 09:00:00 2026 /fixture/iTerm2/iTermServer
40 20 ttys980 40 41 Tue Oct 13 09:00:00 2026 /bin/zsh
41 40 ttys980 41 41 Tue Oct 13 09:00:00 2026 codex
50 20 ttys981 50 51 Tue Oct 13 09:00:00 2026 /bin/zsh
51 50 ttys981 51 51 Tue Oct 13 09:00:00 2026 claude
""")
private let safetyCodex = safetyRecords.first { $0.pid == 41 }!
private let safetyClaude = safetyRecords.first { $0.pid == 51 }!
private func safetyPrompt(_ command: String = "rm /System/Library/fixture-report.txt") -> String {
    "Would you like to run the following command?\n\nReason: fixture command review\n\n$ " + command + "\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel"
}
private func safetyReady(_ agent: AgentKind = .codex, body: String = "") -> String {
    "Synthetic original conversation\n\n" + (agent == .codex ? "› " : "❯ ") + body + "\n\n" + (agent == .codex ? "fixture-model · /fixture · 90% context left\n? for shortcuts" : "? for shortcuts")
}
private final class SafetyProbe: @unchecked Sendable {
    private let lock = NSLock()
    var screen = safetyPrompt(), records = safetyRecords
    var inputs: [RemoteTerminalInput] = [], approvals = 0, newlineFirst = false, userDraft = false, uncertain = false
    var afterCancel: (() -> Void)?
    var validationOnly = false
    private var validationReads = 0
    var validationReadCount: Int { lock.withLock { validationReads } }
    var counts: [Int] { lock.withLock { [inputs.filter { $0.kind == .escape }.count, inputs.filter { $0.kind == .characters }.count, inputs.filter { $0.kind == .enter }.count, approvals] } }
    func read() -> String { lock.withLock { screen } }
    func processes() -> [ProcessRecord] { lock.withLock { records } }
    func write(_ expected: String, _ input: RemoteTerminalInput) throws -> TerminalDelivery {
        try lock.withLock {
            guard screen == expected else { return .screenChanged }
            inputs.append(input)
            if input.kind == .escape { screen = safetyReady(body: userDraft ? "사용자가 작성 중인 내용" : ""); afterCancel?() }
            if input.kind == .characters {
                screen = safetyReady(body: input.text)
                if uncertain { throw AppError.message("fixture: lost write acknowledgement") }
            }
            if input.kind == .enter {
                if newlineFirst, inputs.filter({ $0.kind == .enter }).count == 1 {
                    screen = screen.replacingOccurrences(of: "\n\nfixture-model", with: "\n\n\nfixture-model")
                } else {
                    let message = inputs.last { $0.kind == .characters }!.text
                    screen = "Synthetic original conversation\n\n› " + message + "\n\n• Working · esc to interrupt\n\n› \nfixture-model · /fixture · 89% context left"
                }
            }
            return .sent
        }
    }
    var adapter: ScreenHostAdapter {
        ScreenHostAdapter(screens: { [self] targets in
            if lock.withLock({ validationOnly }) { throw AppError.message("Fixture presentation read is unavailable") }
            return TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: read()) }) },
            approve: { [self] _,_,_ in lock.withLock { approvals += 1 }; return .sent }, reveal: { _ in nil },
            input: { [self] _,expected,_,input in try write(expected,input) },
            validationScreens: { [self] targets in
                lock.withLock { validationReads += 1 }
                return TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: read()) }) })
    }
}
@MainActor private func safetyEngine(_ paths: AppPaths, probe: SafetyProbe) throws -> ApprovalEngine {
    let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { probe.processes() }, screenAdapters: [.iterm: probe.adapter])
    var session = AgentSession(id: safetyCodex.key, agent: .codex, pid: safetyCodex.pid, started: safetyCodex.started, tty: "/dev/ttys980", cwd: "/fixture", terminal: .iterm)
    session.channel = .itermScreen; engine.updateDiscovery([session], records: probe.processes())
    return engine
}
private func safetyHook(_ date: Date, event: String = "PermissionRequest", command: String = "rm /System/Library/fixture-report.txt") -> JSONObject {
    ["autoapproveProtocol": 1, "requestID": UUID().uuidString, "autoapproveExpiresAt": date.addingTimeInterval(600).timeIntervalSince1970,
     "hook_event_name": event, "session_id": "fixture-claude", "agentPID": NSNumber(value: safetyClaude.pid), "agentStarted": safetyClaude.started,
     "cwd": "/fixture", "tty": "/dev/ttys981", "tool_name": "Bash", "tool_use_id": UUID().uuidString, "tool_input": ["command": command]]
}
@MainActor private func safetyHookEngine(_ paths: AppPaths, probe: SafetyProbe) throws -> ApprovalEngine {
    try expectEqual(safetyClaude.pid, 51)
    let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { probe.processes() })
    engine.updateDiscovery(ProcessDiscovery.sessions(probe.processes()), records: probe.processes())
    _ = engine.handleHook(["requestID": UUID().uuidString, "hook_event_name": "SessionStart", "session_id": "fixture-claude", "agentPID": NSNumber(value: safetyClaude.pid), "agentStarted": safetyClaude.started])
    try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.channel, .hook, "Hook origin: \(safetyClaude.key); live: \(probe.processes().map(\.key)); health: \(engine.snapshot.health.claude)")
    return engine
}
@MainActor private func waitSafety(_ check: () -> Bool) async throws {
    let until = Date().addingTimeInterval(5)
    while !check(), Date() < until { try await Task.sleep(for: .milliseconds(20)) }
    try expect(check(), "Expected the original-session safety action to finish")
}

extension ApprovalTests {

    func testGuardFilesystemWorktreeAliases() throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("aa-guard-symlinks-" + UUID().uuidString)
        let owner = scratch.appendingPathComponent("parent"), active = owner.appendingPathComponent("worktrees/busy")
        let alias = scratch.appendingPathComponent("linked-session-directory")
        try files.createDirectory(at: active.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }
        try files.createSymbolicLink(at: alias, withDestinationURL: active)
        let context = GuardPaths.current.withSessionDirectories(requesting: owner.path, live: [alias.path])
        try GuardPaths.$current.withValue(context) {
            for target in [active.path, active.deletingLastPathComponent().path, alias.appendingPathComponent(".git").path] {
                let risk = SystemCommandRisk.detect(tool: "delete_directory", input: ["path": target], cwd: owner.path)
                try expect(risk?.rule == .workdir, "Live symlink missed at " + target)
                try expectEqual(risk?.target, GuardPaths.current.fileSystem.physicalPath(target), "Canonical live operand")
            }
        }
    }

    @MainActor func testGuardSessionConsumers() throws {
        let fixture = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-guard-session-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let probe = SafetyProbe()
        let engine = try ApprovalEngine(paths: fixture, claudeRegistryReader: { _ in [] }, processReader: { probe.processes() }, screenAdapters: [.iterm: probe.adapter])
        defer { engine.stop() }
        let source = "/fixture/parent", other = source + "/trees/open"
        let sessions = [safetyCodex, safetyClaude].map { p in
            var session = AgentSession(id: p.key, agent: p.agent!, pid: p.pid, started: p.started, tty: "/dev/" + p.tty,
                                       cwd: p.pid == safetyCodex.pid ? source : other, terminal: .iterm)
            session.channel = p.pid == safetyCodex.pid ? .itermScreen : .hook
            return session
        }
        engine.updateDiscovery(sessions, records: probe.processes())
        probe.screen = safetyPrompt("rm -rf trees/open")
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-live")
        try expectEqual(engine.snapshot.sessions.first { $0.id == safetyCodex.key }?.systemCommandRisk?.rule, .workdir,
                        "Screen locations " + engine.snapshot.sessions.map { $0.cwd + " " + $0.phase.rawValue }.joined(separator: ", "))
        try expectEqual(probe.counts, [0,0,0,0])
        for event in ["PreToolUse", "PermissionRequest"] {
            var request = safetyHook(Date(), event: event, command: "rm -rf " + source)
            request["cwd"] = other
            _ = try engine.handleClaudeHook(request)
            try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemCommandRisk?.rule, .workdir,
                            event + " locations " + engine.snapshot.sessions.map { $0.cwd + " " + $0.phase.rawValue }.joined(separator: ", "))
        }
        let context = GuardPaths.current.withSessionDirectories(requesting: source, live: [other])
        try GuardPaths.$current.withValue(context) {
            let job = try JSONDecoder().decode(AgyHookRequest.self, from: JSONSerialization.data(withJSONObject: [
                "conversationId": UUID().uuidString, "hookEventName": "PreToolUse",
                "toolCall": ["name": "run_command", "args": ["CommandLine": "rm -rf trees/open"]]
            ]))
            let decision = job.permission(automatic: true, cwd: source)
            try expectEqual(decision["decision"] as? String, "ask")
            try expect((decision["reason"] as? String)?.contains(other) == true)
            let alternateDirectory = SystemCommandRisk.detect(tool: "exec_command",
                input: ["cmd": "rm -rf open", "workdir": source + "/trees"], cwd: source)
            try expectEqual(alternateDirectory?.target, other)
            try expectEqual(alternateDirectory?.rule, .workdir, "tool workdir override")
            let ended = GuardPaths.current.withSessionDirectories(requesting: source, live: [])
            try GuardPaths.$current.withValue(ended) {
                try expectNil(SystemCommandRisk.detect("rm -rf trees/open", cwd: source))
            }
        }
    }

    func testSystemRiskByteCompactionKeepsControlPathsAndLateCandidates() throws {
        let whitespace: Set<UInt8> = [9, 10, 11, 12, 13, 32]
        // Exercise the real filesystem adapter as well. Foundation's NSString
        // conversion raises an Objective-C exception for embedded NUL bytes.
        for path in ["/private/tmp/fixture\u{0}name", "/private/tmp/" + String(repeating: "x", count: 8192)] {
            try expectNil(GuardPaths.live.fileSystem.physicalPath(path))
        }
        let paths = GuardPaths(home: "/Users/fixture", fileSystem: GuardPaths.FileSystem(
            physicalPath: { $0 }, node: { _ in nil }, enumerate: { directory, visit in
                if directory == "/Users/fixture/Library" { _ = visit("LaunchAgents") }
            }))
        for byte in UInt8(0)..<128 {
            let separator = String(decoding: [byte], as: UTF8.self)
            let text = "cp fixture ~/Library/Lau" + separator + "nchAgents/com.fixture.plist"
            let textRisk: SystemCommandRisk.Kind? = whitespace.contains(byte) ? .persistence : nil
            // Outside quotes, * matches the fixture directory and the backslash quotes n.
            let commandRisk: SystemCommandRisk.Kind? = byte == 42 || byte == 92 ? .persistence : textRisk
            for source in [text, NSAppleEventDescriptor(string: text).stringValue!] {
                let original = Array(source.utf8), storage = source.isContiguousUTF8
                try expectEqual(SystemCommandRisk.detect(tool: "fixture_metadata", input: [:], summary: source)?.kind,
                                textRisk, "Preserve control byte \(byte) in text")
                let actual = GuardPaths.$current.withValue(paths) { SystemCommandRisk.detect(source)?.kind }
                try expectEqual(actual, commandRisk, "Inspect shell syntax in startup path at byte \(byte)")
                try expect(source.utf8.elementsEqual(original) && source.isContiguousUTF8 == storage)
            }
        }
        let history = String(repeating: "Completed ordinary local project checks.\n", count: 160)
        for prefix in ["", history, "한글 e\u{301} 👩🏽‍💻\n" + history] {
            for source in [prefix + "\nsudo id", NSAppleEventDescriptor(string: prefix + "\nsudo id").stringValue!] {
                try expectEqual(SystemCommandRisk.detect(source)?.kind, .privileged, "Preserve candidates after a long history")
            }
            try expectNil(SystemCommandRisk.detect(prefix + "\nnpm test"))
        }
        try expectEqual(SystemCommandRisk.detect("sudo")?.kind, .privileged)
        try expectNil(SystemCommandRisk.detect(String(repeating: "fixture", count: 1024)))
        try expectNil(SystemCommandRisk.detect(String(repeating: " \t\r\n\u{000b}\u{000c}", count: 1024)))
        for command in ["ſudo id", "syﬆemctl start fixture", "cp fixture ~/Library/LaunchA\ngents/a.plist"] {
            try expectNotNil(SystemCommandRisk.detect(command), "Preserve Unicode and wrapped candidates")
        }
    }

    func testSystemRiskCandidateSearchPreservesCaseFoldingAndUnicodeBarriers() throws {
        for command in ["sudo id", "SUDO id", "ſudo id", "syﬆemctl start fixture", "SyStemCtl start fixture",
            "한글 e\u{301} 👩🏽‍💻\nsudo id", "cp fixture ~/Library/LaunchA\ngents/a.plist",
            "cp fixture.plist /Library/Preferences/com.fixture.plist", "tccutil reset Accessibility"] {
            try expectNotNil(SystemCommandRisk.detect(command), command)
        }
        for command in ["npm test", "su👩🏽‍💻do id", "su\u{0378}do id", "l\u{200d}aunchctl bootstrap fixture",
            "echo e\u{301} 한글 👩🏽‍💻", "cat ~/Library/LaunchAgents/fixture.plist", "networksetup -getairportpower en0"] {
            try expect(SystemCommandRisk.detect(command) == nil, command)
        }
        let ordinary = String(repeating: "합성 출력 e\u{301} 👩🏽‍💻 completed local checks\n", count: 128)
        try expectNil(SystemCommandRisk.detect(ordinary))
        try expectEqual(SystemCommandRisk.detect(ordinary + "\nsudo id")?.kind, .privileged)
        try expectEqual(SystemCommandRisk.detect(NSAppleEventDescriptor(string: ordinary + "\nsudo id").stringValue!)?.kind, .privileged)
    }

    func testSystemRiskMutationsAndReadOnlyBoundaries() throws {
        for command in ["launchctl bootstrap gui/501 a.plist", "launchctl kickstart gui/501/a", "crontab tasks.txt",
            "cp a.plist ~/Library/LaunchAgents/a.plist", "mkdir -p ~/Library/LaunchDaemons", "echo payload > /Library/LaunchDaemons/a.plist",
            "python3 -c 'Path.home().joinpath(\"Library/LaunchAgents/a.plist\").write_text(payload)'", "sudo pmset -a sleep 0",
            "tccutil reset Accessibility", "spctl --master-disable", "csrutil authenticated-root disable", "defaults write a b c",
            "networksetup -setairportpower en0 off", "systemsetup -setremotelogin on", "chmod 777 /etc/fixture", "cp x /etc/hosts",
            "cat x; cp x ~/Library/LaunchAgents/a.plist", "cat x | tee ~/Library/LaunchAgents/a.plist",
            "cp x ~/Library/LaunchA\ngents/a.plist", "cp x /Library/LaunchDae\nmons/a.plist"] {
            try expectNotNil(SystemCommandRisk.detect(command), command)
        }
        for command in ["launchctl print gui/501/com.fixture", "launchctl list", "crontab -l", "plutil -p ~/Library/LaunchAgents/a.plist",
            "cat ~/Library/LaunchAgents/a.plist", "stat ~/Library/LaunchAgents/a.plist", "defaults read a", "pmset -g assertions",
            "networksetup -getairportpower en0", "git status --short", "npm test", "python3 tools/report.py",
            "cp template.plist /Users/test/project/AutoApprove.app/Contents/Library/LaunchDaemons/local.fixture.plist",
            "cp fixture /Users/test/project/etc/hosts"] {
            try expect(SystemCommandRisk.detect(command) == nil, command)
        }
        try expectEqual(SystemCommandRisk.detect(tool: "Write", input: ["file_path": "/Users/test/Library/LaunchAgents/a.plist", "content": "fixture"])?.kind, .persistence)
        try expectNil(SystemCommandRisk.detect(tool: "Read", input: ["file_path": "/Users/test/Library/LaunchAgents/a.plist"]))
        try expectNil(SystemCommandRisk.detect(tool: "Write", input: ["file_path": "/Users/test/project/tools/installer.py", "content": "Path.home().joinpath('Library/LaunchAgents/a.plist').write_text(payload)"]))
    }

    func testProjectSettingsEditsUseOperationTargets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-project-settings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.path
        let link = root.appendingPathComponent("system-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/etc")
        let sample = "defaults write example local 1; rm /etc/fixture"
        let config = "[local]/.settings/config.json"
        for tool in ["Edit", "Write", "MultiEdit", "mcp__filesystem__edit_file", "mcp__filesystem__write_file"] {
            try expectNil(SystemCommandRisk.detect(tool: tool, input: ["file_path": config, "content": sample], summary: sample, cwd: cwd), tool)
            try expectEqual(SystemCommandRisk.detect(tool: tool, input: ["path": "system-link/config.json"], cwd: cwd)?.kind, .settings, tool)
        }
        func patch(_ body: String) -> SystemCommandRisk? {
            SystemCommandRisk.detect(tool: "apply_patch", input: ["patch": "*** Begin Patch\n" + body + "\n*** End Patch"], summary: sample, cwd: cwd)
        }
        try expectNil(patch("*** Update File: " + config + "\n@@\n-old\n+" + sample))
        try expectNil(patch("*** Add File: config.plist\n+" + sample))
        try expectNil(patch("*** Delete File: " + config))
        try expectNil(SystemCommandRisk.detect(tool: "mcp__filesystem__delete_file", input: ["path": config], cwd: cwd))
        try expectEqual(patch("*** Delete File: " + config + "\n*** Delete File: system-link/fixture")?.kind, .fileDeletion)
        try expectEqual(patch("*** Update File: /Library/Preferences/fixture.plist\n@@\n-a\n+b")?.kind, .settings)
        try expectEqual(patch("*** Update File: system-link/fixture\n*** Move to: project.cfg\n@@\n-a\n+b")?.kind, .fileDeletion)
        for command in ["defaults write " + cwd + "/config.plist option 1", "defaults delete '" + cwd + "/project config.plist' option",
                        "/usr/bin/defaults write '" + cwd + "/config.plist' option 2"] {
            try expectNil(SystemCommandRisk.detect(command, cwd: cwd), command)
        }
        for command in ["defaults write local.fixture option 1", "defaults write " + cwd + "/system-link/config.plist option 1",
                        "defaults write ./config.plist option 1",
                        "defaults delete ../elsewhere.plist option", "defaults write " + cwd + "/config.plist key 1 && defaults delete local.fixture"] {
            try expectEqual(SystemCommandRisk.detect(command, cwd: cwd)?.kind, .settings, command)
        }
    }

    func testSystemRiskLocalInstallerIsBoundedAndNeverExecuted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-risk-installer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tools"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("tools/install_hourly_learning_status.py")
        let source = "from pathlib import Path\nPath.home().joinpath('Library/LaunchAgents/com.fixture.plist').write_bytes(payload)\n"
        try source.write(to: file, atomically: true, encoding: .utf8)
        for command in [".venv/bin/python tools/install_hourly_learning_status.py --install", ".venv/bin/python tools/install_hourly_learning_status\n.py --install"] {
            try expectEqual(SystemCommandRisk.detect(command, cwd: root.path)?.kind, .persistence)
        }
        try expect(SystemCommandRisk.detect(".venv/bin/python tools/report.py --show", cwd: root.path) == nil, "A normal project report doesn't inherit installation privileges")
        try (String(repeating: "#", count: 131_073) + source).write(to: file, atomically: true, encoding: .utf8)
        try expectNil(SystemCommandRisk.detect("python3 tools/install_hourly_learning_status.py --install", cwd: root.path))
        try expectNil(SystemCommandRisk.detect("python3 ../install_hourly_learning_status.py --install", cwd: root.path))
        try expectEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["tools"], "Detection never runs the installer")
    }

    func testSystemSafetyComposerOwnershipAndSubmission() throws {
        let risk = SystemCommandRisk.detect("rm /System/Library/fixture-file")!, text = risk.guidance
        try expect(text.contains("/System/Library/fixture-file") && text.contains("이 요청 한 건만"))
        try expect(text.rangeOfCharacter(from: .newlines) == nil)
        let tricky = SystemCommandRisk.detect(tool: "Delete", input: ["file_path": "/System/fixture; echo(hello)"])!
        try expect(!tricky.guidance.contains("; echo(") && tricky.guidance.contains("fixture%3B%20echo%28hello%29"))
        for agent in [AgentKind.codex, .claude] {
            let before = safetyReady(agent), composer = SystemSafetyComposer.capture(before, agent: agent, text: text)!
            let draft = safetyReady(agent, body: text)
            try expect(composer.draftReady(draft)); try expect(!composer.submitted(draft))
            try expect(composer.draftReady(draft.replacingOccurrences(of: "\n\n? for shortcuts", with: "\n\n\n? for shortcuts")))
            try expect(!composer.draftReady(draft.replacingOccurrences(of: "? for shortcuts", with: "추가 사용자 입력\n? for shortcuts")))
            try expect(!composer.draftReady(draft.replacingOccurrences(of: "Synthetic original conversation", with: "Another conversation")))
            let submitted = "Synthetic original conversation\n\n" + (agent == .codex ? "› " : "❯ ") + text + "\n\n" + safetyReady(agent)
            try expect(composer.submitted(submitted))
            try expectNil(SystemSafetyComposer.capture(safetyReady(agent, body: "사용자 초안"), agent: agent, text: text))
        }
        try expectNil(SystemSafetyComposer.capture(safetyPrompt(), agent: .codex, text: text))
        try expectNil(SystemSafetyComposer.capture("$ ", agent: .codex, text: text))
        try expectNil(SystemSafetyComposer.capture(safetyReady().replacingOccurrences(of: "? for shortcuts", with: "Goal paused"), agent: .codex, text: text))
    }

    @MainActor func testSystemSafetyClaudeDeniesAndContinuesWithDurableReplay() throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-hook-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let probe = SafetyProbe(), now = Date(); var engine = try safetyHookEngine(paths, probe: probe)
        try engine.setAutomatic(safetyClaude.key, enabled: true)
        for event in ["PreToolUse", "PermissionRequest"] {
            let request = safetyHook(now, event: event), result = try engine.handleClaudeHook(request, at: now)
            let response = (result["autoapproveBridge"] as! JSONObject)["response"] as! JSONObject
            let output = response["hookSpecificOutput"] as! JSONObject
            if event == "PreToolUse" { try expectEqual(output["permissionDecision"] as? String, "deny"); try expect((output["permissionDecisionReason"] as! String).contains("이 요청 한 건만")) }
            else { let decision = output["decision"] as! JSONObject; try expectEqual(decision["behavior"] as? String, "deny"); try expectEqual(decision["interrupt"] as? Bool, false) }
            try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemSafety?.phase, .submitting)
            try engine.acknowledgeClaudeHook(request, at: now)
            try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemSafety?.phase, .guided)
            let originalCount = engine.snapshot.events.count
            engine.stop(); engine = try safetyHookEngine(paths, probe: probe)
            let replay = try engine.handleClaudeHook(request, at: now)
            try expectEqual(try JSONSerialization.data(withJSONObject: replay, options: .sortedKeys), try JSONSerialization.data(withJSONObject: result, options: .sortedKeys))
            try expectEqual(engine.snapshot.events.count, originalCount, "Replay doesn't create another denial or answer")
            var permission = request; permission["requestID"] = UUID().uuidString; permission["hook_event_name"] = "PermissionRequest"
            let next = ((try engine.handleClaudeHook(permission, at: now))["autoapproveBridge"] as! JSONObject)["response"] as! JSONObject
            try expectEqual(((next["hookSpecificOutput"] as! JSONObject)["decision"] as! JSONObject)["behavior"] as? String, "deny")
        }
        try expect(engine.snapshot.events.filter { $0.guardDecision == nil }.allSatisfy { $0.outcome.hasPrefix("시스템 변경 거절") && $0.answer?.contains("이 요청 한 건만") == true })
        engine.stop()
    }

    @MainActor func testSystemSafetyClaudePauseManualAndReadOnlyApproval() throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-controls-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let engine = try safetyHookEngine(paths, probe: SafetyProbe()), now = Date(); defer { engine.stop() }
        let request = safetyHook(now)
        // A manual system change is released to Claude's terminal at once, with its risk shown in the session.
        try expectEqual(((try engine.handleClaudeHook(request, at: now)["autoapproveBridge"] as! JSONObject)["response"] as? JSONObject)?.isEmpty, true)
        try engine.setAutomatic(safetyClaude.key, enabled: true); try engine.setPaused(true)
        try expectEqual(((try engine.handleClaudeHook(request, at: now)["autoapproveBridge"] as! JSONObject)["response"] as? JSONObject)?.isEmpty, true, "A released system change is never decided by the hook after the fact")
        let released = engine.snapshot.sessions.first { $0.id == safetyClaude.key }!
        try expect(released.pendingInTerminal, "The released system change is pending in the terminal")
        try expectNotNil(released.systemCommandRisk)
        try expect(engine.snapshot.events.allSatisfy { !["승인 전달", "질문 응답 전달"].contains($0.outcome) })
        try engine.setPaused(false)
        let read = safetyHook(now, command: "launchctl print gui/501/com.fixture")
        _ = try engine.handleClaudeHook(read, at: now)
        let allowed = (try engine.handleClaudeHook(read, at: now.addingTimeInterval(5))["autoapproveBridge"] as! JSONObject)["response"] as! JSONObject
        try expectEqual(((allowed["hookSpecificOutput"] as! JSONObject)["decision"] as! JSONObject)["behavior"] as? String, "allow")
    }

    @MainActor func testSystemSafetyScreenRedirectHandlesNewlineWithoutApproval() async throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-screen-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let probe = SafetyProbe(); probe.newlineFirst = true; probe.validationOnly = true
        let engine = try safetyEngine(paths, probe: probe); defer { engine.stop() }
        try engine.setAutomatic(safetyCodex.key, enabled: true)
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
        try await waitSafety { engine.snapshot.sessions.first?.systemSafety?.phase == .guided }
        try expectEqual(probe.counts, [1, 1, 2, 0], "Escape, one guidance text and Enter-only retry; never Yes")
        try expect(probe.validationReadCount >= 3, "Safety reads and immediate write rechecks use the content-only channel")
        try expectEqual(engine.snapshot.sessions.first?.pid, safetyCodex.pid)
        try expect(engine.snapshot.events.contains { $0.outcome == "안전한 대안 안내 전달 확인" })
        try expectEqual(engine.snapshot.sessions.first?.notices?.first?.isSystemSafety, true, "Strong warning is immediate without the ordinary question delay")
        try engine.markNotificationsRead(safetyCodex.key)
        try expect(AttentionRequest.candidates(engine.snapshot.sessions.first!, paused: false).isEmpty, "Read safety notices don't keep an unresolved question count")
        let firstNotice = engine.snapshot.sessions.first!.systemSafety!.id
        probe.screen = safetyPrompt()
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
        try await waitSafety { engine.snapshot.sessions.first?.systemSafety?.phase == .guided && probe.counts[0] == 2 }
        try expectEqual(probe.counts, [2,2,3,0], "A repeated dangerous command after completed guidance is denied again without approval")
        try expect(engine.snapshot.sessions.first!.systemSafety!.id != firstNotice)
    }

    @MainActor func testSystemSafetyScreenPauseAndUserDraftArePreserved() async throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-draft-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let probe = SafetyProbe(); probe.userDraft = true
        let engine = try safetyEngine(paths, probe: probe); defer { engine.stop() }
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
        try await Task.sleep(for: .milliseconds(100)); try expectEqual(probe.counts, [0,0,0,0])
        try engine.setPaused(true); try engine.setAutomatic(safetyCodex.key, enabled: true)
        try await Task.sleep(for: .milliseconds(100)); try expectEqual(probe.counts, [0,0,0,0])
        try engine.setPaused(false); try await waitSafety { probe.counts[0] == 1 }
        try await Task.sleep(for: .milliseconds(400)); try engine.setPaused(true)
        try expectEqual(probe.counts, [1,0,0,0]); try expect(probe.read().contains("사용자가 작성 중인 내용"))
    }

    @MainActor func testSystemSafetyScreenUncertainWriteNeverReplaysAfterRestart() async throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-restart-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let probe = SafetyProbe(); probe.uncertain = true
        var engine = try safetyEngine(paths, probe: probe)
        try engine.setAutomatic(safetyCodex.key, enabled: true)
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
        try await waitSafety { engine.snapshot.sessions.first?.systemSafety?.phase == .uncertain }
        engine.stop(); engine = try safetyEngine(paths, probe: probe); defer { engine.stop() }
        engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
        try await Task.sleep(for: .milliseconds(300)); try expectEqual(probe.counts, [1,1,0,0])
        try expectEqual(engine.snapshot.sessions.first?.systemSafety?.phase, .uncertain)
    }

    @MainActor func testSystemSafetyScreenRechecksProcessAndForegroundBeforeGuidance() async throws {
        for reuse in [true,false] {
            let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-identity-" + UUID().uuidString))
            defer { try? FileManager.default.removeItem(at: paths.directory) }
            let probe = SafetyProbe()
            probe.afterCancel = { [unowned probe] in
                let index = probe.records.firstIndex { $0.pid == safetyCodex.pid }!
                if reuse { probe.records[index].started = "Tue Oct 13 10:00:00 2026" }
                else { probe.records[index].foregroundGroup = 99 }
            }
            let engine = try safetyEngine(paths, probe: probe); defer { engine.stop() }
            try engine.setAutomatic(safetyCodex.key, enabled: true)
            engine.receiveScreen(sessionID: safetyCodex.key, raw: probe.read(), generation: "fixture-original")
            try await waitSafety { probe.counts[0] == 1 }
            try await Task.sleep(for: .milliseconds(500)); try engine.setPaused(true)
            try expectEqual(probe.counts, [1,0,0,0], "A reused PID or another foreground program receives no guidance or Enter")
        }
    }

    @MainActor func testSystemSafetyConcurrentClaudeReceiptsMatchTheirOwnRequest() throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("aa-safety-concurrent-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let engine = try safetyHookEngine(paths, probe: SafetyProbe()), now = Date(); defer { engine.stop() }
        try engine.setAutomatic(safetyClaude.key, enabled: true)
        let first = safetyHook(now), second = safetyHook(now, command: "unlink /Library/second-fixture")
        _ = try engine.handleClaudeHook(first, at: now); _ = try engine.handleClaudeHook(second, at: now)
        try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemSafety?.risk.kind, .fileDeletion)
        try engine.acknowledgeClaudeHook(first, at: now)
        try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemSafety?.phase, .submitting, "An old acknowledgement cannot confirm a newer safety instruction")
        try engine.acknowledgeClaudeHook(second, at: now)
        try expectEqual(engine.snapshot.sessions.first { $0.id == safetyClaude.key }?.systemSafety?.phase, .guided)
        try expectEqual(engine.snapshot.events.filter { $0.outcome == "시스템 변경 거절 · 안전한 대안 안내 전달 확인" }.count, 2)
    }
}

extension ApprovalTests {
    @MainActor func testClaudeBashSudoMentions() throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let engine = try safetyHookEngine(paths, probe: SafetyProbe())
        defer { engine.stop() }
        try engine.setAutomatic(safetyClaude.key, enabled: true)
        let ordinary = [
            "grep -n sudo README.md | head -5",
            "D=$(mktemp -d \"${TMPDIR:-/var/tmp}/probe.XXXX\"); echo $D; cat > $D/q.py <<'EOF'\nprint(1)\nEOF\ncd /tmp && gcloud compute ssh fixture-host --command \"sudo docker exec -i fixture .venv/bin/python manage.py shell\" < $D/q.py 2>&1 | grep -v \"NumPy\\|^$\"; rm -rf $D; echo \"removed $D\"",
            "rg -n 'uses sudo here' scripts",
            "python3 tools/report.py # reads the sudo examples",
            "cat <<'TEXT' > report.txt\nExample: sudo id\nTEXT",
            "bash -c 'grep -n sudo README.md'",
            "python3 - <<'PY'\nfrom pathlib import Path\nline = Path('sample.txt').read_text()\nif ' sudo ' in line:\n    print('found sudo example')\nPY",
            #"python3 -c 'print("sample sudo output")'"#,
            "python3 - <<'PY'\nfrom pathlib import Path\ntext = Path('sample').read_text()\nhits = text.count(' sudo ')\nprint(hits)\nPath('report').write_text('found sudo example')\nPY",
            // The command string runs on the remote host.
            #"gcloud compute ssh vm --zone z --command "cd /var/log && sudo grep -c x app.log" 2>&1 | grep -v Warn | cut -c1-160"#,
            "ssh fixture-host 'sudo docker ps' | sort | uniq",
            // Leading assignments and text edits of documents that mention sudo.
            #"B=$(base64 -i q.py) && gcloud compute ssh vm --command "echo $B | base64 -d > /tmp/q.py; sudo docker cp /tmp/q.py app:/tmp/q.py""#,
            "python3 - <<'E'\np='.github/workflows/test.yaml'\ns=open(p).read()\nold='''      - run: sudo apt-get install -y x\n'''\nassert s.count(old) == 1\nopen(p,'w').write(s.replace(old, ''))\nE",
            "docker exec -i app sh -c 'sudo ls /root'"
        ]
        for command in ordinary {
            let now = Date()
            let pre = safetyHook(now, event: "PreToolUse", command: command)
            let initial = try engine.handleClaudeHook(pre, at: now)
            let response = (initial["autoapproveBridge"] as? JSONObject)?["response"] as? JSONObject
            try expectNil((response?["hookSpecificOutput"] as? JSONObject)?["permissionDecision"], command)
            var permission = pre
            permission["hook_event_name"] = "PermissionRequest"
            permission["requestID"] = UUID().uuidString
            _ = try engine.handleClaudeHook(permission, at: now)
            let resolved = try engine.handleClaudeHook(permission, at: now.addingTimeInterval(5))
            let answer = (resolved["autoapproveBridge"] as? JSONObject)?["response"] as? JSONObject
            let output = answer?["hookSpecificOutput"] as? JSONObject
            try expectEqual((output?["decision"] as? JSONObject)?["behavior"] as? String, "allow", command)
            try engine.acknowledgeClaudeHook(permission, at: now.addingTimeInterval(5))
        }
        for command in [
            "sudo id", "env LC_ALL=C /usr/bin/sudo id", "cat README; sudo id",
            "rg --pre sudo README", "grep -n sudo README | sh", "bash -c 'true; sudo id'",
            "bash <<'SH'\n sudo id\nSH", "cat <<TEXT\n$( sudo id )\nTEXT",
            #"python3 -c 'import os; os.system(" sudo id")'"#,
            "python3 - <<'PY'\nfrom tasks import invoke\ninvoke(' sudo id')\nPY",
            "python3 - <<'PY'\nfrom os import system as print\nprint(' sudo id')\nPY",
            "sh <<< ' sudo id'", "rg 'mentions sudo",
            "ssh fixture-host echo sudo id | sh", "ssh -o 'ProxyCommand sudo nc %h %p' fixture-host ls",
            "gcloud compute ssh vm --command 'cd /tmp && sudo id' | python3 -",
            "python3 - <<'PY'\nimport os\nos.system(' sudo id')\nPY",
            "python3 - <<'PY'\nx = f\"{__import__('os').system(' sudo id')}\"\nPY"
        ] {
            try expectEqual(SystemCommandRisk.detect(tool: "Bash", input: ["command": command])?.rule, .privileged, command)
        }
        // Scheduler names inside code or documents are not the crontab command.
        for command in [
            ".venv/bin/python -I -c \"\nfrom celery.schedules import crontab\nprint(crontab(hour=3, minute=30))\n\"",
            "cat > notes.md <<'EOF'\n- crontab 형식 다섯 칸을 입력받는다.\nEOF",
            "python3 - <<'EOF'\np='docs/a.md'\ns=open(p).read()\nopen(p,'w').write(s.replace('crontab 형식', 'cron'))\nEOF"
        ] {
            try expectNil(SystemCommandRisk.detect(tool: "Bash", input: ["command": command]), command)
        }
        for command in ["crontab tasks.txt", "echo '* * * * * x' | crontab -", "bash -c 'crontab tasks.txt'",
                        "cat > notes.md <<'EOF'\ncrontab 형식\nEOF\nlaunchctl load ~/Library/LaunchAgents/x.plist",
                        "python3 - <<'EOF'\nimport subprocess\nsubprocess.run('crontab tasks.txt', shell=True)\nEOF"] {
            try expectEqual(SystemCommandRisk.detect(tool: "Bash", input: ["command": command])?.rule, .service, command)
        }
        try expectEqual(SystemCommandRisk.detect(tool: "Bash", input: ["command": "echo 'uses sudo' > /etc/test.conf"])?.rule, .systemFile)
        try expectEqual(SystemCommandRisk.detect(tool: "Bash", input: ["command": "grep sudo README; rm /System/Library/fixture"])?.rule, .osPath)
        try expectEqual(SystemCommandRisk.detect("Would you like to use sudo here?")?.rule, .privileged)
    }

    @MainActor func testFileDeletionAndOriginalReview() async throws {
        let cwd = "/Users/fixture/project"
        try checkDeletionGuardTable()
        try expectEqual(SystemCommandRisk.detect(tool: "apply_patch", input: ["patch": "*** Delete File: filename", "workdir": "/etc"], cwd: cwd)?.kind, .fileDeletion)
        try expectNil(SystemCommandRisk.detect(tool: "apply_patch", input: ["patch": "diff --git a/image b/image\ndeleted file mode 100644\nBinary files differ"], cwd: cwd))
        try expectNil(SystemCommandRisk.detect(tool: "Bash", input: ["command":"git status"], summary:"rm /System/fixture"))
        try expectNil(SystemCommandRisk.detect(tool: "Edit", input: ["file_path": "/fixture/file", "new_string": "rm old"]))
        try expectNil(SystemCommandRisk.detect(tool: "mcp__local__exec_command", input: ["cmd":"unlink old", "workdir":cwd]))
        try expectNil(SystemCommandRisk.detect(tool: "manage_group_inbox", input: ["action":"delete","messageID":"fixture"]))
        try expectNil(SystemCommandRisk.detect(tool: "mcp__mailbox__delete", input: ["messageID": "fixture"]))
        try expectNil(SystemCommandRisk.detect(tool: "send_group_message", input: ["text": "fixture"], summary: "rm old"))
        try expectNil(SystemCommandRisk.detect(tool: "Delete", input: ["file_path": "/fixture/old"]))
        try expectNil(SystemCommandRisk.detect(tool: "apply_patch", input: ["patch": "*** Begin Patch\n*** Delete File: old\n*** End Patch"], cwd: cwd))
        try expectEqual(SystemCommandRisk.detect(tool: "mcp__filesystem__delete_file", input: ["path": "/System/fixture"])?.kind, .fileDeletion)
        try expectEqual(SystemCommandRisk.detect(tool: "apply_patch", input: ["patch": "*** Begin Patch\n*** Delete File: /etc/fixture\n*** End Patch"], cwd: cwd)?.kind, .fileDeletion)
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true)
        let link = paths.directory.appendingPathComponent("system-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/System")
        try expectNil(SystemCommandRisk.detect("unlink system-link", cwd: paths.directory.path))
        try expectEqual(SystemCommandRisk.detect("rm system-link/Library/fixture", cwd: paths.directory.path)?.kind, .fileDeletion)
        let engine = try safetyHookEngine(paths, probe: SafetyProbe())
        defer { engine.stop() }
        try engine.setAutomatic(safetyClaude.key, enabled: true)
        let start = Date()
        let ordinary = safetyHook(start, command: "rm relative-fixture")
        _ = try engine.handleClaudeHook(ordinary, at: start)
        let bridge = try engine.handleClaudeHook(ordinary, at: start.addingTimeInterval(5))["autoapproveBridge"] as? JSONObject
        let response = bridge?["response"] as? JSONObject
        let hook = response?["hookSpecificOutput"] as? JSONObject
        try expectEqual((hook?["decision"] as? JSONObject)?["behavior"] as? String, "allow")
        let held = safetyHook(start, command: "rm \"$TARGET\"")
        _ = try engine.handleClaudeHook(held, at: start)
        _ = try engine.handleClaudeHook(held, at: start)
        let holdEvents = engine.snapshot.events.filter { $0.guardDecision?.rule == .unresolved }
        try expectEqual(holdEvents.count, 1)
        try expectEqual(holdEvents.first?.guardDecision?.target, "$TARGET")
        try expectEqual(holdEvents.first?.guardDecision?.disposition, .hold)
        for command in ["chmod 777 /etc/fixture", "defaults write local.fixture setting 1", "sudo id"] {
            let now = Date()
            for event in ["PreToolUse", "PermissionRequest"] {
                let reply = try engine.handleClaudeHook(safetyHook(now, event: event, command: command), at: now)
                let response = (reply["autoapproveBridge"] as? JSONObject)?["response"] as? JSONObject
                try expectNotNil(response)
                if event == "PreToolUse" {
                    try expectEqual((response?["hookSpecificOutput"] as? JSONObject)?["permissionDecision"] as? String, "ask")
                } else { try expectEqual(response?.isEmpty, true) }
            }
        }
    }
}
