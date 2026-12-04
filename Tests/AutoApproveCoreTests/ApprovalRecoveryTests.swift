import Foundation
import AppKit
import CryptoKit
import Darwin
import JavaScriptCore
import CoreGraphics
import TerminalInputSupport
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

private func recoveryPrompt(_ command: String, agent: AgentKind = .codex) -> String {
    let heading = agent == .codex ? "Would you like to run the following command?" : "Bash command\n  \(command)\nDo you want to proceed?"
    let context = agent == .codex ? "\n\n  $ \(command)" : ""
    return heading + context + "\n\n› 1. Yes\n  2. No\n\nEnter to confirm or esc to cancel"
}

private final class ApprovalRecoveryProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var calls: [(ScreenTarget, String)] = []
    var blockedTTY: String?
    var rejectFirst = false
    var deferFirst = false
    var throwFirst = false
    var requiredFrame:String?
    var readsAtAcceptance:(@Sendable()->Int)?
    private var acceptedReads:[Int]=[]
    func approve(_ target: ScreenTarget, _ raw: String) throws -> TerminalDelivery {
        lock.lock(); calls.append((target, raw)); let first = calls.count == 1; lock.unlock()
        if first && target.tty == blockedTTY { _ = gate.wait(timeout: .now() + 5) }
        if first && deferFirst { throw AutomationIPC.InputNotStarted(.busy) }
        if first && throwFirst { throw AppError.message("Fixture lost delivery receipt") }
        if let requiredFrame,raw != requiredFrame {return .screenChanged}
        if let count=readsAtAcceptance?() {lock.lock();acceptedReads.append(count);lock.unlock()}
        return first && rejectFirst ? .screenChanged : .sent
    }
    func release() { gate.signal() }
    var inputs: [(ScreenTarget, String)] { lock.lock(); defer { lock.unlock() }; return calls }
    var acceptanceReadCounts:[Int] {lock.lock();defer {lock.unlock()};return acceptedReads}
}

private final class NativeTypingActivity:@unchecked Sendable {
    private let lock = NSLock()
    private var idle:TimeInterval = 0,bundle:String? = ScreenHost.iterm.bundleID
    func set(idle:TimeInterval,bundle:String?) {lock.lock();self.idle = idle;self.bundle = bundle;lock.unlock()}
    var activity:NativeKeyboardActivity {NativeKeyboardActivity(idleSeconds:{self.lock.lock();defer {self.lock.unlock()};return self.idle},frontmostBundle:{self.lock.lock();defer {self.lock.unlock()};return self.bundle})}
}

private final class NativeTypingValidationGate:@unchecked Sendable {
    private let lock = NSLock(),gate = DispatchSemaphore(value:0)
    private var entered = false
    func wait() {lock.lock();let first = !entered;entered = true;lock.unlock();if first {_ = gate.wait(timeout:.now()+3)}}
    var started:Bool {lock.lock();defer {lock.unlock()};return entered}
    func release() {gate.signal()}
}

private let computerUsePermission="""
Field 1/1
Allow Computer Use to use "AutoApprove Profiles QA"?

App: AutoApprove Profiles QA

› 1. Allow                  Run the tool and continue
  2. Allow for this session Run the tool and remember this choice for this session
  3. Always allow           Run the tool and remember this choice for future tool calls
  4. Cancel                 Cancel this tool call
enter to submit | esc to cancel
"""
private final class DeliveredFrameProbe:@unchecked Sendable {
    let frame:String
    private let lock=NSLock()
    private var reads:[ScreenTarget]=[]
    init(_ frame:String) {self.frame=frame}
    func read(_ targets:[ScreenTarget]) -> TerminalSnapshot {
        lock.lock();reads += targets;lock.unlock()
        return .init(screens:targets.map {.init(tty:$0.tty,contents:frame)})
    }
    var targets:[ScreenTarget] {lock.lock();defer {lock.unlock()};return reads}
}

extension ApprovalTests {
#if DEBUG
    func testCancelledScreenReservationReleasesOnlyItsToken() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id
        engine.receiveScreen(sessionID: id, raw: recoveryPrompt("pwd"), generation: "fixture")
        try expect(engine.screens[id]?.scheduledID != nil)
        engine.automationRuntime.cancelScreenApprovals(id)
        try await waitForRecovery({ engine.screens[id]?.scheduledID == nil }, "Cancelled before launch")
        engine.screens[id]?.retryAfter = Date(timeIntervalSinceNow: 60)
        engine.scheduleScreenApproval(id)
        try expect(engine.screens[id]?.scheduledID != nil)
        await Task.yield()
        engine.automationRuntime.cancelScreenApprovals(id)
        try await waitForRecovery({ engine.screens[id]?.scheduledID == nil }, "Cancelled during backoff")
        engine.scheduleScreenApproval(id)
        let replacement = UUID()
        engine.automationRuntime.cancelScreenApprovals(id)
        engine.screens[id]?.scheduledID = replacement
        try await waitForRecovery({ !engine.automationRuntime.sessionIDs.contains(id) }, "Cancelled task still registered")
        try expectEqual(engine.screens[id]?.scheduledID, replacement)
        try expect(probe.inputs.isEmpty)
    }
