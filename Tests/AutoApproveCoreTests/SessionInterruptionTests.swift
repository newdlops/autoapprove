import Foundation
import AutoApproveCore

private func interruptionFrame(_ error: String, agent: AgentKind) -> String {
    error + "\n\n" + (agent == .claude ? "❯ " : "› Ask Codex to do anything") + "\n\n? for shortcuts"
}

private final class InterruptionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var inputs: [String] = []
    let reply: ResumeDelivery
    init(_ reply: ResumeDelivery = .sent) { self.reply = reply }
    func send(_ text: String = CodexCapacityStop.resumeText) -> ResumeDelivery { lock.lock(); defer { lock.unlock() }; calls += 1; inputs.append(text); return reply }
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return inputs }
}

private final class ExitProbe: @unchecked Sendable {
    let lock = NSLock()
    var records: [ProcessRecord] = []
    var commands: [String] = []
    var uncertain = false
    var replies: [TerminalDelivery] = []
    var validationReads = 0
    var screen = "To continue this session, run codex resume 00000000-0000-4000-8000-000000000061\nqa% "
    func read() -> [ProcessRecord] { lock.lock(); defer {lock.unlock()}; return records }
    func launch(_ command: String) throws -> TerminalDelivery {
        lock.lock(); defer {lock.unlock()}; commands.append(command)
        if uncertain { throw AppError.message("QA lost result after write") }
        return replies.isEmpty ? .sent : replies.removeFirst()
    }
}

extension ApprovalTests {
    @MainActor func testDiscoveryRecoveryUsesLatestSnapshotAndExactOriginal() throws {
        let root = URL(fileURLWithPath:"/private/tmp/aa-recovery-index-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        for duplicate in [false,true] {
            let records = ProcessDiscovery.parse("""
            41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
            43 1 ttys901 43 42 Mon Sep 21 09:00:00 2026 /bin/bash
            42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /fixture/claude
            """)
            let paths = AppPaths(directory:root.appendingPathComponent(duplicate ? "duplicates" : "fresh"))
            try paths.prepare()
            let store = try AuditStore(path:paths.database)
            let original = records[2]
            try store.set("automatic:"+original.key,"true"); try store.set("paused","true")
            let error = SessionInterruption(id:"fixture-error",kind:.transport,detail:"connection error")
            try store.set("interruption:"+original.key,String(decoding:try JSONEncoder().encode(error),as:UTF8.self))
            let engine = try ApprovalEngine(paths:paths,claudeRegistryReader:{_ in []},processReader:{[]})
            defer { engine.stop() }
            let session = AgentSession(id:original.key,agent:.claude,pid:42,started:original.started,
                tty:"/dev/ttys901",cwd:"/fixture",terminal:.terminal)
            engine.updateDiscovery([session],records:records,claudeRegistrations:[])
            var next = records
            next[2].parent = 43
            next[1].started = "Mon Sep 21 09:00:02 2026"
            let expectedShell = next[1]
            if duplicate {
                var wrongShell = records[1]; wrongShell.tty = "ttys902"
                next.append(wrongShell)
                var reused = original; reused.started = "Mon Sep 21 10:00:00 2026"
                next.insert(reused,at:0)
            }
            engine.updateDiscovery([session],records:next,claudeRegistrations:[])
            engine.updateDiscovery([],records:next.filter {$0.pid != 42},claudeRegistrations:[])
            let encoded = store.value("interruptedSessions") ?? "[]"
            let plans = try JSONDecoder().decode([SessionExitRecovery].self,from:Data(encoded.utf8))
            try expectEqual(plans.count,1)
            try expectEqual(plans[0].shell,expectedShell,"A new snapshot replaces the old parent; ancestor duplicate policy stays first-wins")
            try expectEqual(plans[0].session.started,original.started,"A reused PID cannot replace the exact original lifetime")
            try expectEqual(plans[0].executable,original.executable)
            try expect(engine.snapshot.paused)
            try expect(engine.snapshot.events.isEmpty,"Snapshot bookkeeping never sends recovery input")
        }
    }

    @MainActor func testExitedRecoveryRetriesPastThreeNonWrites() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/aa-exit-nonwrite-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
        42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /usr/local/bin/claude
        """)
        let probe = ExitProbe(); probe.records = records
        probe.replies = [.missingTarget, .screenChanged, .agentMissing, .missingTarget, .sent]
        let adapter = ScreenHostAdapter(screens: { targets in TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: probe.screen) }) },
            approve: { _,_,_ in .sent }, reveal: { _ in nil }, restart: { _,_,command in try probe.launch(command) })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), claudeRegistryReader: { _ in [] }, processReader: { probe.read() }, screenAdapters: [.terminal: adapter])
        defer { engine.stop() }; await engine.connectScreenHost(.terminal)
        engine.interruptionResumeDelays = [0.01]
        var session = AgentSession(id: records[1].key, agent: .claude, pid: 42, started: records[1].started, tty: "/dev/ttys901", cwd: "/tmp/qa", terminal: .terminal)
        session.providerID = "00000000-0000-4000-8000-000000000061"; session.channel = .terminalScreen
        engine.updateDiscovery([session], records: records); try engine.setAutomatic(session.id, enabled: true)
        engine.receiveScreen(sessionID: session.id, raw: interruptionFrame("API Error: Connection error.", agent: .claude), generation: "QA")
        var shell = records[0]; shell.foregroundGroup = shell.processGroup; probe.records = [shell]
        let until = Date().addingTimeInterval(12)
        repeat {
            engine.updateDiscovery([], records: [shell])
            try await Task.sleep(for: .milliseconds(110))
        } while probe.commands.count < 5 && Date() < until
        try await Task.sleep(for: .milliseconds(100))
        try expectEqual(probe.commands.count, 5, "A definite failed launch must remain scheduled past the third attempt")
        try expectEqual(engine.snapshot.sessions.first?.interruption?.recoveryStatus, "awaiting")
        try expectEqual(engine.snapshot.sessions.first?.interruption?.resumeUncertain, true)
        for _ in 0..<3 { engine.updateDiscovery([], records: [shell]); try await Task.sleep(for: .milliseconds(100)) }
        try expectEqual(probe.commands.count, 5, "A confirmed launch is never repeated")
    }

    func testGoalFailureRecoveryUsesLifecycleCommand() throws {
        let frame = interruptionFrame("■ stream disconnected before completion: network error",agent:.codex)
        let stalled = frame.replacingOccurrences(of:"? for shortcuts",with:"? for shortcuts · Goal stalled (/goal resume)")
        guard let stop = CodexCapacityStop.detect(stalled,agent:.codex) else { throw AppError.message("Expected an interrupted Goal") }
        try expectEqual(stop.continuationText,"/goal resume")
        try expectEqual(CodexCapacityStop.detect(frame,agent:.codex)?.continuationText,"이어서 진행하자.")
        try expect(CodexResumeCheck.ready(stalled,region:stop.region,text:stop.continuationText))
        try expectFalse(CodexResumeCheck.ready(stalled,region:stop.region,text:CodexCapacityStop.resumeText))
        for status in ["Goal paused (/goal resume)","Goal hit usage limits (/goal resume)","Goal budget reached","Goal achieved (1h)"] {
            let held = stalled.replacingOccurrences(of:"Goal stalled (/goal resume)",with:status)
            try expect(CodexCapacityStop.detect(held,agent:.codex) == nil,"A held or completed Goal is never resumed")
            try expectFalse(CodexResumeCheck.ready(held,region:stop.region,text:stop.continuationText))
        }
        try expect(CodexCapacityStop.detect(stalled.replacingOccurrences(of:"› Ask Codex to do anything",with:"› 1"),agent:.codex) == nil,"Preserve a user draft, even a single digit")
        try expectEqual(CodexCapacityStop.detect(stalled.replacingOccurrences(of:"■ stream disconnected before completion: network error",with:"• External dependency unavailable"),agent:.codex)?.kind,.goalBlocked,"A blocked Goal does not need an API error")
        let quoted = "Goal stalled (/goal resume)\n\n"+frame
        try expectEqual(CodexCapacityStop.detect(quoted,agent:.codex)?.continuationText,CodexCapacityStop.resumeText,"Only the current status footer counts")
        let working = "› 이어서 진행하자.\n\nWorking · esc to interrupt"
        try expectFalse(CodexResumeCheck.draftVisible(working,text:CodexCapacityStop.resumeText))
        let plain = CodexCapacityStop.detect(frame,agent:.codex)!
        try expectEqual(CodexResumeCheck.state(before:frame,after:working,region:plain.region,text:plain.continuationText),.submitted)
        try expectEqual(CodexResumeCheck.state(before:frame,after:"",region:plain.region,text:plain.continuationText),.typed)
        let resumed = stalled.replacingOccurrences(of:"Goal stalled (/goal resume)",with:"Pursuing goal")
        try expectEqual(CodexResumeCheck.state(before:stalled,after:resumed,region:stop.region,text:stop.continuationText),.submitted)
        try expectEqual(CodexResumeCheck.state(before:stalled,after:stalled,region:stop.region,text:stop.continuationText),.typed)
        var legacy = try JSONSerialization.jsonObject(with:JSONEncoder().encode(stop)) as! JSONObject
        legacy.removeValue(forKey:"inputText")
        try expectEqual(try JSONDecoder().decode(CodexCapacityStop.self,from:JSONSerialization.data(withJSONObject:legacy)).continuationText,CodexCapacityStop.resumeText)
    }

    @MainActor func testGoalRecoveryRetiresNumericApprovalAndAuditsActualCommand() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-goal-error-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let record = ProcessDiscovery.parse("42 1 ttys901 42 42 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")[0]
        let approval = InterruptionProbe(), recovery = InterruptionProbe()
        let adapter = ScreenHostAdapter(screens:{_ in TerminalSnapshot()},approve:{_,_,_ in _ = approval.send("1"); return .sent},reveal:{_ in nil},resume:{_,_,text in recovery.send(text)})
        let engine = try ApprovalEngine(paths:AppPaths(directory:directory),processReader:{[record]},screenAdapters:[.terminal:adapter])
        defer {engine.stop()}
        engine.interruptionResumeDelays = [0.02]
        var session = AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
        session.channel = .terminalScreen; engine.updateDiscovery([session],records:[record]); try engine.setAutomatic(session.id,enabled:true)
        let permission = "Would you like to run the following command?\n\n$ echo QA\n\n› 1. Yes\n  2. No\n\nEnter to confirm or esc to cancel"
        engine.receiveScreen(sessionID:session.id,raw:permission,generation:"QA")
        let frame = interruptionFrame("■ stream disconnected before completion: network error",agent:.codex)+" · Goal stalled (/goal resume)"
        engine.receiveScreen(sessionID:session.id,raw:permission+"\n\n"+frame,generation:"QA")
        try expectEqual(engine.snapshot.sessions.first?.capacityResume?.message,"/goal resume")
        try await Task.sleep(for:.milliseconds(250))
        try expectEqual(approval.count,0,"A permission replaced by an error cannot type 1 into its composer")
        try expectEqual(recovery.texts,["/goal resume"])
        try expectEqual(engine.snapshot.events.first?.answer,"/goal resume")
        try expectEqual(engine.snapshot.sessions.first?.capacityResume?.phase,.awaiting)
        engine.receiveScreen(sessionID:session.id,raw:permission+"\n\n"+frame,generation:"QA")
        try await Task.sleep(for:.milliseconds(80)); try expectEqual(recovery.count,1)
        engine.receiveScreen(sessionID:session.id,raw:"Working · esc to interrupt\n\n› Ask Codex to do anything\n\n? for shortcuts · Pursuing goal",generation:"QA")
        try expectNotNil(engine.snapshot.sessions.first?.interruption?.recoveredAt)
    }

    func testSessionInterruptionDetection() throws {
        let examples: [(AgentKind,String,SessionInterruption.Kind)] = [
            (.codex,"■ stream disconnected before completion: Transport error: network error: error decoding response body",.transport),
            (.codex,"■ unexpected status 503 Service Unavailable",.api),
            (.claude,"API Error: 529 server overloaded",.api),
            (.claude,"API Error: Connection error.",.transport),
            (.claude,"API Error: 401 unauthorized",.authentication)
        ]
        for (agent,error,kind) in examples {
            let frame = interruptionFrame(error,agent:agent)
            let stop = CodexCapacityStop.detect(frame,agent:agent)
            try expectEqual(stop?.kind,kind); try expectEqual(stop?.agent,agent)
            try expectNil(CodexCapacityStop.detect(frame.replacingOccurrences(of:"? for shortcuts",with:"esc to interrupt"),agent:agent))
            try expectNil(CodexCapacityStop.detect(frame.replacingOccurrences(of:error,with:"Note: "+error),agent:agent))
            let glyph = agent == .claude ? "❯ " : "› Ask Codex to do anything"
            try expectNil(CodexCapacityStop.detect(frame.replacingOccurrences(of:glyph,with:(agent == .claude ? "❯ " : "› ")+"직접 작성 중"),agent:agent))
            try expectNil(CodexCapacityStop.detect(frame.replacingOccurrences(of:"\n\n"+glyph,with:"\n\n● Completed a later response\n\n"+glyph),agent:agent))
        }
    }

    func testInterruptionNotificationKeepsEndedFailureAndDeduplicates() throws {
        var session = AgentSession(id:"qa-error",agent:.codex,pid:41,started:"QA",tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
        session.interruption = SessionInterruption(id:"episode",kind:.transport,detail:"network error")
        session.setPhase(.ended,detail:"CLI exited")
        let directory = URL(fileURLWithPath:"/private/tmp/aa-error-notice-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let engine = try ApprovalEngine(paths:AppPaths(directory:directory),processReader:{ [] })
        var snapshot = engine.snapshot; snapshot.sessions = [session]
        var tracker = AttentionTracker()
        let first = tracker.update(snapshot), second = tracker.update(snapshot)
        try expectEqual(first.count,1); try expectEqual(first.first?.kind,.interruption)
        try expectEqual(first.first?.id,second.first?.id)
        try expect(first.first?.title.contains("작업 중단") == true)
        try expect(session.needsReview); try expectEqual(session.phaseTitle,"오류로 종료됨")
        var normal = session; normal.interruption = nil
        snapshot.sessions = [normal]
        try expectEqual(tracker.update(snapshot).count,0)
        var inbox = SessionInbox(); let now = Date()
        let candidate = SessionInbox.Candidate(key:"error",kind:.question,summary:"작업 중단",isInterruption:true)
        inbox.update([candidate],at:now); inbox.update([candidate],at:now.addingTimeInterval(1))
        try expectEqual(inbox.entries.first?.title,"작업 중단")
    }

    @MainActor func testTransientRecoverySupportsClaudeAndPersistsUncertainWrites() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-interruption-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        for agent in [AgentKind.codex,.claude] {
            let record = ProcessDiscovery.parse("42 1 ttys901 42 42 Mon Sep 21 09:00:00 2026 /usr/local/bin/"+agent.rawValue)[0]
            let probe = InterruptionProbe(.typed)
            let adapter = ScreenHostAdapter(screens:{ _ in TerminalSnapshot() },approve:{ _,_,_ in .sent },reveal:{ _ in nil },resume:{ _,_,_ in probe.send() })
            let paths = AppPaths(directory:directory.appendingPathComponent(agent.rawValue))
            func engine() throws -> ApprovalEngine {
                let value = try ApprovalEngine(paths:paths,processReader:{ [record] },screenAdapters:[.terminal:adapter])
                value.interruptionResumeDelays = [0.03]
                var session = AgentSession(id:record.key,agent:agent,pid:record.pid,started:record.started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
                session.channel = .terminalScreen; value.updateDiscovery([session],records:[record]); return value
            }
            let frame = interruptionFrame(agent == .codex ? "■ stream disconnected before completion: network error" : "API Error: Connection error.",agent:agent)
            let subject = try engine(); try subject.setAutomatic(record.key,enabled:true)
            subject.receiveScreen(sessionID:record.key,raw:frame,generation:"QA")
            try expectEqual(subject.snapshot.sessions.first?.interruption?.kind,.transport)
            try subject.markNotificationsRead(record.key, interruptionID: subject.snapshot.sessions.first!.interruption!.id)
            try expectNotNil(subject.snapshot.sessions.first?.interruption?.acknowledgedAt)
            try await Task.sleep(for:.milliseconds(250))
            try expectEqual(probe.count,1); try expectEqual(subject.snapshot.sessions.first?.capacityResume?.phase,.review)
            subject.stop()
            let restored = try engine(); restored.receiveScreen(sessionID:record.key,raw:frame,generation:"QA")
            try await Task.sleep(for:.milliseconds(250))
            try expectEqual(probe.count,1,"An app restart cannot repeat an uncertain continuation")
            try expectEqual(restored.snapshot.sessions.first?.capacityResume?.phase,.review)
            restored.stop()
        }
    }

    func testExitedRecoveryRequiresExactConversationAndIdleOriginalShell() throws {
        let records = ProcessDiscovery.parse("""
        41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
        42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /tmp/qa folder/codex
        """)
        for name in ["-zsh","-bash","-sh","-fish","-dash","-ksh","-tcsh","-csh","/bin/csh","/bin/tcsh"] {
            var login=records[0];login.executable=name;login.foregroundGroup=login.processGroup
            try expect(SessionExitRecovery.isShell(login))
            let selected=ProcessDiscovery.sessions(records).first!
            let saved=SessionExitRecovery(session:selected,process:records[1],shell:login,conversationID:nil)
            try expectNotNil(saved.verifiedShell(in:[login]))
        }
        for shellName in ["/bin/csh", "-tcsh", "-zsh"] {
            var shell=records[0]; shell.executable=shellName
            var process=records[1]; process.executable="/tmp/Projects!/claude"
            var agent=ProcessDiscovery.sessions(records).first!; agent.agent = .claude
            let command=SessionExitRecovery(session:agent,process:process,shell:shell,conversationID:"00000000-0000-4000-8000-000000000061").command
            try expect(command?.hasPrefix(shellName == "-zsh" ? "'/tmp/Projects!/claude'" : "'/tmp/Projects\\!/claude'") == true)
        }
        for name in ["--zsh","-python","/tmp/-zsh","-zsh command","-","-zsh\0ignored"] {
            var other=records[0];other.executable=name;try expectFalse(SessionExitRecovery.isShell(other))
        }
        let session = AgentSession(id:records[1].key,agent:.codex,pid:42,started:records[1].started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
        let plan = SessionExitRecovery(session:session,process:records[1],shell:records[0],conversationID:"00000000-0000-4000-8000-000000000061")
        try expect(plan.command?.contains("'resume' '00000000-0000-4000-8000-000000000061'") == true)
        try expect(!plan.command!.contains("--last")); try expect(!plan.command!.contains("fork"))
        var claude = session; claude.agent = .claude
        for name in ["claude", "./x/claude", "claude\n", "/tmp/claude\u{0085}"] {
            var process = records[1]; process.executable = name
            let saved = SessionExitRecovery(session: claude, process: process, shell: records[0], conversationID: plan.conversationID)
            if name == "claude" { try expect(saved.command?.hasPrefix("'claude' '--resume' ") == true) }
            else { try expectNil(saved.command) }
        }
        let prior = try JSONEncoder().encode(plan)
        var legacy = try JSONSerialization.jsonObject(with: prior) as! JSONObject
        legacy["state"] = "unknown_future_value"
        let migrated = try JSONDecoder().decode(SessionExitRecovery.self, from: JSONSerialization.data(withJSONObject: legacy))
        try expectEqual(migrated.state, .review, "A single unknown persisted state must retain a non-launching recovery notice")
        try expectNil(plan.verifiedShell(in:records))
        var shell = records[0]; shell.foregroundGroup = 41
        try expectNotNil(plan.verifiedShell(in:[shell]))
        var other = records[1]; other.pid = 44; other.processGroup = 41
        try expectNil(plan.verifiedShell(in:[shell,other]))
        shell.started = "changed"; try expectNil(plan.verifiedShell(in:[shell]))
        try expect(SessionExitRecovery.emptyShellPrompt("history\nqa% "))
        try expect(!SessionExitRecovery.emptyShellPrompt("qa% unfinished command"))
        try expect(SessionExitRecovery.emptyShellPrompt("❯ "))
        try expect(SessionExitRecovery.emptyShellPrompt("project on main\n❯ "))
        try expect(!SessionExitRecovery.emptyShellPrompt("project on main\n❯ echo pending"))
        try expect(!SessionExitRecovery.emptyShellPrompt("──────────\n❯ "))
        try expectEqual(SessionExitRecovery.conversation(in:"To continue this session, run codex resume 00000000-0000-4000-8000-000000000061\nqa% "),"00000000-0000-4000-8000-000000000061")
        try expectNil(SessionExitRecovery.conversation(in:"Example: To continue this session, run codex resume 00000000-0000-4000-8000-000000000061"))
        var unknown = plan; unknown.conversationID = nil; try expectNil(unknown.command)
        let script = try TerminalAdapter.restartScript(target:ScreenTarget(tty:session.tty),expected:"qa%",command:plan.command!)
        try expect(script.contains("jobs.length !== 1")); try expect(script.contains("if (tab.tty() !== target.tty)"))
    }

    @MainActor func testExitedCodexWithoutHomeDoesNotBorrowAnotherLogin() async throws {
        let directory=URL(fileURLWithPath:"/private/tmp/aa-exit-home-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let records=ProcessDiscovery.parse("""
        41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
        42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /owned/missing/codex
        """)
        let probe=ExitProbe();probe.records=records
        let adapter=ScreenHostAdapter(screens:{ targets in TerminalSnapshot(screens:targets.map{TerminalScreen(tty:$0.tty,contents:probe.screen)}) },
            approve:{_,_,_ in .sent},reveal:{_ in nil},restart:{_,_,command in try probe.launch(command)})
        let paths=AppPaths(directory:directory)
        let engine=try ApprovalEngine(paths:paths,processReader:{probe.read()},screenAdapters:[.terminal:adapter])
        defer {engine.stop()}
        await engine.connectScreenHost(.terminal);engine.interruptionResumeDelays=[0.01]
        var session=AgentSession(id:records[1].key,agent:.codex,pid:42,started:records[1].started,tty:"/dev/ttys901",cwd:"/owned",terminal:.terminal)
        session.channel = .terminalScreen
        engine.updateDiscovery([session],records:records);try engine.setAutomatic(session.id,enabled:true)
        engine.receiveScreen(sessionID:session.id,raw:interruptionFrame("■ stream disconnected before completion: network error",agent:.codex),generation:"QA")
        var shell=records[0];shell.foregroundGroup=shell.processGroup;probe.records=[shell]
        engine.updateDiscovery([],records:[shell]);try await Task.sleep(for:.milliseconds(30));engine.updateDiscovery([],records:[shell])
        let deadline=Date().addingTimeInterval(3)
        while engine.snapshot.sessions.first?.interruption?.recoveryStatus != "review",Date()<deadline {try await Task.sleep(for:.milliseconds(25))}
        try expectEqual(probe.commands.count,0)
        try expectEqual(engine.snapshot.sessions.first?.interruption?.recoveryStatus,"review")
        try expect(engine.snapshot.sessions.first?.interruption?.recoveryDetail?.contains("로그인 홈") == true)
        engine.stop()
        let restored=try ApprovalEngine(paths:paths,processReader:{probe.read()},screenAdapters:[.terminal:adapter])
        defer {restored.stop()};restored.updateDiscovery([],records:[shell])
        try expectEqual(restored.snapshot.sessions.first?.interruption?.recoveryStatus,"review")
        try expectEqual(probe.commands.count,0)
    }

    @MainActor func testExitedRecoveryRestoresExactConversationAndNeverReplays() async throws {
        try await checkRecoveryIntentAndReplacement()
        for outcome in ["sent", "uncertain", "foregroundChanged"] {
            let uncertain = outcome == "uncertain"
            let directory = URL(fileURLWithPath:"/private/tmp/aa-exit-"+UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:directory)}
            let records = ProcessDiscovery.parse("""
            41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
            42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /usr/local/bin/claude
            """)
            let probe = ExitProbe(); probe.records = records; probe.uncertain = uncertain
            let adapter = ScreenHostAdapter(screens:{ targets in TerminalSnapshot(screens:targets.map {TerminalScreen(tty:$0.tty,contents:probe.screen)}) },approve:{_,_,_ in .sent},reveal:{_ in nil},restart:{_,_,command in try probe.launch(command)},
                validationScreens:{ targets in
                    probe.lock.withLock {
                        probe.validationReads += 1
                        if outcome == "foregroundChanged", probe.validationReads == 2, var foreign = probe.records.first {
                            foreign.pid = 99
                            foreign.executable = "/bin/cat"
                            probe.records.append(foreign)
                        }
                    }
                    return TerminalSnapshot(screens:targets.map {TerminalScreen(tty:$0.tty,contents:probe.screen)}) })
            let paths = AppPaths(directory:directory)
            let engine = try ApprovalEngine(paths:paths,claudeRegistryReader:{_ in []},processReader:{probe.read()},screenAdapters:[.terminal:adapter])
            await engine.connectScreenHost(.terminal)
            engine.interruptionResumeDelays = [0.01]
            var session = AgentSession(id:records[1].key,agent:.claude,pid:42,started:records[1].started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
            session.providerID = "00000000-0000-4000-8000-000000000061"; session.channel = .terminalScreen
            engine.updateDiscovery([session],records:records); try engine.setAutomatic(session.id,enabled:true)
            engine.receiveScreen(sessionID:session.id,raw:interruptionFrame("API Error: Connection error.",agent:.claude),generation:"QA")
            var shell = records[0]; shell.foregroundGroup = shell.processGroup; probe.records = [shell]
            engine.updateDiscovery([],records:[shell]); try await Task.sleep(for:.milliseconds(30)); engine.updateDiscovery([],records:[shell])
            try await Task.sleep(for:.milliseconds(1400))
            if outcome == "foregroundChanged" {
                try expect(probe.commands.isEmpty, "A foreground job that appeared after validation must not receive the resume command")
                try expectEqual(engine.snapshot.sessions.first?.interruption?.recoveryStatus, "scheduled")
                engine.stop()
                continue
            }
            try expectEqual(probe.commands.count,1)
            try expect(probe.lock.withLock { probe.validationReads } >= 2, "Exit recovery must freshly compare the original contents twice")
            try expect(probe.commands[0].contains("'--resume' '00000000-0000-4000-8000-000000000061'"))
            try expectEqual(engine.snapshot.sessions.first?.interruption?.recoveryStatus,uncertain ? "review" : "awaiting")
            engine.stop()
            let restored = try ApprovalEngine(paths:paths,claudeRegistryReader:{_ in []},processReader:{probe.read()},screenAdapters:[.terminal:adapter])
            restored.updateDiscovery([],records:[shell]); try await Task.sleep(for:.milliseconds(50)); try expectEqual(probe.commands.count,1)
            try expectEqual(restored.snapshot.sessions.first?.phase,.ended)
            if !uncertain {
                var process = records[1]; process.pid = 43; process.started = "Mon Sep 21 09:01:00 2026"; process.processGroup = 43; process.foregroundGroup = 43
                var next = session; next.id = process.key; next.pid = process.pid; next.started = process.started; next.channel = .terminalScreen
                probe.records = [shell,process]; restored.updateDiscovery([next],records:probe.records)
                try await Task.sleep(for:.milliseconds(100))
                let old = restored.snapshot.sessions.first {$0.id == session.id}
                try expectEqual(old?.interruption?.resumedSessionID,next.id); try expectNotNil(old?.interruption?.recoveredAt)
                try expect(restored.snapshot.sessions.first {$0.id == next.id}?.automatic == true)
            }
            restored.stop()
        }
    }

    @MainActor private func checkRecoveryIntentAndReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-recovery-intent-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let conversation = UUID().uuidString.lowercased()
        for scenario in ["userExit", "otherCLI", "sameConversation", "disabled", "reconnect", "codexOriginal", "codexOther", "codexUnknown"] {
            let isCodex = scenario.hasPrefix("codex")
            let cli = isCodex ? "codex" : "claude"
            let records = ProcessDiscovery.parse("""
            41 1 ttys901 41 42 Mon Sep 21 09:00:00 2026 /bin/zsh
            42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 \(cli)
            """)
            let paths = AppPaths(directory: root.appendingPathComponent(scenario))
            try paths.prepare()
            let store = try AuditStore(path: paths.database)
            let failed = SessionInterruption(id: "owned-failure", kind: .transport, detail: "fixture")
            try store.set("interruption:" + records[1].key, String(decoding: try JSONEncoder().encode(failed), as: UTF8.self))
            try store.set("automatic:" + records[1].key, "true")
            let probe = ExitProbe()
            probe.records = records
            let adapter = ScreenHostAdapter(screens: { targets in TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: probe.screen) }) },
                approve: { _,_,_ in .sent }, reveal: { _ in nil }, restart: { _,_,command in try probe.launch(command) })
            let activity = NativeKeyboardActivity(idleSeconds: { 0.2 }, frontmostBundle: { scenario == "codexUnknown" ? nil : "com.apple.Terminal" }, inputTargetTTY: { _ in scenario == "codexOriginal" ? "/dev/ttys901" : "/dev/ttys902" })
            let engine = try ApprovalEngine(paths:paths, claudeRegistryReader:{_ in []}, processReader:{probe.read()},
                screenAdapters:[.terminal:adapter], nativeKeyboardActivity:isCodex ? activity : .inactive)
            defer { engine.stop() }
            var session = AgentSession(id:records[1].key,agent:isCodex ? .codex : .claude,pid:42,started:records[1].started,
                tty:"/dev/ttys901",cwd:"/fixture",terminal:.terminal)
            session.providerID = conversation; session.channel = .terminalScreen
            engine.interruptionResumeDelays = scenario == "reconnect" ? [0.01] : [100]
            engine.updateDiscovery([session], records:records, claudeRegistrations:[])
            var shell = records[0]; shell.foregroundGroup = shell.processGroup
            probe.records = [shell]
            func status() -> String? { engine.snapshot.sessions.first(where: {$0.id == session.id})?.interruption?.recoveryStatus }
            if scenario == "userExit" {
                _ = engine.handleHook(["hook_event_name":"SessionEnd", "session_id":conversation, "reason":"prompt_input_exit",
                    "agentPID":42, "agentStarted":records[1].started, "tty":session.tty, "requestID":UUID().uuidString])
                // A still-live process snapshot after SessionEnd cannot rearm this failure.
                engine.updateDiscovery([session], records:records, claudeRegistrations:[])
            }
            engine.updateDiscovery([], records:[shell], claudeRegistrations:[])
            switch scenario {
            case "userExit":
                try expectEqual(status(), "review")
            case "otherCLI", "sameConversation":
                var replacement = records[1]; replacement.pid = 43; replacement.processGroup = 43
                replacement.foregroundGroup = 43; replacement.started = "Mon Sep 21 09:00:10 2026"
                var next = session; next.id = replacement.key; next.pid = 43; next.started = replacement.started
                next.providerID = scenario == "sameConversation" ? conversation : UUID().uuidString
                engine.updateDiscovery([next], records:[shell,replacement], claudeRegistrations:[])
                try await Task.sleep(for: .milliseconds(100))
                engine.updateDiscovery([], records:[shell], claudeRegistrations:[])
                try expectEqual(status(),scenario == "sameConversation" ? "recovered" : "review")
            case "disabled":
                try engine.setAutomatic(session.id,enabled:false)
                engine.updateDiscovery([],records:[shell], claudeRegistrations:[])
                try expectEqual(status(), "cancelled")
            case "reconnect":
                let until = Date().addingTimeInterval(4)
                while status() != "unavailable" && Date() < until {
                    try await Task.sleep(for:.milliseconds(25)); engine.updateDiscovery([],records:[shell],claudeRegistrations:[])
                }
                try expectEqual(status(), "unavailable")
                try expectFalse(engine.snapshot.sessions.first(where: {$0.id == session.id})!.automatic)
                await engine.connectScreenHost(.terminal)
                let deadline = Date().addingTimeInterval(5)
                while probe.commands.isEmpty && Date() < deadline {
                    engine.updateDiscovery([], records:[shell], claudeRegistrations:[])
                    try await Task.sleep(for: .milliseconds(40))
                }
                try expectEqual(probe.commands.count,1)
                try expect(probe.commands[0].hasPrefix("'claude' '--resume' "))
            default:
                try await Task.sleep(for:.milliseconds(100))
                try expectEqual(status(), scenario == "codexOriginal" ? "review" : "scheduled")
            }
            if scenario != "reconnect" { try expect(probe.commands.isEmpty) }
        }
    }

    @MainActor func testNormalExitDoesNotRestartAndEmptyRecoveryScheduleIsSafe() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-normal-exit-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let record = ProcessDiscovery.parse("42 1 ttys901 42 42 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")[0]
        let probe = ExitProbe(), adapter = ScreenHostAdapter(screens:{_ in TerminalSnapshot()},approve:{_,_,_ in .sent},reveal:{_ in nil},restart:{_,_,command in try probe.launch(command)})
        let engine = try ApprovalEngine(paths:AppPaths(directory:directory),processReader:{[]},screenAdapters:[.terminal:adapter])
        var session = AgentSession(id:record.key,agent:.codex,pid:42,started:record.started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
        session.channel = .terminalScreen; engine.updateDiscovery([session],records:[record]); try engine.setAutomatic(record.key,enabled:true)
        engine.updateDiscovery([],records:[]); try await Task.sleep(for:.milliseconds(50))
        try expectEqual(probe.commands.count,0); try expectNil(engine.snapshot.sessions.first?.interruption)
        var nextRecord = record; nextRecord.pid = 43
        session.id = nextRecord.key; session.pid = nextRecord.pid
        engine.updateDiscovery([session],records:[nextRecord]); try engine.setAutomatic(nextRecord.key,enabled:true)
        engine.interruptionResumeDelays = []
        engine.receiveScreen(sessionID:nextRecord.key,raw:interruptionFrame("■ network error",agent:.codex),generation:"QA")
        try expectEqual(engine.snapshot.sessions.first {$0.id == nextRecord.key}?.capacityResume?.phase,.review); engine.stop()
    }

    func testStopFailureHookMigrationPreservesUserHooks() throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-stop-failure-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let url = directory.appendingPathComponent("settings.json"), executable = "/tmp/autoapprove"
        var settings = HookInstaller.merged(["env":["KEEP":"yes"]],executable:executable)
        var hooks = settings["hooks"] as! [String:[JSONObject]]; hooks.removeValue(forKey:"StopFailure"); settings["hooks"] = hooks
        try JSONSerialization.data(withJSONObject:settings).write(to:url)
        try expectNotNil(try HookInstaller.upgradeTimeouts(executable:executable,url:url))
        let migrated = try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! JSONObject
        try expectEqual((migrated["env"] as? [String:String])?["KEEP"],"yes")
        try expectNotNil((migrated["hooks"] as? [String:[JSONObject]])?["StopFailure"])
        try expectNil(try HookInstaller.upgradeTimeouts(executable:executable,url:url))
        hooks["StopFailure"] = []; settings["hooks"] = hooks
        try JSONSerialization.data(withJSONObject:settings).write(to:url)
        try expectNil(try HookInstaller.upgradeTimeouts(executable:executable,url:url))
        try expectEqual(SessionInterruption.Kind.claudeFailure("billing_error"),.configuration)
        try expect(SessionInterruption.Kind.claudeFailure("authentication_failed").retryable)
    }

    @MainActor func testCompactInventoryDefersAuditWithoutLosingExactHistory() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-cold-inventory-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let paths = AppPaths(directory:directory); try paths.prepare()
        let store = try AuditStore(path:paths.database)
        let record = ProcessDiscovery.parse("42 1 ttys901 42 42 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")[0]
        let session = AgentSession(id:record.key,agent:.codex,pid:42,started:record.started,tty:"/dev/ttys901",cwd:"/tmp/qa",terminal:.terminal)
        for index in 0..<200 { try store.append(AuditEvent(sessionID:session.id,summary:"QA \(index)",outcome:"승인 전달",source:"QA",request:String(repeating:"private audit body ",count:500))) }
        let engine = try ApprovalEngine(paths:paths,processReader:{[record]})
        engine.updateDiscovery([session],records:[record]); try engine.setWebEnabled(true,port:0,bonjourEnabled:false,discoveryAddresses:{[]})
        defer {engine.stop()}
        let service = engine.webService!
        func get(_ route: String) async throws -> RemoteHTTPResponse {
            let request = try RemoteHTTPRequest.parse(Data("GET \(route) HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))!
            return await service.handle(request)
        }
        let full = try await get("/api/state"), initial = try await get("/api/network?initial=1")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let value = try decoder.decode(RemoteDashboard.self,from:initial.body)
        try expectEqual(value.partial,true); try expectEqual(value.nodes.first?.state?.sessions.count,1)
        try expectEqual(value.nodes.first?.state?.snapshot.sessions.count,0); try expectEqual(value.nodes.first?.state?.snapshot.events.count,0)
        try expect(initial.body.count * 100 < full.body.count,"Inventory must not carry full audit bodies")
        let history = try await get("/api/history?session="+session.id.addingPercentEncoding(withAllowedCharacters:.urlQueryAllowed)!)
        let events = try decoder.decode([AuditEvent].self,from:history.body)
        try expectEqual(events.count,12); try expect(events.allSatisfy {$0.request?.contains("private audit body") == true})
        let missing = try await get("/api/history?session=other"); try expectEqual(missing.status,404)
    }

    @MainActor func testClaudeStopFailurePublishesAnErrorAndClearsOnUserProgress() throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aa-failure-hook-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let record = ProcessDiscovery.parse("42 1 ttys901 42 42 Mon Sep 21 09:00:00 2026 /usr/local/bin/claude")[0]
        let engine = try ApprovalEngine(paths:AppPaths(directory:directory),claudeRegistryReader:{_ in []},processReader:{[record]})
        engine.updateDiscovery(ProcessDiscovery.sessions([record]),records:[record])
        var payload: JSONObject = ["hook_event_name":"StopFailure","session_id":"00000000-0000-4000-8000-000000000061","requestID":UUID().uuidString,
            "agentPID":42,"agentStarted":record.started,"tty":"/dev/ttys901","error":"server_error","error_details":"API Error: 503"]
        _ = engine.handleHook(payload)
        try expectEqual(engine.snapshot.sessions.first?.interruption?.kind,.api)
        try expectNil(engine.snapshot.sessions.first?.completion)
        payload["hook_event_name"] = "UserPromptSubmit"; payload["requestID"] = UUID().uuidString
        _ = engine.handleHook(payload)
        try expectNotNil(engine.snapshot.sessions.first?.interruption?.recoveredAt)
        try expectEqual(engine.snapshot.sessions.first?.phase,.working); engine.stop()
    }
}