#endif
    @MainActor func testCodexFenceHoldsPreserveReasonAndAudit() throws {
        let probe = ApprovalRecoveryProbe()
        let (engine,sessions,dir) = try recoveryEngine(probe, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: dir) }
        let base = recoveryPrompt("echo fixture").replacingOccurrences(of: "1. Yes", with: "1. Yes, proceed (y)")
            .replacingOccurrences(of: "2. No", with: "2. No, and tell Codex what to do differently (esc)")
        try expect(PromptDetector.detect(base, agent: .codex) != nil)
        for quoted in ["```text\n" + base + "\n```", "• Ran a command\n    ```text\n" + base] {
            try expectNil(PromptDetector.detect(quoted, agent: .codex))
            try expectNil(TerminalChoiceQuestion.detectPermission(quoted, agent: .codex))
        }
        for (raw, phrase) in [("   ```\n\n" + base, "제목 앞의 코드 블록"),
                              (base.replacingOccurrences(of: "echo fixture", with: "echo 'prefix ``` suffix'"), "요청에 코드 블록")] {
            try expectNil(PromptDetector.detect(raw, agent: .codex))
            try expectNil(TerminalChoiceQuestion.detectPermission(raw, agent: .codex))
            for _ in 0..<2 { engine.receiveScreen(sessionID: sessions[0].id, raw: raw, generation: "fixture") }
            let current = engine.snapshot.sessions.first { $0.id == sessions[0].id }
            try expect(current?.pendingInTerminal == true && current?.pendingSummary?.contains(phrase) == true)
            try expectEqual(engine.snapshot.events.filter { $0.outcome.contains(phrase) }.count, 1)
        }
        try expect(probe.inputs.isEmpty)
    }

    func testTerminalTimeoutRetriesOnlyBeforeDispatch() async throws {
        final class CapturedScript: @unchecked Sendable {
            let lock = NSLock()
            var text = ""
            func save(_ value: String) { lock.withLock { text = value } }
            func run() throws -> String {
                let source = lock.withLock { text }
                let result = try CommandRunner.run("/usr/bin/osascript", ["-l", "JavaScript"], input: Data(source.utf8))
                try expectEqual(result.status, 0, result.error)
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let target = ScreenTarget(tty: "/dev/fixture"), raw = recoveryPrompt("pwd")
        let literal = String(decoding: try JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed), as: UTF8.self)
        for (host, dispatched) in [(ScreenHost.terminal,false),(.terminal,true),(.iterm,false),(.iterm,true)] {
            let captured = CapturedScript()
            var adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
            adapter.guardedApproval = { target, screen, agent, permit in
                let script = host == .iterm
                    ? try ITermAdapter.approvalScript(target: target, expectedScreen: screen, agent: agent, permit: permit)
                    : try TerminalAdapter.approvalScript(tty: target.tty, expectedScreen: screen, agent: agent, permit: permit)
                captured.save("""
                    (() => {
                    let writes = 0;
                    const tab = {tty:()=>'/dev/fixture', processes:()=>['codex'], contents:()=>\(literal),
                      rows:()=>100, variable:()=>0, write:x=>{if(x.text!=='')throw Error('Extra input');writes++}};
                    tab.sessions=()=>[tab];
                    function Application() { return {running:()=>true,frontmost:()=>false,
                      windows:()=>[{tabs:()=>[tab]}],doScript:(s, opts)=>{if(opts.in!==tab)throw Error('Wrong tab');writes++}}; }
                    \(terminalFixtureAddresses)
                    const status = \(script)
                    return status + ':' + writes;
                    })();
                    """)
                if dispatched { try expectEqual(try captured.run(), "sent:1") }
                throw AutomationIPC.Failure.timeout
            }
            do {
                _ = try await adapter.dispatchApproval(host, target: target, screen: raw, agent: .codex)
                throw AppError.message("A missing reply cannot report successful delivery")
            } catch is AutomationIPC.InputNotStarted {
                try expectFalse(dispatched, "An attempted write must stay uncertain")
            } catch AutomationIPC.Failure.timeout {
                try expect(dispatched, "A cancelled permit proves no input began")
            }
            try expectEqual(try captured.run(), "missingTarget:0", "A late worker cannot enter the next dialog")
        }
    }

    func testBackgroundMonitorDeliversCompleteFramesBeforeSiblingTimeout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = ProcessDiscovery.parse((1...4).map { i in
            "\(93100+i) 1 ttys70\(i) \(93100+i) \(93100+i) Mon Sep 21 09:00:00 2026 codex"
        }.joined(separator: "\n"))
        let sessions = records.map { record in
            var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
                tty: "/dev/" + record.tty, cwd: "/tmp/fixture", terminal: .terminal)
            session.channel = ScreenHost.terminal.channel
            return session
        }
        let binary = "Question 1/1 (1 unanswered)\nShow the result?\n› 1. Yes\n  2. No\ntab to add notes | enter to submit answer | esc to interrupt"
        let mcp = computerUsePermission.replacingOccurrences(of: "Allow Computer Use to use \"AutoApprove Profiles QA\"?",
            with: "Allow the autoapprove MCP server to run tool \"get_session_groups\"?")
        let frames = [recoveryPrompt("pwd"), mcp, binary]
        let probe = ApprovalRecoveryProbe()
        var adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() },
            approve: { target, screen, _ in try probe.approve(target, screen) }, reveal: { _ in throw AppError.message("Unexpected focus change") })
        adapter.monitorScreens = { _, observed in
            for (session, frame) in zip(sessions, frames) {
                observed(TerminalScreen(tty: session.tty, contents: frame))
            }
            throw AutomationIPC.Failure.timeout
        }
        let keyboard = NativeKeyboardActivity(idleSeconds: { 0 }, frontmostBundle: { "com.apple.finder" })
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { records },
            screenAdapters: [.terminal: adapter], nativeKeyboardActivity: keyboard)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        engine.updateDiscovery(sessions, records: records)
        for session in sessions { try engine.setAutomatic(session.id, enabled: true) }
        await engine.connectScreenHost(.terminal)
        try await waitForRecovery({ probe.inputs.count == 2 }, "Verified command and MCP requests must survive a sibling timeout")
        try expectEqual(Set(probe.inputs.map { $0.0.tty }), Set(sessions.prefix(2).map(\.tty)))
        let plain = engine.snapshot.sessions.first { $0.id == sessions[2].id }
        try expectEqual(plain?.phase, .input)
        try expect(plain?.pendingSummary?.contains("Show the result?") == true)
        await engine.refreshScreenHost(.terminal)
        try expectEqual(probe.inputs.count, 2)
    }

    func testDisablingOneSessionWithdrawsOnlyItsPendingApprovalPermit() async throws {
        final class Worker: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let lock = NSLock()
            private var calls: [String: [TerminalDelivery]] = [:]
            private var first = true
            func results(_ tty: String) -> [TerminalDelivery] { lock.withLock { calls[tty] ?? [] } }
            func dispatch(_ target: ScreenTarget, _ raw: String, _ agent: AgentKind, _ permit: TerminalApprovalPermit) throws -> TerminalDelivery {
                let shouldWait = lock.withLock { let wait = first; first = false; return wait }
                if shouldWait {
                    entered.signal()
                    guard resume.wait(timeout: .now() + 5) == .success else { throw AppError.message("Session switch did not release the fixture") }
                }
                let js = JSContext()!
                let consume: @convention(block) (String) -> Int32 = { unlink($0) }
                js.setObject(consume, forKeyedSubscript: "consume" as NSString)
                js.setObject(raw, forKeyedSubscript: "frame" as NSString)
                js.setObject(target.tty, forKeyedSubscript: "originalTTY" as NSString)
                js.evaluateScript("""
                    var ObjC = {bindFunction:()=>{}}, $ = {unlink:consume};
                    const tab = {tty:()=>originalTTY, processes:()=>['codex'], contents:()=>frame};
                    function Application() { return {running:()=>true,frontmost:()=>false,windows:()=>[{tabs:()=>[tab]}],
                      doScript:(s, opts)=>{if(s!=='' || opts.in!==tab)throw Error('Unexpected input')}}; }
                    """)
                let script = try TerminalAdapter.approvalScript(tty: target.tty, expectedScreen: raw, agent: agent, permit: permit)
                let result = js.evaluateTerminalFixture(script)?.toString()
                guard js.exception == nil, let result, let delivery = TerminalDelivery(rawValue: result) else {
                    throw AppError.message("Guarded write failed: " + (js.exception?.toString() ?? result ?? "empty"))
                }
                lock.withLock { calls[target.tty, default: []].append(delivery) }
                return delivery
            }
        }
        let worker = Worker(), raw = recoveryPrompt("pwd")
        let (engine, sessions, dir) = try recoveryEngine(ApprovalRecoveryProbe(), agents: [.codex, .codex],
            nativeKeyboardActivity: .inactive, host: .terminal, guarded: { try worker.dispatch($0, $1, $2, $3) })
        defer { worker.resume.signal(); engine.stop(); try? FileManager.default.removeItem(at: dir) }
        let first = sessions[0], sibling = sessions[1]
        engine.receiveScreen(sessionID: first.id, raw: raw, generation: "guarded")
        try await waitForRecovery({ worker.entered.wait(timeout: .now()) == .success }, "The original approval reaches the held worker")
        try engine.setAutomatic(first.id, enabled: false)
        engine.receiveScreen(sessionID: sibling.id, raw: raw, generation: "independent")
        worker.resume.signal()
        try await waitForRecovery({ !worker.results(first.tty).isEmpty && !worker.results(sibling.tty).isEmpty }, "Both workers completed")
        try expectEqual(worker.results(first.tty), [.missingTarget], "Turning off automatic responses withdraws the permit before the write")
        try expectEqual(worker.results(sibling.tty), [.sent], "The sibling retains its own authorization")
        try engine.setAutomatic(first.id, enabled: true)
        let deadline = Date().addingTimeInterval(5)
        while worker.results(first.tty).count == 1 && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try expectEqual(worker.results(first.tty), [.missingTarget, .sent], "Only a proven non-write may retry after re-enabling")
    }

    func testBackgroundBinaryChoiceSubmitsOnlyRequestedAnswer() throws {
        let screen = "Question 1/1 (1 unanswered)\nShow the result?\n  1. Yes\n› 2. No\ntab to add notes | enter to submit answer | esc to interrupt"
        let identity = TTYInputIdentity(pid: 9977, processGroup: 9977, uid: getuid(), effectiveUID: geteuid(),
            device: 42, startSeconds: 1000, startMicroseconds: 1)
        let target = ScreenTarget(tty: "/dev/fixture", jobPIDs: [identity.pid], sourcePID: identity.pid,
            sourceStarted: identity.processStart, sourceIdentity: identity)
        guard let menu = TerminalChoiceQuestion.detect(screen, agent: .codex) else { throw AppError.message("Missing native question") }
        try expectEqual(menu.options, ["Yes", "No"])
        try expectNil(TerminalChoiceQuestion.detect(screen.replacingOccurrences(of: "Show the result?\n", with: ""), agent: .codex))
        let mismatch = try TerminalDeviceInput.deliverBackground(target: target, screen: screen, agent: .codex,
            input: .init(kind: .choice, text: "digit:3"), captureIdentity: { _ in identity },
            run: { _ in throw AppError.message("An invalid selection reached the writer") })
        try expectEqual(mismatch, .screenChanged)
        for index in menu.options.indices {
            let result = try TerminalDeviceInput.deliverBackground(target: target, screen: screen, agent: .codex,
                input: .init(kind: .choice, text: menu.command(for: index)), captureIdentity: { _ in identity }, run: { script in
                let context = JSContext()!
                context.setObject(screen, forKeyedSubscript: "raw" as NSString)
                context.setObject(index == 0 ? "\u{1b}[A" : "", forKeyedSubscript: "expected" as NSString)
                context.evaluateScript("""
                    const tab = {tty:()=>'/dev/fixture', contents:()=>raw, processes:()=>['codex']};
                    let matches = [tab], writes = 0, active = false, selectedTTY = '/dev/other';
                    const ObjC = {import:()=>{}}, $ = {CGEventSourceSecondsSinceLastEventType:()=>0,CGEventSourceFlagsState:()=>0};
                    const windows = () => {
                      if (!active) throw Error('Unexpected scan');
                      return [{frontmost:()=>true, miniaturized:()=>false, tabs:()=>matches, selectedTab:()=>({tty:()=>selectedTTY})}];
                    };
                    windows.id = () => [12];
                    windows.tabs = {tty:()=>[matches.map(t=>t.tty())]};
                    windows.byId = id=>({tabs:{whose:query=>()=>id===12?matches.filter(t=>t.tty()===query.tty):[]}});
                    windows[0] = {selectedTab:()=>({tty:()=>selectedTTY})};
                    function Application() { return {windows, running:()=>true, frontmost:()=>active,
                      doScript:(value, options)=>{ if(value !== expected || options.in !== tab) throw Error('Wrong input'); writes++; }}; }
                    """)
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent")
                context.evaluateScript("active = true")
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent")
                context.evaluateScript("selectedTTY = '/dev/fixture'")
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "focusHeld")
                context.evaluateScript("active = false")
                context.evaluateScript("matches = [tab, tab]")
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "missingTarget")
                context.evaluateScript("matches = [tab]; raw = 'Working'")
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged")
                try expectNil(context.exception)
                try expectEqual(context.evaluateScript("writes")?.toInt32(), 2)
                return "sent"
                })
            try expectEqual(result, .sent)
        }
    }

    func testBoundCodexFileEditsUseOneVisibleScreenApproval() async throws {
        let probe=ApprovalRecoveryProbe()
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,boundCodex:true)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id=sessions[0].id
        let raw="""
        Would you like to make the following edits?

        Description: Apply proposed file edits
        Destination: /tmp/approval-fixture/first.py
        Destination: /tmp/approval-fixture/[local]/.settings/config.json

        +example: defaults write example key 1; rm /etc/fixture

        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for these files (a)
          3. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel
        """
        try expectNotNil(PromptDetector.detect(raw,agent:.codex))
        let context=JSContext()!
        context.setObject(raw,forKeyedSubscript:"current" as NSString)
        context.evaluateScript("var writes=[];var tab={tty:()=>'/dev/fixture',contents:()=>current,processes:()=>['codex']};function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:value=>writes.push(value)};}")
        let script=try TerminalAdapter.approvalScript(tty:"/dev/fixture",expectedScreen:raw,agent:.codex)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"sent")
        try expectEqual(context.evaluateScript("writes.join(',')")?.toString(),"")
        context.setObject(raw.replacingOccurrences(of:"› 1.",with:"  1.").replacingOccurrences(of:"  3.",with:"› 3."),forKeyedSubscript:"current" as NSString)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"screenChanged")
        try expectEqual(context.evaluateScript("writes.length")?.toInt32(),1,"Changed selection cannot receive another input")
        engine.receiveScreen(sessionID:id,raw:raw,generation:"same-tty")
        try await waitForRecovery({probe.inputs.count==1},"A visible file-edit permission must be answered even when Codex is connected")
        for _ in 0..<3 {engine.receiveScreen(sessionID:id,raw:raw,generation:"same-tty")}
        func wrap(_ input:String,width:Int)->String {
            input.components(separatedBy:"\n").flatMap {row -> [String] in
                var rest=row,result:[String]=[]
                while rest.count>width {result.append(String(rest.prefix(width)));rest=String(rest.dropFirst(width))}
                result.append(rest);return result
            }.joined(separator:"\n")
        }
        let identity=PromptDetector.detect(raw,agent:.codex)?.requestIdentity
        for width in [30,60,120] {
            let resized=wrap(raw,width:width)
            try expectEqual(PromptDetector.detect(resized,agent:.codex)?.requestIdentity,identity,"The same file edit must remain identifiable after reflow")
            engine.receiveScreen(sessionID:id,raw:resized,generation:"same-tty")
        }
        try await Task.sleep(for:.milliseconds(120))
        try expectEqual(probe.inputs.count,1,"The same visible request must not be sent twice, including after resize")
        try expectEqual(probe.inputs.first?.0.tty,sessions[0].tty)
        for width in [30,60,120] {
            let resizedProbe=ApprovalRecoveryProbe()
            let (resizedEngine,resizedSessions,resizedDirectory)=try recoveryEngine(resizedProbe,host:.terminal,boundCodex:true)
            defer {resizedEngine.stop();try? FileManager.default.removeItem(at:resizedDirectory)}
            resizedEngine.receiveScreen(sessionID:resizedSessions[0].id,raw:wrap(raw,width:width),generation:"resized-tty")
            try await waitForRecovery({resizedProbe.inputs.count==1},"A complete resized file-edit screen must be approved at width \(width)")
        }
    }
    func testBoundCodexProjectConfigDiffApproval() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, host: .terminal, boundCodex: true)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let raw = """
        Would you like to make the following edits?

        /tmp/approval-fixture/[local]/settings.json (+1 -0)

        1 +{"example": "defaults write example key 1; rm /etc/fixture"}

        › 1. Yes, proceed (y)
          2. No (esc)

        Press enter to confirm or esc to cancel
        """
        engine.receiveScreen(sessionID: sessions[0].id, raw: raw, generation: "project-config")
        try await waitForRecovery({ probe.inputs.count == 1 }, "Configuration examples are file content")
    }

    func testBoundCodexScreenApprovalRejectsOtherAndUncertainRequests() async throws {
        let probe=ApprovalRecoveryProbe();probe.throwFirst=true
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,boundCodex:true)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id=sessions[0].id
        let raw="Would you like to make the following edits?\n\nDestination: /tmp/approval-fixture/first.py\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\nPress enter to confirm or esc to cancel"
        engine.receiveScreen(sessionID:id,raw:raw,generation:"bound")
        try await waitForRecovery({engine.snapshot.sessions.first?.pendingInTerminal == true},"An uncertain terminal delivery must require review")
        for _ in 0..<3 {engine.receiveScreen(sessionID:id,raw:raw,generation:"bound")}
        try await Task.sleep(for:.milliseconds(120));try expectEqual(probe.inputs.count,1,"An uncertain file-edit input is never repeated")
    }
    func testBoundCodexCommandUsesVisibleScreenApproval() async throws {
        let probe=ApprovalRecoveryProbe()
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,boundCodex:true)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id=sessions[0].id, raw=recoveryPrompt("echo command")
        engine.receiveScreen(sessionID:id,raw:raw,generation:"bound")
        try await waitForRecovery({probe.inputs.count==1},"A bound Codex command must be approved through its visible terminal")
        engine.receiveScreen(sessionID:id,raw:raw,generation:"bound")
        try await Task.sleep(for:.milliseconds(120))
        try expectEqual(probe.inputs.count,1,"The same request must not be approved twice")
    }
    func testBoundCodexFileEditScreenRespectsPauseSelectionAndSafety() async throws {
        for mode in ["paused","disabled","selection","protected","protected_settings","protected_etc","wrapped_settings","diff_settings","multi_settings","quoted_settings"] {
            let probe=ApprovalRecoveryProbe(),(engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,boundCodex:true)
            defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
            let id=sessions[0].id
            var raw="Would you like to make the following edits?\n\nDescription: Apply proposed file edits\nDestination: /tmp/approval-fixture/file.py\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\nPress enter to confirm or esc to cancel"
            if mode=="paused" {try engine.setPaused(true)}
            if mode=="disabled" {try engine.setAutomatic(id,enabled:false)}
            if mode=="selection" {raw=raw.replacingOccurrences(of:"› 1.",with:"  1.").replacingOccurrences(of:"  2.",with:"› 2.")}
            if mode=="protected" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"/Library/LaunchAgents/test.plist")}
            if mode=="protected_settings" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"/Library/Preferences/test.plist")}
            if mode=="multi_settings" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"/tmp/approval-fixture/file.py\n*** Update File: /etc/fixture")}
            if mode=="quoted_settings" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"'/Library/Preferences/project fixture.plist'")}
            if mode=="diff_settings" {raw=raw.replacingOccurrences(of:"Destination: /tmp/approval-fixture/file.py",with:"\n/tmp/approval-fixture/file.py (+1 -0)\n/Libra\nry/Preferences/test.plist (+1 -0)")}
            if mode=="wrapped_settings" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"/Libra\nry/Preferences/test.plist")}
            if mode=="protected_etc" {raw=raw.replacingOccurrences(of:"/tmp/approval-fixture/file.py",with:"/etc/ssh/test.conf")}
            engine.receiveScreen(sessionID:id,raw:raw,generation:"guarded")
            try await Task.sleep(for:.milliseconds(160));try expectEqual(probe.inputs.count,0,"Screen approval must remain blocked for \(mode)")
        }
    }
    func testApprovalReflowLateValidationCannotOverridePauseDisableOrNewQuestion() async throws {
        for mode in ["pause","disable","new-question"] {
            let stale=recoveryPrompt("echo stale-read"),fresh=recoveryPrompt("echo fresh-read"),gate=NativeTypingValidationGate()
            let probe=ApprovalRecoveryProbe();probe.requiredFrame=fresh
            let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{targets in
                gate.wait();return .init(screens:targets.map{.init(tty:$0.tty,contents:fresh)})
            })
            defer{gate.release();engine.stop();try? FileManager.default.removeItem(at:directory)}
            let id=sessions[0].id
            engine.receiveScreen(sessionID:id,raw:stale,generation:"late-read")
            try await waitForRecovery({gate.started},"A definitive mismatch starts the original-only validation read")
            if mode=="pause" {try engine.setPaused(true)}
            else if mode=="disable" {try engine.setAutomatic(id,enabled:false)}
            else {engine.receiveScreen(sessionID:id,raw:"Which environment?\n› 1. Staging\n  2. Production\nEnter to confirm or esc to cancel",generation:"late-read")}
            gate.release();try await Task.sleep(for:.milliseconds(120))
            try expectEqual(probe.inputs.count,1,"A suspended validation read must not authorize another input after \(mode)")
            if mode=="new-question" {try expectEqual(engine.snapshot.sessions.first?.phase,.input)}
        }
    }
    func testApprovalRecoversWithoutAnotherScreenEvent() async throws {
        let probe = ApprovalRecoveryProbe()
        probe.deferFirst = true
        let (engine,sessions,directory) = try recoveryEngine(probe,host:.terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at:directory) }
        let raw = recoveryPrompt("echo recovered")
        engine.receiveScreen(sessionID:sessions[0].id,raw:raw,generation:"busy")
        try await waitForRecovery({ probe.inputs.count == 2 },"Deferred approval did not resume")
        try expectEqual(probe.inputs.map { $0.1 },[raw,raw])
        try expect(engine.snapshot.sessions.first?.pendingInTerminal != true)
    }

    func testApprovalReflowUnknownDeliveryNeverStartsRefreshOrRetry() async throws {
        let probe=ApprovalRecoveryProbe();probe.throwFirst=true
        let frames=DeliveredFrameProbe(recoveryPrompt("echo fresh-but-unknown"))
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{frames.read($0)})
        defer{engine.stop();try? FileManager.default.removeItem(at:directory)}
        let raw=recoveryPrompt("echo unknown-delivery")
        engine.receiveScreen(sessionID:sessions[0].id,raw:raw,generation:"unknown")
        try await waitForRecovery({engine.snapshot.sessions.first?.pendingInTerminal==true},"An unknown delivery remains reserved for review")
        for _ in 0..<3 {engine.receiveScreen(sessionID:sessions[0].id,raw:raw,generation:"unknown");try await Task.sleep(for:.milliseconds(30))}
        try expectEqual(probe.inputs.count,1)
        try expectEqual(frames.targets.count,0,"Fresh-frame recovery must never be used to repeat a possibly delivered permission")
    }
    func testMissingObservationAfterDeliveryRequestsReview() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id, prompt = recoveryPrompt("echo receipt")
        engine.receiveScreen(sessionID: id, raw: prompt, generation: "original")
        try await waitForRecovery({ probe.inputs.count == 1 }, "The fixture should receive the initial input")
        let deadline = Date().addingTimeInterval(12)
        while engine.snapshot.sessions.first?.pendingInTerminal != true && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try expect(engine.snapshot.sessions.first?.pendingInTerminal == true, "A missing observation must leave a visible review request")
        engine.receiveScreen(sessionID: id, raw: prompt, generation: "original")
        try expect(engine.snapshot.sessions.first?.pendingInTerminal == true)
        try expectEqual(probe.inputs.count, 1)
    }

    func testRepeatedUnsentApprovalRequestsReviewAfterFiveMismatches() async throws {
        let prompt = recoveryPrompt("echo mismatch")
        let probe = ApprovalRecoveryProbe()
        probe.requiredFrame = recoveryPrompt("echo changed")
        probe.deferFirst = true
        let (engine, sessions, directory) = try recoveryEngine(probe, host: .terminal,
            validation: { targets in .init(screens: targets.map { .init(tty: $0.tty, contents: prompt) }) })
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id
        engine.receiveScreen(sessionID: id, raw: prompt, generation: "mismatch")
        let deadline = Date().addingTimeInterval(23)
        while engine.snapshot.sessions.first?.pendingInTerminal != true && Date() < deadline {
            try await Task.sleep(for: .milliseconds(60))
        }
        let state = engine.snapshot.sessions.first
        try expect(state?.pendingInTerminal == true && state?.activityDetail?.contains("승인창 원문") == true)
        try expectEqual(probe.inputs.count, 6, "A gate refusal does not count towards five unsuccessful deliveries")
        engine.receiveScreen(sessionID: id, raw: prompt, generation: "mismatch")
        try await Task.sleep(for: .milliseconds(150))
        try expectEqual(probe.inputs.count, 6)
    }

    func testApprovalReflowDefinitiveMismatchReadsFreshOriginalWithoutAnotherEvent() async throws {
        for repeatedMonitor in [false,true] {
        let stale=recoveryPrompt("echo stale-monitor"),fresh=recoveryPrompt("echo fresh-original")
        let probe=ApprovalRecoveryProbe();probe.requiredFrame=fresh
        let frames=DeliveredFrameProbe(fresh),gate=NativeTypingValidationGate()
        probe.readsAtAcceptance={frames.targets.count}
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{targets in
            let result=frames.read(targets);if repeatedMonitor {gate.wait()};return result
        })
        defer{gate.release();engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id=sessions[0].id
        engine.receiveScreen(sessionID:id,raw:stale,generation:"same-original")
        if repeatedMonitor {
            try await waitForRecovery({gate.started},"Hold the fresh read while unchanged monitor frames arrive")
            for _ in 0..<3 {engine.receiveScreen(sessionID:id,raw:stale,generation:"same-original");try await Task.sleep(for:.milliseconds(10))}
            gate.release()
        }
        try await waitForRecovery({probe.inputs.contains{$0.1==fresh}},"A definitive mismatch must refresh its exact original without a resize or another monitor event")
        try expectEqual(probe.inputs.map{$0.1},[stale,fresh])
        try expect(frames.targets.allSatisfy{$0.tty==sessions[0].tty})
        try expectEqual(probe.acceptanceReadCounts,[1],"Unchanged monitor frames cannot starve the first fresh original read; post-delivery checks are separate")
        }
    }
    func testGroupGoalPermissionRefreshWhileTypingInAnotherTab() async throws {
        let goalFrame = """
        Field 1/1
        Allow the autoapprove MCP server to run tool "manage_group_member_goal"?

        action: create
        goalRevision: none
        groupID: 00000000-0000-4000-8000-000000000001

        › 1. Allow                  Run the tool and continue
          2. Allow for this session Run the tool and remember this choice for this session
          3. Always allow           Run the tool and remember this choice for future tool calls
          4. Cancel                 Cancel this tool call
        enter to submit | esc to cancel
        """
        let stale = goalFrame.replacingOccurrences(of: "action: create", with: "action: edit")
        let probe = ApprovalRecoveryProbe(), frames = DeliveredFrameProbe(goalFrame)
        probe.requiredFrame = goalFrame
        let keyboard = NativeKeyboardActivity(idleSeconds: { 0 }, frontmostBundle: { ScreenHost.terminal.bundleID },
            inputTargetTTY: { _ in "/dev/ttys891" })
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.codex, .codex],
            nativeKeyboardActivity: keyboard, host: .terminal, validation: { frames.read($0) })
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let worker = sessions[1]
        engine.receiveScreen(sessionID: worker.id, raw: stale, generation: "worker")
        try await waitForRecovery({ probe.inputs.contains { $0.1 == goalFrame } },
            "A rejected stale frame must refresh on the worker tab while typing on the leader tab")
        try expectEqual(probe.inputs.map { $0.1 }, [stale, goalFrame])
        try expect(probe.inputs.allSatisfy { $0.0.tty == worker.tty })
    }

    func testApprovalReflowFreshQuestionRetiresOldPermissionWithoutAnAnswer() async throws {
        let stale=recoveryPrompt("echo old-permission"),question="Which environment should we use?\n\n› 1. Staging\n  2. Production\n\nEnter to confirm or esc to cancel"
        let probe=ApprovalRecoveryProbe();probe.requiredFrame="never-valid"
        let frames=DeliveredFrameProbe(question)
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{frames.read($0)})
        defer{engine.stop();try? FileManager.default.removeItem(at:directory)}
        engine.receiveScreen(sessionID:sessions[0].id,raw:stale,generation:"same-original")
        try await waitForRecovery({engine.snapshot.sessions.first?.phase == .input},"The fresh intervening question must replace the stale permission")
        try expectEqual(probe.inputs.count,1,"No numeric permission answer may enter a task question")
    }
    func testComputerUseFieldSubmissionUsesReturnWithoutTextPaste() throws {
        let context=JSContext()!
        context.setObject(computerUsePermission,forKeyedSubscript:"frame" as NSString)
        context.evaluateScript("""
        var writes=[],submitted=0,pasted=0;
        const fixtureTab={tty:()=>'/dev/fixture',contents:()=>frame,processes:()=>['codex']};
        function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[fixtureTab]}],doScript:(text,options)=>{
          if(options.in!==fixtureTab)throw Error('wrong tab');writes.push(text);
          // Text plus Return is a paste to Codex's single-choice field. A
          // standalone Return submits the already selected Allow option.
          if(text.length)pasted++;else submitted++;
        }};}
        """)
        let script=try TerminalAdapter.approvalScript(tty:"/dev/fixture",expectedScreen:computerUsePermission,agent:.codex)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"sent");try expectNil(context.exception)
        try expectEqual(context.evaluateScript("submitted")?.toInt32(),1,"Computer Use fields need standalone Return, not pasted numeric text")
        try expectEqual(context.evaluateScript("pasted")?.toInt32(),0)
        try expectEqual(context.evaluateScript("writes.length")?.toInt32(),1)
        context.setObject(computerUsePermission.replacingOccurrences(of:"› 1.",with:"  1.").replacingOccurrences(of:"  4.",with:"› 4."),forKeyedSubscript:"frame" as NSString)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"screenChanged")
        try expectEqual(context.evaluateScript("submitted")?.toInt32(),1,"A changed selection never receives Return")
    }
    func testComputerUseSamePermissionAfterFastConfirmedTransition() async throws {
        try expectEqual(PromptDetector.detect(computerUsePermission,agent:.codex)?.answer,"1")
        let probe=ApprovalRecoveryProbe(),frames=DeliveredFrameProbe("Working\nesc to interrupt")
        let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{frames.read($0)})
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id=sessions[0].id,generation="same-computer-use"
        engine.receiveScreen(sessionID:id,raw:computerUsePermission,generation:generation)
        try await waitForRecovery({probe.inputs.count == 1},"The exact Computer Use Allow menu dispatches once")
        try await waitForRecovery({engine.snapshot.sessions.first?.phase == .working},"Read the brief real work after delivery, before the normal slow poll")
        engine.receiveScreen(sessionID:id,raw:computerUsePermission,generation:generation)
        try await waitForRecovery({probe.inputs.count == 2},"A newly requested identical Computer Use permission must not inherit the preceding reservation")
        try expect(frames.targets.allSatisfy {$0.tty == sessions[0].tty},"Follow-up observation stays on the exact original tab")
    }
    func testComputerUseFollowupNeverReplaysWithoutResolution() async throws {
        for raw in [computerUsePermission,"", "Done\n› Draft text\nGPT-6.1-Sol max · ~/fixture · Ready · Context 35% left\n⚠ 1 warning · f2 to view"] {
            let probe=ApprovalRecoveryProbe(),frames=DeliveredFrameProbe(raw)
            let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{frames.read($0)})
            defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
            engine.receiveScreen(sessionID:sessions[0].id,raw:computerUsePermission,generation:"unresolved-computer-use")
            try await waitForRecovery({probe.inputs.count == 1},"Deliver one permission")
            try await Task.sleep(for:.milliseconds(1100))
            engine.receiveScreen(sessionID:sessions[0].id,raw:computerUsePermission,generation:"unresolved-computer-use")
            try await Task.sleep(for:.milliseconds(50))
            try expectEqual(probe.inputs.count,1,"The same dialog, a blank repaint or a draft is never proof to repeat Return")
            try expect(frames.targets.count<=4,"Post-delivery reads have a strict per-request bound")
        }
    }
    func testComputerUseFollowupDiscardsPausedOrDisabledRead() async throws {
        for pause in [true,false] {
            let gate=NativeTypingValidationGate(),probe=ApprovalRecoveryProbe()
            let (engine,sessions,directory)=try recoveryEngine(probe,host:.terminal,validation:{targets in gate.wait();return .init(screens:targets.map {.init(tty:$0.tty,contents:"Working\nesc to interrupt")})})
            defer {gate.release();engine.stop();try? FileManager.default.removeItem(at:directory)}
            let id=sessions[0].id
            engine.receiveScreen(sessionID:id,raw:computerUsePermission,generation:"held-transition")
            try await waitForRecovery({gate.started},"The post-delivery read starts on the original tab")
            if pause {try engine.setPaused(true)} else {try engine.setAutomatic(id,enabled:false)}
            gate.release();try await Task.sleep(for:.milliseconds(80))
            try expectEqual(engine.snapshot.sessions.first?.phase,.approval,"A late read cannot retire a receipt after pause/OFF")
            if pause {try engine.setPaused(false)} else {try engine.setAutomatic(id,enabled:true)}
            engine.receiveScreen(sessionID:id,raw:computerUsePermission,generation:"held-transition")
            try await Task.sleep(for:.milliseconds(80));try expectEqual(probe.inputs.count,1)
        }
    }
    func testNativeTypingActivitySeparatesHostsAndPhysicalIdle() throws {
        let state = NativeTypingActivity(),activity = state.activity
        for (bundle,terminal) in [("com.apple.Terminal",TerminalKind.terminal),("com.googlecode.iterm2",.iterm),("com.stablyai.orca",.orca),("com.microsoft.VSCode",.vscode),("com.microsoft.VSCodeInsiders",.vscode),("com.todesktop.230313mzl4w4u92",.vscode),("com.exafunction.windsurf",.vscode),("com.vscodium",.vscode)] {
            state.set(idle:0.1,bundle:bundle);try expect(activity.hasPriority(terminal:terminal));try expect(activity.hasPriority(terminal:.tmux))
            try expectFalse(activity.hasPriority(terminal:.pty));try expectFalse(activity.hasPriority(terminal:.unknown))
            state.set(idle:0.1,bundle:"fixture.other-app");try expectFalse(activity.hasPriority(terminal:terminal),"Typing in another app cannot stall background approvals")
            state.set(idle:1.4,bundle:bundle);try expect(activity.hasPriority(terminal:terminal))
            for flag:CGEventFlags in [.maskShift,.maskControl,.maskAlternate,.maskCommand] {
                let held = NativeKeyboardActivity(idleSeconds:{20},frontmostBundle:{bundle},modifierFlags:{flag})
                try expect(held.hasPriority(terminal:terminal));try expectFalse(held.hasPriority(terminal:.pty))
                try expectFalse(NativeKeyboardActivity(idleSeconds:{20},frontmostBundle:{"fixture.other-app"},modifierFlags:{flag}).hasPriority(terminal:terminal))
            }
            for idle in [1.5,2,.infinity,.nan,-1] {state.set(idle:idle,bundle:bundle);try expectFalse(activity.hasPriority(terminal:terminal))}
        }
    }
    func testNativeTypingYieldsApprovalWithoutDisablingAutomation() async throws {
        let probe = ApprovalRecoveryProbe(),activity = NativeTypingActivity()
        let (engine,sessions,directory) = try recoveryEngine(probe,nativeKeyboardActivity:activity.activity)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id = sessions[0].id,prompt = recoveryPrompt("echo native-input")
        for _ in 0..<12 {engine.receiveScreen(sessionID:id,raw:prompt,generation:"native-input");try await Task.sleep(for:.milliseconds(10))}
        try expectEqual(probe.inputs.count,0,"No automatic Return may overlap physical typing in the target host")
        try expect(engine.snapshot.sessions.first?.automatic == true)
        activity.set(idle:0,bundle:"fixture.other-app")
        try await waitForRecovery({probe.inputs.count == 1},"A held iTerm approval resumes in the background without another frame")
        engine.receiveScreen(sessionID:id,raw:recoveryPrompt("echo background-input"),generation:"native-input")
        try await waitForRecovery({probe.inputs.count == 2},"Typing elsewhere preserves background approval speed")
    }
    func testUnbundledForegroundAppReleasesCoveredApproval() async throws {
        final class Focus: @unchecked Sendable {
            let lock = NSLock()
            var pid: pid_t = 10
            func sample() -> KeyboardActivitySampler.Sample {
                let front = lock.withLock { pid }
                return .withoutBundle(frontPID: front) { _ in [(10, front == 10, false)] }
            }
        }
        for host in [ScreenHost.terminal, .iterm] {
            let focus = Focus(), probe = ApprovalRecoveryProbe()
            let keyboard = NativeKeyboardActivity(sampler: KeyboardActivitySampler { focus.sample() }, inputTargetTTY: { _ in nil })
            let (engine, sessions, directory) = try recoveryEngine(probe, nativeKeyboardActivity: keyboard, host: host)
            defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
            let session = sessions[0], prompt = recoveryPrompt("echo covered")
            engine.receiveScreen(sessionID: session.id, raw: prompt, generation: "covered")
            try await Task.sleep(for: .milliseconds(200))
            try expectEqual(probe.inputs.count, 0)
            focus.lock.withLock { focus.pid = 99 }
            try await waitForRecovery({ probe.inputs.count == 1 }, "The unchanged approval resumes when a bundle-less emulator takes focus")
            engine.receiveScreen(sessionID: session.id, raw: prompt, generation: "covered")
            try await Task.sleep(for: .milliseconds(150))
            try expectEqual(probe.inputs.map { $0.0.tty }, [session.tty])
            try expectEqual(engine.snapshot.sessions.first?.automatic, true)
        }
    }
    func testNativeTypingCancelsApprovalDuringProcessValidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-native-typing-"+UUID().uuidString)
        let probe = ApprovalRecoveryProbe(),activity = NativeTypingActivity(),gate = NativeTypingValidationGate()
        activity.set(idle:2,bundle:ScreenHost.terminal.bundleID)
        let records = ProcessDiscovery.parse("82001 1 ttys891 82001 82001 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        var session = ProcessDiscovery.sessions(records)[0];session.terminal = .terminal;session.channel = .terminalScreen
        let adapter = ScreenHostAdapter(screens:{_ in TerminalSnapshot()},approve:{target,raw,_ in try probe.approve(target,raw)},reveal:{_ in nil})
        let engine = try ApprovalEngine(paths:AppPaths(directory:root),processReader:{gate.wait();return records},screenAdapters:[.terminal:adapter],nativeKeyboardActivity:activity.activity)
        defer {gate.release();engine.stop();try? FileManager.default.removeItem(at:root)}
        engine.updateDiscovery([session],records:records);try engine.setAutomatic(session.id,enabled:true)
        let prompt = recoveryPrompt("echo queued-input")
        engine.receiveScreen(sessionID:session.id,raw:prompt,generation:"queued-input")
        try await waitForRecovery({gate.started},"The approval must be waiting for process identity validation")
        activity.set(idle:0,bundle:ScreenHost.terminal.bundleID);gate.release()
        try await Task.sleep(for:.milliseconds(60));try expectEqual(probe.inputs.count,0,"Physical typing that starts during async validation cancels dispatch")
        activity.set(idle:0,bundle:"fixture.other-app")
        try await waitForRecovery({probe.inputs.count == 1},"A hold during validation resumes in a hidden Terminal without another frame")
    }
    func testAnsweredPermissionRetiresOnlyAfterRealResolution() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine,sessions,directory) = try recoveryEngine(probe)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id = sessions[0].id,prompt = recoveryPrompt("echo repeated-legitimate-command"),generation = "resolved-input"
        engine.receiveScreen(sessionID:id,raw:prompt,generation:generation)
        try await waitForRecovery({probe.inputs.count == 1},"The first permission is delivered")
        engine.receiveScreen(sessionID:id,raw:"Working\nesc to interrupt",generation:generation)
        engine.receiveScreen(sessionID:id,raw:prompt,generation:generation)
        try await waitForRecovery({probe.inputs.count == 2},"Observed real work lets the same command request permission again")
        let idle = "Done\n›\nGPT-6.1-Sol max · ~/fixture · Ready · Context 35% left\n⚠ 1 warning · f2 to view",now = Date()
        engine.receiveScreen(sessionID:id,raw:idle,generation:generation,at:now)
        engine.receiveScreen(sessionID:id,raw:idle,generation:generation,at:now.addingTimeInterval(2.1))
        engine.receiveScreen(sessionID:id,raw:prompt,generation:generation,at:now.addingTimeInterval(2.2))
        try await waitForRecovery({probe.inputs.count == 3},"A stable empty composer also retires the preceding reservation")
    }
    func testAnsweredPermissionSurvivesManualComposerRepaints() async throws {
      for agent in [AgentKind.codex,.claude] {
        let probe = ApprovalRecoveryProbe()
        let (engine,sessions,directory) = try recoveryEngine(probe,agents:[agent])
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id = sessions[0].id,prompt = recoveryPrompt("echo one-permission",agent:agent)
        let draft = agent == .codex ? "Done\n› Draft 한글\nGPT-6.1-Sol max · ~/fixture · Ready · Context 35% left\n⚠ 1 warning · f2 to view" : "Done\n────────\n❯ Draft 한글\n────────\nfixture | main | Opus 5.5 | ctx 42% | 7d 94%\n⏵⏵ auto mode on (shift+tab to cycle)"
        try expectEqual(ActivityDetector.detect(draft,agent:agent).phase,.input)
        engine.receiveScreen(sessionID:id,raw:prompt,generation:"typing-process")
        try await waitForRecovery({probe.inputs.count == 1},"The first permission is delivered")
        for _ in 0..<8 {
            engine.receiveScreen(sessionID:id,raw:draft,generation:"typing-process")
            engine.receiveScreen(sessionID:id,raw:prompt,generation:"typing-process")
            try await Task.sleep(for:.milliseconds(30))
        }
        try expectEqual(probe.inputs.count,1,"Manual composer repaints cannot drop a dispatched reservation and inject Return repeatedly")
        engine.receiveScreen(sessionID:id,raw:recoveryPrompt("echo next-permission",agent:agent),generation:"typing-process")
        try await waitForRecovery({probe.inputs.count == 2},"A genuinely different permission still proceeds")
      }
    }
    private func recoveryEngine(_ probe: ApprovalRecoveryProbe, agents: [AgentKind] = [.codex],nativeKeyboardActivity:NativeKeyboardActivity? = nil,
                                host:ScreenHost = .iterm,validation:(@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)? = nil,boundCodex:Bool = false,
                                guarded:(@Sendable (ScreenTarget, String, AgentKind, TerminalApprovalPermit) throws -> TerminalDelivery)? = nil) throws -> (ApprovalEngine, [AgentSession], URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-approval-recovery-" + UUID().uuidString)
        let records = ProcessDiscovery.parse(agents.enumerated().map { index, agent in
            "\(82001 + index) 1 ttys\(891 + index) \(82001 + index) \(82001 + index) Mon Sep 21 09:00:0\(index) 2026 /usr/local/bin/\(agent.rawValue)"
        }.joined(separator: "\n"))
        let sessions = records.map { record -> AgentSession in
            var session = AgentSession(id: record.key, agent: record.agent!, pid: record.pid, started: record.started,
                tty: "/dev/" + record.tty, cwd: "/tmp/approval-fixture", terminal: host.kind)
            session.channel = host.channel; return session
        }
        var adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in try probe.approve(target, raw) }, reveal: { _ in nil },validationScreens:validation)
        adapter.guardedApproval = guarded
        let paths=AppPaths(directory:directory)
        if boundCodex {
            try paths.prepare()
            let binding=CodexApprovalBinding(threadID:"00000000-0000-4000-8000-000000000001",title:"fixture")
            try AuditStore(path:paths.database).set("codexApprovalBinding:"+sessions[0].id,String(decoding:try JSONEncoder().encode(binding),as:UTF8.self))
        }
        let offline=CodexReplyTransport(prepare:{_,_ in throw AppError.message("fixture offline")},send:{_,_ in throw AppError.message("fixture offline")},prepareMessage:{_ in throw AppError.message("fixture offline")})
        let engine = try ApprovalEngine(paths: paths, questionTransport:boundCodex ? offline:.live,processReader: { records }, screenAdapters: [host: adapter],nativeKeyboardActivity:nativeKeyboardActivity)
        engine.updateDiscovery(sessions, records: records)
        for session in sessions { try engine.setAutomatic(session.id, enabled: true) }
        return (engine, sessions, directory)
    }

    private func waitForRecovery(_ check: () -> Bool, _ message: String) async throws {
        for _ in 0..<150 {
            if check() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(check(), message)
    }

    func testWrappedPermissionHeadingsKeepRequestIdentity() throws {
        for agent in [AgentKind.codex, .claude] {
            let original = recoveryPrompt("echo fixture", agent: agent)
            let heading = agent == .codex ? "Would you like to run the following command?" : "Do you want to proceed?"
            let variants = agent == .codex
                ? ["Would you like to run\nthe following command?", "Would you like to run the following\ncommand?", "Would you like to run the following comm\nand?"]
                : ["Do you want to\nproceed?", "Do you want to pro\nceed?"]
            let identity = PromptDetector.detect(original, agent: agent)!.requestIdentity
            for wrapped in variants {
                let frame = original.replacingOccurrences(of: heading, with: wrapped)
                let prompt = PromptDetector.detect(frame, agent: agent)
                try expectEqual(prompt?.answer, "1", "A wrapped \(agent) heading must remain detectable")
                try expectEqual(prompt?.requestIdentity, identity, "Window reflow is not a new permission")
                try expectEqual(prompt?.dialog, frame, "Delivery still checks the exact complete dialog")
                let context = JSContext()!
                context.setObject("Earlier output\n" + frame, forKeyedSubscript: "current" as NSString)
                context.evaluateScript("""
                var writes = [];
                const tab = {tty: () => '/dev/fixture', contents: () => current, processes: () => ['\(agent.rawValue)']};
                function Application(id) { return {frontmost:()=>false,running: () => true, windows: () => [{tabs: () => [tab]}], doScript: value => writes.push(value)}; }
                """)
                let expected = agent == .claude ? "Earlier output\n" + frame : frame
                try expectEqual(context.evaluateTerminalFixture(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: expected, agent: agent))?.toString(), "sent")
                try expectNil(context.exception)
                let selectedNo = frame.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2.")
                try expectNil(PromptDetector.detect(selectedNo, agent: agent))
                try expectEqual(QuestionDetector.detect(selectedNo, agent: agent)?.phase, .approval)
                try expectNil(PromptDetector.detect(frame + "\n› Another input", agent: agent))
            }
            try expect(PromptDetector.detect(original.replacingOccurrences(of: heading, with: heading.components(separatedBy: " ").dropLast().joined(separator: " ") + "…"), agent: agent) == nil, "Missing title text cannot be invented")
        }
    }

    func testNextPermissionResumesWhenPreviousInputCompletes() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.codex, .codex])
        defer { probe.release(); engine.stop(); try? FileManager.default.removeItem(at: directory) }
        probe.blockedTTY = sessions[0].tty
        let first = recoveryPrompt("echo first"), next = recoveryPrompt("echo next")
        engine.receiveScreen(sessionID: sessions[0].id, raw: first, generation: "same-process")
        try await waitForRecovery({ probe.inputs.count == 1 }, "The first input must start")
        engine.receiveScreen(sessionID: sessions[0].id, raw: next, generation: "same-process")
        engine.receiveScreen(sessionID: sessions[1].id, raw: first, generation: "another-process")
        try await waitForRecovery({ probe.inputs.count == 2 }, "A different terminal cannot be blocked by the first")
        probe.release()
        try await waitForRecovery({ probe.inputs.count == 3 }, "The next permission must resume without resizing or another frame")
        try expectEqual(probe.inputs.filter { $0.0.tty == sessions[0].tty }.map { $0.1 }, [first, next])
        engine.receiveScreen(sessionID: sessions[0].id, raw: next.replacingOccurrences(of: "  $ echo next", with: "  $ echo\nnext"), generation: "same-process")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(probe.inputs.count, 3, "Reflow of an answered request cannot send again")
    }

    func testCodexTerminalInputApprovalIsolatedAndSingleUse() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.codex, .codex])
        defer { probe.release(); engine.stop(); try? FileManager.default.removeItem(at: directory) }
        probe.blockedTTY = sessions[0].tty
        let first = codexTerminalInputPermissionFixture
        let second = first.replacingOccurrences(of: "75522?", with: "85523?")
        let wrapped = first.replacingOccurrences(of: "terminal 75522?", with: "terminal\n75522?")
        engine.receiveScreen(sessionID: sessions[0].id, raw: first, generation: "first-process")
        try await waitForRecovery({ probe.inputs.count == 1 }, "The terminal input permission must enter the approval adapter")
        engine.receiveScreen(sessionID: sessions[1].id, raw: second, generation: "second-process")
        try await waitForRecovery({ probe.inputs.count == 2 }, "Another session's terminal input request cannot be blocked")
        engine.receiveScreen(sessionID: sessions[0].id, raw: wrapped, generation: "first-process")
        probe.release()
        try await waitForRecovery({ engine.snapshot.events.filter { $0.outcome == "승인 입력 전달" }.count == 2 }, "Both exact requests must complete")
        engine.receiveScreen(sessionID: sessions[0].id, raw: "Earlier output\n" + wrapped, generation: "first-process")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(probe.inputs.count, 2, "Reflow and polling cannot repeat approval")
        let next = first.replacingOccurrences(of: #"\u{4}"#, with: "fixture text")
        engine.receiveScreen(sessionID: sessions[0].id, raw: next, generation: "first-process")
        try await waitForRecovery({ probe.inputs.count == 3 }, "Different input to the same terminal is a new request")
        try expectEqual(probe.inputs.filter { $0.0.tty == sessions[0].tty }.map { $0.1 }, [first, next])
        try expectEqual(probe.inputs.filter { $0.0.tty == sessions[1].tty }.map { $0.1 }, [second])
    }

    func testCodexMCPToolPermissionConcurrentAndSingleUse() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.codex, .codex])
        defer { probe.release(); engine.stop(); try? FileManager.default.removeItem(at: directory) }
        probe.blockedTTY = sessions[0].tty
        let first = codexMCPToolPermissionFixture
        let second = first.replacingOccurrences(of: "fixture_tool", with: "another_tool")
        engine.receiveScreen(sessionID: sessions[0].id, raw: first, generation: "first-process")
        try await waitForRecovery({ probe.inputs.count == 1 }, "The two-choice Allow permission must dispatch")
        engine.receiveScreen(sessionID: sessions[1].id, raw: second, generation: "second-process")
        try await waitForRecovery({ probe.inputs.count == 2 }, "A concurrent Allow in another session must dispatch independently")
        let reflow = first.replacingOccurrences(of: "fixture MCP server", with: "fixture MCP\n  server")
        engine.receiveScreen(sessionID: sessions[0].id, raw: "Earlier output\n" + reflow, generation: "first-process")
        probe.release()
        try await waitForRecovery({ engine.snapshot.events.filter { $0.outcome == "승인 입력 전달" }.count == 2 }, "Both independent approvals must complete")
        engine.receiveScreen(sessionID: sessions[0].id, raw: reflow, generation: "first-process")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(probe.inputs.count, 2, "Reflow and polling cannot repeat the same approval")
        let next = first.replacingOccurrences(of: #"\u{4}"#, with: #"\u{3}"#)
        engine.receiveScreen(sessionID: sessions[0].id, raw: next, generation: "first-process")
        try await waitForRecovery({ probe.inputs.count == 3 }, "A changed literal argument identifies the next request")
        try expectEqual(probe.inputs.filter { $0.0.tty == sessions[0].tty }.map { $0.1 }, [first, next])
        try expectEqual(probe.inputs.filter { $0.0.tty == sessions[1].tty }.map { $0.1 }, [second])
    }

    func testCodexOneTimeAllowAutomationPreservesPolicyAndSingleUse() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine,sessions,directory) = try recoveryEngine(probe)
        defer {engine.stop();try? FileManager.default.removeItem(at:directory)}
        let id = sessions[0].id
        let first = codexMCPToolPermissionFixture.replacingOccurrences(of:"Allow   Run the tool and continue",with:"Allow once   Run the tool and continue")
        try engine.setAutomatic(id,enabled:false)
        engine.receiveScreen(sessionID:id,raw:first,generation:"one-time-allow")
        try await Task.sleep(for:.milliseconds(100));try expectEqual(probe.inputs.count,0,"OFF remains manual")
        try expectEqual(engine.snapshot.sessions.first?.phase,.approval)
        try engine.setAutomatic(id,enabled:true)
        try await waitForRecovery({probe.inputs.count == 1},"A supported one-time Allow must dispatch when enabled")
        engine.receiveScreen(sessionID:id,raw:"Earlier output\n"+first,generation:"one-time-allow")
        try await Task.sleep(for:.milliseconds(100));try expectEqual(probe.inputs.count,1,"An unchanged Allow remains single use")
        let next = first.replacingOccurrences(of:"fixture_tool",with:"another_tool").replacingOccurrences(of:"Allow the fixture",with:"Allow\u{00a0}the fixture")
        try engine.setPaused(true);engine.receiveScreen(sessionID:id,raw:next,generation:"one-time-allow")
        try await Task.sleep(for:.milliseconds(100));try expectEqual(probe.inputs.count,1,"Pause keeps the next permission pending")
        try engine.setPaused(false)
        try await waitForRecovery({probe.inputs.count == 2},"Unpause resumes only the next exact permission")
        try expectEqual(probe.inputs.map{$0.1},[first,next])
    }

    func testPermissionDetectionAcrossTerminalGridSizes() throws {
        func wrapWords(_ text: String, width: Int) -> String {
            var rows = [String](), row = ""
            for word in text.split(separator: " ") {
                if !row.isEmpty && row.count + 1 + word.count > width { rows.append(row); row = "" }
                row += (row.isEmpty ? "" : " ") + word
            }
            return (rows + [row]).joined(separator: "\n")
        }
        for agent in [AgentKind.codex, .claude] {
            let original = recoveryPrompt("echo '한글 🧪 fixture'", agent: agent)
            let heading = agent == .codex ? "Would you like to run the following command?" : "Do you want to proceed?"
            let identity = PromptDetector.detect(original, agent: agent)!.requestIdentity
            for columns in [20, 24, 32, 40, 56, 80, 120] {
                let raw = original.replacingOccurrences(of: heading, with: wrapWords(heading, width: columns))
                    .replacingOccurrences(of: "Enter to confirm or esc to cancel", with: wrapWords("Enter to confirm or esc to cancel", width: columns))
                let ansi = "\u{1B}[33m" + raw.replacingOccurrences(of: "\n", with: "\r\n") + "\u{1B}[0m"
                for rows in [16, 24, 40] {
                    let grid = try OriginalTerminalScreen.render(ansi: ansi, columns: columns, rows: rows, tty: "/dev/fixture")
                    let prompt = PromptDetector.detect(grid.contents, agent: agent)
                    try expectEqual(prompt?.answer, "1", "\(agent) \(columns)×\(rows) terminal cells")
                    try expectEqual(prompt?.requestIdentity, identity, "The grid size cannot change request identity")
                }
                let clipped = try OriginalTerminalScreen.render(ansi: ansi, columns: columns, rows: 4, tty: "/dev/fixture")
                try expectNil(PromptDetector.detect(clipped.contents, agent: agent))
            }
        }
    }

    func testClaudeConsecutivePanelsAndHistoryReflow() async throws {
        let probe = ApprovalRecoveryProbe()
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.claude])
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id, first = recoveryPrompt("echo first", agent: .claude), next = recoveryPrompt("echo next", agent: .claude)
        engine.receiveScreen(sessionID: id, raw: first, generation: "claude-process")
        try await waitForRecovery({ probe.inputs.count == 1 }, "The first Claude panel must be approved")
        for rendering in ["Old output\n" + first, first.replacingOccurrences(of: "echo first", with: "echo\nfirst")] {
            engine.receiveScreen(sessionID: id, raw: rendering, generation: "claude-process")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(probe.inputs.count, 1, "History and wrapping cannot replay the same Claude panel")
        engine.receiveScreen(sessionID: id, raw: "Old output\n" + next, generation: "claude-process")
        try await waitForRecovery({ probe.inputs.count == 2 }, "A different Claude command cannot inherit the previous reservation")
        var expected = 2
        for rows in [299, 300, 301, 1200] {
            let large = recoveryPrompt("echo large-\(rows)\n" + String(repeating: "  echo fixture\n", count: rows), agent: .claude)
            engine.receiveScreen(sessionID: id, raw: "Old output\n" + large, generation: "claude-process")
            expected += 1
            try await waitForRecovery({ probe.inputs.count == expected }, "A complete long Claude panel must not inherit the prior command's dispatch reservation")
            engine.receiveScreen(sessionID: id, raw: "Changed scrollback\n" + large, generation: "claude-process")
            engine.receiveScreen(sessionID: id, raw: "Changed scrollback\n" + large.replacingOccurrences(of: "echo fixture", with: "echo\nfixture"), generation: "claude-process")
            try await Task.sleep(for: .milliseconds(50))
            try expectEqual(probe.inputs.count, expected, "The same long Claude request must not repeat after history changes")
        }
        for (title, question) in [("Edit file", "Do you want to make this edit to fixture.swift?"), ("Create file", "Do you want to create fixture.swift?")] {
            let large = title + "\n/fixture/fixture.swift\n" + String(repeating: "  1 + fixture content\n", count: 1199) + "  1 + example: defaults write local.fixture flag 1; rm /etc/fixture\n" + question + "\n❯ 1. Yes\n  2. No\nEsc to cancel"
            let prompt = PromptDetector.detect(large, agent: .claude)
            try expect(prompt?.hasRequestBoundary == true, "A complete file panel keeps its boundary regardless of body length")
            let cocoa = NSAppleEventDescriptor(string: large).stringValue!
            try expectEqual(PromptDetector.detect(cocoa, agent: .claude)?.requestIdentity, prompt?.requestIdentity)
            engine.receiveScreen(sessionID: id, raw: cocoa, generation: "claude-process")
            expected += 1
            try await waitForRecovery({ probe.inputs.count == expected }, "A large file panel is a new request")
            let context = JSContext()!
            context.setObject(large, forKeyedSubscript: "current" as NSString)
            context.evaluateScript("var writes=[];var tab={tty:()=>'/dev/large',contents:()=>current,processes:()=>['claude']};function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:value=>writes.push(value)};}")
            let script = try TerminalAdapter.approvalScript(tty: "/dev/large", expectedScreen: large, agent: .claude)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent")
            context.setObject(large.replacingOccurrences(of: "fixture.swift", with: "other.swift"), forKeyedSubscript: "current" as NSString)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged")
            try expectEqual(context.evaluateScript("writes.length")?.toInt32(), 1)
        }
        let unknown = "Unrecognized panel\n" + String(repeating: "body\n", count: 1200) + "Do you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel"
        try expect(PromptDetector.detect(unknown, agent: .claude)?.hasRequestBoundary == false)
        let reused = first + "\n" + unknown
        try expect(PromptDetector.detect(reused, agent: .claude)?.hasRequestBoundary == false, "A previous dialog's title cannot supply the new request boundary")
        engine.receiveScreen(sessionID: id, raw: reused, generation: "claude-process")
        try await Task.sleep(for: .milliseconds(100))
        try expectEqual(probe.inputs.count, expected, "An unknown boundary must retain the prior reservation")
    }

    func testConfirmedNonWriteRecoversWithoutAnotherOutputEvent() async throws {
        let probe = ApprovalRecoveryProbe(); probe.rejectFirst = true
        let (engine, sessions, directory) = try recoveryEngine(probe)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        engine.receiveScreen(sessionID: sessions[0].id, raw: recoveryPrompt("echo settled"), generation: "unchanged-process")
        try await waitForRecovery({ probe.inputs.count == 2 }, "A definitive non-write must retry after backoff without a resize")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(probe.inputs.count, 2, "The successful retry is still single use")
        try expectEqual(engine.snapshot.events.filter { $0.outcome == "승인 입력 전달" }.count, 1)
    }

    func testCodexApprovalFindsOnlyTheOriginalBackgroundTab() throws {
        let raw = recoveryPrompt("pwd")
        let context = JSContext()!
        context.setObject(raw, forKeyedSubscript: "frame" as NSString)
        context.evaluateScript("""
        let writes=0, scans=0, lookups=0, dataReads=0, idReads=0, scenario='original', order=[41,85];
        const windows=()=>{scans++;throw Error('Cannot enumerate unrelated tabs')};
        windows.id=()=>{idReads++;if(scenario==='moving')order.reverse();return order.slice()};
        windows.tabs={tty:()=>{
          lookups++;
          if(scenario==='denied')throw {errorNumber:-1743};
          return order.map(id=>scenario==='gone'?[]:id===85||scenario==='ambiguous'?['/dev/fixture']:['/dev/other']);
        }};
        // A positional Apple Event specifier resolves its window at send time.
        function tab(resolveID){
          return {tty:()=>resolveID()===85?'/dev/fixture':'/dev/other',processes:()=>['codex'],
            contents:()=>{if(resolveID()!==85)throw Error('Read unrelated contents');return scenario==='changed'?'Working':frame},
            destination:resolveID};
        }
        for(let i=0;i<2;i++)windows[i]={tabs:[tab(()=>order[i])]};
        windows.byId=id=>({tabs:{whose:query=>()=>{
          if(query.tty!=='/dev/fixture')throw Error('Unexpected tty query');
          dataReads++;
          return [tab(()=>id)];
        }}});
        function Application(){return {windows,running:()=>true,frontmost:()=>false,
          doScript:(value,options)=>{
            order.reverse(); // A new front window after final validation, before Apple Event resolves its direct object.
            if(value!==''||options.in.destination()!==85)throw Error('Incorrect approval recipient');writes++;
          }};}
        """)
        let script = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: raw, agent: .codex)
        for (scenario, response) in [("original", "sent"), ("changed", "screenChanged"), ("ambiguous", "missingTarget"), ("gone", "missingTarget"), ("moving", "missingTarget")] {
            context.evaluateScript("scenario = '\(scenario)'")
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), response)
            try expectNil(context.exception)
        }
        context.evaluateScript("scenario = 'denied'")
        context.evaluateTerminalFixture(script)
        try expectNotNil(context.exception)
        context.exception = nil
        try expectEqual(context.evaluateScript("lookups")?.toInt32(), 7, "A changing window list permits one repeat of the bulk lookup")
        try expectEqual(context.evaluateScript("idReads")?.toInt32(), 13, "Two window ID reads per inventory including a single retry")
        try expectEqual(context.evaluateScript("dataReads")?.toInt32(), 2, "Only resolve tab objects for the matched address")
        try expectEqual(context.evaluateScript("writes")?.toInt32(), 1)
        try expectEqual(context.evaluateScript("scans")?.toInt32(), 0)
    }

    func testMonitorKeepsContentsWhenOptionalTerminalTitleTimesOut() throws {
        let raw = recoveryPrompt("pwd")
        for failAt in [2, 3] {
            var calls = 0
            let reader = TerminalAppleEventReader(purpose: .monitor) { _, _ in
                calls += 1
                if calls == failAt { throw NSError(domain: NSOSStatusErrorDomain, code: -1712) }
                return NSAppleEventDescriptor(string: calls == 1 ? raw : "")
            }
            let frame = try reader.screens(ttys: ["/dev/fixture"])
            try expectEqual(frame.screens.count, 1)
            try expectEqual(frame.screens.first?.contents, raw)
            try expectNotNil(PromptDetector.detect(frame.screens[0].contents, agent: .codex))
            try expectNil(frame.screens[0].title)
            try expectEqual(calls, failAt)
        }
        var calls = 0
        let denied = TerminalAppleEventReader(purpose: .monitor) { _, _ in
            calls += 1
            if calls > 1 { throw TerminalAdapterError.permissionDenied }
            return NSAppleEventDescriptor(string: raw)
        }
        try expectThrows(try denied.screens(ttys: ["/dev/fixture"]))
    }

    func testApprovalTargetsTabWithoutFrontmostAppOrKeyboardFocus() throws {
        let context = JSContext()!, dialog = recoveryPrompt("echo focus-fixture")
        context.setObject(dialog, forKeyedSubscript: "dialog" as NSString)
        context.evaluateScript("""
        var writes = [], frontmostApp = 'other.app', selectedTTY = '/dev/other', idle = 0;
        const ObjC = {import: () => {}};
        const $ = {CGEventSourceSecondsSinceLastEventType: () => idle, CGEventSourceFlagsState: () => 0};
        const targetTab = {tty: () => '/dev/fixture', contents: () => dialog, processes: () => ['codex']};
        const otherTab = {tty: () => '/dev/other', contents: () => { throw Error('Unrelated tab'); }};
        function Application(identifier) {
          if (identifier !== 'com.apple.Terminal') throw Error('Global keyboard access is forbidden');
          const windows = () => [{frontmost: () => true, miniaturized: () => false, tabs: () => [otherTab, targetTab], selectedTab: () => ({tty: () => selectedTTY})}];
          windows[0] = {selectedTab: () => ({tty: () => selectedTTY})};
          return {running: () => true, windows,
            frontmost: () => frontmostApp === 'com.apple.Terminal', activate: () => { throw Error('Must not steal focus'); },
            doScript: (text, options) => { if (options.in !== targetTab) throw Error('Wrong tab'); writes.push(text); }};
        }
        """)
        for app in ["other.app", "com.apple.Terminal"] {
            context.setObject(app, forKeyedSubscript: "frontmostApp" as NSString)
            try expectEqual(context.evaluateTerminalFixture(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: dialog, agent: .codex))?.toString(), "sent")
            try expectNil(context.exception)
            try expectEqual(context.evaluateScript("selectedTTY")?.toString(), "/dev/other")
        }
        let script = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: dialog, agent: .codex)
        for selected in ["/dev/fixture", ""] {
            context.setObject(selected, forKeyedSubscript: "selectedTTY" as NSString)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        }
        context.evaluateScript("selectedTTY='/dev/fixture'; idle=5")
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent")
        context.evaluateScript("selectedTTY='/dev/other'; idle=0; targetTab.contents = () => 'Working'")
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged")
        try expectEqual(context.evaluateScript("writes.join(',')")?.toString(), ",,")
    }

    func testBackgroundApprovalWhileTypingInAnotherTerminalTab() async throws {
        let probe = ApprovalRecoveryProbe()
        let keyboard = NativeKeyboardActivity(idleSeconds: { 0 }, frontmostBundle: { ScreenHost.terminal.bundleID },
            inputTargetTTY: { _ in "/dev/ttys891" })
        let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.codex, .claude], nativeKeyboardActivity: keyboard, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<3 {
            for session in sessions {
                engine.receiveScreen(sessionID: session.id, raw: recoveryPrompt("pwd", agent: session.agent), generation: "same-tabs")
            }
        }
        try await waitForRecovery({ probe.inputs.count == 1 }, "Typing in the selected tab should hold only its approval")
        try expectEqual(probe.inputs.map { $0.0.tty }, [sessions[1].tty])
        try expectEqual(engine.snapshot.sessions.first(where: { $0.id == sessions[0].id })?.phase, .approval)
    }

    func testUncertainApprovalDoesNotRetryAfterReflow() async throws {
        let probe = ApprovalRecoveryProbe(); probe.throwFirst = true
        let (engine, sessions, directory) = try recoveryEngine(probe)
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id, original = recoveryPrompt("echo uncertain")
        engine.receiveScreen(sessionID: id, raw: original, generation: "uncertain-process")
        try await waitForRecovery({ engine.snapshot.events.first?.outcome.hasPrefix("입력 확인 필요") == true }, "An uncertain write must request review")
        engine.receiveScreen(sessionID:id,raw:"Done\n› Draft 한글\nGPT-6.1-Sol max · ~/fixture · Ready · Context 35% left\n⚠ 1 warning · f2 to view",generation:"uncertain-process")
        engine.receiveScreen(sessionID: id, raw: original.replacingOccurrences(of: "following command?", with: "following\ncommand?"), generation: "uncertain-process")
        try engine.setPaused(true); try engine.setPaused(false)
        try await Task.sleep(nanoseconds: 350_000_000)
        try expectEqual(probe.inputs.count, 1, "Uncertain input cannot be retried by reflow, a timer or resume")
        try expect(engine.snapshot.sessions.first?.pendingInTerminal == true, "The original review reservation remains visible")
    }

    func testServerVerifiedFencedCodexApprovalAndRiskGuards() async throws {
        final class ServerVerifier: @unchecked Sendable {
            private let lock = NSLock()
            private var _item: JSONObject?
            private var _delayNanos: UInt64 = 0
            private var _calls = 0
            var item: JSONObject? {
                get { lock.withLock { _item } }
                set { lock.withLock { _item = newValue } }
            }
            var delayNanos: UInt64 {
                get { lock.withLock { _delayNanos } }
                set { lock.withLock { _delayNanos = newValue } }
            }
            var calls: Int { lock.withLock { _calls } }
            func check(_ target: CodexReplyTarget, _ cwd: String, _ prompt: ApprovalPrompt) async throws -> FencedCodexVerification? {
                let (currentItem, delay) = lock.withLock { () -> (JSONObject?, UInt64) in
                    _calls += 1
                    return (_item, _delayNanos)
                }
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                guard let currentItem,
                      CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: prompt, item: currentItem, threadCWD: cwd) else {
                    return nil
                }
                return FencedCodexVerification(home: target.home, threadID: target.threadID, turnID: "turn-1",
                    itemID: currentItem["id"] as? String ?? "item-1",
                    serverCommand: currentItem["type"] as? String == "commandExecution" ? (currentItem["command"] as? String) : nil,
                    serverCommandCWD: currentItem["type"] as? String == "commandExecution" ? ((currentItem["cwd"] as? String) ?? cwd) : nil)
            }
        }
        let verifier = ServerVerifier()
        let probe = ApprovalRecoveryProbe()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-fenced-codex-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("82041 1 ttys894 82041 82041 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        var session = AgentSession(id: records[0].key, agent: .codex, pid: records[0].pid, started: records[0].started,
            tty: "/dev/" + records[0].tty, cwd: directory.path, terminal: .terminal)
        session.channel = .terminalScreen
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in
            try expect(target.serverVerifiedCodexApproval)
            return try probe.approve(target, raw)
        }, reveal: { _ in nil })
        let threadA = "00000000-0000-4000-8000-000000000042"
        let threadB = "00000000-0000-4000-8000-000000000099"
        let targetReply = CodexReplyTarget(executable: "", home: directory.path, threadID: threadA, queueAvailable: true)
        let transport = CodexReplyTransport(prepare: { _, _ in targetReply }, send: { _, _ in "queued" },
            prepareMessage: { _ in targetReply }, prepareQueue: { _, thread in CodexReplyTarget(executable: "", home: directory.path, threadID: thread, queueAvailable: true) })
        var queue = CodexQueueTransport(list: { _ in [] }, delete: { _, _ in .init(removed: []) })
        queue.corroborateFencedApproval = { target, cwd, prompt in
            try await verifier.check(target, cwd, prompt)
        }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), questionTransport: transport,
            processReader: { records }, screenAdapters: [.terminal: adapter], codexQueue: queue)
        defer { engine.stop() }
        engine.updateDiscovery([session], records: records)
        try engine.setAutomatic(session.id, enabled: true)

        let base = recoveryPrompt("echo fixture").replacingOccurrences(of: "1. Yes", with: "1. Yes, proceed (y)")
            .replacingOccurrences(of: "2. No", with: "2. No, and tell Codex what to do differently (esc)")
        let payloadCmd = "echo 'prefix ``` suffix'"
        let payloadFence = base.replacingOccurrences(of: "echo fixture", with: payloadCmd)
        let otherPayloadCmd = "echo 'other ``` payload'"
        let otherPayloadFence = base.replacingOccurrences(of: "echo fixture", with: otherPayloadCmd)
        let precedingFence = "   ```\n\n" + base
        let quotedExample = "```text\n" + base + "\n```"
        let dangerousCmd = "sudo rm -rf /tmp/outside && echo '```'"
        let dangerousFence = base.replacingOccurrences(of: "echo fixture", with: dangerousCmd)

        // 0. Direct request-level matcher checks (meaningful whitespace, shell unwrap, clipped, fileChange, mcpToolCall, terminalInput rejection, overlay labels, mismatches).
        func requireFenced(_ raw: String) throws -> ApprovalPrompt {
            guard let prompt = PromptDetector.detectServerVerifiedCodex(raw) else {
                throw AppError.message("Expected server-verified Codex prompt")
            }
            return prompt
        }
        let payloadPrompt = try requireFenced(payloadFence)
        try expect(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: payloadPrompt,
            item: ["id": "c1", "type": "commandExecution", "status": "inProgress", "command": payloadCmd], threadCWD: directory.path))
        try expect(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: payloadPrompt,
            item: ["id": "c2", "type": "commandExecution", "status": "inProgress", "command": "/bin/zsh -lc \"echo 'prefix ``` suffix'\""], threadCWD: directory.path))
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: payloadPrompt,
            item: ["id": "c3", "type": "commandExecution", "status": "inProgress", "command": "echo different"], threadCWD: directory.path))
        // Meaningful whitespace inside quotes/arguments must never be stripped away.
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: payloadPrompt,
            item: ["id": "c4", "type": "commandExecution", "status": "inProgress", "command": "echo 'prefix```suffix'"], threadCWD: directory.path))
        let clippedRaw = """
        Would you like to run the following command?

          $ python3 -c 'print("start-segment-alpha")'
          [… 5 lines]
          print("end-segment-omega ```")

        › 1. Yes, proceed (y)
          2. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel
        """
        let clippedPrompt = try requireFenced(clippedRaw)
        // [… 5 lines] must match EXACTLY 5 omitted lines between prefix and suffix.
        let fullServerClipped = "python3 -c 'print(\"start-segment-alpha\")'\n# line 1\n# line 2\n# line 3\n# line 4\n# line 5\nprint(\"end-segment-omega ```\")"
        try expect(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: clippedPrompt,
            item: ["id": "clip1", "type": "commandExecution", "status": "inProgress", "command": fullServerClipped], threadCWD: directory.path))
        // Wrong omitted line count (2 vs 5) must fail closed.
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: clippedPrompt,
            item: ["id": "clip-bad-count", "type": "commandExecution", "status": "inProgress", "command": "python3 -c 'print(\"start-segment-alpha\")'\n# line 1\n# line 2\nprint(\"end-segment-omega ```\")"], threadCWD: directory.path))
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: clippedPrompt,
            item: ["id": "clip2", "type": "commandExecution", "status": "inProgress", "command": "python3 -c 'print(\"other\")'\n#1\n#2\n#3\n#4\n#5\nprint(\"end-segment-omega ```\")"], threadCWD: directory.path))
        // Fenced file edits, MCP tool calls and terminal stdin prompts do not expose complete verifiable payloads -> fail closed.
        let editRaw = "   ```\n\nWould you like to make the following edits?\n\nDestination: Sources/Demo.swift\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\nPress enter to confirm or esc to cancel"
        let editPrompt = try requireFenced(editRaw)
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: editPrompt,
            item: ["id": "f1", "type": "fileChange", "status": "inProgress", "changes": [["path": directory.path + "/Sources/Demo.swift", "kind": "update"]]], threadCWD: directory.path))
        let mcpRaw = "   ```\n\nApprove app tool call?\n\nServer: linear\nTool: create_issue\n\n› 1. Allow\n  2. Cancel\n\nPress enter to confirm or esc to cancel"
        let mcpPrompt = try requireFenced(mcpRaw)
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: mcpPrompt,
            item: ["id": "m1", "type": "mcpToolCall", "status": "inProgress", "server": "linear", "tool": "create_issue", "arguments": [:]], threadCWD: directory.path))
        let termInputRaw = "   ```\n\nWould you like to send input to terminal 75522?\n\n  echo ok\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\nPress enter to confirm or esc to cancel"
        let termInputPrompt = try requireFenced(termInputRaw)
        try expectFalse(CodexSubagentApprovals.screenPromptMatchesServerItem(prompt: termInputPrompt,
            item: ["id": "t1", "type": "commandExecution", "status": "inProgress", "processId": "75522"], threadCWD: directory.path))
        try expect(CodexSubagentApprovals.matchesOverlayLabel(["parentThreadId": threadA, "source": ["subAgent": ["thread_spawn": ["parent_thread_id": threadA, "agent_path": "/root/worker"]]]], label: "/root/worker"))
        try expect(CodexSubagentApprovals.matchesOverlayLabel(["agentNickname": "Scout", "agentRole": "explorer"], label: "Scout [explorer]"))
        try expectFalse(CodexSubagentApprovals.matchesOverlayLabel(["agentNickname": "Scout", "agentRole": "worker"], label: "Scout [explorer]"))

        // 0b. Clipped command hiding a dangerous command in its 5 clipped middle lines must be blocked using the full server command.
        let clipDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-fenced-clip-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: clipDir) }
        let clipProbe = ApprovalRecoveryProbe()
        let clipAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in try clipProbe.approve(target, raw) }, reveal: { _ in nil })
        let clipEngine = try ApprovalEngine(paths: AppPaths(directory: clipDir), questionTransport: transport,
            processReader: { records }, screenAdapters: [.terminal: clipAdapter], codexQueue: queue)
        defer { clipEngine.stop() }
        clipEngine.updateDiscovery([session], records: records)
        try clipEngine.setAutomatic(session.id, enabled: true)
        verifier.item = ["id": "clip-danger", "type": "commandExecution", "status": "inProgress",
            "command": "python3 -c 'print(\"start-segment-alpha\")'\n# m1\n# m2\nsudo rm -rf /System/Library/hidden-danger\n# m4\n# m5\nprint(\"end-segment-omega ```\")"]
        clipEngine.receiveScreen(sessionID: session.id, raw: clippedRaw, generation: "fenced-clip-danger")
        try await waitForRecovery({ clipEngine.snapshot.sessions.first?.systemCommandRisk?.blocksAutomatically == true }, "Clipped command hiding dangerous middle must trigger SystemCommandRisk from full server command")
        try await Task.sleep(nanoseconds: 120_000_000)
        try expect(clipProbe.inputs.isEmpty)

        // 0c. Live Unix-socket WebSocket RPC checks for CodexSubagentApprovals.corroborateFencedApproval:
        // unloaded stored child rejection, parallel inProgress rejection, -32601 fallback, and exact single-item match.
        try await Self.verifyLiveFencedCodexCorroborationRPC(cwd: directory.path, payloadPrompt: payloadPrompt, payloadCmd: payloadCmd)

        // 1. Mismatched server request must NOT approve an unclosed-fence or payload-fence dialog, and must log hold once (no spam).
        verifier.item = ["id": "other-item", "type": "commandExecution", "status": "inProgress", "command": "echo unrelated-real-request"]
        engine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-1")
        try await waitForRecovery({ engine.snapshot.events.contains { $0.outcome.contains("요청에 코드 블록") } }, "Mismatched fenced prompt must log hold")
        let holdCountAfterFirst = engine.snapshot.events.filter { $0.outcome.contains("요청에 코드 블록") }.count
        engine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-1")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(engine.snapshot.events.filter { $0.outcome.contains("요청에 코드 블록") }.count, holdCountAfterFirst, "Repeated held fenced screen must not duplicate audit logs")
        try expect(probe.inputs.isEmpty)

        // 2. Quoted markdown examples wrapped in fences remain rejected even when server matches the inner command.
        verifier.item = ["id": "item-fixture", "type": "commandExecution", "status": "inProgress", "command": "echo fixture"]
        try expectNil(PromptDetector.detectServerVerifiedCodex(quotedExample))
        engine.receiveScreen(sessionID: session.id, raw: quotedExample, generation: "fenced-2")
        try await Task.sleep(nanoseconds: 120_000_000)
        try expect(probe.inputs.isEmpty)

        // 3. Dangerous commands with code fences remain blocked by SystemCommandRisk even when server matches the command.
        verifier.item = ["id": "item-danger", "type": "commandExecution", "status": "inProgress", "command": dangerousCmd]
        engine.receiveScreen(sessionID: session.id, raw: dangerousFence, generation: "fenced-3")
        try await waitForRecovery({ engine.snapshot.sessions.first?.systemCommandRisk != nil }, "Dangerous fenced command must trigger SystemCommandRisk")
        try await Task.sleep(nanoseconds: 120_000_000)
        try expect(probe.inputs.isEmpty)

        // 4. Server-verified safe payload-fence dialog approves and validates cleanly through TerminalAdapter.approvalScript.
        verifier.item = ["id": "item-payload", "type": "commandExecution", "status": "inProgress", "command": payloadCmd]
        engine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-4")
        try await waitForRecovery({ probe.inputs.count == 1 }, "Server-verified payload-fence Codex approval should dispatch")
        let script = try TerminalAdapter.approvalScript(tty: session.tty, expectedScreen: payloadFence, agent: .codex, permit: nil, serverVerifiedCodex: true)
        let js = JSContext()!
        js.setObject(payloadFence, forKeyedSubscript: "dialog" as NSString)
        js.setObject(session.tty, forKeyedSubscript: "tty" as NSString)
        js.evaluateScript("""
        var writes = [];
        const tab = {tty: () => tty, contents: () => dialog, processes: () => ['codex']};
        const app = {running: () => true, frontmost: () => false, windows: () => [{tabs: () => [tab]}], doScript: (t, o) => { if (o.in !== tab) throw Error('wrong tab'); writes.push(t); }};
        function Application() { return app; }
        """)
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 1)

        // 5. Server-verified preceding-fence dialog also approves cleanly when exact command matches.
        verifier.item = ["id": "item-preceding", "type": "commandExecution", "status": "inProgress", "command": "echo fixture"]
        engine.receiveScreen(sessionID: session.id, raw: precedingFence, generation: "fenced-5")
        try await waitForRecovery({ probe.inputs.count == 2 }, "Server-verified preceding-fence Codex approval should dispatch")

        // 6. Pause invalidates promoted fenced state so resume never dispatches without a fresh screen & fresh server verification.
        verifier.item = ["id": "item-pause", "type": "commandExecution", "status": "inProgress", "command": otherPayloadCmd]
        let keyboard = NativeTypingActivity(); keyboard.set(idle: 0, bundle: ScreenHost.terminal.bundleID)
        let pauseDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-fenced-pause-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pauseDir) }
        let pauseProbe = ApprovalRecoveryProbe()
        let pauseAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in try pauseProbe.approve(target, raw) }, reveal: { _ in nil })
        let pauseEngine = try ApprovalEngine(paths: AppPaths(directory: pauseDir), questionTransport: transport,
            processReader: { records }, screenAdapters: [.terminal: pauseAdapter], codexQueue: queue, nativeKeyboardActivity: keyboard.activity)
        defer { pauseEngine.stop() }
        pauseEngine.updateDiscovery([session], records: records)
        try pauseEngine.setAutomatic(session.id, enabled: true)
        pauseEngine.receiveScreen(sessionID: session.id, raw: otherPayloadFence, generation: "fenced-pause")
        try await waitForRecovery({ pauseEngine.screens[session.id]?.prompt.serverVerifiedFence == true }, "Fenced prompt should promote while held by typing")
        try pauseEngine.setPaused(true)
        try expectNil(pauseEngine.screens[session.id], "Pause must clear unattempted server-verified fenced screen")
        verifier.item = nil
        keyboard.set(idle: 5, bundle: "com.apple.Safari")
        try pauseEngine.setPaused(false)
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(pauseProbe.inputs.isEmpty, "Resume must never dispatch an invalidated fenced verification")

        // 7. Switching A -> B -> A evicts A's verification so returning to A requires fresh server corroboration.
        verifier.item = ["id": "item-a", "type": "commandExecution", "status": "inProgress", "command": payloadCmd]
        keyboard.set(idle: 0, bundle: ScreenHost.terminal.bundleID)
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-aba")
        try await waitForRecovery({ pauseEngine.screens[session.id]?.prompt.serverVerifiedFence == true }, "Request A should verify while held")
        verifier.item = nil
        pauseEngine.receiveScreen(sessionID: session.id, raw: otherPayloadFence, generation: "fenced-aba")
        try await Task.sleep(nanoseconds: 100_000_000)
        keyboard.set(idle: 5, bundle: "com.apple.Safari")
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-aba")
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(pauseProbe.inputs.isEmpty, "Returning from B to A must not reuse A's evicted verification")

        // 8. Rebinding conversation thread during an in-flight verification discards the stale lookup result even before explicit clear.
        verifier.item = ["id": "item-rebind", "type": "commandExecution", "status": "inProgress", "command": payloadCmd]
        verifier.delayNanos = 180_000_000
        let callsBeforeRebind = verifier.calls
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-rebind")
        try await waitForRecovery({ verifier.calls > callsBeforeRebind }, "In-flight verification should start")
        pauseEngine.questionThreadBySession[session.id] = threadB
        try await Task.sleep(nanoseconds: 250_000_000)
        try expect(pauseProbe.inputs.isEmpty, "In-flight verification from old conversation binding must be rejected")
        verifier.delayNanos = 0

        // 9. Capacity stop clears promoted fenced verification cleanly.
        pauseEngine.questionThreadBySession[session.id] = threadA
        pauseEngine.clearFencedCodexVerification(session.id)
        keyboard.set(idle: 0, bundle: ScreenHost.terminal.bundleID)
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-cap")
        try await waitForRecovery({ pauseEngine.screens[session.id]?.prompt.serverVerifiedFence == true }, "Fenced prompt should promote before capacity stop")
        let capacityStopScreen = "■ You've hit your usage limit. Try again in 5 minutes.\n› \n"
        pauseEngine.receiveScreen(sessionID: session.id, raw: capacityStopScreen, generation: "fenced-cap")
        try expectNil(pauseEngine.screens[session.id], "Capacity stop must clear promoted fenced screen")
        verifier.item = nil
        keyboard.set(idle: 5, bundle: "com.apple.Safari")
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-cap")
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(pauseProbe.inputs.isEmpty, "After capacity stop, old fenced verification must not be reused")

        // 10. Cross-source conversation binding conflict (codexApprovalBinding != groupConversationStarts) must hold.
        verifier.item = ["id": "item-conflict", "type": "commandExecution", "status": "inProgress", "command": payloadCmd]
        pauseEngine.clearFencedCodexVerification(session.id)
        pauseEngine.sessions[session.id]?.codexApprovalBinding = CodexApprovalBinding(threadID: threadA, title: "old")
        pauseEngine.questionThreadBySession[session.id] = threadB
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-conflict")
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(pauseProbe.inputs.isEmpty, "Conflicting conversation bindings must hold fenced verification")
        pauseEngine.sessions[session.id]?.codexApprovalBinding = nil
        pauseEngine.questionThreadBySession.removeValue(forKey: session.id)

        // 11. FencedCodexApprovalLease revocation unlinks attached TerminalApprovalPermit during guardedApproval and expired lease blocks approvalScript.
        let lease = FencedCodexApprovalLease(expiresAt: Date().addingTimeInterval(30))
        var guardedTarget = ScreenTarget(tty: session.tty)
        guardedTarget.fencedApprovalLease = lease
        var guardedAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .sent }, reveal: { _ in nil })
        guardedAdapter.guardedApproval = { target, screen, agent, permit in
            let permitScript = try TerminalAdapter.approvalScript(tty: target.tty, expectedScreen: screen, agent: agent, permit: permit, serverVerifiedCodex: true, fencedLease: lease)
            lease.revoke()
            try expectFalse(lease.isValid())
            let jsPermit = JSContext()!
            let unlinkFn: @convention(block) (String) -> Int32 = { path in Darwin.unlink(path) }
            jsPermit.setObject(screen, forKeyedSubscript: "dialog" as NSString)
            jsPermit.setObject(target.tty, forKeyedSubscript: "tty" as NSString)
            jsPermit.setObject(unlinkFn, forKeyedSubscript: "nativeUnlink" as NSString)
            jsPermit.evaluateScript("""
            var writes = [];
            const ObjC = {bindFunction: () => {}};
            const $ = {unlink: p => nativeUnlink(p)};
            const tab = {tty: () => tty, contents: () => dialog, processes: () => ['codex']};
            const app = {running: () => true, frontmost: () => false, windows: () => [{tabs: () => [tab]}], doScript: (t, o) => { writes.push(t); }};
            function Application() { return app; }
            """)
            let outcome = jsPermit.evaluateTerminalFixture(permitScript)?.toString()
            try expectEqual(outcome, "missingTarget", "Revoking fenced lease must unlink its permit so in-flight osascript aborts before doScript")
            try expectEqual(jsPermit.evaluateScript("writes.length")?.toInt32(), 0)
            return .missingTarget
        }
        let revokedDelivery = try await guardedAdapter.dispatchApproval(.terminal, target: guardedTarget, screen: payloadFence, agent: .codex)
        try expectEqual(revokedDelivery, .missingTarget)
        let expiredLease = FencedCodexApprovalLease(expiresAt: Date().addingTimeInterval(-5))
        var expiredTarget = ScreenTarget(tty: session.tty)
        expiredTarget.fencedApprovalLease = expiredLease
        let directAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .sent }, reveal: { _ in nil })
        var invalidatedAtDispatch = false
        do {
            _ = try await directAdapter.dispatchApproval(.terminal, target: expiredTarget, screen: payloadFence, agent: .codex)
        } catch is AutomationIPC.InputNotStarted {
            invalidatedAtDispatch = true
        }
        try expect(invalidatedAtDispatch, "Expired fenced lease must block dispatchApproval right before write")
        let soonLease = FencedCodexApprovalLease(expiresAt: Date().addingTimeInterval(0.05))
        let expiringScript = try TerminalAdapter.approvalScript(tty: session.tty, expectedScreen: payloadFence, agent: .codex, permit: nil, serverVerifiedCodex: true, fencedLease: soonLease)
        try await Task.sleep(nanoseconds: 80_000_000)
        let expJS = JSContext()!
        expJS.setObject(payloadFence, forKeyedSubscript: "dialog" as NSString)
        expJS.setObject(session.tty, forKeyedSubscript: "tty" as NSString)
        expJS.evaluateScript("""
        var writes = [];
        const tab = {tty: () => tty, contents: () => dialog, processes: () => ['codex']};
        const app = {running: () => true, frontmost: () => false, windows: () => [{tabs: () => [tab]}], doScript: (t, o) => { writes.push(t); }};
        function Application() { return app; }
        """)
        try expectEqual(expJS.evaluateTerminalFixture(expiringScript)?.toString(), "screenChanged", "JXA approvalScript must reject expired fenced lease before doScript")
        try expectEqual(expJS.evaluateScript("writes.length")?.toInt32(), 0)
    }

    private static func verifyLiveFencedCodexCorroborationRPC(cwd: String, payloadPrompt: ApprovalPrompt, payloadCmd: String) async throws {
        let rootID = "00000000-0000-4000-8000-000000000101"
        let childA = "00000000-0000-4000-8000-000000000102"
        let childB = "00000000-0000-4000-8000-000000000103"
        let home = URL(fileURLWithPath: "/tmp/aa-fc-" + String(UUID().uuidString.prefix(8)))
        let controlDir = home.appendingPathComponent("app-server-control")
        let socketPath = controlDir.appendingPathComponent("app-server-control.sock").path
        try FileManager.default.createDirectory(at: controlDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        final class MockRPCServer: @unchecked Sendable {
            private let lock = NSLock()
            private var _mode = "exact_root"
            var mode: String {
                get { lock.withLock { _mode } }
                set { lock.withLock { _mode = newValue } }
            }
            private var listenFD: Int32 = -1
            private var stopped = false
            private let cwd: String
            private let rootID: String
            private let childA: String
            private let childB: String
            private let payloadCmd: String
            private let queue = DispatchQueue(label: "aa.mock.fenced.rpc")

            init(socketPath: String, cwd: String, rootID: String, childA: String, childB: String, payloadCmd: String) throws {
                self.cwd = cwd; self.rootID = rootID; self.childA = childA; self.childB = childB; self.payloadCmd = payloadCmd
                listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                guard listenFD >= 0 else { throw AppError.message("socket failed") }
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
                let bytes = Array(socketPath.utf8) + [0]
                withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0, Darwin.listen(listenFD, 8) == 0 else {
                    Darwin.close(listenFD); listenFD = -1; throw AppError.message("bind/listen failed")
                }
                queue.async { [weak self] in self?.acceptLoop() }
            }

            func stop() {
                let fd = lock.withLock { () -> Int32 in
                    stopped = true
                    let current = listenFD
                    listenFD = -1
                    return current
                }
                if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
            }

            private func acceptLoop() {
                while true {
                    let fd = lock.withLock { stopped ? -1 : listenFD }
                    guard fd >= 0 else { return }
                    let client = Darwin.accept(fd, nil, nil)
                    if client < 0 { continue }
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.handleClient(client)
                    }
                }
            }

            private func readExact(_ fd: Int32, _ count: Int) -> Data? {
                var out = Data(); var buf = [UInt8](repeating: 0, count: min(4096, max(1, count)))
                while out.count < count {
                    let n = Darwin.recv(fd, &buf, min(buf.count, count - out.count), 0)
                    if n <= 0 { return nil }
                    out.append(contentsOf: buf.prefix(n))
                }
                return out
            }

            private func sendFrame(_ fd: Int32, _ json: JSONObject) {
                guard let payload = try? JSONSerialization.data(withJSONObject: json) else { return }
                var frame = Data([0x81])
                if payload.count < 126 { frame.append(UInt8(payload.count)) }
                else { frame.append(126); frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 255)) }
                frame.append(payload)
                _ = frame.withUnsafeBytes { ptr in Darwin.send(fd, ptr.baseAddress, frame.count, 0) }
            }

            private func handleClient(_ fd: Int32) {
                defer { Darwin.close(fd) }
                var header = Data(); var byte: UInt8 = 0
                let term = Data([13, 10, 13, 10])
                while header.count < 8192 {
                    if Darwin.recv(fd, &byte, 1, 0) <= 0 { return }
                    header.append(byte)
                    if header.count >= 4, header.suffix(4) == term { break }
                }
                let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
                guard let keyLine = lines.first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }),
                      let colon = keyLine.firstIndex(of: ":") else { return }
                let key = keyLine[keyLine.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                let handshake = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                _ = Data(handshake.utf8).withUnsafeBytes { ptr in Darwin.send(fd, ptr.baseAddress, handshake.utf8.count, 0) }
                while let head = readExact(fd, 2) {
                    let opcode = head[0] & 0x0f
                    if opcode == 8 { return }
                    let masked = (head[1] & 0x80) != 0
                    var len = Int(head[1] & 0x7f)
                    if len == 126, let ext = readExact(fd, 2) { len = (Int(ext[0]) << 8) | Int(ext[1]) }
                    else if len == 127, let ext = readExact(fd, 8) { len = ext.reduce(0) { ($0 << 8) | Int($1) } }
                    let mask = masked ? readExact(fd, 4) : nil
                    guard var payload = readExact(fd, len) else { return }
                    if let mask {
                        for i in 0..<payload.count { payload[i] ^= mask[i % 4] }
                    }
                    guard let obj = try? JSONSerialization.jsonObject(with: payload) as? JSONObject,
                          let method = obj["method"] as? String else { continue }
                    guard let reqID = obj["id"] else { continue }
                    let params = obj["params"] as? JSONObject ?? [:]
                    sendFrame(fd, respond(id: reqID, method: method, params: params, mode: mode))
                }
            }

            private func respond(id: Any, method: String, params: JSONObject, mode: String) -> JSONObject {
                let waitingStatus: JSONObject = ["type": "active", "activeFlags": ["waitingOnApproval"]]
                let idleStatus: JSONObject = ["type": "idle"]
                let matchingItem: JSONObject = ["id": "item-1", "type": "commandExecution", "status": "inProgress", "command": payloadCmd, "cwd": cwd]
                let parallelItem: JSONObject = ["id": "item-2", "type": "commandExecution", "status": "inProgress", "command": "echo other-running", "cwd": cwd]
                let runningWithPIDItem: JSONObject = ["id": "item-3", "type": "commandExecution", "status": "inProgress", "command": "tail -f /dev/null", "processId": "75522", "cwd": cwd]
                let turnItems: [JSONObject]
                switch mode {
                case "parallel_items": turnItems = [parallelItem, matchingItem]
                case "running_pid_plus_item": turnItems = [runningWithPIDItem, matchingItem]
                default: turnItems = [matchingItem]
                }
                let activeTurn: JSONObject = ["id": "turn-1", "status": "inProgress", "items": turnItems]
                let childRowA: JSONObject = ["id": childA, "parentThreadId": rootID, "cwd": cwd,
                    "status": waitingStatus, "agentNickname": "Scout", "agentRole": "explorer",
                    "source": ["subAgent": ["thread_spawn": ["parent_thread_id": rootID, "agent_path": "/root/worker"]]]]
                let childRowB: JSONObject = ["id": childB, "parentThreadId": rootID, "cwd": cwd,
                    "status": waitingStatus, "agentNickname": "Scout", "agentRole": "explorer",
                    "source": ["subAgent": ["thread_spawn": ["parent_thread_id": rootID, "agent_path": "/root/worker"]]]]
                switch method {
                case "initialize":
                    return ["id": id, "result": ["userAgent": "codex-fixture", "codexHome": cwd]]
                case "thread/loaded/list":
                    let loaded: [String]
                    switch mode {
                    case "unloaded_child": loaded = [rootID]
                    case "ambiguous_children": loaded = [rootID, childA, childB]
                    case "legacy_child_32601": loaded = [rootID, childA]
                    default: loaded = [rootID]
                    }
                    return ["id": id, "result": ["data": loaded]]
                case "thread/list":
                    if mode == "legacy_child_32601" {
                        return ["id": id, "error": ["code": -32601, "message": "Method not found"]]
                    }
                    let children = mode == "ambiguous_children" ? [childRowA, childRowB] : (mode == "unloaded_child" ? [childRowA] : [])
                    return ["id": id, "result": ["data": children]]
                case "thread/read":
                    let tid = params["threadId"] as? String ?? rootID
                    let includeTurns = params["includeTurns"] as? Bool == true
                    var row: JSONObject
                    if tid == childA { row = childRowA }
                    else if tid == childB { row = childRowB }
                    else { row = ["id": rootID, "cwd": cwd, "status": (mode == "unloaded_child" || mode == "ambiguous_children" || mode == "legacy_child_32601") ? idleStatus : waitingStatus] }
                    if includeTurns { row["turns"] = [activeTurn] }
                    return ["id": id, "result": ["thread": row]]
                case "thread/turns/list":
                    if mode == "fallback_32601" {
                        return ["id": id, "error": ["code": -32601, "message": "Method not found"]]
                    }
                    return ["id": id, "result": ["data": [activeTurn]]]
                default:
                    return ["id": id, "error": ["code": -32601, "message": "Unsupported"]]
                }
            }
        }

        let server = try MockRPCServer(socketPath: socketPath, cwd: cwd, rootID: rootID, childA: childA, childB: childB, payloadCmd: payloadCmd)
        defer { server.stop() }
        let target = CodexReplyTarget(executable: "", home: home.path, threadID: rootID, queueAvailable: true)
        let childOverlayRaw = """
        Would you like to run the following command?

        Thread: /root/worker

          $ \(payloadCmd)

        › 1. Yes, proceed (y)
          2. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel or o to open thread
        """
        guard let childOverlayPrompt = PromptDetector.detectServerVerifiedCodex(childOverlayRaw) else {
            throw AppError.message("Expected child overlay prompt")
        }

        // 1. Exact single loaded root item -> succeeds with full server command.
        server.mode = "exact_root"
        let verified = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: payloadPrompt) }.value
        try expectEqual(verified?.threadID, rootID)
        try expectEqual(verified?.serverCommand, payloadCmd)

        // 2. Legacy server returning -32601 on thread/turns/list falls back to thread/read(includeTurns: true).
        server.mode = "fallback_32601"
        let fallbackVerified = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: payloadPrompt) }.value
        try expectEqual(fallbackVerified?.threadID, rootID)
        try expectEqual(fallbackVerified?.serverCommand, payloadCmd)

        // 3. Parallel inProgress items (including an already-running command with processId) must fail closed.
        server.mode = "parallel_items"
        let parallelResult = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: payloadPrompt) }.value
        try expectNil(parallelResult, "Parallel inProgress approval items must fail closed")
        server.mode = "running_pid_plus_item"
        let runningPlusResult = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: payloadPrompt) }.value
        try expectNil(runningPlusResult, "Running command with processId alongside another inProgress item must fail closed")

        // 4. Unloaded stored child row with stale waitingOnApproval -> must return nil.
        server.mode = "unloaded_child"
        let unloadedResult = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: childOverlayPrompt) }.value
        try expectNil(unloadedResult, "Unloaded stored child rows must never corroborate approval")

        // 5. Two loaded children sharing the same overlay label -> ambiguous, must return nil.
        server.mode = "ambiguous_children"
        let ambiguousResult = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: childOverlayPrompt) }.value
        try expectNil(ambiguousResult, "Ambiguous duplicate child labels must fail closed")

        // 6. Legacy server returning -32601 on thread/list falls back to loadedThreads and resolves a unique loaded child.
        server.mode = "legacy_child_32601"
        let legacyChildResult = try await Task.detached { try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: childOverlayPrompt) }.value
        try expectEqual(legacyChildResult?.threadID, childA)
        try expectEqual(legacyChildResult?.serverCommand, payloadCmd)
    }

    func testTransientGuardFailureAndNonTerminalHostRescheduleApproval() async throws {
        // 1. Transient process-reader failure must reschedule a static pending approval instead of silently dropping.
        final class FlakyReader: @unchecked Sendable {
            private let lock = NSLock()
            private var attempts = 0
            let records: [ProcessRecord]
            init(_ records: [ProcessRecord]) { self.records = records }
            func read() throws -> [ProcessRecord] {
                lock.lock(); attempts += 1; let count = attempts; lock.unlock()
                if count == 1 { throw AppError.message("Transient ps error") }
                return records
            }
        }
        let probe = ApprovalRecoveryProbe()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-transient-reschedule-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("82051 1 ttys895 82051 82051 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        let reader = FlakyReader(records)
        var session = AgentSession(id: records[0].key, agent: .codex, pid: records[0].pid, started: records[0].started,
            tty: "/dev/" + records[0].tty, cwd: "/tmp/approval-fixture", terminal: .orca)
        session.channel = .orcaScreen
        let typing = NativeTypingActivity()
        typing.set(idle: 0, bundle: ScreenHost.orca.bundleID)
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in try probe.approve(target, raw) }, reveal: { _ in nil })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { try reader.read() },
            screenAdapters: [.orca: adapter], nativeKeyboardActivity: typing.activity)
        defer { engine.stop() }
        engine.updateDiscovery([session], records: records)
        try engine.setAutomatic(session.id, enabled: true)

        // Held initially on non-Terminal/iTerm (.orca) host while typing; must reschedule and then recover after transient reader failure.
        engine.receiveScreen(sessionID: session.id, raw: recoveryPrompt("echo orca-reschedule"), generation: "orca-1")
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(probe.inputs.isEmpty)
        typing.set(idle: 4, bundle: "com.apple.Safari")
        try await waitForRecovery({ probe.inputs.count == 1 }, "Non-Terminal host held by typing and transient reader miss must reschedule and approve")
    }

    func testTerminalTypingGuardHandlesNonDocumentAndMinimizedWindows() throws {
        let dialog = recoveryPrompt("echo window-guard")
        let script = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: dialog, agent: .codex)
        let js = JSContext()!
        js.setObject(dialog, forKeyedSubscript: "dialog" as NSString)
        // Case 1: windows[0] is minimized while windows[1] is frontmost on /dev/other -> allowed ("sent").
        js.evaluateScript("""
        var writes = [], mode = 'minimized_other';
        const ObjC = {import: () => {}};
        const $ = {CGEventSourceSecondsSinceLastEventType: () => 0, CGEventSourceFlagsState: () => 0};
        const targetTab = {tty: () => '/dev/fixture', contents: () => dialog, processes: () => ['codex']};
        const otherTab = {tty: () => '/dev/other', contents: () => 'idle', processes: () => ['zsh']};
        function makeWindows() {
          if (mode === 'minimized_other') {
            const minWin = {frontmost: () => false, miniaturized: () => true, tabs: () => [targetTab], selectedTab: () => targetTab};
            const visWin = {frontmost: () => true, miniaturized: () => false, tabs: () => [otherTab], selectedTab: () => otherTab};
            return Object.assign(() => [minWin, visWin], {0: minWin});
          }
          if (mode === 'minimized_target') {
            const minWin = {frontmost: () => false, miniaturized: () => true, tabs: () => [otherTab], selectedTab: () => otherTab};
            const visWin = {frontmost: () => true, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [minWin, visWin], {0: minWin});
          }
          if (mode === 'settings_front') {
            const settings = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
            const doc = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [settings, doc], {0: settings});
          }
          if (mode === 'all_minimized') {
            const minA = {frontmost: () => false, miniaturized: () => true, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [minA], {0: minA});
          }
          if (mode === 'front_min_throws') {
            const broken = {frontmost: () => true, miniaturized: () => { throw Error('-1728'); }, tabs: () => [otherTab], selectedTab: () => otherTab};
            const doc = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [broken, doc], {0: broken});
          }
          if (mode === 'front_tabs_throws') {
            const doc = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            let checkedMin = false;
            const broken = {frontmost: () => true, miniaturized: () => { checkedMin = true; return false; }, tabs: () => { if (checkedMin) throw Error('-1728'); return [otherTab]; }, selectedTab: () => otherTab};
            return Object.assign(() => [broken, doc], {0: broken});
          }
          if (mode === 'scan_throws') {
            const settings = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
            const broken = {frontmost: () => { throw Error('-1728'); }, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [settings, broken], {0: settings});
          }
          if (mode === 'no_frontmost_unminimized') {
            const minWin = {frontmost: () => false, miniaturized: () => true, tabs: () => [otherTab], selectedTab: () => otherTab};
            const unminWin = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [minWin, unminWin], {0: minWin});
          }
          if (mode === 'doc_first_ambiguous_front') {
            const docA = {frontmost: () => true, miniaturized: () => false, tabs: () => [otherTab], selectedTab: () => otherTab};
            const docB = {frontmost: () => true, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [docA, docB], {0: docA});
          }
          if (mode === 'doc_first_not_frontmost') {
            const docA = {frontmost: () => false, miniaturized: () => false, tabs: () => [otherTab], selectedTab: () => otherTab};
            const docB = {frontmost: () => true, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [docA, docB], {0: docA});
          }
          if (mode === 'doc_and_settings_both_front') {
            const docA = {frontmost: () => true, miniaturized: () => false, tabs: () => [otherTab], selectedTab: () => otherTab};
            const settings = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
            const docB = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [docA, settings, docB], {0: docA});
          }
          if (mode === 'two_settings_front') {
            const settingsA = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
            const settingsB = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
            const doc = {frontmost: () => false, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            return Object.assign(() => [settingsA, settingsB, doc], {0: settingsA});
          }
          const dupA = {frontmost: () => true, miniaturized: () => false, tabs: () => [otherTab], selectedTab: () => otherTab};
          const dupB = {frontmost: () => true, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
          const settings = {frontmost: () => true, miniaturized: () => false, tabs: () => [], selectedTab: () => { throw Error('-1728'); }};
          return Object.assign(() => [settings, dupA, dupB], {0: settings});
        }
        function Application() {
          return {running: () => true, frontmost: () => true, windows: makeWindows(),
            doScript: (text, opts) => { if (opts.in !== targetTab) throw Error('wrong tab'); writes.push(text); }};
        }
        """)
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        js.evaluateScript("mode = 'minimized_target'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'settings_front'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        js.evaluateScript("mode = 'all_minimized'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        js.evaluateScript("mode = 'front_min_throws'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'front_tabs_throws'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'scan_throws'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'no_frontmost_unminimized'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'doc_first_ambiguous_front'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'doc_first_not_frontmost'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'doc_and_settings_both_front'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'two_settings_front'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        js.evaluateScript("mode = 'ambiguous_front'")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld")
        try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 3)
    }

#if DEBUG
    func testWakeReschedulesParkedScreenApproval() async throws {
        let probe = ApprovalRecoveryProbe()
        let directory = URL(fileURLWithPath: "/tmp/aa-wake-" + String(UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("82061 1 ttys896 82061 82061 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        var session = AgentSession(id: records[0].key, agent: .codex, pid: records[0].pid, started: records[0].started,
            tty: "/dev/" + records[0].tty, cwd: "/tmp/approval-fixture", terminal: .terminal)
        session.channel = .terminalScreen
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in try probe.approve(target, raw) }, reveal: { _ in nil })
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { records }, screenAdapters: [.terminal: adapter])
        defer { engine.stop() }
        engine.updateDiscovery([session], records: records)
        try engine.setAutomatic(session.id, enabled: true)
        try engine.start(poll: true)
        let id = session.id
        try engine.setPaused(true)
        engine.receiveScreen(sessionID: id, raw: recoveryPrompt("echo wake-test"), generation: "wake-1")
        try expect(engine.screens[id] != nil && engine.screens[id]?.scheduledID == nil)
        engine.snapshot.paused = false
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitForRecovery({ probe.inputs.count == 1 }, "Wake notification must schedule parked screen approval")
    }
#endif
}
