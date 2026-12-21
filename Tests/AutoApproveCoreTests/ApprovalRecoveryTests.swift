import Foundation
import AppKit
import CryptoKit
import CSQLite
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
    var alternateRefusals = false
    var requiredFrame:String?
    var readsAtAcceptance:(@Sendable()->Int)?
    private var acceptedReads:[Int]=[]
    func approve(_ target: ScreenTarget, _ raw: String) throws -> TerminalDelivery {
        lock.lock(); calls.append((target, raw)); let attempt = calls.count; lock.unlock()
        let first = attempt == 1
        if alternateRefusals && attempt <= 5 {
            if attempt.isMultiple(of: 2) { throw AutomationIPC.InputNotStarted(.busy) }
            return .inputHeld
        }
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
    func testAgySingleUseScreenDelivery() async throws {
        // Keep each scenario's locals and defers in its own scope. Combining
        // them in one async function makes Swift duplicate a huge coroutine.
        try checkAgyTranscriptValidation()
        let raw = Self.agyCommandScreen
        try await checkAgyScreenScenarios(raw: raw)
        try await checkAgyHostLeaseRequirements(raw: raw)
        try await checkAgyReceiptPersistence(raw: raw)
        let fixture = try await checkAgyHookGuardPersistence(frameA: raw)
        try await checkAgyHostDisconnect(frameA: raw)
        try await checkAgyRiskNotice(raw: raw)
        try await checkAgySuccessiveSteps(frameA: raw)
        try await checkAgySlowLookup(frameA: raw)
        try await checkAgyRetryAfterGenerationChange(frameA: raw)
        try checkAgyLeaseRevocation()
        try await checkAgyOrphanedSeal(fixture)
        try await checkAgyReadOnlySeal(fixture)
        try await checkAgyStalePersistenceRetry(fixture)
        try await checkAgyVSCodePermitSupport(fixture)
        try await checkAgyManagedPTYAbort(raw: raw)
        try await checkAgyGuardAcrossDiscovery(fixture)
        try checkAgyMissingReceiptAndOversizedSeal(fixture)
        try await checkAgySameEngineRestart(fixture)
        try await checkAgyCrossProcessPermitRevocation(fixture)
        try await checkAgyPreStartupHold(fixture)
        try await checkAgyRestoredGuardOwnership(fixture)
        try await checkAgyExternalStoreGeneration(fixture)
        try await checkAgyStartupLockContention(fixture)
        try checkAgyMissingGuardRow(fixture)
        try await checkAgyConcurrentSealUpdate(fixture)
        try checkAgyRefreshOnStart(fixture)
        try await checkAgyStopDuringSeal(fixture)
        try checkAgySiblingCallOwnership(fixture)
        try await checkAgyRestoredCallOwnership(fixture)
        try await checkAgyExternalCommitDuringRetry(fixture)
        try await checkAgyDatabaseSwapDuringRetry(fixture)
        try checkAgySynchronousSaveConflict(fixture)
        try await checkAgyBusyInitialBaseline(fixture)
        try checkAgyInactiveConversationAge()
        try checkAgyEmbeddedNULCorruption(fixture)
        try await checkAgyHooksDuringStartup(fixture)
        try await checkAgyReplacedDatabase(fixture)
        try checkAgySealPublication()
        try await checkAgyDiscoveryReadiness(fixture)
        try checkAgyStopDuringStartup(fixture)
        try await checkAgyOrderedCompletionReplay(fixture)
        try checkAgyStartupSentinelFailure(fixture)
        try checkAgyManagedSessionFreshness(fixture)
        try await checkAgyNestedProcesses(fixture)
        try await checkAgyConcurrentOwnerStartup(fixture)
        try await checkAgyCompletionSnapshot(fixture)
        try await checkAgyLiveGenerationChange(fixture)
        try checkAgyPublicStoreInitialization()
        try await checkAgyCompletionOverflow(fixture)
        try checkAgyPersistentFailureMarker(fixture)
        try checkAgyLiveProcessAfterDiscovery(fixture)
        try await checkAgyEarlyIdleStop(fixture)
        try checkAgyNestedConversationSwitch(fixture)
        try checkAgyTransientSealReadFailure(fixture)
        try await checkAgyEngineDatabaseStartup(fixture)
        try checkAgyPersistenceLockBusy(fixture)
        try checkAgyOwnerLockPermissions(fixture)
        try await checkAgyR18Hardening(
            guardRecords: fixture.records,
            guardSessions: fixture.sessions,
            guardAgent: fixture.agent,
            guardID: fixture.sessionID,
            conv1: fixture.conv1,
            safePwdHook: fixture.safePwdHook,
            noopITermAdapter: fixture.adapter,
            vscKeyboard: fixture.keyboard,
            decodeHook: { try decodeHook($0, conversation: $1, extra: $2) },
            configureAgy: { configureAgy($0, clean: $1) }
        )
    }

    private func configureAgy(_ engine: ApprovalEngine, host: ScreenHost = .iterm, cwd: String = "/tmp/approval-fixture", clean: String? = nil) {
        engine.screenConnections[host]?.enabled = true
        engine.agyProcessCWD = { _ in cwd }
        if let clean {
            for sid in engine.sessions.keys {
                engine.agyObservedCleanSessions.insert(ApprovalEngine.agyCleanSessionKey(sid, conversation: clean))
            }
        }
    }

    private func decodeHook(_ event: String, conversation: String, extra: JSONObject = [:]) throws -> AgyHookRequest {
        var payload = extra
        payload["conversationId"] = conversation
        payload["hookEventName"] = event
        return try JSONDecoder().decode(AgyHookRequest.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    private final class AgySealOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }

    private func checkAgyTranscriptValidation() throws {
        let args = ["CommandLine": #""git status --short""#, "BypassSandbox": "false", "toolSummary": #""Git status""#, "WaitMsBeforeAsync": "1000"]
        let bypassArgs = ["CommandLine": #""git status --short""#, "BypassSandbox": "true", "toolSummary": #""Git status""#, "WaitMsBeforeAsync": "1000"]
        let call: JSONObject = ["name": "run_command", "args": args]
        let bypassCall: JSONObject = ["name": "run_command", "args": bypassArgs]
        let unknownArgSibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""git status --short""#, "Cwd": #""/etc""#]]
        let badDaemonSibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "IsDaemon": "maybe"]]
        let badWaitSibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "WaitMsBeforeAsync": "-1"]]
        let leadingZeroWaitSibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "WaitMsBeforeAsync": "01"]]
        let doubleZeroNotifySibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "NotificationTimeoutSeconds": "00"]]
        let badNotifySibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "NotificationTimeoutSeconds": "abc"]]
        let badSummarySibling: JSONObject = ["name": "run_command", "args": ["CommandLine": #""echo hi""#, "toolSummary": "unquoted"]]
        let readCall: JSONObject = ["name": "read_file", "args": ["Path": #""/tmp/example""#]]
        let pending: JSONObject = [
            "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
            "step_index": 1, "created_at": "2026-12-07T09:00:00Z", "tool_calls": [call]
        ]
        for (override, expected): (JSONObject, Int?) in [
            ([:], 1), (["source": "USER_EXPLICIT"], nil), (["type": "GENERIC"], nil),
            (["tool_calls": [call, call]], nil), (["truncated_fields": ["args"]], nil),
            (["tool_calls": [bypassCall]], nil),
            (["tool_calls": [call, unknownArgSibling]], nil),
            (["tool_calls": [unknownArgSibling, call]], nil),
            (["tool_calls": [call, badDaemonSibling]], nil),
            (["tool_calls": [call, badWaitSibling]], nil),
            (["tool_calls": [call, leadingZeroWaitSibling]], nil),
            (["tool_calls": [call, doubleZeroNotifySibling]], nil),
            (["tool_calls": [call, badNotifySibling]], nil),
            (["tool_calls": [call, badSummarySibling]], nil),
            (["tool_calls": [["args": [:]] as JSONObject, call]], nil),
            (["tool_calls": [["name": "run_command", "args": ["CommandLine": #""git status --short""#, "Cwd": #""/etc""#]]]], nil),
            (["tool_calls": [["name": "run_command", "args": ["CommandLine": #""git status --short""#, "BypassSandbox": "maybe"]]]], nil),
            (["tool_calls": [["name": "run_command", "args": ["CommandLine": #""git status --short && whoami""#]]]], nil)
        ] {
            let data = try JSONSerialization.data(withJSONObject: pending.merging(override) { _, next in next })
            try expectEqual(AgyTranscript.pendingCommandStep(row: data, command: "git status --short"), expected)
        }
        // Completed step bound uses a strict positive allowlist (rejecting bare step, RUNNING, or null tool_calls).
        let plannerStep5 = try JSONSerialization.data(withJSONObject: pending.merging(["step_index": 5]) { _, next in next })
        let genericStep5 = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "GENERIC", "status": "DONE", "step_index": 5, "content": "done"] as JSONObject)
        let finalTextStep5 = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "step_index": 5, "content": "finished"] as JSONObject)
        let userInputStep6 = try JSONSerialization.data(withJSONObject: ["source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "step_index": 6, "content": "hi"] as JSONObject)
        let bareStep5 = try JSONSerialization.data(withJSONObject: ["step_index": 5] as JSONObject)
        let boolTrueStep = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "GENERIC", "status": "DONE", "step_index": true, "content": "done"] as JSONObject)
        let boolFalseStep = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "GENERIC", "status": "DONE", "step_index": false, "content": "done"] as JSONObject)
        let boolPlannerStep = try JSONSerialization.data(withJSONObject: pending.merging(["step_index": true]) { _, next in next })
        let fractionalStep = Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":1.0000000000000000001,"content":"done"}"#.utf8)
        let exactLargeStep = Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":9007199254740993,"content":"done"}"#.utf8)
        let fractionalPlanner = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":1.0000000000000000001,"created_at":"2026-12-07T09:00:00Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status --short\"","BypassSandbox":"false"}}]}"#.utf8)
        let exactLargePlanner = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":9007199254740993,"created_at":"2026-12-07T09:00:00Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status --short\"","BypassSandbox":"false"}}]}"#.utf8)
        let invalidStepRows: [Data] = [
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":1.0,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":1e0,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":01,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":-1,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":"1","content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step_index":1,"step_index":2,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step\u005findex":1,"content":"done"}"#.utf8),
            Data(#"{"source":"MODEL","type":"GENERIC","status":"DONE","step\u005findex":1.5,"content":"done"}"#.utf8)
        ]
        let nestedAndZeroStep = Data(#"{"meta":{"step_index":9},"source":"MODEL","type":"GENERIC","status":"DONE","step_index":0,"content":"done"}"#.utf8)
        let runningNullCalls = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "PLANNER_RESPONSE", "status": "RUNNING", "step_index": 5, "tool_calls": NSNull()] as JSONObject)
        let doneNullCalls = try JSONSerialization.data(withJSONObject: ["source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "step_index": 5, "tool_calls": NSNull()] as JSONObject)
        try expectEqual(AgyTranscript.completedStepBound(row: plannerStep5), 4)
        try expectEqual(AgyTranscript.completedStepBound(row: genericStep5), 5)
        try expectEqual(AgyTranscript.completedStepBound(row: finalTextStep5), 5)
        try expectEqual(AgyTranscript.completedStepBound(row: userInputStep6), 6)
        try expectNil(AgyTranscript.completedStepBound(row: bareStep5))
        try expectNil(AgyTranscript.completedStepBound(row: boolTrueStep))
        try expectNil(AgyTranscript.completedStepBound(row: boolFalseStep))
        try expectNil(AgyTranscript.pendingCommandStep(row: boolPlannerStep, command: "git status --short"))
        try expectNil(AgyTranscript.completedStepBound(row: fractionalStep))
        try expectEqual(AgyTranscript.completedStepBound(row: exactLargeStep), 9_007_199_254_740_993)
        try expectNil(AgyTranscript.pendingCommandStep(row: fractionalPlanner, command: "git status --short"))
        try expectEqual(AgyTranscript.pendingCommandStep(row: exactLargePlanner, command: "git status --short"), 9_007_199_254_740_993)
        for bad in invalidStepRows {
            try expectNil(AgyTranscript.completedStepBound(row: bad), "Malformed/non-integer step_index must fail closed")
        }
        try expectEqual(AgyTranscript.completedStepBound(row: nestedAndZeroStep), 0)
        // AgyTranscript.isTurnIdle(row:fullRow:) proves a finished text reply with zero pending tool calls,
        // and enforces exact (step_index, created_at) anchor binding when falling back to transcript_full.jsonl.
        let idleEmptyCalls = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":5,"created_at":"2026-12-07T09:05:00Z","tool_calls":[],"content":"finished"}"#.utf8)
        let idleTruncated = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":5,"created_at":"2026-12-07T09:05:00Z","truncated_fields":["content"],"content":"finished"}"#.utf8)
        let idleTruncatedToolCall = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":6,"created_at":"2026-12-07T09:06:00Z","truncated_fields":["args"],"tool_calls":[{"name":"run_command","args":{"CommandLine":"\"pwd\""}}]}"#.utf8)
        let idleFullStaleStep = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":4,"created_at":"2026-12-07T09:05:00Z","tool_calls":[],"content":"finished"}"#.utf8)
        let idleFullShiftedTime = Data(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","step_index":5,"created_at":"2026-12-07T09:04:59Z","tool_calls":[],"content":"finished"}"#.utf8)
        try expect(AgyTranscript.isTurnIdle(row: finalTextStep5))
        try expect(AgyTranscript.isTurnIdle(row: idleEmptyCalls))
        try expectFalse(AgyTranscript.isTurnIdle(row: plannerStep5))
        try expectFalse(AgyTranscript.isTurnIdle(row: genericStep5))
        try expectFalse(AgyTranscript.isTurnIdle(row: userInputStep6))
        try expectFalse(AgyTranscript.isTurnIdle(row: idleTruncated))
        try expect(AgyTranscript.isTurnIdle(row: idleTruncated, fullRow: idleEmptyCalls))
        try expectFalse(AgyTranscript.isTurnIdle(row: idleTruncated, fullRow: idleFullStaleStep))
        try expectFalse(AgyTranscript.isTurnIdle(row: idleTruncated, fullRow: idleFullShiftedTime))
        try expectFalse(AgyTranscript.isTurnIdle(row: idleTruncatedToolCall, fullRow: idleEmptyCalls))
        // R10 P2-2: completedStepBound falls back to anchored transcript_full.jsonl for truncated final replies.
        try expectNil(AgyTranscript.completedStepBound(row: idleTruncated))
        try expectEqual(AgyTranscript.completedStepBound(row: idleTruncated, fullRow: idleEmptyCalls), 5)
        try expectNil(AgyTranscript.completedStepBound(row: idleTruncated, fullRow: idleFullStaleStep))
        try expectNil(AgyTranscript.completedStepBound(row: idleTruncated, fullRow: idleFullShiftedTime))
        try expectNil(AgyTranscript.completedStepBound(row: runningNullCalls))
        try expectNil(AgyTranscript.completedStepBound(row: doneNullCalls))
        // Sandbox bypass mode must match strictly between transcript and dialog.
        let bypassRow = try JSONSerialization.data(withJSONObject: pending.merging(["tool_calls": [bypassCall]]) { _, next in next })
        let nonBypassRow = try JSONSerialization.data(withJSONObject: pending)
        try expectEqual(AgyTranscript.pendingCommandStep(row: bypassRow, command: "git status --short", sandboxBypass: true), 1)
        try expectNil(AgyTranscript.pendingCommandStep(row: bypassRow, command: "git status --short", sandboxBypass: false))
        try expectNil(AgyTranscript.pendingCommandStep(row: nonBypassRow, command: "git status --short", sandboxBypass: true))

        guard let parsedCommand = AgyCommandDialog.parse(Self.agyCommandScreen) else {
            throw AppError.message("Expected parsed agy command screen")
        }
        // Compact -> full step anchor binding: must match exact step_index, created_at, and call count.
        let truncatedCompact = try JSONSerialization.data(withJSONObject: pending.merging(["truncated_fields": ["thinking"]]) { _, next in next })
        let matchingFull = try JSONSerialization.data(withJSONObject: pending)
        let staleFull = try JSONSerialization.data(withJSONObject: pending.merging(["step_index": 0]) { _, next in next })
        let shiftedTimestampFull = try JSONSerialization.data(withJSONObject: pending.merging(["created_at": "2026-12-07T08:59:00Z"]) { _, next in next })
        let fullMatch = AgyTranscript.pendingApproval(rows: [truncatedCompact], fullRows: [matchingFull], dialog: parsedCommand)
        try expectEqual(fullMatch?.step, 1)
        try expectNil(AgyTranscript.pendingApproval(rows: [truncatedCompact], fullRows: [staleFull], dialog: parsedCommand))
        try expectNil(AgyTranscript.pendingApproval(rows: [truncatedCompact], fullRows: [shiftedTimestampFull], dialog: parsedCommand))

        // Parallel tool calls: 0 completed results matches unique run_command; any subsequent GENERIC row fails closed.
        let parallelRow = try JSONSerialization.data(withJSONObject: [
            "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
            "step_index": 4, "created_at": "2026-12-07T09:00:01Z",
            "tool_calls": [readCall, call]
        ] as JSONObject)
        let genericRow = try JSONSerialization.data(withJSONObject: [
            "source": "MODEL", "type": "GENERIC", "status": "DONE", "step_index": 5, "content": "ok"
        ] as JSONObject)
        guard let parallelMatch = AgyTranscript.pendingApproval(rows: [parallelRow], dialog: parsedCommand) else {
            throw AppError.message("Expected pending parallel tool call match before any GENERIC result")
        }
        try expectEqual(parallelMatch.step, 4)
        try expectEqual(parallelMatch.callIndex, 1)
        try expectNil(AgyTranscript.pendingApproval(rows: [parallelRow, genericRow], dialog: parsedCommand))
    }

    private func checkAgyScreenScenarios(raw: String) async throws {
        let elevenSafe = (1...11).map { "echo line_\($0)" }.joined(separator: "\n")
        let elevenDangerous = (1...7).map { "echo line_\($0)" }.joined(separator: "\n") + "\nsudo shutdown -h now\n" + (9...11).map { "echo line_\($0)" }.joined(separator: "\n")
        let fullBypassCmd = "/usr/bin/swift build --disable-sandbox --cache-path .build/cache --product AutoApproveApp"
        let scenarios = [
            "valid", "sandbox-bypass", "hidden-safe", "hidden-dangerous",
            "hook-ask-safe", "hook-guarded-call", "hook-guarded-until-idle",
            "cwd-mismatch", "orca-manual", "tmux-manual",
            "paused", "disabled", "cursor-2", "cursor-3", "quoted", "deletion-os", "deletion-unresolved", "system",
            "unbound", "different-process", "typing"
        ]
        for scenario in scenarios {
            let probe = ApprovalRecoveryProbe()
            let keyboard = NativeTypingActivity()
            let host: ScreenHost = scenario == "orca-manual" ? .orca : (scenario == "tmux-manual" ? .tmux : .iterm)
            keyboard.set(idle: scenario == "typing" ? 0 : 100, bundle: host.bundleID)
            let (engine, sessions, directory) = try recoveryEngine(probe, agents: [.agy], nativeKeyboardActivity: keyboard.activity, host: host)
            defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
            let id = sessions[0].id, conversation = UUID().uuidString.lowercased()
            configureAgy(engine, host: host, cwd: scenario == "cwd-mismatch" ? "/tmp/other-cwd" : "/tmp/approval-fixture", clean: conversation)
            engine.sessions[id]?.providerID = conversation
            if scenario == "hook-ask-safe" || scenario == "hook-guarded-call" || scenario == "hook-guarded-until-idle" {
                engine.sessions[id]?.channel = .hook
                engine.agyEvents[id] = .init(
                    conversationId: conversation,
                    isIdle: false,
                    modelName: nil,
                    modelRecordedAt: nil
                )
                if scenario == "hook-guarded-call" {
                    engine.agyHookGuards[conversation] = .init(guardedCallIDs: ["call-risky"], guardedUntilIdle: false)
                } else if scenario == "hook-guarded-until-idle" {
                    engine.agyHookGuards[conversation] = .init(guardedCallIDs: [], guardedUntilIdle: true)
                }
            }
            var frame = raw
            var transcriptCommand = "git status --short"
            switch scenario {
            case "sandbox-bypass":
                frame = Self.agySandboxBypassScreen
                transcriptCommand = fullBypassCmd
            case "hidden-safe":
                frame = Self.agyHiddenLinesScreen
                transcriptCommand = elevenSafe
            case "hidden-dangerous":
                frame = Self.agyHiddenLinesScreen
                transcriptCommand = elevenDangerous
            case "cursor-2":
                frame = raw.replacingOccurrences(of: "> 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "> 2.")
            case "cursor-3":
                frame = raw.replacingOccurrences(of: "> 1.", with: "  1.").replacingOccurrences(of: "  3.", with: "> 3.")
            case "quoted":
                frame = "```text\n" + raw
            case "deletion-os":
                frame = raw.replacingOccurrences(of: "git status --short", with: "rm /System/Library/fixture")
                    .replacingOccurrences(of: "'git status'", with: "'rm'")
                transcriptCommand = "rm /System/Library/fixture"
            case "deletion-unresolved":
                frame = raw.replacingOccurrences(of: "git status --short", with: #"rm "$TARGET""#)
                    .replacingOccurrences(of: "'git status'", with: "'rm'")
                transcriptCommand = #"rm "$TARGET""#
            case "system":
                frame = raw.replacingOccurrences(of: "git status --short", with: "sudo shutdown -h now")
                    .replacingOccurrences(of: "'git status'", with: "'sudo'")
                transcriptCommand = "sudo shutdown -h now"
            default: break
            }
            let expectedCommand = transcriptCommand
            let isUnbound = scenario == "unbound"
            engine.agyPendingApproval = { _, _ in
                isUnbound ? nil : AgyTranscript.PendingApproval(step: 1, callIndex: 0, toolName: "run_command", command: expectedCommand)
            }
            engine.agyProcessConversation = { _, _ in scenario == "different-process" ? nil : conversation }
            if scenario == "paused" { try engine.setPaused(true) }
            if scenario == "disabled" { try engine.setAutomatic(id, enabled: false) }
            let sourceChannel: ApprovalChannel = host.channel
            engine.receiveScreen(sessionID: id, raw: frame, generation: "agy-fixture", source: sourceChannel)
            let shouldApprove = ["valid", "sandbox-bypass", "hidden-safe", "hook-ask-safe"].contains(scenario)
            if shouldApprove {
                try await waitForRecovery({ probe.inputs.count == 1 }, "A verified agy request (\(scenario)) must receive its one-time answer")
                engine.receiveScreen(sessionID: id, raw: "partial repaint", generation: "agy-fixture", source: sourceChannel)
                engine.receiveScreen(sessionID: id, raw: frame, generation: "refreshed-host", source: sourceChannel)
            } else if ["hidden-dangerous", "deletion-os", "deletion-unresolved", "system"].contains(scenario) {
                try await waitForRecovery({ engine.sessions[id]?.systemCommandRisk != nil }, "Risky agy request (\(scenario)) must surface risk notice")
                try expect(engine.sessions[id]?.pendingInTerminal == true, scenario)
            } else if scenario == "orca-manual" || scenario == "tmux-manual" {
                try await waitForRecovery({ engine.sessions[id]?.phase == .approval && engine.sessions[id]?.pendingInTerminal == true }, "Unsupported atomic-permit host (\(scenario)) must stay manual")
            }
            engine.receiveScreen(sessionID: id, raw: frame, generation: "agy-fixture", source: sourceChannel)
            try await Task.sleep(for: .milliseconds(140))
            try expectEqual(probe.inputs.count, shouldApprove ? 1 : 0, scenario)
        }
    }

    private func checkAgyHostLeaseRequirements(raw: String) async throws {
        // OrcaAdapter and TmuxRelay fail closed for agy even if invoked directly, and guarded/unguarded dispatchApproval
        // rejects missing agy lease without leaving any temporary permit file behind.
        try expectEqual(try OrcaAdapter.approve(target: ScreenTarget(tty: "/dev/fixture", handle: "orca-1"), expectedScreen: raw, agent: .agy), .screenChanged)
        try expectEqual(try TmuxRelay().adapter.approve(ScreenTarget(tty: "/dev/fixture", handle: "tmux-1"), raw, .agy), .screenChanged)
        var leaseCheckAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .sent }, reveal: { _ in nil })
        var missingLeaseRejected = false
        do {
            _ = try await leaseCheckAdapter.dispatchApproval(.iterm, target: ScreenTarget(tty: "/dev/fixture"), screen: raw, agent: .agy)
        } catch is AutomationIPC.InputNotStarted {
            missingLeaseRejected = true
        }
        try expect(missingLeaseRejected, "dispatchApproval must reject agy when agyApprovalLease is missing")
        let tmpDir = FileManager.default.temporaryDirectory
        let permitsBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path))?.filter { $0.hasPrefix("aa-approval-") } ?? [])
        leaseCheckAdapter.guardedApproval = { _, _, _, _ in .sent }
        var guardedMissingLeaseRejected = false
        do {
            _ = try await leaseCheckAdapter.dispatchApproval(.iterm, target: ScreenTarget(tty: "/dev/fixture"), screen: raw, agent: .agy)
        } catch is AutomationIPC.InputNotStarted {
            guardedMissingLeaseRejected = true
        }
        let permitsAfter = Set((try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path))?.filter { $0.hasPrefix("aa-approval-") } ?? [])
        try expect(guardedMissingLeaseRejected, "guardedApproval must reject agy without lease")
        try expectEqual(permitsAfter.subtracting(permitsBefore), [], "Rejected guardedApproval must not leave temporary permit files")
    }

    private func checkAgyReceiptPersistence(raw: String) async throws {
        // Multi-request A -> B -> A must never replay A, and a restarted engine sharing the same store must not replay A either.
        let sharedProbe = ApprovalRecoveryProbe()
        let (engineA, sessionsA, sharedDir) = try recoveryEngine(sharedProbe, agents: [.agy])
        defer { try? FileManager.default.removeItem(at: sharedDir) }
        let sessionID = sessionsA[0].id
        let conv = UUID().uuidString.lowercased()
        configureAgy(engineA, clean: conv)
        engineA.sessions[sessionID]?.providerID = conv
        engineA.agyProcessConversation = { _, _ in conv }
        let frameA = raw
        let frameB = raw.replacingOccurrences(of: "git status --short", with: "echo second").replacingOccurrences(of: "'git status'", with: "'echo'")
        engineA.agyPendingApproval = { _, parsed in
            if parsed.visibleCommandText == "git status --short" {
                return AgyTranscript.PendingApproval(step: 7, callIndex: 0, toolName: "run_command", command: "git status --short")
            }
            return AgyTranscript.PendingApproval(step: 7, callIndex: 1, toolName: "run_command", command: "echo second")
        }
        engineA.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-1", source: .itermScreen)
        try await waitForRecovery({ sharedProbe.inputs.count == 1 }, "Request A should be approved once")
        engineA.receiveScreen(sessionID: sessionID, raw: frameB, generation: "gen-1", source: .itermScreen)
        try await waitForRecovery({ sharedProbe.inputs.count == 2 }, "Request B should be approved once")
        engineA.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-2", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(160))
        try expectEqual(sharedProbe.inputs.count, 2, "Re-observing A after B must never replay A")
        engineA.stop()

        // Persisted receipt survives engine restart on the same store directory.
        let restartedProbe = ApprovalRecoveryProbe()
        let restartedRecords = ProcessDiscovery.parse("\(sessionsA[0].pid) 1 \(sessionsA[0].tty.dropFirst(5)) \(sessionsA[0].pid) \(sessionsA[0].pid) \(sessionsA[0].started) /usr/local/bin/agy")
        let restartedAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try restartedProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let restartedEngine = try ApprovalEngine(paths: AppPaths(directory: sharedDir), processReader: { restartedRecords }, screenAdapters: [.iterm: restartedAdapter])
        defer { restartedEngine.stop() }
        restartedEngine.updateDiscovery(sessionsA, records: restartedRecords)
        try restartedEngine.setAutomatic(sessionID, enabled: true)
        configureAgy(restartedEngine, clean: conv)
        restartedEngine.sessions[sessionID]?.providerID = conv
        restartedEngine.agyProcessConversation = { _, _ in conv }
        restartedEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 7, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        restartedEngine.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-restart", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(180))
        try expectEqual(restartedProbe.inputs.count, 0, "Restarted engine must not replay persisted agy receipt")

        // P1-9: Corrupted receipt store forces fail-closed manual review even for a brand-new step.
        let corruptDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-corrupt-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        let corruptPaths = AppPaths(directory: corruptDir)
        try corruptPaths.prepare()
        try AuditStore(path: corruptPaths.database).set("agyUnconfirmedReceipts", "{broken-json")
        let corruptProbe = ApprovalRecoveryProbe()
        let corruptAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try corruptProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let corruptEngine = try ApprovalEngine(paths: corruptPaths, processReader: { restartedRecords }, screenAdapters: [.iterm: corruptAdapter])
        defer { corruptEngine.stop() }
        corruptEngine.updateDiscovery(sessionsA, records: restartedRecords)
        try corruptEngine.setAutomatic(sessionID, enabled: true)
        configureAgy(corruptEngine, clean: conv)
        corruptEngine.sessions[sessionID]?.providerID = conv
        corruptEngine.agyProcessConversation = { _, _ in conv }
        corruptEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 99, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        corruptEngine.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-corrupt", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(160))
        try expectEqual(corruptProbe.inputs.count, 0, "Corrupted agy receipt store must fail closed")

        // P1-9 + P2: Unconfirmed receipt is never evicted by >500 completed receipts, never graduated by
        // other-conversation idle / SessionStart / transient non-panel repaints, AND restored unconfirmed
        // receipts at the 200 cap DO graduate when their conversation's transcript proves completion.
        let unconfirmedDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-unconfirmed-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: unconfirmedDir) }
        let unconfirmedPaths = AppPaths(directory: unconfirmedDir)
        try unconfirmedPaths.prepare()
        let unconfirmedID = "agy:\(conv):55:0"
        let fillerConv = UUID().uuidString.lowercased()
        let restoredUnconfirmed = [unconfirmedID] + (0..<200).map { "agy:\(fillerConv):\($0):0" }
        let completedList = (0..<600).map { "agy:other:\($0):0" }
        let completedJSON = String(decoding: try JSONEncoder().encode(completedList), as: UTF8.self)
        let unconfirmedJSON = String(decoding: try JSONEncoder().encode(restoredUnconfirmed), as: UTF8.self)
        let guardsJSON = "{}"
        let unconfirmedStoreID = UUID().uuidString
        let unconfirmedNonce = UUID().uuidString
        try AuditStore(path: unconfirmedPaths.database).setValues([
            "agyStoreID": unconfirmedStoreID,
            "agyWriteNonce": unconfirmedNonce,
            "agyUnconfirmedReceipts": unconfirmedJSON,
            "agyApprovalReceipts": completedJSON,
            "agyHookGuards": guardsJSON,
            "agyHookGuardsInitialized": "true"
        ])
        let unconfirmedSeal = ApprovalEngine.agyCleanSealDigest(
            storeID: unconfirmedStoreID,
            writeNonce: unconfirmedNonce,
            completed: completedJSON,
            unconfirmed: unconfirmedJSON,
            guards: guardsJSON
        )
        try Data(unconfirmedSeal.utf8).write(to: unconfirmedDir.appendingPathComponent("agy-hook-guard-clean"))
        let unconfirmedProbe = ApprovalRecoveryProbe()
        let unconfirmedAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try unconfirmedProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let unconfirmedEngine = try ApprovalEngine(paths: unconfirmedPaths, processReader: { restartedRecords }, screenAdapters: [.iterm: unconfirmedAdapter])
        defer { unconfirmedEngine.stop() }
        unconfirmedEngine.updateDiscovery(sessionsA, records: restartedRecords)
        try unconfirmedEngine.setAutomatic(sessionID, enabled: true)
        configureAgy(unconfirmedEngine, clean: conv)
        unconfirmedEngine.sessions[sessionID]?.providerID = conv
        unconfirmedEngine.agyProcessConversation = { _, _ in conv }
        unconfirmedEngine.agyCompletedStepBound = { targetConv in
            // Only fillerConv has finished in transcript; conv step 55 is still pending.
            targetConv == fillerConv ? 200 : nil
        }
        // Other conversation's Stop(fullyIdle: true) and same conversation's SessionStart MUST NOT graduate conv:55:0.
        let hookAgent = restartedRecords[0]
        let otherHookAgent = ProcessDiscovery.parse("82099 1 ttys999 82099 82099 Mon Sep 21 09:00:00 2026 /usr/local/bin/agy")[0]
        _ = unconfirmedEngine.handleAgyHook(try decodeHook("Stop", conversation: UUID().uuidString.lowercased(), extra: ["fullyIdle": true]), from: otherHookAgent)
        _ = unconfirmedEngine.handleAgyHook(try decodeHook("SessionStart", conversation: conv), from: hookAgent)
        unconfirmedEngine.receiveScreen(sessionID: sessionID, raw: "partial repaint", generation: "gen-unconfirmed", source: .itermScreen)
        unconfirmedEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 55, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        unconfirmedEngine.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-unconfirmed", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(160))
        try expectEqual(unconfirmedProbe.inputs.count, 0, "Unconfirmed receipt must never be evicted or prematurely graduated")
        // Now step 56 arrives on conv: reconciliation reclaims finished fillerConv receipts from the 200 cap AND step 56 approves once!
        unconfirmedEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 56, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        unconfirmedEngine.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-unconfirmed", source: .itermScreen)
        try await waitForRecovery({ unconfirmedProbe.inputs.count == 1 }, "Reclaimed restored unconfirmed receipts must unblock new step")
        // Replaying step 55 after it graduated into agyApprovalReceipts must STILL be blocked!
        unconfirmedEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 55, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        unconfirmedEngine.receiveScreen(sessionID: sessionID, raw: frameA, generation: "gen-unconfirmed", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(unconfirmedProbe.inputs.count, 1, "Graduated step 55 receipt must still prevent replay")
    }

    private struct AgyGuardFixture {
        let records: [ProcessRecord]
        let sessions: [AgentSession]
        let sessionID: String
        let agent: ProcessRecord
        let conv1: String
        let conv2: String
        let safePwdHook: AgyHookRequest
        let frame: String
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .screenChanged }, reveal: { _ in nil })
        let keyboard = NativeTypingActivity()
        let idleComposerScreen = "────────────────────────────────────────\n>\n────────────────────────────────────────\ngemini-3.1-pro | 10% context\n"
        let otherSessionRecords = ProcessDiscovery.parse("82097 1 ttys892 82097 82097 Mon Sep 21 09:04:00 2026 /usr/local/bin/agy")
    }

    private func checkAgyHookGuardPersistence(frameA: String) async throws -> AgyGuardFixture {
        // P1-4: Real handleAgyHook per-conversation guard survives SessionStart, conversation switch, AND engine restart;
        // clears only on matching PostToolUse / Stop(fullyIdle: true) for that conversation.
        let guardProbe = ApprovalRecoveryProbe()
        let (guardEngine, guardSessions, guardDir) = try recoveryEngine(guardProbe, agents: [.agy])
        defer { try? FileManager.default.removeItem(at: guardDir) }
        configureAgy(guardEngine)
        let guardID = guardSessions[0].id
        let guardRecords = ProcessDiscovery.parse("\(guardSessions[0].pid) 1 \(guardSessions[0].tty.dropFirst(5)) \(guardSessions[0].pid) \(guardSessions[0].pid) \(guardSessions[0].started) /usr/local/bin/agy")
        let guardAgent = guardRecords[0]
        let conv1 = UUID().uuidString.lowercased(), conv2 = UUID().uuidString.lowercased()
        // Trigger a real guarded PreToolUse on conv1 (dangerous run_command).
        _ = guardEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: conv1, extra: [
            "toolCall": ["id": "call-risky-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: guardAgent)
        // SessionStart on conv1 and Stop(fullyIdle: true) on conv2 MUST NOT clear conv1's guard.
        _ = guardEngine.handleAgyHook(try decodeHook("SessionStart", conversation: conv1), from: guardAgent)
        _ = guardEngine.handleAgyHook(try decodeHook("Stop", conversation: conv2, extra: ["fullyIdle": true]), from: guardAgent)
        _ = guardEngine.handleAgyHook(try decodeHook("PreInvocation", conversation: conv1), from: guardAgent)
        guardEngine.agyProcessConversation = { _, _ in conv1 }
        guardEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 3, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        guardEngine.receiveScreen(sessionID: guardID, raw: frameA, generation: "gen-guard", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(guardProbe.inputs.count, 0, "Real hook guard must survive SessionStart and other-conversation idle")
        guardEngine.stop()
        // Restart engine on the SAME store directory: persisted guard must STILL block conv1!
        let guardRestartProbe = ApprovalRecoveryProbe()
        let guardRestartAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try guardRestartProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let guardRestartEngine = try ApprovalEngine(paths: AppPaths(directory: guardDir), processReader: { guardRecords }, screenAdapters: [.iterm: guardRestartAdapter])
        defer { guardRestartEngine.stop() }
        guardRestartEngine.updateDiscovery(guardSessions, records: guardRecords)
        try guardRestartEngine.setAutomatic(guardID, enabled: true)
        configureAgy(guardRestartEngine, clean: conv1)
        guardRestartEngine.sessions[guardID]?.channel = .hook
        guardRestartEngine.sessions[guardID]?.providerID = conv1
        guardRestartEngine.agyProcessConversation = { _, _ in conv1 }
        guardRestartEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 3, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        guardRestartEngine.receiveScreen(sessionID: guardID, raw: frameA, generation: "gen-guard-restart", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(guardRestartProbe.inputs.count, 0, "Persisted hook guard must survive engine restart")
        // Matching PostToolUse clears call-risky-1 and allows the safe dialog to proceed once.
        _ = guardRestartEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: conv1, extra: ["toolCall": ["id": "call-risky-1", "name": "run_command"]]), from: guardAgent)
        guardRestartEngine.receiveScreen(sessionID: guardID, raw: frameA, generation: "gen-guard-cleared", source: .itermScreen)
        try await waitForRecovery({ guardRestartProbe.inputs.count == 1 }, "Cleared hook guard must allow subsequent safe approval")
        // Simulate a REAL SQLite write failure (EXCLUSIVE lock) during a guarded PreToolUse:
        // two-phase unlink-seal MUST remove the clean seal before failing, globally hold hooks & screen,
        // and force fail-closed after restart even once the DB is unlocked again.
        let cleanSealURL = guardDir.appendingPathComponent("agy-hook-guard-clean")
        try expect(FileManager.default.fileExists(atPath: cleanSealURL.path), "Clean seal must exist after successful hook persistence")
        let cleanSealBeforeBusy = try String(contentsOf: cleanSealURL, encoding: .utf8)
        let safePwdHook = try decodeHook("PreToolUse", conversation: conv1, extra: [
            "toolCall": ["id": "call-safe-pwd", "name": "run_command", "args": ["CommandLine": "/bin/pwd"]]
        ])
        try expectEqual(guardRestartEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "auto_approve")
        var lockDB: OpaquePointer?
        defer {
            if let db = lockDB {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(db)
            }
        }
        try expectEqual(sqlite3_open(AppPaths(directory: guardDir).database, &lockDB), SQLITE_OK)
        try expectEqual(sqlite3_exec(lockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = guardRestartEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: conv1, extra: [
            "toolCall": ["id": "call-risky-fail", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: guardAgent)
        try expectEqual(try String(contentsOf: cleanSealURL, encoding: .utf8), cleanSealBeforeBusy, "SQLite contention must never unlink clean seal outside BEGIN IMMEDIATE")
        try expectEqual(guardRestartEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Global persistence hold must also pause agy hook auto_approve")
        _ = sqlite3_exec(lockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(lockDB)
        lockDB = nil
        guardRestartEngine.stop()
        // Restart on the unlocked DB: missing clean seal MUST force fail-closed for both screen and hooks.
        let failedSaveProbe = ApprovalRecoveryProbe()
        let failedSaveAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try failedSaveProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let failedSaveEngine = try ApprovalEngine(paths: AppPaths(directory: guardDir), processReader: { guardRecords }, screenAdapters: [.iterm: failedSaveAdapter])
        defer { failedSaveEngine.stop() }
        failedSaveEngine.updateDiscovery(guardSessions, records: guardRecords)
        try failedSaveEngine.setAutomatic(guardID, enabled: true)
        configureAgy(failedSaveEngine, clean: conv1)
        failedSaveEngine.sessions[guardID]?.channel = .hook
        failedSaveEngine.sessions[guardID]?.providerID = conv1
        failedSaveEngine.agyProcessConversation = { _, _ in conv1 }
        failedSaveEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 4, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        try expectEqual(failedSaveEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Missing clean seal on restart must hold hook auto_approve")
        failedSaveEngine.receiveScreen(sessionID: guardID, raw: frameA, generation: "gen-missing-seal", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(failedSaveProbe.inputs.count, 0, "Missing clean seal on restart must fail closed for screen approval")

        return AgyGuardFixture(records: guardRecords, sessions: guardSessions, sessionID: guardID, agent: guardAgent,
            conv1: conv1, conv2: conv2, safePwdHook: safePwdHook, frame: frameA)
    }

    private func checkAgyHostDisconnect(frameA: String) async throws {
        // New P1: Disconnecting or failing screen host read cancels and clears hook-mode agy session; reconnect requires fresh observation.
        final class FailReadSwitch: @unchecked Sendable {
            private let lock = NSLock()
            private var shouldFail = false
            func set(_ value: Bool) { lock.withLock { shouldFail = value } }
            func get() -> Bool { lock.withLock { shouldFail } }
        }
        let failRead = FailReadSwitch()
        let discProbe = ApprovalRecoveryProbe()
        let discDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-disc-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: discDir) }
        let discRecords = ProcessDiscovery.parse("82055 1 ttys895 82055 82055 Mon Sep 21 09:00:05 2026 /usr/local/bin/agy")
        var discSession = AgentSession(id: discRecords[0].key, agent: .agy, pid: discRecords[0].pid, started: discRecords[0].started, tty: "/dev/" + discRecords[0].tty, cwd: "/tmp/approval-fixture", terminal: .iterm)
        discSession.channel = .hook
        let discAdapter = ScreenHostAdapter(screens: { _ in
            if failRead.get() { throw TerminalAdapterError.automationDenied("iTerm2") }
            return TerminalSnapshot()
        }, approve: { target, expected, _ in try discProbe.approve(target, expected) }, reveal: { _ in nil })
        let discEngine = try ApprovalEngine(paths: AppPaths(directory: discDir), processReader: { discRecords }, screenAdapters: [.iterm: discAdapter])
        defer { discEngine.stop() }
        discEngine.updateDiscovery([discSession], records: discRecords)
        let discID = discSession.id
        let discConv = UUID().uuidString.lowercased()
        discEngine.sessions[discID]?.channel = .hook
        discEngine.sessions[discID]?.providerID = discConv
        discEngine.agyEvents[discID] = .init(conversationId: discConv, isIdle: false, modelName: nil, modelRecordedAt: nil)
        try discEngine.setAutomatic(discID, enabled: true)
        configureAgy(discEngine, clean: discConv)
        discEngine.agyProcessConversation = { _, _ in discConv }
        discEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 11, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        // Host-level permission failure while enabled=true must invalidate hook-mode agy and block sends.
        failRead.set(true)
        await discEngine.refreshScreenHost(.iterm)
        discEngine.receiveScreen(sessionID: discID, raw: frameA, generation: "gen-denied", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(discProbe.inputs.count, 0, "Hook-mode agy must not schedule when host read hit permission error")
        // Explicit disconnect + reconnect without fresh observation must also stay blocked.
        failRead.set(false)
        discEngine.screenConnections[.iterm]?.permissionBlocked = false
        discEngine.disconnectScreenHost(.iterm)
        discEngine.receiveScreen(sessionID: discID, raw: frameA, generation: "gen-disc", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(discProbe.inputs.count, 0, "Hook-mode agy must not schedule while screen host is disconnected")
        discEngine.screenConnections[.iterm]?.enabled = true
        discEngine.scheduleScreenApproval(discID)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(discProbe.inputs.count, 0, "Reconnect without fresh observation must not send")
        discEngine.receiveScreen(sessionID: discID, raw: frameA, generation: "gen-reconnected", source: .itermScreen)
        try await waitForRecovery({ discProbe.inputs.count == 1 }, "Fresh screen after reconnect must approve once")
    }

    private func checkAgyRiskNotice(raw: String) async throws {
        // P2-5 + P2 reviewDetail: Risk notice survives discovery & transient repaint (1 audit),
        // and reviewDetail on a safe timed-out request is NOT overwritten by subsequent frames.
        let riskProbe = ApprovalRecoveryProbe()
        let (riskEngine, riskSessions, riskDir) = try recoveryEngine(riskProbe, agents: [.agy])
        defer { riskEngine.stop(); try? FileManager.default.removeItem(at: riskDir) }
        configureAgy(riskEngine)
        let riskID = riskSessions[0].id
        let riskConv = UUID().uuidString.lowercased()
        let riskRecords = ProcessDiscovery.parse("\(riskSessions[0].pid) 1 \(riskSessions[0].tty.dropFirst(5)) \(riskSessions[0].pid) \(riskSessions[0].pid) \(riskSessions[0].started) /usr/local/bin/agy")
        riskEngine.sessions[riskID]?.channel = .hook
        riskEngine.sessions[riskID]?.providerID = riskConv
        riskEngine.agyEvents[riskID] = .init(conversationId: riskConv, isIdle: false, modelName: nil, modelRecordedAt: nil)
        riskEngine.agyProcessConversation = { _, _ in riskConv }
        let riskFrame = raw.replacingOccurrences(of: "git status --short", with: "sudo shutdown -h now")
            .replacingOccurrences(of: "'git status'", with: "'sudo'")
        riskEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 12, callIndex: 0, toolName: "run_command", command: "sudo shutdown -h now")
        }
        riskEngine.receiveScreen(sessionID: riskID, raw: riskFrame, generation: "gen-risk", source: .itermScreen)
        try await waitForRecovery({ riskEngine.sessions[riskID]?.systemCommandRisk != nil && riskEngine.sessions[riskID]?.phase == .approval }, "Risky agy must show approval phase and risk detail")
        let initialGuardAudits = riskEngine.snapshot.events.filter { $0.guardDecision != nil }.count
        try expectEqual(initialGuardAudits, 1)
        riskEngine.updateDiscovery(riskSessions, records: riskRecords, agyIDs: [riskID: riskConv])
        try expectEqual(riskEngine.sessions[riskID]?.phase, .approval, "Discovery must preserve live risk approval phase")
        try expect(riskEngine.sessions[riskID]?.systemCommandRisk != nil, "Discovery must preserve live risk detail")
        riskEngine.receiveScreen(sessionID: riskID, raw: "redrawing...", generation: "gen-risk", source: .itermScreen)
        try expectNil(riskEngine.sessions[riskID]?.systemCommandRisk)
        riskEngine.receiveScreen(sessionID: riskID, raw: riskFrame, generation: "gen-risk", source: .itermScreen)
        try await waitForRecovery({ riskEngine.sessions[riskID]?.systemCommandRisk != nil && riskEngine.sessions[riskID]?.phase == .approval }, "Returning to same risky panel must restore risk notice")
        try expectEqual(riskEngine.snapshot.events.filter { $0.guardDecision != nil }.count, 1, "Guard audit must remain deduplicated to 1 record")
        try expectEqual(riskProbe.inputs.count, 0)
    }

    private func checkAgySuccessiveSteps(frameA: String) async throws {
        // New P2-A + reviewDetail preservation: Identical screen across two distinct steps approves each once,
        // and an explicit reviewDetail on an attempted request survives subsequent repaints.
        final class StepCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 20
            func get() -> Int { lock.withLock { value } }
            func set(_ next: Int) { lock.withLock { value = next } }
        }
        let stepCounter = StepCounter()
        let stepProbe = ApprovalRecoveryProbe()
        let (stepEngine, stepSessions, stepDir) = try recoveryEngine(stepProbe, agents: [.agy])
        defer { stepEngine.stop(); try? FileManager.default.removeItem(at: stepDir) }
        let stepID = stepSessions[0].id
        let stepConv = UUID().uuidString.lowercased()
        configureAgy(stepEngine, clean: stepConv)
        stepEngine.sessions[stepID]?.providerID = stepConv
        stepEngine.agyProcessConversation = { _, _ in stepConv }
        stepEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: stepCounter.get(), callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        stepEngine.receiveScreen(sessionID: stepID, raw: frameA, generation: "gen-same", source: .itermScreen)
        try await waitForRecovery({ stepProbe.inputs.count == 1 }, "Step 20 should approve once")
        let reviewMessage = "승인 입력을 전달했지만 같은 요청이 계속 표시됩니다. 터미널에서 입력 상태를 확인해주세요."
        stepEngine.screens[stepID]?.reviewDetail = reviewMessage
        stepEngine.sessions[stepID]?.pendingInTerminal = true
        stepEngine.sessions[stepID]?.activityDetail = reviewMessage
        stepEngine.receiveScreen(sessionID: stepID, raw: frameA, generation: "gen-same", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(stepProbe.inputs.count, 1, "Repaint of step 20 must not double-approve")
        try expectEqual(stepEngine.sessions[stepID]?.activityDetail, reviewMessage, "Repaint must preserve reviewDetail")
        try expectEqual(stepEngine.sessions[stepID]?.pendingInTerminal, true, "Repaint must preserve pendingInTerminal")
        stepCounter.set(21)
        stepEngine.receiveScreen(sessionID: stepID, raw: frameA, generation: "gen-same", source: .itermScreen)
        try await waitForRecovery({ stepProbe.inputs.count == 2 }, "Step 21 on identical screen and generation must approve once")
        stepEngine.receiveScreen(sessionID: stepID, raw: frameA, generation: "gen-same", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(stepProbe.inputs.count, 2, "Repaint of step 21 must not double-approve")
    }

    private func checkAgySlowLookup(frameA: String) async throws {
        // New P2-B: Slow corroboration coalesces repeated identical frames instead of cancelling and restarting.
        final class SlowLookupCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() -> Int { lock.withLock { count += 1; return count } }
            func value() -> Int { lock.withLock { count } }
        }
        let slowCounter = SlowLookupCounter()
        let slowProbe = ApprovalRecoveryProbe()
        let (slowEngine, slowSessions, slowDir) = try recoveryEngine(slowProbe, agents: [.agy])
        defer { slowEngine.stop(); try? FileManager.default.removeItem(at: slowDir) }
        let slowID = slowSessions[0].id
        let slowConv = UUID().uuidString.lowercased()
        configureAgy(slowEngine, clean: slowConv)
        slowEngine.sessions[slowID]?.providerID = slowConv
        slowEngine.agyProcessConversation = { _, _ in slowConv }
        slowEngine.agyPendingApproval = { _, _ in
            _ = slowCounter.increment()
            Thread.sleep(forTimeInterval: 0.22)
            return AgyTranscript.PendingApproval(step: 30, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        for _ in 0..<5 {
            slowEngine.receiveScreen(sessionID: slowID, raw: frameA, generation: "gen-slow", source: .itermScreen)
            try await Task.sleep(for: .milliseconds(20))
        }
        // During the 100ms burst of 5 identical frames, the 220ms initial corroboration must have been coalesced to 1 call.
        try expectEqual(slowCounter.value(), 1, "Repeated identical frames during slow corroboration must coalesce into 1 lookup")
        try await waitForRecovery({ slowProbe.inputs.count == 1 }, "Coalesced slow corroboration must complete and approve once")
        try expectEqual(slowCounter.value(), 3, "Expected 1 coalesced corroboration + 1 scheduler revalidation + 1 final write-boundary lease check")
    }

    private func checkAgyRetryAfterGenerationChange(frameA: String) async throws {
        // P2-1: proven non-delivery (.screenChanged) after a generation change must release the in-flight reservation and retry.
        let retryProbe = ApprovalRecoveryProbe()
        retryProbe.blockedTTY = "/dev/ttys891"
        retryProbe.rejectFirst = true
        let (retryEngine, retrySessions, retryDir) = try recoveryEngine(retryProbe, agents: [.agy])
        defer { retryEngine.stop(); try? FileManager.default.removeItem(at: retryDir) }
        let retryID = retrySessions[0].id
        let retryConv = UUID().uuidString.lowercased()
        configureAgy(retryEngine, clean: retryConv)
        retryEngine.sessions[retryID]?.providerID = retryConv
        retryEngine.agyProcessConversation = { _, _ in retryConv }
        retryEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 9, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        retryEngine.receiveScreen(sessionID: retryID, raw: frameA, generation: "gen-old", source: .itermScreen)
        try await waitForRecovery({ retryProbe.inputs.count == 1 }, "First attempt should enter host approval")
        retryEngine.receiveScreen(sessionID: retryID, raw: frameA, generation: "gen-new", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(80))
        retryProbe.release()
        try await waitForRecovery({ retryProbe.inputs.count == 2 }, "Proven non-delivery on older generation must release reservation for newer generation retry")
    }

    private func checkAgyLeaseRevocation() throws {
        // P1-5: AgyApprovalLease revalidation at final write boundary aborts if live transcript/conversation/permit changed.
        final class LeaseFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var valid = true
            func get() -> Bool { lock.withLock { valid } }
            func invalidate() { lock.withLock { valid = false } }
        }
        let flag = LeaseFlag()
        let permit = try TerminalApprovalPermit()
        let lease = AgyApprovalLease(expiresAt: Date().addingTimeInterval(10)) { flag.get() }
        try expect(lease.attach(permit))
        try expect(lease.isValid())
        try expect(FileManager.default.fileExists(atPath: permit.path))
        flag.invalidate()
        try expectFalse(lease.isValid(), "Lease must fail closed when live ownership/transcript revalidation fails")
        lease.revoke()
        try expectFalse(FileManager.default.fileExists(atPath: permit.path), "Revoking lease must unlink attached permit")
    }

    private func checkAgyOrphanedSeal(_ fixture: AgyGuardFixture) async throws {
        // R7 P1-2: Orphaned clean seal with deleted/reset DB MUST fail closed and MUST NOT be overwritten.
        let orphanDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-orphan-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: orphanDir) }
        let orphanInitEngine = try ApprovalEngine(paths: AppPaths(directory: orphanDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        orphanInitEngine.stop()
        let orphanSealURL = orphanDir.appendingPathComponent("agy-hook-guard-clean")
        let originalSeal = try String(contentsOf: orphanSealURL, encoding: .utf8)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: AppPaths(directory: orphanDir).database + suffix)
        }
        let orphanProbe = ApprovalRecoveryProbe()
        let orphanAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try orphanProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let orphanEngine = try ApprovalEngine(paths: AppPaths(directory: orphanDir), processReader: { fixture.records }, screenAdapters: [.iterm: orphanAdapter])
        defer { orphanEngine.stop() }
        orphanEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try orphanEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(orphanEngine)
        orphanEngine.sessions[fixture.sessionID]?.channel = .hook
        orphanEngine.sessions[fixture.sessionID]?.providerID = fixture.conv1
        orphanEngine.agyProcessConversation = { _, _ in fixture.conv1 }
        orphanEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 5, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        try expectEqual(orphanEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Orphaned seal with reset DB must hold hook auto_approve")
        let orphanRiskyDecision = orphanEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-orphan-risky", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(orphanRiskyDecision, "deny", "Corrupted store must deny risky PreToolUse instead of opening unguarded prompt")
        orphanEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-orphan", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(orphanProbe.inputs.count, 0, "Orphaned seal with reset DB must fail closed for screen approval")
        try expectEqual(try String(contentsOf: orphanSealURL, encoding: .utf8), originalSeal, "Orphaned clean seal must not be overwritten")
    }

    private func checkAgyReadOnlySeal(_ fixture: AgyGuardFixture) async throws {
        // R7 residual P1-1: Unremovable clean seal (0o555 dir) must deny risky ask-hook, write seal_unremovable to DB,
        // and fail closed after directory permissions are restored and engine restarts.
        let roDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-ro-" + UUID().uuidString)
        defer {
            _ = chmod(roDir.path, 0o755)
            try? FileManager.default.removeItem(at: roDir)
        }
        let roEngine = try ApprovalEngine(paths: AppPaths(directory: roDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        roEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try roEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(roEngine)
        roEngine.sessions[fixture.sessionID]?.channel = .hook
        roEngine.sessions[fixture.sessionID]?.providerID = fixture.conv1
        try expectEqual(chmod(roDir.path, 0o555), 0)
        let roRiskyDecision = roEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-ro-risky", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(roRiskyDecision, "deny", "Unpersistable risky PreToolUse must upgrade ask to deny")
        try expectEqual(chmod(roDir.path, 0o755), 0)
        roEngine.stop()
        let roRestartStore = try AuditStore(path: AppPaths(directory: roDir).database)
        try expectEqual(try roRestartStore.strictValue("agyHookGuardsInitialized"), "seal_unremovable")
        let roRestartProbe = ApprovalRecoveryProbe()
        let roRestartAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try roRestartProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let roRestartEngine = try ApprovalEngine(paths: AppPaths(directory: roDir), processReader: { fixture.records }, screenAdapters: [.iterm: roRestartAdapter])
        defer { roRestartEngine.stop() }
        roRestartEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try roRestartEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(roRestartEngine)
        roRestartEngine.sessions[fixture.sessionID]?.channel = .hook
        roRestartEngine.sessions[fixture.sessionID]?.providerID = fixture.conv1
        roRestartEngine.agyProcessConversation = { _, _ in fixture.conv1 }
        roRestartEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 6, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        try expectEqual(roRestartEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask")
        roRestartEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-ro-restart", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(roRestartProbe.inputs.count, 0, "seal_unremovable marker must fail closed across restart")
    }

    private func checkAgyStalePersistenceRetry(_ fixture: AgyGuardFixture) async throws {
        // R7 P1-1: Detached persistence retry MUST NOT issue a clean seal for a stale revision or after stop().
        final class RetryGate: @unchecked Sendable {
            private let lock = NSLock()
            private var call = 0
            let firstRelease = DispatchSemaphore(value: 0)
            let secondRelease = DispatchSemaphore(value: 0)
            func enteredCount() -> Int { lock.withLock { call } }
            func enter() {
                let current = lock.withLock { call += 1; return call }
                if current == 1 {
                    _ = firstRelease.wait(timeout: .now() + 5)
                } else if current == 2 {
                    _ = secondRelease.wait(timeout: .now() + 5)
                }
            }
        }
        let raceDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-retry-race-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: raceDir) }
        let raceGate = RetryGate()
        let raceEngine = try ApprovalEngine(paths: AppPaths(directory: raceDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        raceEngine.agyPersistenceRetryDelay = 0.03
        raceEngine.agyBeforeDetachedPersistenceWrite = { raceGate.enter() }
        raceEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try raceEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(raceEngine)
        raceEngine.sessions[fixture.sessionID]?.channel = .hook
        raceEngine.sessions[fixture.sessionID]?.providerID = fixture.conv1
        var raceLockDB: OpaquePointer?
        defer {
            if let db = raceLockDB {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(db)
            }
        }
        try expectEqual(sqlite3_open(AppPaths(directory: raceDir).database, &raceLockDB), SQLITE_OK)
        try expectEqual(sqlite3_exec(raceLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        let firstFailedDecision = raceEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-race-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(firstFailedDecision, "deny")
        _ = sqlite3_exec(raceLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(raceLockDB)
        raceLockDB = nil
        // Wait until detached retry for rev1 pauses before writing SQLite, then mutate state on MainActor (rev2).
        try await waitForRecovery({ raceGate.enteredCount() >= 1 }, "First detached retry should enter gate")
        let secondDirtyDecision = raceEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-race-2", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(secondDirtyDecision, "deny")
        // Release rev1 detached write; it MUST NOT create a clean seal because rev2 superseded it.
        raceGate.firstRelease.signal()
        try await waitForRecovery({ raceGate.enteredCount() >= 2 }, "Second detached retry should enter gate")
        let raceSealURL = raceDir.appendingPathComponent("agy-hook-guard-clean")
        try expectFalse(FileManager.default.fileExists(atPath: raceSealURL.path), "Stale detached retry must never publish a clean seal")
        // Call stop() while rev2 detached write is paused, then release rev2; stop() must also prevent sealing.
        raceEngine.stop()
        raceGate.secondRelease.signal()
        try await Task.sleep(for: .milliseconds(100))
        try expectFalse(FileManager.default.fileExists(atPath: raceSealURL.path), "Stopped detached retry must never publish a clean seal")
        let raceRestartEngine = try ApprovalEngine(paths: AppPaths(directory: raceDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        defer { raceRestartEngine.stop() }
        raceRestartEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try raceRestartEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(raceRestartEngine)
        try expectEqual(raceRestartEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Unsealed state after cancelled retry must fail closed on restart")
    }

    private func checkAgyVSCodePermitSupport(_ fixture: AgyGuardFixture) async throws {
        // R7 P2-2: Outdated VS Code extension (missing agyPermitApproval) stays manual; updated extension auto-approves with permit.
        let vscDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-vsc-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: vscDir) }
        let vscRecords = ProcessDiscovery.parse("82066 1 ttys896 82066 82066 Mon Sep 21 09:00:06 2026 /usr/local/bin/agy")
        var vscSession = AgentSession(id: vscRecords[0].key, agent: .agy, pid: vscRecords[0].pid, started: vscRecords[0].started, tty: "/dev/" + vscRecords[0].tty, cwd: "/tmp/approval-fixture", terminal: .vscode)
        vscSession.channel = .hook
        let vscConv = UUID().uuidString.lowercased()
        fixture.keyboard.set(idle: 100, bundle: nil)
        let vscEngine = try ApprovalEngine(paths: AppPaths(directory: vscDir), processReader: { vscRecords }, screenAdapters: [:], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { vscEngine.stop() }
        vscEngine.updateDiscovery([vscSession], records: vscRecords)
        try vscEngine.setAutomatic(vscSession.id, enabled: true)
        configureAgy(vscEngine, clean: vscConv)
        vscEngine.sessions[vscSession.id]?.channel = .hook
        vscEngine.sessions[vscSession.id]?.providerID = vscConv
        vscEngine.agyEvents[vscSession.id] = .init(conversationId: vscConv, isIdle: false, modelName: nil, modelRecordedAt: nil)
        vscEngine.agyProcessConversation = { _, _ in vscConv }
        vscEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 7, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        var pair: [Int32] = [-1, -1]
        try expectEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let bridgePeer = SocketConnection(fd: pair[0], timeout: 1)
        let clientPeer = SocketConnection(fd: pair[1], timeout: 1)
        defer { bridgePeer.close(); clientPeer.close() }
        let vscTermID = "vsc-term-1"
        vscEngine.receive([
            "id": "reg-old",
            "method": "register",
            "params": ["terminals": [["id": vscTermID, "shellPID": Int(vscSession.pid), "name": "agy", "streamAttached": true, "executionActive": true, "remoteInputVersion": 3, "choiceInput": true]]]
        ], from: bridgePeer)
        _ = clientPeer.receive() // ack for register
        vscEngine.sessions[vscSession.id]?.bridgeID = bridgePeer.id
        vscEngine.sessions[vscSession.id]?.terminalID = vscTermID
        vscEngine.receive([
            "id": "scr-old",
            "method": "screen",
            "params": ["terminalID": vscTermID, "screen": fixture.frame, "generation": "gen-vsc-old"]
        ], from: bridgePeer)
        _ = clientPeer.receive() // ack for screen
        try await waitForRecovery({ vscEngine.sessions[vscSession.id]?.pendingInTerminal == true && vscEngine.sessions[vscSession.id]?.activityDetail?.contains("확장") == true }, "Outdated VS Code extension must explain update requirement")
        var vscPoll = pollfd(fd: pair[1], events: Int16(POLLIN), revents: 0)
        try expectEqual(poll(&vscPoll, 1, 100), 0, "Outdated VS Code extension must never receive approve payload")
        // Re-register with agyPermitApproval: true (0.2.11+ extension).
        vscEngine.receive([
            "id": "reg-new",
            "method": "register",
            "params": ["terminals": [["id": vscTermID, "shellPID": Int(vscSession.pid), "name": "agy", "streamAttached": true, "executionActive": true, "remoteInputVersion": 3, "choiceInput": true, "agyPermitApproval": true]]]
        ], from: bridgePeer)
        _ = clientPeer.receive() // ack for register
        vscEngine.receive([
            "id": "scr-new",
            "method": "screen",
            "params": ["terminalID": vscTermID, "screen": fixture.frame, "generation": "gen-vsc-new"]
        ], from: bridgePeer)
        _ = clientPeer.receive() // ack for screen
        var approvePayload: JSONObject? = nil
        let vscDeadline = Date().addingTimeInterval(3)
        while approvePayload == nil && Date() < vscDeadline {
            var p = pollfd(fd: pair[1], events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 50) > 0, let msg = clientPeer.receive() {
                if msg["method"] as? String == "approve" { approvePayload = msg }
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try expectEqual(approvePayload?["agent"] as? String, "agy", "Updated VS Code extension must receive agy approve payload")
        try expectEqual(approvePayload?["answer"] as? String, "")
        let vscPermitPath = approvePayload?["permit"] as? String
        try expect(vscPermitPath != nil && FileManager.default.fileExists(atPath: vscPermitPath!), "VS Code agy approve payload must carry a live single-use permit")
    }

    private func checkAgyManagedPTYAbort(raw: String) async throws {
        // R8 P2-3 + R7 P2-1: ManagedPTY aborted guarded write (even after a >1s slow guard) MUST still flush deferred VT query replies without sending approval bytes.
        let ptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-pty-vt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: ptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ptyDir) }
        let triggerPath = ptyDir.appendingPathComponent("trigger").path
        let emittedPath = ptyDir.appendingPathComponent("emitted").path
        let outPath = ptyDir.appendingPathComponent("received").path
        let readyPath = ptyDir.appendingPathComponent("ready").path
        let dialogPath = ptyDir.appendingPathComponent("dialog.txt").path
        try Data(raw.utf8).write(to: URL(fileURLWithPath: dialogPath))
        let perlScript = #"""
        use strict; use warnings; use POSIX; use IO::Select; use Time::HiRes qw(sleep time);
        my ($dialog, $ready, $trigger, $emitted, $out) = @ARGV;
        open my $df, '<', $dialog or die $!;
        local $/; my $text = <$df>; close $df;
        $text =~ s/\n/\r\n/g;
        syswrite(STDOUT, $text);
        my $t = POSIX::Termios->new; $t->getattr(0);
        $t->setlflag($t->getlflag & ~(POSIX::ICANON | POSIX::ECHO));
        $t->setattr(0, POSIX::TCSANOW);
        open my $rf, '>', $ready or die $!; close $rf;
        my $wait_end = time() + 5;
        while (!-e $trigger && time() < $wait_end) { sleep(0.005); }
        syswrite(STDOUT, "\x1b[6nCHANGED");
        open my $ef, '>', $emitted or die $!; close $ef;
        my $sel = IO::Select->new(\*STDIN);
        my $buf = '';
        my $end = time() + 2.5;
        while (time() < $end) {
          if ($sel->can_read(0.05)) {
            my $chunk = '';
            my $n = sysread(STDIN, $chunk, 64);
            last if !$n;
            $buf .= $chunk;
            if (index($buf, 'R') >= 0) {
              sleep(0.05);
              while ($sel->can_read(0.01)) {
                my $extra = '';
                my $m = sysread(STDIN, $extra, 64);
                last if !$m;
                $buf .= $extra;
              }
              last;
            }
          }
        }
        open my $of, '>', "$out.tmp" or die $!;
        binmode $of; print $of $buf; close $of;
        rename("$out.tmp", $out) or die $!;
        """#
        let pty = try ManagedPTY(cwd: ptyDir.path, command: ["/usr/bin/perl", "-e", perlScript, dialogPath, readyPath, triggerPath, emittedPath, outPath], columns: 120, rows: 40)
        defer { pty.close() }
        try await waitForRecovery({ FileManager.default.fileExists(atPath: readyPath) && pty.screen().contains("accept-edits · fixture") }, "ManagedPTY fixture should render agy dialog")
        let expectedPTYScreen = pty.screen()
        try expect(AgyCommandDialog.parse(expectedPTYScreen) != nil, "ManagedPTY screen must parse as agy 4-choice dialog")
        final class PTYTriggerOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            let triggerPath: String
            let emittedPath: String
            init(trigger: String, emitted: String) { self.triggerPath = trigger; self.emittedPath = emitted }
            func callCount() -> Int { lock.withLock { calls } }
            func check() -> Bool {
                let n = lock.withLock { calls += 1; return calls }
                if n == 2 {
                    // Exceed the initial 1.0s write deadline inside beforeFirstByte to verify replyDeadline is fresh.
                    Thread.sleep(forTimeInterval: 1.08)
                    FileManager.default.createFile(atPath: triggerPath, contents: Data())
                    let end = Date().addingTimeInterval(2)
                    while !FileManager.default.fileExists(atPath: emittedPath) && Date() < end {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                return true
            }
        }
        let ptyTrigger = PTYTriggerOnce(trigger: triggerPath, emitted: emittedPath)
        let ptyLease = AgyApprovalLease(expiresAt: Date().addingTimeInterval(10)) { ptyTrigger.check() }
        let ptyDelivery = try pty.approve(expected: expectedPTYScreen, agent: .agy, jobPIDs: [pty.descriptor.pid], fencedLease: nil, agyLease: ptyLease)
        try expectEqual(ptyTrigger.callCount(), 2, "beforeFirstByte must invoke agyLease revalidate")
        try expectEqual(ptyDelivery, .screenChanged, "ManagedPTY must abort when output changes before byte 0")
        try await waitForRecovery({ FileManager.default.fileExists(atPath: outPath) }, "Aborted guarded write after >1s guard must still flush deferred VT DSR reply")
        let receivedBytes = try Data(contentsOf: URL(fileURLWithPath: outPath))
        let receivedText = String(decoding: receivedBytes, as: UTF8.self)
        try expect(receivedText.hasPrefix("\u{1B}[") && receivedText.hasSuffix("R"), "Child must receive deferred DSR cursor reply: \(receivedText.debugDescription)")
        try expectFalse(receivedText.contains("\r") || receivedText.contains("\n"), "Aborted approval must never leak Return byte")
    }

    private func checkAgyGuardAcrossDiscovery(_ fixture: AgyGuardFixture) async throws {
        // R8 P1-1: Unresolved hook guard MUST survive process disappearance from discovery AND conversation resume by a new PID.
        final class LiveRecordBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: [ProcessRecord]
            init(_ records: [ProcessRecord]) { self.current = records }
            func get() -> [ProcessRecord] { lock.withLock { current } }
            func set(_ next: [ProcessRecord]) { lock.withLock { current = next } }
        }
        let liveDiscRecords = LiveRecordBox(fixture.records)
        let discGuardDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-disc-guard-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: discGuardDir) }
        let discGuardProbe = ApprovalRecoveryProbe()
        let discGuardAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try discGuardProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let discGuardEngine = try ApprovalEngine(paths: AppPaths(directory: discGuardDir), processReader: { liveDiscRecords.get() }, screenAdapters: [.iterm: discGuardAdapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { discGuardEngine.stop() }
        discGuardEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try discGuardEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(discGuardEngine, clean: fixture.conv1)
        discGuardEngine.sessions[fixture.sessionID]?.channel = .hook
        discGuardEngine.sessions[fixture.sessionID]?.providerID = fixture.conv1
        _ = discGuardEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-survive-discovery", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        // Process disappears from discovery completely.
        liveDiscRecords.set([])
        discGuardEngine.updateDiscovery([], records: [])
        // A brand-new PID resumes the exact same conversation.
        let resumedRecords = ProcessDiscovery.parse("82099 1 ttys894 82099 82099 Mon Sep 21 09:05:00 2026 /usr/local/bin/agy")
        liveDiscRecords.set(resumedRecords)
        var resumedSession = AgentSession(id: resumedRecords[0].key, agent: .agy, pid: resumedRecords[0].pid, started: resumedRecords[0].started, tty: "/dev/" + resumedRecords[0].tty, cwd: "/tmp/approval-fixture", terminal: .iterm)
        resumedSession.channel = .hook
        discGuardEngine.updateDiscovery([resumedSession], records: resumedRecords)
        try discGuardEngine.setAutomatic(resumedSession.id, enabled: true)
        configureAgy(discGuardEngine, clean: fixture.conv1)
        discGuardEngine.sessions[resumedSession.id]?.channel = .hook
        discGuardEngine.sessions[resumedSession.id]?.providerID = fixture.conv1
        discGuardEngine.agyProcessConversation = { _, _ in fixture.conv1 }
        discGuardEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 8, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        discGuardEngine.receiveScreen(sessionID: resumedSession.id, raw: fixture.frame, generation: "gen-resumed-guarded", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(discGuardProbe.inputs.count, 0, "Unresolved hook guard must survive discovery loss and new-PID conversation resume")
        _ = discGuardEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-survive-discovery", "name": "run_command"]
        ]), from: resumedRecords[0])
        discGuardEngine.receiveScreen(sessionID: resumedSession.id, raw: fixture.frame, generation: "gen-resumed-cleared", source: .itermScreen)
        try await waitForRecovery({ discGuardProbe.inputs.count == 1 }, "Matching PostToolUse must clear conversation hook guard")
    }

    private func checkAgyMissingReceiptAndOversizedSeal(_ fixture: AgyGuardFixture) throws {
        // R8 P2-2 (residual): Missing empty receipt row in SQLite MUST fail closed on restart.
        let missingRowDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-missing-row-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: missingRowDir) }
        let missingRowInit = try ApprovalEngine(paths: AppPaths(directory: missingRowDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        missingRowInit.stop()
        var delDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: missingRowDir).database, &delDB), SQLITE_OK)
        defer { if let db = delDB { sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(delDB, "DELETE FROM settings WHERE key = 'agyApprovalReceipts';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(delDB); delDB = nil
        let missingRowEngine = try ApprovalEngine(paths: AppPaths(directory: missingRowDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        defer { missingRowEngine.stop() }
        missingRowEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try missingRowEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(missingRowEngine)
        try expectEqual(missingRowEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Deleted empty agyApprovalReceipts row must fail closed on restart")

        // R8 P2-1 (new): Oversized (>256B) clean seal file MUST fail closed on startup.
        let bigSealDir = FileManager.default.temporaryDirectory.appendingPathComponent("aa-agy-bigseal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: bigSealDir) }
        let bigSealInit = try ApprovalEngine(paths: AppPaths(directory: bigSealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        bigSealInit.stop()
        try Data(repeating: 0x41, count: 512).write(to: bigSealDir.appendingPathComponent("agy-hook-guard-clean"))
        let bigSealEngine = try ApprovalEngine(paths: AppPaths(directory: bigSealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        defer { bigSealEngine.stop() }
        bigSealEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try bigSealEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(bigSealEngine)
        try expectEqual(bigSealEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Oversized clean seal must fail closed on startup")
    }

    private func checkAgySameEngineRestart(_ fixture: AgyGuardFixture) async throws {
        // R8 P2-2 (new): Stopping and restarting the SAME engine instance must re-enable persistence retry.
        let restartSameDir = URL(fileURLWithPath: "/tmp/aa-r-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: restartSameDir) }
        let restartSameEngine = try ApprovalEngine(paths: AppPaths(directory: restartSameDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter])
        defer { restartSameEngine.stop() }
        restartSameEngine.agyPersistenceRetryDelay = 0.03
        restartSameEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try restartSameEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(restartSameEngine)
        restartSameEngine.stop()
        try restartSameEngine.start(poll: false)
        var sameLockDB: OpaquePointer?
        defer {
            if let db = sameLockDB {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(db)
            }
        }
        let sameSealURL = restartSameDir.appendingPathComponent("agy-hook-guard-clean")
        let sameSealBefore = try String(contentsOf: sameSealURL, encoding: .utf8)
        try expectEqual(sqlite3_open(AppPaths(directory: restartSameDir).database, &sameLockDB), SQLITE_OK)
        try expectEqual(sqlite3_exec(sameLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = restartSameEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-same-restart", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        try expectEqual(try String(contentsOf: sameSealURL, encoding: .utf8), sameSealBefore, "SQLite contention must preserve clean seal until retry acquires BEGIN IMMEDIATE")
        try expectEqual(restartSameEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask")
        _ = sqlite3_exec(sameLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(sameLockDB); sameLockDB = nil
        try await waitForRecovery({
            guard let updated = try? String(contentsOf: sameSealURL, encoding: .utf8) else { return false }
            return updated != sameSealBefore
        }, "Restarted engine instance must resume persistence retry and re-seal")
        try expectEqual(restartSameEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "auto_approve", "Recovered restarted engine must lift global hold")
    }

    private func checkAgyCrossProcessPermitRevocation(_ fixture: AgyGuardFixture) async throws {
        // R9 P1-1 (new): Risky hook from another PID sharing the same conversation MUST immediately
        // revoke and unlink an already-issued VS Code permit and active lease on the first session.
        let crossDir = URL(fileURLWithPath: "/tmp/aa-x-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: crossDir) }
        let crossRecords = ProcessDiscovery.parse(
            "82071 1 ttys897 82071 82071 Mon Sep 21 09:00:07 2026 /usr/local/bin/agy\n" +
            "82072 1 ttys898 82072 82072 Mon Sep 21 09:00:08 2026 /usr/local/bin/agy"
        )
        var crossSession1 = AgentSession(id: crossRecords[0].key, agent: .agy, pid: crossRecords[0].pid, started: crossRecords[0].started, tty: "/dev/" + crossRecords[0].tty, cwd: "/tmp/approval-fixture", terminal: .vscode)
        crossSession1.channel = .hook
        let crossConv = UUID().uuidString.lowercased()
        let crossEngine = try ApprovalEngine(paths: AppPaths(directory: crossDir), processReader: { crossRecords }, screenAdapters: [:], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { crossEngine.stop() }
        crossEngine.updateDiscovery([crossSession1], records: crossRecords)
        try crossEngine.setAutomatic(crossSession1.id, enabled: true)
        configureAgy(crossEngine, clean: crossConv)
        crossEngine.sessions[crossSession1.id]?.channel = .hook
        crossEngine.sessions[crossSession1.id]?.providerID = crossConv
        crossEngine.agyEvents[crossSession1.id] = .init(conversationId: crossConv, isIdle: false, modelName: nil, modelRecordedAt: nil)
        crossEngine.agyProcessConversation = { _, _ in crossConv }
        crossEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 15, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        var crossPair: [Int32] = [-1, -1]
        try expectEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &crossPair), 0)
        let crossBridge = SocketConnection(fd: crossPair[0], timeout: 1)
        let crossClient = SocketConnection(fd: crossPair[1], timeout: 1)
        defer { crossBridge.close(); crossClient.close() }
        crossEngine.receive([
            "id": "cross-reg",
            "method": "register",
            "params": ["terminals": [["id": "cross-term", "shellPID": Int(crossSession1.pid), "name": "agy", "streamAttached": true, "executionActive": true, "remoteInputVersion": 3, "choiceInput": true, "agyPermitApproval": true]]]
        ], from: crossBridge)
        _ = crossClient.receive()
        crossEngine.sessions[crossSession1.id]?.bridgeID = crossBridge.id
        crossEngine.sessions[crossSession1.id]?.terminalID = "cross-term"
        crossEngine.receive([
            "id": "cross-scr",
            "method": "screen",
            "params": ["terminalID": "cross-term", "screen": fixture.frame, "generation": "gen-cross"]
        ], from: crossBridge)
        _ = crossClient.receive()
        var crossApprove: JSONObject? = nil
        let crossDeadline = Date().addingTimeInterval(3)
        while crossApprove == nil && Date() < crossDeadline {
            var p = pollfd(fd: crossPair[1], events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 50) > 0, let msg = crossClient.receive() {
                if msg["method"] as? String == "approve" { crossApprove = msg }
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        guard let crossPermitPath = crossApprove?["permit"] as? String else {
            throw AppError.message("Expected live VS Code permit before cross-session hook")
        }
        try expect(FileManager.default.fileExists(atPath: crossPermitPath))
        // Now a SECOND PID sharing the same conversation fires a risky PreToolUse hook!
        _ = crossEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: crossConv, extra: [
            "toolCall": ["id": "call-cross-risky", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: crossRecords[1])
        try expectFalse(FileManager.default.fileExists(atPath: crossPermitPath), "Risky hook on same conversation from another PID must immediately unlink existing VS Code permit")
    }

    private func checkAgyPreStartupHold(_ fixture: AgyGuardFixture) async throws {
        // R10 zero-file pre-startup protection:
        // 1) A dialog visible before observing a clean boundary (Stop(fullyIdle: true), unguarded SessionStart,
        //    or transcript-corroborated idle composer) stays manual so prompts opened while AutoApprove was closed
        //    or offline are never auto-approved.
        let preDir = URL(fileURLWithPath: "/tmp/aa-p-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preDir) }
        let preProbe = ApprovalRecoveryProbe()
        let preAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try preProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let preEngine = try ApprovalEngine(paths: AppPaths(directory: preDir), processReader: { fixture.records }, screenAdapters: [.iterm: preAdapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { preEngine.stop() }
        let preConv = UUID().uuidString.lowercased()
        preEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try preEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(preEngine) // NOTE: intentionally NOT marking `preConv` clean yet!
        preEngine.sessions[fixture.sessionID]?.channel = .hook
        preEngine.sessions[fixture.sessionID]?.providerID = preConv
        preEngine.agyProcessConversation = { _, _ in preConv }
        preEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 14, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        preEngine.agyConversationIsTurnIdle = { _ in false }
        preEngine.agyConversationIsSessionStartClean = { _ in false }
        // R11 P1-1: Same-PID SessionStart BEFORE first screen observation must NOT bypass pre-startup hold
        // when the transcript still has a pending turn (`isSessionStartClean == false`).
        _ = preEngine.handleAgyHook(try decodeHook("SessionStart", conversation: preConv), from: fixture.agent)
        try await Task.sleep(for: .milliseconds(80))
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-pre-1", source: .itermScreen)
        try await waitForRecovery({ preEngine.sessions[fixture.sessionID]?.pendingInTerminal == true && preEngine.sessions[fixture.sessionID]?.activityDetail?.contains("시작 전") == true }, "Pre-startup agy dialog must stay manual even after same-PID SessionStart with pending transcript")
        try expectEqual(preProbe.inputs.count, 0)
        // Spoofed `>` composer text while transcript is NOT idle must NOT mark conversation clean.
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-pre-spoof", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-pre-2", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(preProbe.inputs.count, 0, "Unverified idle screen without idle transcript must not lift pre-startup hold")
        // Another PID resuming the same conversation with SessionStart OR Stop(fullyIdle: true) must NOT lift
        // pre-startup hold on the older session (R11 P1-2).
        _ = preEngine.handleAgyHook(try decodeHook("SessionStart", conversation: preConv), from: fixture.otherSessionRecords[0])
        _ = preEngine.handleAgyHook(try decodeHook("Stop", conversation: preConv, extra: ["fullyIdle": true]), from: fixture.otherSessionRecords[0])
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-pre-cross-start", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(140))
        try expectEqual(preProbe.inputs.count, 0, "Sibling PID SessionStart/Stop must not clear pre-startup hold on existing session")
        // Genuine idle composer corroborated by transcript (`isTurnIdle == true`) marks this session clean.
        preEngine.agyConversationIsTurnIdle = { $0 == preConv }
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-pre-idle", source: .itermScreen)
        try await waitForRecovery({ preEngine.agyObservedCleanSessions.contains(ApprovalEngine.agyCleanSessionKey(fixture.sessionID, conversation: preConv)) }, "Transcript-corroborated idle composer must mark session clean")
        preEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-pre-clean", source: .itermScreen)
        try await waitForRecovery({ preProbe.inputs.count == 1 }, "Post-idle safe dialog must approve once")
    }

    private func checkAgyRestoredGuardOwnership(_ fixture: AgyGuardFixture) async throws {
        // R11 P1-2 (guard owner isolation) + R10 P2-3 (offline restored guard recovery via idle transcript):
        // 1) A sibling PID's Stop(fullyIdle: true) MUST NOT clear PID 1's unresolved risky guard.
        // 2) An online guard from the current run is NOT cleared merely by an idle screen;
        //    only a restored prior-run guard (after restart) recovers via idle composer + idle transcript.
        let isoDir = URL(fileURLWithPath: "/tmp/aa-i-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: isoDir) }
        let isoProbe = ApprovalRecoveryProbe()
        let isoAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try isoProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let isoEngine = try ApprovalEngine(paths: AppPaths(directory: isoDir), processReader: { fixture.records }, screenAdapters: [.iterm: isoAdapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { isoEngine.stop() }
        let isoConv = UUID().uuidString.lowercased()
        isoEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try isoEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(isoEngine, clean: isoConv)
        isoEngine.sessions[fixture.sessionID]?.channel = .hook
        isoEngine.sessions[fixture.sessionID]?.providerID = isoConv
        isoEngine.agyProcessConversation = { _, _ in isoConv }
        isoEngine.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 16, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        isoEngine.agyConversationIsTurnIdle = { $0 == isoConv }
        _ = isoEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: isoConv, extra: [
            "toolCall": ["id": "call-owner-pid1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        // Sibling PID's Stop(fullyIdle: true) must NOT clear fixture.agent's risky guard!
        _ = isoEngine.handleAgyHook(try decodeHook("Stop", conversation: isoConv, extra: ["fullyIdle": true]), from: fixture.otherSessionRecords[0])
        try expect(isoEngine.agyHookGuards[isoConv]?.isActive == true, "Sibling PID Stop must not clear another PID's risky guard")
        // Current-run online guard must NOT be cleared by idle screen alone!
        isoEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-iso-online-idle", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expect(isoEngine.agyHookGuards[isoConv]?.isActive == true, "Online risky guard from current run must not clear via idle screen")
        isoEngine.stop()
        // Restart engine: the persisted guard is now a prior-run guard (could have finished offline).
        let isoRestartProbe = ApprovalRecoveryProbe()
        let isoRestartAdapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, expected, _ in
            try isoRestartProbe.approve(target, expected)
        }, reveal: { _ in nil })
        let isoRestart = try ApprovalEngine(paths: AppPaths(directory: isoDir), processReader: { fixture.records }, screenAdapters: [.iterm: isoRestartAdapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { isoRestart.stop() }
        isoRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try isoRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(isoRestart)
        isoRestart.sessions[fixture.sessionID]?.channel = .hook
        isoRestart.sessions[fixture.sessionID]?.providerID = isoConv
        isoRestart.agyProcessConversation = { _, _ in isoConv }
        isoRestart.agyPendingApproval = { _, _ in
            AgyTranscript.PendingApproval(step: 16, callIndex: 0, toolName: "run_command", command: "git status --short")
        }
        isoRestart.agyConversationIsTurnIdle = { $0 == isoConv }
        // While 4-choice dialog is still shown, restored guard blocks approval.
        isoRestart.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-iso-restored-dialog", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(isoRestartProbe.inputs.count, 0)
        // Once idle composer + idle transcript are observed (offline turn completion proven), restored guard recovers!
        isoRestart.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-iso-restored-idle", source: .itermScreen)
        try await waitForRecovery({ isoRestart.agyHookGuards[isoConv] == nil && isoRestart.agyObservedCleanSessions.contains(ApprovalEngine.agyCleanSessionKey(fixture.sessionID, conversation: isoConv)) }, "Restored prior-run guard must recover when idle composer + idle transcript prove offline completion")
        isoRestart.receiveScreen(sessionID: fixture.sessionID, raw: fixture.frame, generation: "gen-iso-restored-clean", source: .itermScreen)
        try await waitForRecovery({ isoRestartProbe.inputs.count == 1 }, "Recovered conversation must approve subsequent safe dialog")
    }

    private func checkAgyExternalStoreGeneration(_ fixture: AgyGuardFixture) async throws {
        // 2) R10 P1-3 + R15 P1-6: Post-init `.agy-persistence.lock` contention during a risky hook MUST unlink
        //    D0 so a brand-new engine fails closed; AND a dirty stopped engine restarted after an external DB + D1
        //    update MUST detect D1 != D0, fail closed, and preserve D1!
        let extDir = URL(fileURLWithPath: "/tmp/aa-e-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: extDir) }
        let extEngine1 = try ApprovalEngine(paths: AppPaths(directory: extDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { extEngine1.stop() }
        extEngine1.agyPersistenceRetryDelay = 0.03
        extEngine1.updateDiscovery(fixture.sessions, records: fixture.records)
        try extEngine1.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(extEngine1)
        try extEngine1.start(poll: false)
        // Hold `.agy-persistence.lock` externally so extEngine1's sync save fails and unlinks D0 seal.
        let lockPath = extDir.appendingPathComponent(".agy-persistence.lock").path
        let extLockFD = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(extLockFD >= 0)
        try expectEqual(flock(extLockFD, LOCK_EX | LOCK_NB), 0)
        let extSealBefore = try String(contentsOf: extDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        let extDirtyDecision = extEngine1.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-ext-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(extDirtyDecision, "deny")
        try expectEqual(try String(contentsOf: extDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), extSealBefore, "File-lock contention must preserve clean seal instead of unlinking outside lock")
        extEngine1.stop()
        _ = flock(extLockFD, LOCK_UN)
        _ = Darwin.close(extLockFD)
        // R15 P1-6 + R18 P1-1: A brand-new engine starting right after extEngine1 stopped MUST fail closed via pre-armed active owner slot!
        let extFreshAfterBusy = try ApprovalEngine(paths: AppPaths(directory: extDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        extFreshAfterBusy.updateDiscovery(fixture.sessions, records: fixture.records)
        try extFreshAfterBusy.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(extFreshAfterBusy)
        try expectEqual(extFreshAfterBusy.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Fresh process after post-init lock-busy risky hook stop must fail closed")
        extFreshAfterBusy.stop()
        // Now simulate an external writer committing a new DB generation + clean seal D1.
        let extStoreID = UUID().uuidString
        let extNonceD1 = UUID().uuidString
        let extGuardsD1 = String(decoding: try JSONSerialization.data(withJSONObject: [fixture.conv2: ["guardedCalls": ["call-ext-owner2": [fixture.agent.key]], "guardedUntilIdleOwners": []]]), as: UTF8.self)
        try AuditStore(path: AppPaths(directory: extDir).database).setValues([
            "agyStoreID": extStoreID,
            "agyWriteNonce": extNonceD1,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": "[]",
            "agyHookGuards": extGuardsD1,
            "agyHookGuardsInitialized": "true"
        ])
        let sealD1 = ApprovalEngine.agyCleanSealDigest(storeID: extStoreID, writeNonce: extNonceD1, completed: "[]", unconfirmed: "[]", guards: extGuardsD1)
        try Data(sealD1.utf8).write(to: extDir.appendingPathComponent("agy-hook-guard-clean"))
        // Restarting dirty extEngine1 MUST detect D1 != D0, fail closed, and preserve D1!
        try extEngine1.start(poll: false)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(extEngine1.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Dirty restarted engine must fail closed when another owner updated DB")
        try expectEqual(try String(contentsOf: extDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), sealD1, "Dirty restarted engine must never overwrite newer clean seal")
        extEngine1.stop()

        // 2b) Even if another owner updated DB and crashed BEFORE writing a clean seal (leaving unsealed D1),
        //     a dirty restarted engine MUST detect the external unsealed DB update and preserve D1!
        let unsealedExtDir = URL(fileURLWithPath: "/tmp/aa-u-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: unsealedExtDir) }
        let unsealedExt1 = try ApprovalEngine(paths: AppPaths(directory: unsealedExtDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { unsealedExt1.stop() }
        unsealedExt1.agyPersistenceRetryDelay = 0.03
        unsealedExt1.updateDiscovery(fixture.sessions, records: fixture.records)
        try unsealedExt1.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(unsealedExt1)
        try unsealedExt1.start(poll: false)
        let uLockFD = open(unsealedExtDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(uLockFD >= 0)
        try expectEqual(flock(uLockFD, LOCK_EX | LOCK_NB), 0)
        _ = unsealedExt1.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-uext-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        unsealedExt1.stop()
        _ = flock(uLockFD, LOCK_UN)
        _ = Darwin.close(uLockFD)
        // Simulate another owner unsealing, updating DB, and crashing before sealing (seal absent, DB has fixture.conv2 guard).
        _ = unlink(unsealedExtDir.appendingPathComponent("agy-hook-guard-clean").path)
        let uExtStoreID = UUID().uuidString
        let uExtNonce = UUID().uuidString
        let uExtGuards = String(decoding: try JSONSerialization.data(withJSONObject: [fixture.conv2: ["guardedCalls": ["call-uext-owner2": [fixture.agent.key]], "guardedUntilIdleOwners": []]]), as: UTF8.self)
        try AuditStore(path: AppPaths(directory: unsealedExtDir).database).setValues([
            "agyStoreID": uExtStoreID,
            "agyWriteNonce": uExtNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": "[]",
            "agyHookGuards": uExtGuards,
            "agyHookGuardsInitialized": "true"
        ])
        let unsealedDBGuards = try AuditStore(path: AppPaths(directory: unsealedExtDir).database).strictValue("agyHookGuards")
        try unsealedExt1.start(poll: false)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(unsealedExt1.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Dirty restarted engine must fail closed when another owner left unsealed DB")
        try expectFalse(FileManager.default.fileExists(atPath: unsealedExtDir.appendingPathComponent("agy-hook-guard-clean").path), "Dirty restarted engine must not publish a clean seal over external unsealed DB")
        try expectEqual(try AuditStore(path: AppPaths(directory: unsealedExtDir).database).strictValue("agyHookGuards"), unsealedDBGuards, "Dirty restarted engine must preserve external unsealed DB rows")
        unsealedExt1.stop()
    }

    private func checkAgyStartupLockContention(_ fixture: AgyGuardFixture) async throws {
        // 3) R10 P2-1 & P2-3 + R10 P1-2: Non-blocking lock contention during BOTH init AND start() does NOT
        //    permanently corrupt the store; once lock is released AFTER start(), backoff recovery lifts the hold.
        //    Also verify owner-lock prevents socket bind before bridge.sock even exists.
        let contDir = URL(fileURLWithPath: "/tmp/aa-l-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: contDir) }
        let contSeed = try ApprovalEngine(paths: AppPaths(directory: contDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        contSeed.stop()
        // R10 P1-2: Holding `.agy-owner.lock` alone (with NO bridge.sock yet) must reject start() without creating bridge.sock.
        let ownerLockPath = contDir.appendingPathComponent(".agy-owner.lock").path
        let rawOwnerFD = open(ownerLockPath, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(rawOwnerFD >= 0)
        try expectEqual(flock(rawOwnerFD, LOCK_EX | LOCK_NB), 0)
        let blockedOwnerEngine = try ApprovalEngine(paths: AppPaths(directory: contDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { blockedOwnerEngine.stop() }
        try expectThrows(try blockedOwnerEngine.start(poll: false))
        try expectFalse(FileManager.default.fileExists(atPath: AppPaths(directory: contDir).socket), "Non-owner start() must never touch or bind bridge.sock")
        _ = flock(rawOwnerFD, LOCK_UN)
        _ = Darwin.close(rawOwnerFD)
        // Contention spanning BOTH init and start(): must recover automatically once released after start()!
        let contLockFD = open(contDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(contLockFD >= 0)
        try expectEqual(flock(contLockFD, LOCK_EX | LOCK_NB), 0)
        let contEngine = try ApprovalEngine(paths: AppPaths(directory: contDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { contEngine.stop() }
        contEngine.agyPersistenceRetryDelay = 0.03
        contEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try contEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(contEngine)
        // Start WHILE `.agy-persistence.lock` is STILL held!
        try contEngine.start(poll: false)
        try expectEqual(contEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Contended start() must stay safely held while lock is held")
        _ = flock(contLockFD, LOCK_UN)
        _ = Darwin.close(contLockFD)
        try await waitForRecovery({ contEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String == "auto_approve" }, "Contention during start() must recover via backoff once lock releases")
        // Overlapping second engine cannot acquire ownership while contEngine is running.
        let contOverlap = try ApprovalEngine(paths: AppPaths(directory: contDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { contOverlap.stop() }
        try expectThrows(try contOverlap.start(poll: false))
    }

    private func checkAgyMissingGuardRow(_ fixture: AgyGuardFixture) throws {
        // 4) R11 P1-3: Missing required DB row while clean seal exists MUST fail closed without deleting seal or overwriting DB.
        let missRowWriteDir = URL(fileURLWithPath: "/tmp/aa-m-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: missRowWriteDir) }
        let missRowWriteEngine = try ApprovalEngine(paths: AppPaths(directory: missRowWriteDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { missRowWriteEngine.stop() }
        missRowWriteEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try missRowWriteEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(missRowWriteEngine)
        let sealBeforeMissingRow = try String(contentsOf: missRowWriteDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        var mrDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: missRowWriteDir).database, &mrDB), SQLITE_OK)
        defer { if let db = mrDB { sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(mrDB, "DELETE FROM settings WHERE key = 'agyApprovalReceipts';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(mrDB); mrDB = nil
        let mrDecision = missRowWriteEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-mr-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(mrDecision, "deny")
        try expectEqual(try String(contentsOf: missRowWriteDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), sealBeforeMissingRow, "Missing DB row must fail closed without unlinking existing clean seal")
        try expectNil(try AuditStore(path: AppPaths(directory: missRowWriteDir).database).strictValue("agyApprovalReceipts"), "Missing DB row must not be overwritten by stale memory snapshot")
    }

    private func checkAgyConcurrentSealUpdate(_ fixture: AgyGuardFixture) async throws {
        // 5) R11 P1-4: External DB + clean seal update between detached DB write and MainActor re-seal MUST NOT
        //    let re-seal clobber the newer external seal or lift the global hold.
        let resealDir = URL(fileURLWithPath: "/tmp/aa-s-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: resealDir) }
        let resealEngine = try ApprovalEngine(paths: AppPaths(directory: resealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { resealEngine.stop() }
        resealEngine.agyPersistenceRetryDelay = 0.03
        resealEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try resealEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(resealEngine)
        let extSealInjected = "ext-newer-seal-" + UUID().uuidString
        let resealOnce = AgySealOnceFlag()
        resealEngine.agyBeforeDetachedPersistenceSeal = {
            guard resealOnce.take() else { return }
            try? Data(extSealInjected.utf8).write(to: resealDir.appendingPathComponent("agy-hook-guard-clean"))
        }
        var rsLockDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: resealDir).database, &rsLockDB), SQLITE_OK)
        defer { if let db = rsLockDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(rsLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = resealEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-reseal-race", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = sqlite3_exec(rsLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(rsLockDB); rsLockDB = nil
        try await waitForRecovery({ resealEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Re-seal must detect external seal injected after detached DB write")
        try expectEqual(try String(contentsOf: resealDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), extSealInjected, "Re-seal must preserve newer external seal")
        try expectEqual(resealEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask")
    }

    private func checkAgyRefreshOnStart(_ fixture: AgyGuardFixture) throws {
        // 6) R11 P2-1: Clean engine initialized before another owner commits D1 must refresh to D1 on start() without false conflict.
        let refreshDir = URL(fileURLWithPath: "/tmp/aa-f-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: refreshDir) }
        let refreshE1 = try ApprovalEngine(paths: AppPaths(directory: refreshDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { refreshE1.stop() }
        refreshE1.updateDiscovery(fixture.sessions, records: fixture.records)
        try refreshE1.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(refreshE1)
        // Before refreshE1 starts, refreshE2 starts, commits D1, and stops.
        let refreshE2 = try ApprovalEngine(paths: AppPaths(directory: refreshDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        refreshE2.updateDiscovery(fixture.sessions, records: fixture.records)
        try refreshE2.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(refreshE2)
        try refreshE2.start(poll: false)
        _ = refreshE2.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv2, extra: [
            "toolCall": ["id": "call-refresh-e2", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        refreshE2.stop()
        // Now refreshE1 starts cleanly: must load D1 (fixture.conv2 guard) and persist new writes without conflict.
        try refreshE1.start(poll: false)
        try expect(refreshE1.agyHookGuards[fixture.conv2]?.isActive == true, "start() must refresh clean engine to latest committed DB state")
        try expectEqual(refreshE1.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "auto_approve")
        _ = refreshE1.handleAgyHook(try decodeHook("PostToolUse", conversation: fixture.conv2, extra: [
            "toolCall": ["id": "call-refresh-e2", "name": "run_command"]
        ]), from: fixture.agent)
        try expectEqual(refreshE1.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "auto_approve", "Refreshed engine must persist subsequent saves without false external conflict")
    }

    private func checkAgyStopDuringSeal(_ fixture: AgyGuardFixture) async throws {
        // 7) R11 P2-2: stop() racing right after detached DB write completes must preserve own unsealed digest
        //    so restarting the SAME engine recovers and re-seals cleanly without false conflict.
        let stopRaceDir = URL(fileURLWithPath: "/tmp/aa-z-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: stopRaceDir) }
        let stopRaceEngine = try ApprovalEngine(paths: AppPaths(directory: stopRaceDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { stopRaceEngine.stop() }
        stopRaceEngine.agyPersistenceRetryDelay = 0.03
        stopRaceEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try stopRaceEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(stopRaceEngine)
        try stopRaceEngine.start(poll: false)
        let stopDone = DispatchSemaphore(value: 0)
        let stopOnce = AgySealOnceFlag()
        stopRaceEngine.agyBeforeDetachedPersistenceSeal = { [weak stopRaceEngine] in
            guard stopOnce.take() else { return }
            DispatchQueue.main.async {
                stopRaceEngine?.stop()
                stopDone.signal()
            }
            _ = stopDone.wait(timeout: .now() + 2)
        }
        var srLockDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: stopRaceDir).database, &srLockDB), SQLITE_OK)
        defer { if let db = srLockDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(srLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = stopRaceEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-stop-race", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = sqlite3_exec(srLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(srLockDB); srLockDB = nil
        // Wait for stopRaceEngine.stop() to fire inside beforeSeal (cancelling MainActor continuation after DB write).
        try await waitForRecovery({ stopRaceEngine.remoteInputStopped }, "Overlapping stop() should fire after detached DB write")
        stopRaceEngine.agyBeforeDetachedPersistenceSeal = nil
        // Restarting the same engine must recognize its own unsealed write and re-seal cleanly!
        try stopRaceEngine.start(poll: false)
        try await waitForRecovery({ FileManager.default.fileExists(atPath: stopRaceDir.appendingPathComponent("agy-hook-guard-clean").path) }, "Restarted engine must recover its own unsealed write after overlapping stop()")
        try expectEqual(stopRaceEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "auto_approve")
    }

    private func checkAgySiblingCallOwnership(_ fixture: AgyGuardFixture) throws {
        // 8) R12 P1-1: Same callID shared by two sibling PIDs + PostToolUse sender verification + legacy unknown-owner preservation.
        let ownDir = URL(fileURLWithPath: "/tmp/aa-o-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: ownDir) }
        let ownEngine = try ApprovalEngine(paths: AppPaths(directory: ownDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ownEngine.stop() }
        ownEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try ownEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ownEngine)
        let ownConv = UUID().uuidString.lowercased()
        let siblingAgent = fixture.otherSessionRecords[0]
        // Both fixture.agent (PID 1) and siblingAgent (PID 2) register risky PreToolUse with the EXACT SAME callID!
        _ = ownEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: ownConv, extra: [
            "toolCall": ["id": "call-colliding-id", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = ownEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: ownConv, extra: [
            "toolCall": ["id": "call-colliding-id", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: siblingAgent)
        // Sibling PID's PostToolUse and Stop(fullyIdle: true) must NOT clear fixture.agent's ownership of call-colliding-id!
        _ = ownEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: ownConv, extra: [
            "toolCall": ["id": "call-colliding-id", "name": "run_command"]
        ]), from: siblingAgent)
        _ = ownEngine.handleAgyHook(try decodeHook("Stop", conversation: ownConv, extra: ["fullyIdle": true]), from: siblingAgent)
        try expect(ownEngine.agyHookGuards[ownConv]?.isActive == true, "Sibling PostToolUse/Stop must not clear live PID 1 guard sharing the same callID")
        // Only fixture.agent's own PostToolUse clears its ownership.
        _ = ownEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: ownConv, extra: [
            "toolCall": ["id": "call-colliding-id", "name": "run_command"]
        ]), from: fixture.agent)
        try expectNil(ownEngine.agyHookGuards[ownConv], "Matching owner PostToolUse must clear call guard")
        // Legacy format `{"guardedCallIDs":[],"guardedUntilIdle":true}` (unknown owner) must stay active even after
        // a new PID adds and clears an ID-less until-idle guard!
        let legacyGuardConv = UUID().uuidString.lowercased()
        let legacyDecoded = try JSONDecoder().decode(ApprovalEngine.AgyHookGuardState.self, from: Data(#"{"guardedCallIDs":[],"guardedUntilIdle":true}"#.utf8))
        ownEngine.agyHookGuards[legacyGuardConv] = legacyDecoded
        _ = ownEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: legacyGuardConv, extra: [
            "toolCall": ["name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: siblingAgent)
        _ = ownEngine.handleAgyHook(try decodeHook("Stop", conversation: legacyGuardConv, extra: ["fullyIdle": true]), from: siblingAgent)
        try expect(ownEngine.agyHookGuards[legacyGuardConv]?.isActive == true, "Legacy unknown-owner until-idle guard must not be cleared when another PID adds and clears its own until-idle guard")
    }

    private func checkAgyRestoredCallOwnership(_ fixture: AgyGuardFixture) async throws {
        let siblingAgent = fixture.otherSessionRecords[0]
        // 9) R12 P1-2: Re-registering an identical callID on a restored prior-run guard revokes auto-recovery;
        //    undiscovered sibling PID present only in agyEvents also blocks auto-recovery.
        let reregDir = URL(fileURLWithPath: "/tmp/aa-g-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: reregDir) }
        let reregSeed = try ApprovalEngine(paths: AppPaths(directory: reregDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        reregSeed.updateDiscovery(fixture.sessions, records: fixture.records)
        let reregConv = UUID().uuidString.lowercased()
        _ = reregSeed.handleAgyHook(try decodeHook("PreToolUse", conversation: reregConv, extra: [
            "toolCall": ["id": "call-rereg-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        reregSeed.stop()
        let reregEngine = try ApprovalEngine(paths: AppPaths(directory: reregDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { reregEngine.stop() }
        reregEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try reregEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(reregEngine)
        reregEngine.sessions[fixture.sessionID]?.channel = .hook
        reregEngine.sessions[fixture.sessionID]?.providerID = reregConv
        reregEngine.agyProcessConversation = { _, _ in reregConv }
        reregEngine.agyConversationIsTurnIdle = { $0 == reregConv }
        // First verify an undiscovered sibling PID (present only in agyEvents) blocks restored-guard recovery!
        let snapshotBeforeSibling = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(5))
        _ = reregEngine.handleAgyHook(try decodeHook("PreInvocation", conversation: reregConv), from: siblingAgent)
        // R14 P1-3: A stale discovery snapshot captured BEFORE siblingAgent's hook must NOT prune or mark siblingAgent ended!
        reregEngine.updateDiscovery(fixture.sessions, records: fixture.records, capturedUptime: snapshotBeforeSibling)
        try expect(reregEngine.agyEvents[siblingAgent.key] != nil, "Discovery snapshot older than hook arrival must not prune live hook sender")
        reregEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-rereg-sibling", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expect(reregEngine.agyHookGuards[reregConv]?.isActive == true, "Undiscovered sibling PID in agyEvents must block restored guard auto-recovery")
        // R13 P2-1: A fresh discovery captured AFTER siblingAgent exited automatically cleans up the exited hook-only sender!
        reregEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try expectNil(reregEngine.agyEvents[siblingAgent.key], "Exited hook-only sender must be pruned on fresh discovery")
        // Now re-send the EXACT SAME risky callID online from fixture.agent (value identical to restored snapshot!).
        _ = reregEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: reregConv, extra: [
            "toolCall": ["id": "call-rereg-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        reregEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-rereg-online", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expect(reregEngine.agyHookGuards[reregConv]?.isActive == true, "Online re-registration with identical callID must permanently revoke prior-run restored-guard auto-recovery")
    }

    private func checkAgyExternalCommitDuringRetry(_ fixture: AgyGuardFixture) async throws {
        // 10) R12 P1-3: External SQLite commit during SQLITE_BUSY contention MUST NOT be overwritten when lock releases.
        let busyCommitDir = URL(fileURLWithPath: "/tmp/aa-b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: busyCommitDir) }
        let busyCommitEngine = try ApprovalEngine(paths: AppPaths(directory: busyCommitDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { busyCommitEngine.stop() }
        busyCommitEngine.agyPersistenceRetryDelay = 0.03
        busyCommitEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try busyCommitEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(busyCommitEngine)
        let bcSealBefore = try String(contentsOf: busyCommitDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        var bcDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: busyCommitDir).database, &bcDB), SQLITE_OK)
        defer { if let db = bcDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(bcDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = busyCommitEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-bc-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        // While locked, external writer mutates agyHookGuards and COMMITs instead of rolling back!
        let externalMutatedGuards = #"{"\#(fixture.conv2)":{"guardedCalls":{"call-ext-sql":["ext-owner"]},"guardedUntilIdleOwners":[]}}"#
        let escapedMutated = externalMutatedGuards.replacingOccurrences(of: "'", with: "''")
        try expectEqual(sqlite3_exec(bcDB, "UPDATE settings SET value = '\(escapedMutated)' WHERE key = 'agyHookGuards'; COMMIT;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(bcDB); bcDB = nil
        try await waitForRecovery({ busyCommitEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Retry after SQLITE_BUSY must detect external SQLite commit inside BEGIN IMMEDIATE")
        try expectEqual(try AuditStore(path: AppPaths(directory: busyCommitDir).database).strictValue("agyHookGuards"), externalMutatedGuards, "External SQLite commit during contention must be preserved")
        try expectEqual(try String(contentsOf: busyCommitDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), bcSealBefore, "Must never unlink or re-seal over external SQLite commit")
    }

    private func checkAgyDatabaseSwapDuringRetry(_ fixture: AgyGuardFixture) async throws {
        // 11) R12 P1-4: Replacing the DB file itself (new inode) between detached write and re-seal MUST fail closed.
        let swapDir = URL(fileURLWithPath: "/tmp/aa-w-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: swapDir) }
        let swapEngine = try ApprovalEngine(paths: AppPaths(directory: swapDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { swapEngine.stop() }
        swapEngine.agyPersistenceRetryDelay = 0.03
        swapEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try swapEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(swapEngine)
        let swapOnce = AgySealOnceFlag()
        swapEngine.agyBeforeDetachedPersistenceSeal = {
            guard swapOnce.take() else { return }
            let dbPath = AppPaths(directory: swapDir).database
            let tmpPath = dbPath + ".replacement"
            if let replacement = try? AuditStore(path: tmpPath) {
                try? replacement.setValues([
                    "agyApprovalReceipts": "[]",
                    "agyUnconfirmedReceipts": "[]",
                    "agyHookGuards": "{}",
                    "agyHookGuardsInitialized": "true"
                ])
            }
            _ = rename(tmpPath, dbPath)
        }
        var swLockDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: swapDir).database, &swLockDB), SQLITE_OK)
        defer { if let db = swLockDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(swLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = swapEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-swap-race", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = sqlite3_exec(swLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(swLockDB); swLockDB = nil
        try await waitForRecovery({ swapEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Re-seal must detect replaced DB file inode")
        try expectFalse(FileManager.default.fileExists(atPath: swapDir.appendingPathComponent("agy-hook-guard-clean").path), "Must never publish clean seal after DB file inode replacement")
    }

    private func checkAgySynchronousSaveConflict(_ fixture: AgyGuardFixture) throws {
        // 12) R12 P1-5: Normal synchronous save MUST reject and fail closed if legacy `agy-hook-guard-unsaved` marker appears.
        let markerDir = URL(fileURLWithPath: "/tmp/aa-k-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: markerDir) }
        let markerEngine = try ApprovalEngine(paths: AppPaths(directory: markerDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { markerEngine.stop() }
        markerEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try markerEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(markerEngine)
        let sealBeforeMarker = try String(contentsOf: markerDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        try Data("unsaved\n".utf8).write(to: markerDir.appendingPathComponent("agy-hook-guard-unsaved"))
        let markerDecision = markerEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-marker-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(markerDecision, "deny")
        try expectEqual(markerEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Sync save must fail closed when legacy unsaved marker exists")
        try expectEqual(try String(contentsOf: markerDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), sealBeforeMarker)
    }

    private func checkAgyBusyInitialBaseline(_ fixture: AgyGuardFixture) async throws {
        // 13) R12 P2-1: Initial baseline creation hitting SQLite BEGIN IMMEDIATE write lock (while SELECT succeeds!)
        //     must NOT become permanent corruption and must auto-recover via backoff after unlock!
        let initWriteDir = URL(fileURLWithPath: "/tmp/aa-q-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: initWriteDir) }
        let initWritePaths = AppPaths(directory: initWriteDir)
        try initWritePaths.prepare()
        // Hold `.agy-persistence.lock` during init so AuditStore opens cleanly while baseline creation defers to start().
        let iwFileLockFD = open(initWriteDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(iwFileLockFD >= 0)
        try expectEqual(flock(iwFileLockFD, LOCK_EX | LOCK_NB), 0)
        let iwEngine = try ApprovalEngine(paths: initWritePaths, processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { iwEngine.stop() }
        iwEngine.agyPersistenceRetryDelay = 0.03
        iwEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try iwEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(iwEngine)
        _ = flock(iwFileLockFD, LOCK_UN)
        _ = Darwin.close(iwFileLockFD)
        // Now acquire SQLite BEGIN IMMEDIATE on another connection: SELECT succeeds (empty baseline),
        // while baseline creation's BEGIN IMMEDIATE transaction hits SQLITE_BUSY!
        var iwDB: OpaquePointer?
        try expectEqual(sqlite3_open(initWritePaths.database, &iwDB), SQLITE_OK)
        defer { if let db = iwDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(iwDB, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        try iwEngine.start(poll: false)
        try expectFalse(FileManager.default.fileExists(atPath: initWriteDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Transient BEGIN IMMEDIATE contention on baseline init must not leave permanent failure marker")
        try expectEqual(iwEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask")
        _ = sqlite3_exec(iwDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(iwDB); iwDB = nil
        try await waitForRecovery({ iwEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String == "auto_approve" }, "Baseline BEGIN IMMEDIATE contention must auto-recover once SQLite write lock releases")
    }

    private func checkAgyInactiveConversationAge() throws {
        // 14) R12 P2-2 + P2-3: Stale inactive conversations with missing/truncated transcripts (even when directory remains)
        //     are graduated in a single batched save under 200-cap pressure so unrelated conversations stay unblocked.
        let brainRoot = FileManager.default.temporaryDirectory.appendingPathComponent("aa-brain-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: brainRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: brainRoot) }
        let absentConv = UUID().uuidString.lowercased()
        let missingTranscriptConv = UUID().uuidString.lowercased()
        let recentlyDeletedTranscriptConv = UUID().uuidString.lowercased()
        let truncatedTranscriptConv = UUID().uuidString.lowercased()
        let freshTruncatedConv = UUID().uuidString.lowercased()
        let oldDate = Date(timeIntervalSinceNow: -120)
        try FileManager.default.createDirectory(at: brainRoot.appendingPathComponent(missingTranscriptConv), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: brainRoot.appendingPathComponent(missingTranscriptConv).path)
        // R13 P2-2: Old top-level `convDir` whose `logs` directory was JUST modified (transcript recently deleted) must NOT be stale!
        let recentDelConvDir = brainRoot.appendingPathComponent(recentlyDeletedTranscriptConv)
        let recentDelLogsDir = recentDelConvDir.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: recentDelLogsDir, withIntermediateDirectories: true)
        let recentDelFile = recentDelLogsDir.appendingPathComponent("transcript.jsonl")
        try Data("{\"step_index\":1}\n".utf8).write(to: recentDelFile)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: recentDelConvDir.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: recentDelConvDir.appendingPathComponent(".system_generated").path)
        try FileManager.default.removeItem(at: recentDelFile) // updates `logs` mtime to now while `convDir` stays old!
        let truncLogs = brainRoot.appendingPathComponent(truncatedTranscriptConv + "/.system_generated/logs")
        try FileManager.default.createDirectory(at: truncLogs, withIntermediateDirectories: true)
        let truncFile = truncLogs.appendingPathComponent("transcript.jsonl")
        try Data("{\"step_index\":1,\"partial\":true".utf8).write(to: truncFile) // truncated without newline
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: truncFile.path)
        let freshLogs = brainRoot.appendingPathComponent(freshTruncatedConv + "/.system_generated/logs")
        try FileManager.default.createDirectory(at: freshLogs, withIntermediateDirectories: true)
        try Data("{\"step_index\":1,\"partial\":true".utf8).write(to: freshLogs.appendingPathComponent("transcript.jsonl"))
        try expect(AgyTranscript.isConversationStaleInactive(conversation: absentConv, brainRoot: brainRoot, staleAfter: 60))
        try expect(AgyTranscript.isConversationStaleInactive(conversation: missingTranscriptConv, brainRoot: brainRoot, staleAfter: 60))
        try expectFalse(AgyTranscript.isConversationStaleInactive(conversation: recentlyDeletedTranscriptConv, brainRoot: brainRoot, staleAfter: 60), "Recently deleted transcript under old convDir must honor logs dir mtime grace window")
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: recentDelLogsDir.path)
        try expect(AgyTranscript.isConversationStaleInactive(conversation: recentlyDeletedTranscriptConv, brainRoot: brainRoot, staleAfter: 60), "Missing transcript whose logs dir mtime is >= staleAfter must be classified stale")
        try expect(AgyTranscript.isConversationStaleInactive(conversation: truncatedTranscriptConv, brainRoot: brainRoot, staleAfter: 60))
        try expectFalse(AgyTranscript.isConversationStaleInactive(conversation: freshTruncatedConv, brainRoot: brainRoot, staleAfter: 60))
        // R14 P2-3: Sub-second mtime boundary (59.5s elapsed) must NOT be truncated down by tv_sec and treated as >= 60s!
        let boundaryConv = UUID().uuidString.lowercased()
        let boundaryLogs = brainRoot.appendingPathComponent(boundaryConv + "/.system_generated/logs")
        try FileManager.default.createDirectory(at: boundaryLogs, withIntermediateDirectories: true)
        let boundaryFile = boundaryLogs.appendingPathComponent("transcript.jsonl")
        try Data("{\"step_index\":1,\"partial\":true".utf8).write(to: boundaryFile)
        let nowExact = Date()
        try FileManager.default.setAttributes([.modificationDate: nowExact.addingTimeInterval(-59.5)], ofItemAtPath: boundaryFile.path)
        try expectFalse(AgyTranscript.isConversationStaleInactive(conversation: boundaryConv, brainRoot: brainRoot, staleAfter: 60, now: nowExact), "59.5s elapsed must not satisfy 60s stale grace window")
        try expect(AgyTranscript.isConversationStaleInactive(conversation: boundaryConv, brainRoot: brainRoot, staleAfter: 60, now: nowExact.addingTimeInterval(0.6)), "60.1s elapsed must satisfy 60s stale grace window")
    }

    private func checkAgyEmbeddedNULCorruption(_ fixture: AgyGuardFixture) throws {
        // 15) R12 P2-4: Embedded NUL byte corruption in SQLite TEXT row MUST be rejected by strictValue (never truncated by cString).
        let nulDir = URL(fileURLWithPath: "/tmp/aa-n-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: nulDir) }
        let nulSeed = try ApprovalEngine(paths: AppPaths(directory: nulDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        nulSeed.stop()
        var nulDB: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: nulDir).database, &nulDB), SQLITE_OK)
        defer { if let db = nulDB { sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(nulDB, "UPDATE settings SET value = value || CAST(X'00' AS TEXT) || 'corrupt' WHERE key = 'agyApprovalReceipts';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(nulDB); nulDB = nil
        var nulRejected = false
        do { _ = try AuditStore(path: AppPaths(directory: nulDir).database).strictValue("agyApprovalReceipts") }
        catch { nulRejected = true }
        try expect(nulRejected, "strictValue must reject embedded NUL bytes instead of truncating via cString")
        let nulEngine = try ApprovalEngine(paths: AppPaths(directory: nulDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { nulEngine.stop() }
        nulEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try nulEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(nulEngine)
        try expectEqual(nulEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Engine must fail closed on startup when SQLite TEXT row has embedded NUL corruption")
    }

    private func checkAgyHooksDuringStartup(_ fixture: AgyGuardFixture) async throws {
        // 16) R13 P1-1: Online risky hooks arriving DURING init-lock contention recovery MUST be merged into
        //     reloaded DB guards, persisted BEFORE lifting global hold, and permanently revoke restored-guard auto-recovery!
        let initHookDir = URL(fileURLWithPath: "/tmp/aa-h-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: initHookDir) }
        let initHookSeed = try ApprovalEngine(paths: AppPaths(directory: initHookDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        initHookSeed.updateDiscovery(fixture.sessions, records: fixture.records)
        let initHookConv = UUID().uuidString.lowercased()
        _ = initHookSeed.handleAgyHook(try decodeHook("PreToolUse", conversation: initHookConv, extra: [
            "toolCall": ["id": "call-preexisting", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        initHookSeed.stop()
        let ihLockFD = open(initHookDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(ihLockFD >= 0)
        try expectEqual(flock(ihLockFD, LOCK_EX | LOCK_NB), 0)
        let ihEngine = try ApprovalEngine(paths: AppPaths(directory: initHookDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ihEngine.stop() }
        ihEngine.agyPersistenceRetryDelay = 0.03
        ihEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try ihEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ihEngine)
        ihEngine.sessions[fixture.sessionID]?.channel = .hook
        ihEngine.sessions[fixture.sessionID]?.providerID = initHookConv
        ihEngine.agyProcessConversation = { _, _ in initHookConv }
        ihEngine.agyConversationIsTurnIdle = { $0 == initHookConv }
        try ihEngine.start(poll: false)
        // While init recovery is still contended, receive BOTH a brand-new risky call AND a re-registration of call-preexisting!
        let ihNewDecision = ihEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: initHookConv, extra: [
            "toolCall": ["id": "call-during-init-contention", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(ihNewDecision, "deny")
        _ = ihEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: initHookConv, extra: [
            "toolCall": ["id": "call-preexisting", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        // Release contention lock: recovery must merge & persist BOTH guards before lifting global hold!
        _ = flock(ihLockFD, LOCK_UN)
        _ = Darwin.close(ihLockFD)
        try await waitForRecovery({ ihEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String == "auto_approve" }, "Init contention recovery must complete after persisting merged guards")
        try expect(ihEngine.agyHookGuards[initHookConv]?.guardedCalls["call-during-init-contention"]?.contains(fixture.agent.key) == true, "Online risky guard received during init contention must survive reload")
        try expect(ihEngine.agyHookGuards[initHookConv]?.guardedCalls["call-preexisting"]?.contains(fixture.agent.key) == true, "Pre-existing DB guard must survive merge")
        // Verify merged guard was actually persisted to SQLite AND that idle screen cannot clear it (online risky conv!).
        let persistedIHGuards = try AuditStore(path: AppPaths(directory: initHookDir).database).strictValue("agyHookGuards")
        try expect(persistedIHGuards?.contains("call-during-init-contention") == true, "Merged online guard must be persisted to DB before lifting global hold")
        ihEngine.receiveScreen(sessionID: fixture.sessionID, raw: fixture.idleComposerScreen, generation: "gen-ih-idle", source: .itermScreen)
        try await Task.sleep(for: .milliseconds(120))
        try expect(ihEngine.agyHookGuards[initHookConv]?.isActive == true, "Conversation that received online risky hook during init contention must not auto-clear via idle screen")
    }

    private func checkAgyReplacedDatabase(_ fixture: AgyGuardFixture) async throws {
        // 17) R13 P1-2: Detached retry MUST NOT write to a replaced DB inode (even with matching 4 rows) AND MUST NOT
        //     create a brand-new DB file when the original DB path was unlinked!
        let preSwapDir = URL(fileURLWithPath: "/tmp/aa-v-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preSwapDir) }
        let preSwapEngine = try ApprovalEngine(paths: AppPaths(directory: preSwapDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { preSwapEngine.stop() }
        preSwapEngine.agyPersistenceRetryDelay = 0.03
        preSwapEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try preSwapEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(preSwapEngine)
        let preSwapDBPath = AppPaths(directory: preSwapDir).database
        let preSwapOnce = AgySealOnceFlag()
        preSwapEngine.agyBeforeDetachedPersistenceWrite = {
            guard preSwapOnce.take() else { return }
            let clonePath = preSwapDBPath + ".clone"
            if let cloneStore = try? AuditStore(path: clonePath) {
                try? cloneStore.setValues([
                    "agyApprovalReceipts": "[]",
                    "agyUnconfirmedReceipts": "[]",
                    "agyHookGuards": "{}",
                    "agyHookGuardsInitialized": "true"
                ])
            }
            _ = rename(clonePath, preSwapDBPath)
        }
        var psLockDB: OpaquePointer?
        try expectEqual(sqlite3_open(preSwapDBPath, &psLockDB), SQLITE_OK)
        defer { if let db = psLockDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(psLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = preSwapEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-preswap", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = sqlite3_exec(psLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(psLockDB); psLockDB = nil
        try await waitForRecovery({ preSwapEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Detached retry must reject replaced DB inode before opening/writing")
        // Verify the replacement DB was NEVER written to by detached retry!
        try expectEqual(try AuditStore(path: preSwapDBPath, readOnly: true).strictValue("agyHookGuards"), "{}", "Detached retry must never mutate a replaced DB file")
        try expectEqual(preSwapEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Replaced DB inode must keep engine fail-closed")

        // 17b) Missing DB path before detached retry must NOT create a fresh DB file!
        let missingDBDir = URL(fileURLWithPath: "/tmp/aa-d-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: missingDBDir) }
        let missingDBEngine = try ApprovalEngine(paths: AppPaths(directory: missingDBDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { missingDBEngine.stop() }
        missingDBEngine.agyPersistenceRetryDelay = 0.03
        missingDBEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try missingDBEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(missingDBEngine)
        let missingDBPath = AppPaths(directory: missingDBDir).database
        let missingDBOnce = AgySealOnceFlag()
        missingDBEngine.agyBeforeDetachedPersistenceWrite = {
            guard missingDBOnce.take() else { return }
            _ = unlink(missingDBPath)
        }
        var mdLockDB: OpaquePointer?
        try expectEqual(sqlite3_open(missingDBPath, &mdLockDB), SQLITE_OK)
        defer { if let db = mdLockDB { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(mdLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = missingDBEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-missingdb", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = sqlite3_exec(mdLockDB, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(mdLockDB); mdLockDB = nil
        try await waitForRecovery({ missingDBEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Detached retry must fail closed when original DB path is unlinked")
        try expectFalse(FileManager.default.fileExists(atPath: missingDBPath), "Detached retry must never recreate an unlinked DB file via SQLITE_OPEN_CREATE")
    }

    private func checkAgySealPublication() throws {
        // 18) R13 P1-3: `sealAgyValuesIfMatching` refuses to publish a clean seal when an external SQLite commit
        //     mutated rows between COMMIT and seal publication (and respects BEGIN IMMEDIATE write lock).
        let sealLockDir = URL(fileURLWithPath: "/tmp/aa-c-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: sealLockDir) }
        try AppPaths(directory: sealLockDir).prepare()
        let sealLockStore = try AuditStore(path: AppPaths(directory: sealLockDir).database)
        let sealLockStoreID = UUID().uuidString
        let sealLockNonce = UUID().uuidString
        try sealLockStore.setValues([
            "agyStoreID": sealLockStoreID,
            "agyWriteNonce": sealLockNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": "[]",
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        var publishedSealCount = 0
        let mismatchOutcome = try sealLockStore.sealAgyValuesIfMatching(
            expectedStoreID: sealLockStoreID,
            expectedNonce: sealLockNonce,
            expectedDigest: "stale-digest",
            digestBuilder: { ApprovalEngine.agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) },
            verifyExternalMarkers: { true },
            publishSeal: { publishedSealCount += 1 },
            verifyMarkersAfterSeal: { true },
            rollbackSealOnConflict: {}
        )
        try expectEqual(mismatchOutcome, .conflict, "sealAgyValuesIfMatching must reject external commit before seal publication")
        try expectEqual(publishedSealCount, 0)
        // R14 P1-5: If a failure marker appears right during seal publication (`verifyMarkersAfterSeal == false`),
        // the seal must be immediately rolled back and `.conflict` returned!
        let validSealDigest = ApprovalEngine.agyCleanSealDigest(storeID: sealLockStoreID, writeNonce: sealLockNonce, completed: "[]", unconfirmed: "[]", guards: "{}")
        var rolledBackAfterMarker = false
        let markerRaceOutcome = try sealLockStore.sealAgyValuesIfMatching(
            expectedStoreID: sealLockStoreID,
            expectedNonce: sealLockNonce,
            expectedDigest: validSealDigest,
            digestBuilder: { ApprovalEngine.agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) },
            verifyExternalMarkers: { true },
            publishSeal: { publishedSealCount += 1 },
            verifyMarkersAfterSeal: { false },
            rollbackSealOnConflict: { rolledBackAfterMarker = true }
        )
        try expectEqual(markerRaceOutcome, .conflict, "Failure marker appearing during seal publication must return .conflict")
        try expect(rolledBackAfterMarker, "Failure marker appearing during seal publication must roll back newly written seal")
    }

    private func checkAgyDiscoveryReadiness(_ fixture: AgyGuardFixture) async throws {
        // 19) R13 P1-4 + R14 P1-4: Before first discovery succeeds OR while ANY live agy process has no known
        //     conversation ID, stale-inactive graduation MUST NOT fire even at the 200 cap; once every live agy
        //     session is identified while still at >=200, inactive stale convs batch-graduate!
        let preDiscDir = URL(fileURLWithPath: "/tmp/aa-t-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preDiscDir) }
        let preDiscPaths = AppPaths(directory: preDiscDir)
        try preDiscPaths.prepare()
        let liveBeforeDiscConv = UUID().uuidString.lowercased()
        let deadStaleConvs = (0..<199).map { _ in UUID().uuidString.lowercased() }
        let preDiscUnconfirmed = ["agy:\(liveBeforeDiscConv):1:0"] + deadStaleConvs.map { "agy:\($0):1:0" }
        let preDiscUnconfirmedJSON = String(decoding: try JSONEncoder().encode(preDiscUnconfirmed), as: UTF8.self)
        let preDiscStoreID = UUID().uuidString
        let preDiscNonce = UUID().uuidString
        let preDiscSeal = ApprovalEngine.agyCleanSealDigest(storeID: preDiscStoreID, writeNonce: preDiscNonce, completed: "[]", unconfirmed: preDiscUnconfirmedJSON, guards: "{}")
        try AuditStore(path: preDiscPaths.database).setValues([
            "agyStoreID": preDiscStoreID,
            "agyWriteNonce": preDiscNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": preDiscUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(preDiscSeal.utf8).write(to: preDiscDir.appendingPathComponent("agy-hook-guard-clean"))
        let preDiscEngine = try ApprovalEngine(paths: preDiscPaths, processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { preDiscEngine.stop() }
        preDiscEngine.agyCompletedStepBound = { _ in nil }
        preDiscEngine.agyConversationStaleInactive = { _ in true } // Even if disk reports all stale!
        try preDiscEngine.start(poll: false) // NOTE: NO updateDiscovery() has succeeded yet!
        try await Task.sleep(for: .milliseconds(150))
        let unconfirmedBeforeDisc = try AuditStore(path: preDiscPaths.database).strictValue("agyUnconfirmedReceipts")
        try expect(unconfirmedBeforeDisc?.contains(liveBeforeDiscConv) == true, "Before first discovery succeeds, stale-inactive graduation must never move live receipts to completed FIFO")
        // R14 P1-4: Discovery runs with an UNIDENTIFIED live agy session (`providerID == nil`, no `agyIDs`, no `agyEvents`) -> MUST STILL hold stale-inactive graduation!
        var unidentifiedPreDiscSession = fixture.sessions[0]
        unidentifiedPreDiscSession.providerID = nil
        preDiscEngine.updateDiscovery([unidentifiedPreDiscSession], records: fixture.records)
        try await Task.sleep(for: .milliseconds(150))
        let unconfirmedWhileUnidentified = try AuditStore(path: preDiscPaths.database).strictValue("agyUnconfirmedReceipts")
        try expect(unconfirmedWhileUnidentified?.contains(liveBeforeDiscConv) == true, "While a live agy process lacks a conversation ID, stale-inactive graduation must stay held")
        // Now discovery identifies `liveBeforeDiscConv`: ONLY the 199 dead stale convs graduate in one batch!
        var activePreDiscSession = fixture.sessions[0]
        activePreDiscSession.providerID = liveBeforeDiscConv
        preDiscEngine.updateDiscovery([activePreDiscSession], records: fixture.records, agyIDs: [activePreDiscSession.id: liveBeforeDiscConv])
        try await waitForRecovery({
            guard let rawVal = try? AuditStore(path: preDiscPaths.database).strictValue("agyUnconfirmedReceipts"),
                  let arr = try? JSONDecoder().decode([String].self, from: Data(rawVal.utf8)) else { return false }
            return arr == ["agy:\(liveBeforeDiscConv):1:0"]
        }, "After discovery identifies all live agy sessions at 200 cap, inactive stale convs must batch-graduate while preserving the active conversation")
    }

    private func checkAgyStopDuringStartup(_ fixture: AgyGuardFixture) throws {
        // 20) R14 P1-2: Stopping DURING init contention after receiving a risky hook MUST leave on-disk fail-closed
        //     sentinel so the next engine startup fails closed instead of silently losing the risky guard!
        let ihStopDir = URL(fileURLWithPath: "/tmp/aa-p2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: ihStopDir) }
        let ihStopSeed = try ApprovalEngine(paths: AppPaths(directory: ihStopDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        ihStopSeed.stop()
        let ihStopLockFD = open(ihStopDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(ihStopLockFD >= 0)
        try expectEqual(flock(ihStopLockFD, LOCK_EX | LOCK_NB), 0)
        let ihStopEngine = try ApprovalEngine(paths: AppPaths(directory: ihStopDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        ihStopEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try ihStopEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ihStopEngine)
        try ihStopEngine.start(poll: false)
        _ = ihStopEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-lost-on-stop", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        // Stop BEFORE init contention releases!
        ihStopEngine.stop()
        _ = flock(ihStopLockFD, LOCK_UN)
        _ = Darwin.close(ihStopLockFD)
        // Next startup MUST see the init-pending failure marker and fail closed!
        let ihStopRestart = try ApprovalEngine(paths: AppPaths(directory: ihStopDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ihStopRestart.stop() }
        ihStopRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try ihStopRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ihStopRestart)
        try expectEqual(ihStopRestart.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Restart after stopping during init contention with pending risky hook must fail closed")
    }

    private func checkAgyOrderedCompletionReplay(_ fixture: AgyGuardFixture) async throws {
        // 21) R14 P2-2: Ordered replay of completion hook (`PostToolUse`) received DURING init contention clears
        //     matching persisted DB guard and removes our own init-pending sentinel on recovery!
        let ihOrdDir = URL(fileURLWithPath: "/tmp/aa-p3-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: ihOrdDir) }
        let ihOrdSeed = try ApprovalEngine(paths: AppPaths(directory: ihOrdDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        ihOrdSeed.updateDiscovery(fixture.sessions, records: fixture.records)
        let ihOrdConv = UUID().uuidString.lowercased()
        _ = ihOrdSeed.handleAgyHook(try decodeHook("PreToolUse", conversation: ihOrdConv, extra: [
            "toolCall": ["id": "call-ord-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        ihOrdSeed.stop()
        let ihOrdLockFD = open(ihOrdDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(ihOrdLockFD >= 0)
        try expectEqual(flock(ihOrdLockFD, LOCK_EX | LOCK_NB), 0)
        let ihOrdEngine = try ApprovalEngine(paths: AppPaths(directory: ihOrdDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ihOrdEngine.stop() }
        ihOrdEngine.agyPersistenceRetryDelay = 0.03
        ihOrdEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try ihOrdEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ihOrdEngine)
        try ihOrdEngine.start(poll: false)
        // During init contention: re-register call-ord-1, THEN complete it with PostToolUse from the same sender!
        _ = ihOrdEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: ihOrdConv, extra: [
            "toolCall": ["id": "call-ord-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = ihOrdEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: ihOrdConv, extra: [
            "toolCall": ["id": "call-ord-1", "name": "run_command"]
        ]), from: fixture.agent)
        _ = flock(ihOrdLockFD, LOCK_UN)
        _ = Darwin.close(ihOrdLockFD)
        try await waitForRecovery({ ihOrdEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String == "auto_approve" }, "Ordered replay during init recovery must clear completed guard and lift global hold")
        try expectNil(ihOrdEngine.agyHookGuards[ihOrdConv], "Ordered replay of PostToolUse during init contention must clear persisted DB guard")
        try expectFalse(FileManager.default.fileExists(atPath: ihOrdDir.appendingPathComponent("agy-hook-guard-init-pending").path), "Own init-pending sentinel must be removed once recovery completes")
        try expectFalse(FileManager.default.fileExists(atPath: ihOrdDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Permanent failure marker must remain absent after clean recovery")
    }

    private func checkAgyStartupSentinelFailure(_ fixture: AgyGuardFixture) throws {
        // 22) R15 P1-1: Init-pending sentinel creation failure (e.g. chmod 500 directory) MUST durably
        //     invalidate SQLite (`agyHookGuardsInitialized = "dirty"`) so restart fails closed after chmod 700!
        //     Also verify fresh-DB mid-contention risky hook + stop() leaves fail-closed state on restart.
        let roInitDir = URL(fileURLWithPath: "/tmp/aa-r1-\(UUID().uuidString.prefix(8))")
        defer {
            _ = chmod(roInitDir.path, 0o700)
            try? FileManager.default.removeItem(at: roInitDir)
        }
        let roInitSeed = try ApprovalEngine(paths: AppPaths(directory: roInitDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        roInitSeed.stop()
        let roInitLockFD = open(roInitDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(roInitLockFD >= 0)
        try expectEqual(flock(roInitLockFD, LOCK_EX | LOCK_NB), 0)
        let roInitEngine = try ApprovalEngine(paths: AppPaths(directory: roInitDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        roInitEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try roInitEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(roInitEngine)
        try roInitEngine.start(poll: false)
        try expectEqual(chmod(roInitDir.path, 0o500), 0)
        let roInitDeny = roInitEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-ro-init", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(roInitDeny, "deny")
        roInitEngine.stop()
        _ = flock(roInitLockFD, LOCK_UN)
        _ = Darwin.close(roInitLockFD)
        try expectEqual(chmod(roInitDir.path, 0o700), 0)
        let roOwnerSlot = try String(contentsOf: roInitDir.appendingPathComponent(".agy-owner.lock"), encoding: .utf8)
        try expectFalse(roOwnerSlot.hasPrefix("clean\n"), "Sentinel creation failure under read-only dir must leave owner slot non-clean without mutating SQLite")
        try expectEqual(try AuditStore(path: AppPaths(directory: roInitDir).database, readOnly: true).strictValue("agyHookGuardsInitialized"), "true", "Durable invalidation must not mutate SQLite settings rows directly")
        let roInitRestart = try ApprovalEngine(paths: AppPaths(directory: roInitDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { roInitRestart.stop() }
        roInitRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try roInitRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(roInitRestart)
        try expectEqual(roInitRestart.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Restart after chmod-500 init sentinel creation failure must fail closed")

        // 22b) Fresh DB (uninitialized) + init contention + risky hook + stop() -> restart fails closed!
        let freshStopDir = URL(fileURLWithPath: "/tmp/aa-r2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: freshStopDir) }
        try AppPaths(directory: freshStopDir).prepare()
        let freshStopLockFD = open(freshStopDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(freshStopLockFD >= 0)
        try expectEqual(flock(freshStopLockFD, LOCK_EX | LOCK_NB), 0)
        let freshStopEngine = try ApprovalEngine(paths: AppPaths(directory: freshStopDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        freshStopEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try freshStopEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(freshStopEngine)
        try freshStopEngine.start(poll: false)
        _ = freshStopEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-fresh-stop", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        freshStopEngine.stop()
        _ = flock(freshStopLockFD, LOCK_UN)
        _ = Darwin.close(freshStopLockFD)
        let freshStopRestart = try ApprovalEngine(paths: AppPaths(directory: freshStopDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { freshStopRestart.stop() }
        freshStopRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try freshStopRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(freshStopRestart)
        try expectEqual(freshStopRestart.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Fresh DB restart after mid-contention risky hook + stop must fail closed")
    }

    private func checkAgyManagedSessionFreshness(_ fixture: AgyGuardFixture) throws {
        // 23) R15 P1-2: Registered managed `agy` session observed at T2 MUST NOT be marked ended by a stale
        //     async discovery snapshot captured at T1 < T2; sibling PostToolUse on same callID cannot clear its guard!
        let staleRegDir = URL(fileURLWithPath: "/tmp/aa-r3-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: staleRegDir) }
        let staleRegEngine = try ApprovalEngine(paths: AppPaths(directory: staleRegDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { staleRegEngine.stop() }
        let regT1 = ProcessInfo.processInfo.systemUptime - 5.0
        let staleRegConv = UUID().uuidString.lowercased()
        let siblingRec = ProcessDiscovery.parse("9302 1 ttys031 9302 9302 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let siblingSess = AgentSession(id: siblingRec.key, agent: .agy, pid: siblingRec.pid, started: siblingRec.started, tty: "/dev/ttys031", cwd: "/tmp/proj", terminal: .iterm)
        staleRegEngine.updateDiscovery([fixture.sessions[0], siblingSess], records: [fixture.agent, siblingRec], agyIDs: [fixture.sessionID: staleRegConv, siblingSess.id: staleRegConv])
        _ = staleRegEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: staleRegConv, extra: [
            "toolCall": ["id": "call-stale-reg", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        _ = staleRegEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: staleRegConv, extra: [
            "toolCall": ["id": "call-stale-reg", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: siblingRec)
        // Stale snapshot from T1 (before `fixture.agent` was registered!) omits `fixture.agent`:
        staleRegEngine.updateDiscovery([siblingSess], records: [siblingRec], agyIDs: [siblingSess.id: staleRegConv], capturedUptime: regT1)
        try expect(staleRegEngine.sessions[fixture.sessionID]?.phase != .ended, "Registered agy session newer than stale capturedUptime must not be marked ended")
        _ = staleRegEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: staleRegConv, extra: [
            "toolCall": ["id": "call-stale-reg", "name": "run_command"]
        ]), from: siblingRec)
        try expect(staleRegEngine.agyHookGuards[staleRegConv]?.isActive == true, "Sibling PostToolUse must not clear guard of live session protected from stale snapshot")
    }

    private func checkAgyNestedProcesses(_ fixture: AgyGuardFixture) async throws {
        // 24) R15 P1-3: Nested `agy` process on same TTY as an ancestor agent (in `records` but excluded from
        //     `ProcessDiscovery.sessions`) MUST block both 200-cap stale-inactive graduation AND idle Stop
        //     full-conversation receipt graduation while its conversation ID is unknown!
        let nestedDir = URL(fileURLWithPath: "/tmp/aa-r4-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: nestedDir) }
        let nestedPaths = AppPaths(directory: nestedDir)
        try nestedPaths.prepare()
        let nestedConvA = UUID().uuidString.lowercased()
        let nestedConvB = UUID().uuidString.lowercased()
        let nestedDeadConvs = (0..<199).map { _ in UUID().uuidString.lowercased() }
        let nestedUnconfirmed = ["agy:\(nestedConvA):1:0"] + nestedDeadConvs.map { "agy:\($0):1:0" }
        let nestedUnconfirmedJSON = String(decoding: try JSONEncoder().encode(nestedUnconfirmed), as: UTF8.self)
        let nestedStoreID = UUID().uuidString
        let nestedNonce = UUID().uuidString
        let nestedSeal = ApprovalEngine.agyCleanSealDigest(storeID: nestedStoreID, writeNonce: nestedNonce, completed: "[]", unconfirmed: nestedUnconfirmedJSON, guards: "{}")
        try AuditStore(path: nestedPaths.database).setValues([
            "agyStoreID": nestedStoreID,
            "agyWriteNonce": nestedNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": nestedUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(nestedSeal.utf8).write(to: nestedDir.appendingPathComponent("agy-hook-guard-clean"))
        let nestedAllRecords = ProcessDiscovery.parse("""
        9401 1 ttys040 9401 9401 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        9402 9401 ttys040 9402 9402 Mon Jun 2 10:00:05 2025 /opt/homebrew/bin/agy
        """)
        let parentAgentRec = nestedAllRecords[0]
        let nestedAgyRec = nestedAllRecords[1]
        let nestedManagedSessions = ProcessDiscovery.sessions(nestedAllRecords)
        try expectEqual(nestedManagedSessions.count, 1, "Nested agy on same TTY must be excluded from managed sessions")
        let nestedEngine = try ApprovalEngine(paths: nestedPaths, processReader: { nestedAllRecords }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { nestedEngine.stop() }
        nestedEngine.agyCompletedStepBound = { _ -> Int? in nil }
        nestedEngine.agyConversationStaleInactive = { _ -> Bool in true }
        try nestedEngine.start(poll: false)
        // Parent is identified (`nestedConvA`), nested child is UNIDENTIFIED -> MUST hold both 200-cap AND idle Stop!
        nestedEngine.updateDiscovery(nestedManagedSessions, records: nestedAllRecords, agyIDs: [parentAgentRec.key: nestedConvA])
        try await Task.sleep(for: .milliseconds(150))
        let unconfirmedWithNestedUnknown = try AuditStore(path: nestedPaths.database).strictValue("agyUnconfirmedReceipts")
        try expect(unconfirmedWithNestedUnknown?.contains(nestedDeadConvs[0]) == true, "Unidentified nested agy process must hold 200-cap stale-inactive graduation")
        _ = nestedEngine.handleAgyHook(try decodeHook("Stop", conversation: nestedConvA, extra: ["fullyIdle": true]), from: parentAgentRec)
        let unconfirmedAfterStopNestedUnknown = try AuditStore(path: nestedPaths.database).strictValue("agyUnconfirmedReceipts")
        try expect(unconfirmedAfterStopNestedUnknown?.contains(nestedConvA) == true, "Idle Stop must not graduate conversation while an unidentified nested agy process is alive")
        // Now nested child is identified with DIFFERENT conversation `nestedConvB` -> 199 dead convs graduate, and Stop graduates nestedConvA!
        nestedEngine.updateDiscovery(nestedManagedSessions, records: nestedAllRecords, agyIDs: [parentAgentRec.key: nestedConvA, nestedAgyRec.key: nestedConvB])
        try await waitForRecovery({
            guard let rawVal = try? AuditStore(path: nestedPaths.database).strictValue("agyUnconfirmedReceipts"),
                  let arr = try? JSONDecoder().decode([String].self, from: Data(rawVal.utf8)) else { return false }
            return arr == ["agy:\(nestedConvA):1:0"]
        }, "Once nested agy is identified, inactive stale convs must batch-graduate")
        _ = nestedEngine.handleAgyHook(try decodeHook("Stop", conversation: nestedConvA, extra: ["fullyIdle": true]), from: parentAgentRec)
        try expectEqual(try AuditStore(path: nestedPaths.database).strictValue("agyUnconfirmedReceipts"), "[]", "Idle Stop must graduate conversation once nested agy is proven on a different conversation")
    }

    private func checkAgyConcurrentOwnerStartup(_ fixture: AgyGuardFixture) async throws {
        // 25) R15 P1-4: Second engine `init` while Engine 1 holds `.agy-owner.lock` MUST NOT write failure markers
        //     or touch Engine 1's clean seal; AND permanent `agy-hook-guard-unsaved` is never removed by init recovery!
        let ownerIsoDir = URL(fileURLWithPath: "/tmp/aa-r5-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: ownerIsoDir) }
        try AppPaths(directory: ownerIsoDir).prepare()
        let ownerPrimary = try ApprovalEngine(paths: AppPaths(directory: ownerIsoDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ownerPrimary.stop() }
        try ownerPrimary.start(poll: false)
        let primarySealBefore = try String(contentsOf: ownerIsoDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        let ownerSecondary = try ApprovalEngine(paths: AppPaths(directory: ownerIsoDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        ownerSecondary.stop()
        try expectFalse(FileManager.default.fileExists(atPath: ownerIsoDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Secondary init while primary holds owner lock must never create failure marker")
        try expectEqual(try String(contentsOf: ownerIsoDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), primarySealBefore, "Secondary init must preserve primary clean seal")
        // Permanent `agy-hook-guard-unsaved` coexisting with `agy-hook-guard-init-pending` must never be cleared:
        let dualMarkerDir = URL(fileURLWithPath: "/tmp/aa-r5b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dualMarkerDir) }
        let dualSeed = try ApprovalEngine(paths: AppPaths(directory: dualMarkerDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        dualSeed.stop()
        let dualLockFD = open(dualMarkerDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(dualLockFD >= 0)
        try expectEqual(flock(dualLockFD, LOCK_EX | LOCK_NB), 0)
        let dualEngine = try ApprovalEngine(paths: AppPaths(directory: dualMarkerDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { dualEngine.stop() }
        dualEngine.agyPersistenceRetryDelay = 0.03
        dualEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try dualEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(dualEngine)
        try dualEngine.start(poll: false)
        _ = dualEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-dual-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        try expect(FileManager.default.fileExists(atPath: dualMarkerDir.appendingPathComponent("agy-hook-guard-init-pending").path))
        // Inject permanent failure marker alongside init-pending marker:
        try Data("permanent_failure\n".utf8).write(to: dualMarkerDir.appendingPathComponent("agy-hook-guard-unsaved"))
        _ = flock(dualLockFD, LOCK_UN)
        _ = Darwin.close(dualLockFD)
        try await Task.sleep(for: .milliseconds(150))
        try expect(FileManager.default.fileExists(atPath: dualMarkerDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Permanent failure marker must never be deleted by init-pending recovery")
        try expectEqual(dualEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Permanent failure marker alongside init-pending must force fail-closed")
    }

    private func checkAgyCompletionSnapshot(_ fixture: AgyGuardFixture) async throws {
        // 26) R15 P1-5: Replayed `.clearCall` from init contention MUST use the arrival-time `endedOwnersSnapshot`,
        //     never clearing a sibling that exited AFTER the PostToolUse hook arrived!
        let snapDir = URL(fileURLWithPath: "/tmp/aa-r6-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: snapDir) }
        let snapConv = UUID().uuidString.lowercased()
        let snapRecords = ProcessDiscovery.parse("""
        9601 1 ttys060 9601 9601 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        9602 1 ttys061 9602 9602 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        """)
        let snapSibA = snapRecords[0]
        let snapSibB = snapRecords[1]
        let snapSessA = AgentSession(id: snapSibA.key, agent: .agy, pid: snapSibA.pid, started: snapSibA.started, tty: "/dev/ttys060", cwd: "/tmp/proj", terminal: .iterm)
        let snapSessB = AgentSession(id: snapSibB.key, agent: .agy, pid: snapSibB.pid, started: snapSibB.started, tty: "/dev/ttys061", cwd: "/tmp/proj", terminal: .iterm)
        let snapSeed = try ApprovalEngine(paths: AppPaths(directory: snapDir), processReader: { [snapSibA, snapSibB] }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        snapSeed.updateDiscovery([snapSessA, snapSessB], records: [snapSibA, snapSibB])
        _ = snapSeed.handleAgyHook(try decodeHook("PreToolUse", conversation: snapConv, extra: [
            "toolCall": ["id": "call-shared-snap", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: snapSibA)
        _ = snapSeed.handleAgyHook(try decodeHook("PreToolUse", conversation: snapConv, extra: [
            "toolCall": ["id": "call-shared-snap", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: snapSibB)
        snapSeed.stop()
        let snapLockFD = open(snapDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(snapLockFD >= 0)
        try expectEqual(flock(snapLockFD, LOCK_EX | LOCK_NB), 0)
        let snapEngine = try ApprovalEngine(paths: AppPaths(directory: snapDir), processReader: { [snapSibA, snapSibB] }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { snapEngine.stop() }
        snapEngine.agyPersistenceRetryDelay = 0.03
        snapEngine.updateDiscovery([snapSessA, snapSessB], records: [snapSibA, snapSibB])
        try snapEngine.start(poll: false)
        // While sibB is STILL ALIVE, sibA sends PostToolUse for shared callID during init contention:
        _ = snapEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: snapConv, extra: [
            "toolCall": ["id": "call-shared-snap", "name": "run_command"]
        ]), from: snapSibA)
        // AFTER sibA's PostToolUse arrived, sibB exits:
        snapEngine.updateDiscovery([snapSessA], records: [snapSibA])
        // Now release init contention: replay must clear ONLY sibA, preserving sibB's unresolved guard!
        _ = flock(snapLockFD, LOCK_UN)
        _ = Darwin.close(snapLockFD)
        try await waitForRecovery({ snapEngine.agyHookGuards[snapConv]?.guardedCalls["call-shared-snap"] == Set([snapSibB.key]) }, "Replayed PostToolUse must use arrival-time endedOwnersSnapshot and keep sibB guarded")
    }

    private func checkAgyLiveGenerationChange(_ fixture: AgyGuardFixture) async throws {
        // 27) R15 P1-6 (live retry): Staying alive when post-init `.agy-persistence.lock` clears MUST
        //     recover via background retry, verify DB == D0, and publish fresh clean seal D1!
        let lockRetryDir = URL(fileURLWithPath: "/tmp/aa-r7-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: lockRetryDir) }
        let lockRetryEngine = try ApprovalEngine(paths: AppPaths(directory: lockRetryDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { lockRetryEngine.stop() }
        lockRetryEngine.agyPersistenceRetryDelay = 0.03
        lockRetryEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try lockRetryEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(lockRetryEngine)
        try lockRetryEngine.start(poll: false)
        let lrSealBefore = try String(contentsOf: lockRetryDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        let lrFD = open(lockRetryDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(lrFD >= 0)
        try expectEqual(flock(lrFD, LOCK_EX | LOCK_NB), 0)
        _ = lockRetryEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-lr-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        try expectEqual(try String(contentsOf: lockRetryDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), lrSealBefore, "Post-init lock contention must keep clean seal untouched until lock is held")
        _ = flock(lrFD, LOCK_UN)
        _ = Darwin.close(lrFD)
        try await waitForRecovery({
            guard let updated = try? String(contentsOf: lockRetryDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8) else { return false }
            return updated != lrSealBefore
        }, "Live engine must recover and re-seal once post-init file lock releases")
        let lrDB = try AuditStore(path: AppPaths(directory: lockRetryDir).database, readOnly: true)
        let lrGuards = try lrDB.strictValue("agyHookGuards")
        try expect(lrGuards?.contains("call-lr-1") == true, "Re-sealed DB after post-init lock contention must persist call-lr-1 guard")
        let lrSeal = try String(contentsOf: lockRetryDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        let lrExpectedSeal = ApprovalEngine.agyCleanSealDigest(
            storeID: try lrDB.strictValue("agyStoreID") ?? "",
            writeNonce: try lrDB.strictValue("agyWriteNonce") ?? "",
            completed: try lrDB.strictValue("agyApprovalReceipts") ?? "",
            unconfirmed: try lrDB.strictValue("agyUnconfirmedReceipts") ?? "",
            guards: lrGuards ?? ""
        )
        try expectEqual(lrSeal, lrExpectedSeal, "Re-sealed clean seal must match persisted call-lr-1 generation")
    }

    private func checkAgyPublicStoreInitialization() throws {
        // 28) R15 P2-1 + P2-2: Public `AuditStore.init` preserves full non-agy compatibility (`:memory:`,
        //     empty temp path `""`, symlinked DB path) AND never drops another same-process SQLite connection's lock!
        let memStore = try AuditStore(path: ":memory:")
        try memStore.set("compatKey", "memory-ok")
        try expectEqual(memStore.value("compatKey"), "memory-ok", "AuditStore(:memory:) must remain fully functional")
        let tempStore = try AuditStore(path: "")
        try tempStore.set("compatKey", "temp-ok")
        try expectEqual(tempStore.value("compatKey"), "temp-ok", "AuditStore(\"\") temporary DB must remain fully functional")
        let symDir = URL(fileURLWithPath: "/tmp/aa-r8-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: symDir) }
        try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
        let realDB = symDir.appendingPathComponent("real.sqlite")
        let linkDB = symDir.appendingPathComponent("link.sqlite")
        _ = try AuditStore(path: realDB.path)
        try FileManager.default.createSymbolicLink(at: linkDB, withDestinationURL: realDB)
        let symStore = try AuditStore(path: linkDB.path)
        try symStore.set("symKey", "symlink-ok")
        try expectEqual(try AuditStore(path: realDB.path, readOnly: true).value("symKey"), "symlink-ok", "AuditStore must preserve symlinked DB compatibility")
        // Verify same-process SQLite connection lock preservation (no raw POSIX close):
        var heldConn: OpaquePointer?
        try expectEqual(sqlite3_open(realDB.path, &heldConn), SQLITE_OK)
        defer { if let db = heldConn { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(heldConn, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        do {
            let transientStore = try AuditStore(path: realDB.path, readOnly: true)
            _ = transientStore.value("symKey")
        }
        var probeWriter: OpaquePointer?
        try expectEqual(sqlite3_open(realDB.path, &probeWriter), SQLITE_OK)
        defer { if let db = probeWriter { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        sqlite3_busy_timeout(probeWriter, 0)
        let lockProbeRC = sqlite3_exec(probeWriter, "BEGIN IMMEDIATE;", nil, nil, nil)
        try expect(lockProbeRC == SQLITE_BUSY || lockProbeRC == SQLITE_LOCKED, "Opening/closing AuditStore must never release another same-process SQLite connection's lock")
    }

    private func checkAgyCompletionOverflow(_ fixture: AgyGuardFixture) async throws {
        // 29) R15 P2-3: Sustained init contention with >512 completion hooks MUST bound pending op log and
        //     escalate cleanly to fail-closed manual hold without unbounded memory or MainActor stall!
        let capOpDir = URL(fileURLWithPath: "/tmp/aa-r9-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: capOpDir) }
        let capOpSeed = try ApprovalEngine(paths: AppPaths(directory: capOpDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        capOpSeed.stop()
        let capOpLockFD = open(capOpDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(capOpLockFD >= 0)
        try expectEqual(flock(capOpLockFD, LOCK_EX | LOCK_NB), 0)
        let capOpEngine = try ApprovalEngine(paths: AppPaths(directory: capOpDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { capOpEngine.stop() }
        capOpEngine.agyPersistenceRetryDelay = 0.03
        capOpEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try capOpEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(capOpEngine)
        try capOpEngine.start(poll: false)
        for idx in 0..<520 {
            _ = capOpEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: fixture.conv1, extra: [
                "toolCall": ["id": "call-cap-\(idx)", "name": "run_command"]
            ]), from: fixture.agent)
        }
        _ = flock(capOpLockFD, LOCK_UN)
        _ = Darwin.close(capOpLockFD)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(capOpEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Exceeding init-contention op cap must escalate cleanly to fail-closed manual hold")
        // R16 P2-5: Subsequent risky hooks across distinct conversations after cap overflow MUST NOT grow
        // `agyHookGuards` in memory while continuing to fail closed (`deny`).
        for idx in 0..<50 {
            let overflowConv = UUID().uuidString.lowercased()
            let dec = capOpEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: overflowConv, extra: [
                "toolCall": ["id": "call-overflow-\(idx)", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
            ]), from: fixture.agent)["decision"] as? String
            try expectEqual(dec, "deny")
        }
        try expect(capOpEngine.agyHookGuards.isEmpty, "Once permanently fail-closed after cap overflow, agyHookGuards must not grow in memory")
    }

    private func checkAgyPersistentFailureMarker(_ fixture: AgyGuardFixture) throws {
        // 30) R16 P1-1: Even when BOTH directory (`chmod 500`) AND SQLite (`BEGIN EXCLUSIVE`) are blocked
        //     simultaneously during init contention + `stop()`, pre-allocated `.agy-owner.lock` in-place
        //     `"dirty\n"` write guarantees the next process fails closed after permissions & locks clear!
        let allBlockedDir = URL(fileURLWithPath: "/tmp/aa-s1-\(UUID().uuidString.prefix(8))")
        defer {
            _ = chmod(allBlockedDir.path, 0o700)
            try? FileManager.default.removeItem(at: allBlockedDir)
        }
        let abSeed = try ApprovalEngine(paths: AppPaths(directory: allBlockedDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        abSeed.stop()
        let abLockFD = open(allBlockedDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(abLockFD >= 0)
        try expectEqual(flock(abLockFD, LOCK_EX | LOCK_NB), 0)
        let abEngine = try ApprovalEngine(paths: AppPaths(directory: allBlockedDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        abEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try abEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(abEngine)
        try abEngine.start(poll: false)
        var abSQLite: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: allBlockedDir).database, &abSQLite), SQLITE_OK)
        defer { if let db = abSQLite { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(abSQLite, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        try expectEqual(chmod(allBlockedDir.path, 0o500), 0)
        let abDeny = abEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-all-blocked", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(abDeny, "deny")
        // Stop while BOTH chmod 500 AND SQLite BEGIN EXCLUSIVE are still held!
        abEngine.stop()
        _ = sqlite3_exec(abSQLite, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(abSQLite); abSQLite = nil
        _ = flock(abLockFD, LOCK_UN)
        _ = Darwin.close(abLockFD)
        try expectEqual(chmod(allBlockedDir.path, 0o700), 0)
        let abRestart = try ApprovalEngine(paths: AppPaths(directory: allBlockedDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { abRestart.stop() }
        abRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try abRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(abRestart)
        try expectEqual(abRestart.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Pre-allocated owner-lock dirty slot must survive simultaneous chmod 500 + SQLite lock across restart")
    }

    private func checkAgyLiveProcessAfterDiscovery(_ fixture: AgyGuardFixture) throws {
        // 31) R16 P1-2: Live `agy` PID previously in `sessions` that drops out of `managed` while staying alive
        //     in raw `records` MUST NOT be classified as ended (sibling PostToolUse cannot clear its guard);
        //     AND disappearing raw-only `agy` record records exit uptime so stale snapshots cannot resurrect it.
        let rawAliveDir = URL(fileURLWithPath: "/tmp/aa-s2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: rawAliveDir) }
        let rawAliveEngine = try ApprovalEngine(paths: AppPaths(directory: rawAliveDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { rawAliveEngine.stop() }
        let rawAliveConv = UUID().uuidString.lowercased()
        let rawRecs = ProcessDiscovery.parse("""
        9701 1 ttys070 9701 9701 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        9702 1 ttys071 9702 9702 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        """)
        let rawA = rawRecs[0], rawB = rawRecs[1]
        let rawSessA = AgentSession(id: rawA.key, agent: .agy, pid: rawA.pid, started: rawA.started, tty: "/dev/ttys070", cwd: "/tmp/proj", terminal: .iterm)
        let rawSessB = AgentSession(id: rawB.key, agent: .agy, pid: rawB.pid, started: rawB.started, tty: "/dev/ttys071", cwd: "/tmp/proj", terminal: .iterm)
        rawAliveEngine.updateDiscovery([rawSessA, rawSessB], records: [rawA, rawB], agyIDs: [rawA.key: rawAliveConv, rawB.key: rawAliveConv])
        _ = rawAliveEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: rawAliveConv, extra: [
            "toolCall": ["id": "call-raw-alive", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: rawA)
        _ = rawAliveEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: rawAliveConv, extra: [
            "toolCall": ["id": "call-raw-alive", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: rawB)
        // Next discovery excludes `rawA` from managed `found` while `rawA` is STILL alive in raw `records`:
        rawAliveEngine.updateDiscovery([rawSessB], records: [rawA, rawB], agyIDs: [rawA.key: rawAliveConv, rawB.key: rawAliveConv])
        _ = rawAliveEngine.handleAgyHook(try decodeHook("PostToolUse", conversation: rawAliveConv, extra: [
            "toolCall": ["id": "call-raw-alive", "name": "run_command"]
        ]), from: rawB)
        try expectEqual(rawAliveEngine.agyHookGuards[rawAliveConv]?.guardedCalls["call-raw-alive"], Set([rawA.key]), "Live raw agy PID excluded from managed list must not be treated as ended owner")
        // Now test disappearing raw-only record cannot be resurrected by an older snapshot:
        let rawResDir = URL(fileURLWithPath: "/tmp/aa-s2b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: rawResDir) }
        let rawResPaths = AppPaths(directory: rawResDir)
        try rawResPaths.prepare()
        let rawResConv = UUID().uuidString.lowercased()
        let rawResUnconfirmed = String(decoding: try JSONEncoder().encode(["agy:\(rawResConv):4:0"]), as: UTF8.self)
        let rawResSID = UUID().uuidString, rawResNonce = UUID().uuidString
        try AuditStore(path: rawResPaths.database).setValues([
            "agyStoreID": rawResSID,
            "agyWriteNonce": rawResNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": rawResUnconfirmed,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: rawResSID, writeNonce: rawResNonce, completed: "[]", unconfirmed: rawResUnconfirmed, guards: "{}").utf8)
            .write(to: rawResDir.appendingPathComponent("agy-hook-guard-clean"))
        let rawResEngine = try ApprovalEngine(paths: rawResPaths, processReader: { [rawB] }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { rawResEngine.stop() }
        try rawResEngine.start(poll: false)
        let rawOnlyRec = ProcessDiscovery.parse("9703 9702 ttys071 9703 9703 Mon Jun 2 10:00:05 2025 /opt/homebrew/bin/agy")[0]
        let staleRawT1 = ProcessInfo.processInfo.systemUptime - 2.0
        rawResEngine.updateDiscovery([rawSessB], records: [rawB, rawOnlyRec], agyIDs: [rawB.key: rawResConv]) // rawOnlyRec observed alive (unidentified)
        rawResEngine.updateDiscovery([rawSessB], records: [rawB], agyIDs: [rawB.key: rawResConv]) // rawOnlyRec exits at now!
        rawResEngine.updateDiscovery([rawSessB], records: [rawB, rawOnlyRec], agyIDs: [rawB.key: rawResConv], capturedUptime: staleRawT1) // stale snapshot includes exited rawOnlyRec
        // Verify stale snapshot did NOT resurrect unidentified `rawOnlyRec`: idle Stop on rawB MUST graduate rawResConv!
        _ = rawResEngine.handleAgyHook(try decodeHook("Stop", conversation: rawResConv, extra: ["fullyIdle": true]), from: rawB)
        try expectEqual(try AuditStore(path: rawResPaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), "[]", "Stale snapshot must not resurrect a raw-only agy record that already exited")
    }

    private func checkAgyEarlyIdleStop(_ fixture: AgyGuardFixture) async throws {
        // 32) R16 P1-3: Idle `Stop(fullyIdle: true)` BEFORE first `updateDiscovery` MUST NOT graduate restored
        //     unconfirmed receipts for that conversation (unseen sibling PIDs may exist)!
        let preStopDir = URL(fileURLWithPath: "/tmp/aa-s3-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preStopDir) }
        let preStopPaths = AppPaths(directory: preStopDir)
        try preStopPaths.prepare()
        let preStopConv = UUID().uuidString.lowercased()
        let preStopUnconfirmedJSON = String(decoding: try JSONEncoder().encode(["agy:\(preStopConv):7:0"]), as: UTF8.self)
        let preStopSID = UUID().uuidString, preStopNonce = UUID().uuidString
        try AuditStore(path: preStopPaths.database).setValues([
            "agyStoreID": preStopSID,
            "agyWriteNonce": preStopNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": preStopUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: preStopSID, writeNonce: preStopNonce, completed: "[]", unconfirmed: preStopUnconfirmedJSON, guards: "{}").utf8)
            .write(to: preStopDir.appendingPathComponent("agy-hook-guard-clean"))
        let preStopEngine = try ApprovalEngine(paths: preStopPaths, processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { preStopEngine.stop() }
        preStopEngine.agyCompletedStepBound = { _ in nil }
        try preStopEngine.start(poll: false) // NOTE: NO updateDiscovery() yet!
        _ = preStopEngine.handleAgyHook(try decodeHook("Stop", conversation: preStopConv, extra: ["fullyIdle": true]), from: fixture.agent)
        try await Task.sleep(for: .milliseconds(100))
        try expectEqual(try AuditStore(path: preStopPaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), preStopUnconfirmedJSON, "Idle Stop before first discovery must never graduate restored unconfirmed receipts")
    }

    private func checkAgyNestedConversationSwitch(_ fixture: AgyGuardFixture) throws {
        // 33) R16 P1-4: Nested PID with stale hook on convA switched to convB in newer `agyIDs` MUST invalidate
        //     the stale hook so `agyKnownConversation` returns convB and blocks idle Stop graduation of convB!
        let nestedSwitchDir = URL(fileURLWithPath: "/tmp/aa-s4-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: nestedSwitchDir) }
        let nsPaths = AppPaths(directory: nestedSwitchDir)
        try nsPaths.prepare()
        let nsConvA = UUID().uuidString.lowercased(), nsConvB = UUID().uuidString.lowercased()
        let nsUnconfirmedJSON = String(decoding: try JSONEncoder().encode(["agy:\(nsConvB):3:0"]), as: UTF8.self)
        let nsSID = UUID().uuidString, nsNonce = UUID().uuidString
        try AuditStore(path: nsPaths.database).setValues([
            "agyStoreID": nsSID,
            "agyWriteNonce": nsNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": nsUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: nsSID, writeNonce: nsNonce, completed: "[]", unconfirmed: nsUnconfirmedJSON, guards: "{}").utf8)
            .write(to: nestedSwitchDir.appendingPathComponent("agy-hook-guard-clean"))
        let nsRecs = ProcessDiscovery.parse("""
        9801 1 ttys080 9801 9801 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        9802 9801 ttys080 9802 9802 Mon Jun 2 10:00:05 2025 /opt/homebrew/bin/agy
        """)
        let nsParent = nsRecs[0], nsChild = nsRecs[1]
        let nsManaged = ProcessDiscovery.sessions(nsRecs)
        let nsEngine = try ApprovalEngine(paths: nsPaths, processReader: { nsRecs }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { nsEngine.stop() }
        nsEngine.agyCompletedStepBound = { _ in nil }
        try nsEngine.start(poll: false)
        // Nested child initially sends a hook on nsConvA:
        _ = nsEngine.handleAgyHook(try decodeHook("SessionStart", conversation: nsConvA), from: nsChild)
        // Later discovery observes via open files that nested child switched to nsConvB (same as parent!):
        nsEngine.updateDiscovery(nsManaged, records: nsRecs, agyIDs: [nsParent.key: nsConvB, nsChild.key: nsConvB])
        // Parent's idle Stop on nsConvB MUST see nested child on nsConvB and hold receipt graduation!
        _ = nsEngine.handleAgyHook(try decodeHook("Stop", conversation: nsConvB, extra: ["fullyIdle": true]), from: nsParent)
        try expectEqual(try AuditStore(path: nsPaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), nsUnconfirmedJSON, "Newer open-file conversation ID on nested PID must override stale hook ID and hold sibling Stop graduation")
    }

    private func checkAgyTransientSealReadFailure(_ fixture: AgyGuardFixture) throws {
        // 34) R16 P1-5: Transient read failure on `agy-hook-guard-clean` (`chmod 000`) MUST preserve the clean seal
        //     file untouched while durably marking failure so restart fails closed after `chmod 600`!
        let unreadableSealDir = URL(fileURLWithPath: "/tmp/aa-s5-\(UUID().uuidString.prefix(8))")
        let unreadableSealURL = unreadableSealDir.appendingPathComponent("agy-hook-guard-clean")
        defer {
            _ = chmod(unreadableSealURL.path, 0o600)
            try? FileManager.default.removeItem(at: unreadableSealDir)
        }
        let usEngine = try ApprovalEngine(paths: AppPaths(directory: unreadableSealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        usEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try usEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(usEngine)
        try usEngine.start(poll: false)
        let origSealText = try String(contentsOf: unreadableSealURL, encoding: .utf8)
        try expectEqual(chmod(unreadableSealURL.path, 0o000), 0)
        let usDeny = usEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-unreadable-seal", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(usDeny, "deny")
        usEngine.stop()
        try expectEqual(chmod(unreadableSealURL.path, 0o600), 0)
        try expectEqual(try String(contentsOf: unreadableSealURL, encoding: .utf8), origSealText, "Unreadable seal failure must preserve original seal file")
        let usRestart = try ApprovalEngine(paths: AppPaths(directory: unreadableSealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { usRestart.stop() }
        usRestart.updateDiscovery(fixture.sessions, records: fixture.records)
        try usRestart.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(usRestart)
        try expectEqual(usRestart.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Restart after transient clean-seal read failure must fail closed")
    }

    private func checkAgyEngineDatabaseStartup(_ fixture: AgyGuardFixture) async throws {
        // 35) R17 P2-1 + R16 P2-2: `AuditStore(engineDatabasePath:)` creates brand-new DBs via private staging +
        //     atomic `link(2)` and opens already-initialized WAL DBs with 0 writes (succeeding even while another
        //     connection holds `BEGIN IMMEDIATE`); AND pre-start detached retry respects `.agy-owner.lock`!
        let dirtyCheckDir = URL(fileURLWithPath: "/tmp/aa-s6-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dirtyCheckDir) }
        try AppPaths(directory: dirtyCheckDir).prepare()
        let dcDBPath = AppPaths(directory: dirtyCheckDir).database
        do {
            let initStore = try AuditStore(engineDatabasePath: dcDBPath)
            try initStore.set("r18SchemaCheck", "ok")
        }
        var dcHoldConn: OpaquePointer?
        try expectEqual(sqlite3_open(dcDBPath, &dcHoldConn), SQLITE_OK)
        defer { if let db = dcHoldConn { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(dcHoldConn, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        // Because `dcDBPath` already has WAL + all 5 schema objects, opening `AuditStore(engineDatabasePath:)`
        // performs ZERO SQLite writes and succeeds immediately without `SQLITE_BUSY`!
        let zeroWriteStore = try AuditStore(engineDatabasePath: dcDBPath)
        try expectEqual(zeroWriteStore.value("r18SchemaCheck"), "ok", "AuditStore(engineDatabasePath:) must open already-initialized DB with 0 writes even during BEGIN IMMEDIATE")
        _ = sqlite3_exec(dcHoldConn, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(dcHoldConn); dcHoldConn = nil
        // 35b) Pre-start detached retry MUST respect `.agy-owner.lock` when a live started engine owns the directory!
        let preRetryOwnerDir = URL(fileURLWithPath: "/tmp/aa-s6b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preRetryOwnerDir) }
        let preRetryEngine = try ApprovalEngine(paths: AppPaths(directory: preRetryOwnerDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { preRetryEngine.stop() }
        preRetryEngine.agyPersistenceRetryDelay = 0.03
        preRetryEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try preRetryEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(preRetryEngine)
        // NOTE: preRetryEngine has NOT called `start()`! Hold SQLite lock to trigger detached retry, then let Engine 2 acquire `.agy-owner.lock`:
        var prSQLite: OpaquePointer?
        try expectEqual(sqlite3_open(AppPaths(directory: preRetryOwnerDir).database, &prSQLite), SQLITE_OK)
        defer { if let db = prSQLite { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil); sqlite3_close(db) } }
        try expectEqual(sqlite3_exec(prSQLite, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        _ = preRetryEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-pre-retry-owner", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)
        let prOwnerLockFD = open(preRetryOwnerDir.appendingPathComponent(".agy-owner.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(prOwnerLockFD >= 0)
        try expectEqual(flock(prOwnerLockFD, LOCK_EX | LOCK_NB), 0)
        defer { _ = flock(prOwnerLockFD, LOCK_UN); _ = Darwin.close(prOwnerLockFD) }
        _ = sqlite3_exec(prSQLite, "ROLLBACK;", nil, nil, nil)
        sqlite3_close(prSQLite); prSQLite = nil
        try await waitForRecovery({ preRetryEngine.snapshot.health.agyHoldReason?.contains("갱신") == true }, "Pre-start detached retry must fail closed when another owner holds .agy-owner.lock")
        try expectEqual(try AuditStore(path: AppPaths(directory: preRetryOwnerDir).database, readOnly: true).strictValue("agyHookGuards"), "{}", "Pre-start detached retry must never write to DB while another owner holds .agy-owner.lock")
    }

    private func checkAgyPersistenceLockBusy(_ fixture: AgyGuardFixture) throws {
        // 36) R16 P2-3: Post-init `.agy-persistence.lock` busy MUST NOT unlink a newer external clean seal!
        let extBusySealDir = URL(fileURLWithPath: "/tmp/aa-s7-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: extBusySealDir) }
        let ebsEngine = try ApprovalEngine(paths: AppPaths(directory: extBusySealDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { ebsEngine.stop() }
        ebsEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try ebsEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(ebsEngine)
        try ebsEngine.start(poll: false)
        let ebsLockFD = open(extBusySealDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(ebsLockFD >= 0)
        try expectEqual(flock(ebsLockFD, LOCK_EX | LOCK_NB), 0)
        let extInjectedSeal = "external-generation-seal-digest-0123456789abcdef"
        try Data(extInjectedSeal.utf8).write(to: extBusySealDir.appendingPathComponent("agy-hook-guard-clean"))
        let ebsDeny = ebsEngine.handleAgyHook(try decodeHook("PreToolUse", conversation: fixture.conv1, extra: [
            "toolCall": ["id": "call-ebs", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: fixture.agent)["decision"] as? String
        try expectEqual(ebsDeny, "deny")
        _ = flock(ebsLockFD, LOCK_UN)
        _ = Darwin.close(ebsLockFD)
        try expectEqual(try String(contentsOf: extBusySealDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), extInjectedSeal, "File-lock contention branch must preserve a newer external clean seal instead of unlinking it")
        try expect(FileManager.default.fileExists(atPath: extBusySealDir.appendingPathComponent("agy-hook-guard-unsaved").path), "External seal detected during file-lock contention must still leave durable unsaved marker")
    }

    private func checkAgyOwnerLockPermissions(_ fixture: AgyGuardFixture) throws {
        // 37) R16 P2-4: Unwritable `.agy-owner.lock` (`chmod 000`) MUST NOT prevent non-agy `start()` while
        //     keeping `agy` strictly fail-closed!
        let badOwnerDir = URL(fileURLWithPath: "/tmp/aa-s8-\(UUID().uuidString.prefix(8))")
        let badOwnerLockURL = badOwnerDir.appendingPathComponent(".agy-owner.lock")
        defer {
            _ = chmod(badOwnerLockURL.path, 0o600)
            try? FileManager.default.removeItem(at: badOwnerDir)
        }
        try AppPaths(directory: badOwnerDir).prepare()
        try Data().write(to: badOwnerLockURL)
        try expectEqual(chmod(badOwnerLockURL.path, 0o000), 0)
        let badOwnerEngine = try ApprovalEngine(paths: AppPaths(directory: badOwnerDir), processReader: { fixture.records }, screenAdapters: [.iterm: fixture.adapter], nativeKeyboardActivity: fixture.keyboard.activity)
        defer { badOwnerEngine.stop() }
        badOwnerEngine.updateDiscovery(fixture.sessions, records: fixture.records)
        try badOwnerEngine.setAutomatic(fixture.sessionID, enabled: true)
        configureAgy(badOwnerEngine)
        // start() MUST succeed for non-agy app availability even though `.agy-owner.lock` is chmod 000!
        try badOwnerEngine.start(poll: false)
        try expectEqual(badOwnerEngine.agyPermission(fixture.safePwdHook, from: fixture.agent)["decision"] as? String, "ask", "Unwritable .agy-owner.lock must isolate failure to agy (fail-closed) without blocking app startup")
    }

    private func checkAgyR18Hardening(
        guardRecords: [ProcessRecord],
        guardSessions: [AgentSession],
        guardAgent: ProcessRecord,
        guardID: String,
        conv1: String,
        safePwdHook: AgyHookRequest,
        noopITermAdapter: ScreenHostAdapter,
        vscKeyboard: NativeTypingActivity,
        decodeHook: (String, String, [String: Any]) throws -> AgyHookRequest,
        configureAgy: (ApprovalEngine, String?) -> Void
    ) async throws {
        // 38) R17 P1-1: `start()` pre-arms `"active:<runToken>\n"` in `.agy-owner.lock` BEFORE any hook arrives.
        //     If the process exits abnormally / loses all disk write capability (simulated by freezing those exact
        //     pre-armed bytes), a brand-new engine fails closed (`ask`) with ZERO additional writes required!
        //     A clean `stop()` resets `.agy-owner.lock` to `"clean\n"` so a brand-new engine starts normally.
        let preArmDir = URL(fileURLWithPath: "/tmp/aa-r18-1-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: preArmDir) }
        let preArmOwnerURL = preArmDir.appendingPathComponent(".agy-owner.lock")
        let preArmEngine = try ApprovalEngine(paths: AppPaths(directory: preArmDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        preArmEngine.updateDiscovery(guardSessions, records: guardRecords)
        try preArmEngine.setAutomatic(guardID, enabled: true)
        configureAgy(preArmEngine, nil)
        try preArmEngine.start(poll: false)
        let activeBytes = try Data(contentsOf: preArmOwnerURL)
        let activeText = String(decoding: activeBytes, as: UTF8.self)
        try expectEqual(activeBytes.count, 64, "Pre-armed owner slot must be fixed 64 bytes")
        try expect(activeText.hasPrefix("active:"), "start() must pre-arm active:<runToken> in .agy-owner.lock before any hook arrives")
        // Clean stop() resets owner slot to `"clean\n"`:
        preArmEngine.stop()
        let cleanedText = try String(contentsOf: preArmOwnerURL, encoding: .utf8)
        try expect(cleanedText.hasPrefix("clean\n"), "Clean stop() must reset .agy-owner.lock back to clean")
        let cleanRestart = try ApprovalEngine(paths: AppPaths(directory: preArmDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        cleanRestart.updateDiscovery(guardSessions, records: guardRecords)
        try cleanRestart.setAutomatic(guardID, enabled: true)
        configureAgy(cleanRestart, nil)
        try expectEqual(cleanRestart.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "auto_approve", "Brand-new engine after clean stop() must allow auto_approve")
        cleanRestart.stop()
        // Simulate SIGKILL / total write failure (ENOSPC + chmod 500 + SQLite lock) leaving the pre-armed
        // `"active:<runToken>\n"` bytes untouched on disk alongside an intact DB & clean seal:
        try activeBytes.write(to: preArmOwnerURL)
        let crashedRestart = try ApprovalEngine(paths: AppPaths(directory: preArmDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { crashedRestart.stop() }
        crashedRestart.updateDiscovery(guardSessions, records: guardRecords)
        try crashedRestart.setAutomatic(guardID, enabled: true)
        configureAgy(crashedRestart, nil)
        try expectEqual(crashedRestart.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Pre-armed active:<runToken> left on disk must force fail-closed on restart with zero failure-time writes")

        // 39) R17 P1-2: Previously managed `agy` PID (`providerID = convA`) that drops out of `managed` while staying
        //     alive in raw `records` with `agyIDs = convB` MUST NOT return stale ended-row `convA`; its live `convB`
        //     must block a sibling PID's idle `Stop(fullyIdle: true)` from graduating `convB`'s unconfirmed receipt!
        let endedRowDir = URL(fileURLWithPath: "/tmp/aa-r18-2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: endedRowDir) }
        let erPaths = AppPaths(directory: endedRowDir)
        try erPaths.prepare()
        let erConvA = UUID().uuidString.lowercased(), erConvB = UUID().uuidString.lowercased()
        let erUnconfirmedJSON = String(decoding: try JSONEncoder().encode(["agy:\(erConvB):9:0"]), as: UTF8.self)
        let erSID = UUID().uuidString, erNonce = UUID().uuidString
        try AuditStore(path: erPaths.database).setValues([
            "agyStoreID": erSID,
            "agyWriteNonce": erNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": erUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: erSID, writeNonce: erNonce, completed: "[]", unconfirmed: erUnconfirmedJSON, guards: "{}").utf8)
            .write(to: endedRowDir.appendingPathComponent("agy-hook-guard-clean"))
        let erRecs = ProcessDiscovery.parse("""
        9901 1 ttys090 9901 9901 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        9902 1 ttys091 9902 9902 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy
        """)
        let erPid1 = erRecs[0], erPid2 = erRecs[1]
        let erSess1 = AgentSession(id: erPid1.key, agent: .agy, pid: erPid1.pid, started: erPid1.started, tty: "/dev/ttys090", cwd: "/tmp/proj", terminal: .iterm)
        let erSess2 = AgentSession(id: erPid2.key, agent: .agy, pid: erPid2.pid, started: erPid2.started, tty: "/dev/ttys091", cwd: "/tmp/proj", terminal: .iterm)
        let erEngine = try ApprovalEngine(paths: erPaths, processReader: { erRecs }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { erEngine.stop() }
        erEngine.agyCompletedStepBound = { _ in nil }
        try erEngine.start(poll: false)
        // Step 1: Both erPid1 (convA) and erPid2 (convB) are initially managed sessions:
        erEngine.updateDiscovery([erSess1, erSess2], records: [erPid1, erPid2], agyIDs: [erPid1.key: erConvA, erPid2.key: erConvB])
        try expectEqual(erEngine.sessions[erPid1.key]?.providerID, erConvA)
        // Step 2: erPid1 drops out of managed `found` while remaining alive in raw `records` AND switching to `erConvB`:
        erEngine.updateDiscovery([erSess2], records: [erPid1, erPid2], agyIDs: [erPid1.key: erConvB, erPid2.key: erConvB])
        try expectEqual(erEngine.sessions[erPid1.key]?.phase, .ended)
        // Step 3: erPid2 sends idle Stop on erConvB -> MUST see live raw erPid1 on erConvB and hold receipt graduation!
        _ = erEngine.handleAgyHook(try decodeHook("Stop", erConvB, ["fullyIdle": true]), from: erPid2)
        try expectEqual(try AuditStore(path: erPaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), erUnconfirmedJSON, "Previously managed raw-alive PID switched to convB must override ended-row providerID=convA and hold convB graduation")

        // 40) R17 P1-3: Marker check I/O error (`chmod 000` on `agy-hook-guard-init-pending` or directory unreadable)
        //     during save MUST preserve existing clean seal, fail closed in-process, AND fail closed after restart!
        let markerIODir = URL(fileURLWithPath: "/tmp/aa-r18-3-\(UUID().uuidString.prefix(8))")
        let markerIOInitURL = markerIODir.appendingPathComponent("agy-hook-guard-init-pending")
        defer {
            _ = chmod(markerIOInitURL.path, 0o600)
            try? FileManager.default.removeItem(at: markerIODir)
        }
        let mioSeed = try ApprovalEngine(paths: AppPaths(directory: markerIODir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        mioSeed.stop()
        let mioSealBefore = try String(contentsOf: markerIODir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
        let mioLockFD = open(markerIODir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(mioLockFD >= 0)
        try expectEqual(flock(mioLockFD, LOCK_EX | LOCK_NB), 0)
        let mioEngine = try ApprovalEngine(paths: AppPaths(directory: markerIODir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        mioEngine.agyPersistenceRetryDelay = 0.03
        mioEngine.updateDiscovery(guardSessions, records: guardRecords)
        try mioEngine.setAutomatic(guardID, enabled: true)
        configureAgy(mioEngine, nil)
        try mioEngine.start(poll: false)
        _ = mioEngine.handleAgyHook(try decodeHook("PreToolUse", conv1, [
            "toolCall": ["id": "call-mio-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: guardAgent)
        try expect(FileManager.default.fileExists(atPath: markerIOInitURL.path))
        // Make init-pending unreadable (`chmod 000`) before releasing persistence lock so marker check returns `.ioError`:
        try expectEqual(chmod(markerIOInitURL.path, 0o000), 0)
        _ = flock(mioLockFD, LOCK_UN)
        _ = Darwin.close(mioLockFD)
        try await Task.sleep(for: .milliseconds(120))
        try expectEqual(mioEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask")
        mioEngine.stop()
        try expectEqual(chmod(markerIOInitURL.path, 0o600), 0)
        try expectEqual(try String(contentsOf: markerIODir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), mioSealBefore, "Marker check I/O error must preserve clean seal")
        let mioRestart = try ApprovalEngine(paths: AppPaths(directory: markerIODir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { mioRestart.stop() }
        mioRestart.updateDiscovery(guardSessions, records: guardRecords)
        try mioRestart.setAutomatic(guardID, enabled: true)
        configureAgy(mioRestart, nil)
        try expectEqual(mioRestart.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Restart after marker check I/O error must remain fail-closed")

        // 41) R17 P1-4: Completion-only init-op cap overflow (520 PostToolUse hooks) followed by risky PreToolUse
        //     MUST leave durable restart hold while keeping `agyHookGuards.isEmpty == true`!
        let capRestartDir = URL(fileURLWithPath: "/tmp/aa-r18-4-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: capRestartDir) }
        let capRestartSeed = try ApprovalEngine(paths: AppPaths(directory: capRestartDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        capRestartSeed.stop()
        let capRLockFD = open(capRestartDir.appendingPathComponent(".agy-persistence.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(capRLockFD >= 0)
        try expectEqual(flock(capRLockFD, LOCK_EX | LOCK_NB), 0)
        let capREngine = try ApprovalEngine(paths: AppPaths(directory: capRestartDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        capREngine.updateDiscovery(guardSessions, records: guardRecords)
        try capREngine.setAutomatic(guardID, enabled: true)
        configureAgy(capREngine, nil)
        try capREngine.start(poll: false)
        for idx in 0..<520 {
            _ = capREngine.handleAgyHook(try decodeHook("PostToolUse", conv1, [
                "toolCall": ["id": "call-capr-\(idx)", "name": "run_command"]
            ]), from: guardAgent)
        }
        let postCapRiskyDec = capREngine.handleAgyHook(try decodeHook("PreToolUse", UUID().uuidString.lowercased(), [
            "toolCall": ["id": "call-post-cap-risky", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: guardAgent)["decision"] as? String
        try expectEqual(postCapRiskyDec, "deny")
        try expect(capREngine.agyHookGuards.isEmpty, "Post-cap-overflow risky hook must not grow agyHookGuards")
        capREngine.stop()
        _ = flock(capRLockFD, LOCK_UN)
        _ = Darwin.close(capRLockFD)
        let capFreshEngine = try ApprovalEngine(paths: AppPaths(directory: capRestartDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { capFreshEngine.stop() }
        capFreshEngine.updateDiscovery(guardSessions, records: guardRecords)
        try capFreshEngine.setAutomatic(guardID, enabled: true)
        configureAgy(capFreshEngine, nil)
        try expectEqual(capFreshEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Restart after completion-only init-op cap overflow + risky hook must fail closed")

        // 42) R17 P2-3: Temporary `LOCK_SH` on `.agy-owner.lock` (pre-start worker) MUST NOT cause `start()`
        //     to throw `"AutoApprove가 이미 실행 중입니다."`; brief `LOCK_SH` recovers cleanly to `auto_approve`,
        //     stuck `LOCK_SH` still allows non-agy `start()` (isolating failure to agy), and real `LOCK_EX` throws!
        let shBriefDir = URL(fileURLWithPath: "/tmp/aa-r18-5a-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: shBriefDir) }
        let shBriefSeed = try ApprovalEngine(paths: AppPaths(directory: shBriefDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        shBriefSeed.stop()
        let shBriefFD = open(shBriefDir.appendingPathComponent(".agy-owner.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(shBriefFD >= 0)
        try expectEqual(flock(shBriefFD, LOCK_SH | LOCK_NB), 0)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(80)) {
            _ = flock(shBriefFD, LOCK_UN)
            _ = Darwin.close(shBriefFD)
        }
        let shBriefEngine = try ApprovalEngine(paths: AppPaths(directory: shBriefDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { shBriefEngine.stop() }
        shBriefEngine.updateDiscovery(guardSessions, records: guardRecords)
        try shBriefEngine.setAutomatic(guardID, enabled: true)
        configureAgy(shBriefEngine, nil)
        try shBriefEngine.start(poll: false)
        try expectEqual(shBriefEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "auto_approve", "Brief temporary LOCK_SH must not block start() or corrupt agy")

        let shStuckDir = URL(fileURLWithPath: "/tmp/aa-r18-5b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: shStuckDir) }
        let shStuckSeed = try ApprovalEngine(paths: AppPaths(directory: shStuckDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        shStuckSeed.stop()
        let shStuckFD = open(shStuckDir.appendingPathComponent(".agy-owner.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        try expect(shStuckFD >= 0)
        try expectEqual(flock(shStuckFD, LOCK_SH | LOCK_NB), 0)
        defer { _ = flock(shStuckFD, LOCK_UN); _ = Darwin.close(shStuckFD) }
        let shStuckEngine = try ApprovalEngine(paths: AppPaths(directory: shStuckDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { shStuckEngine.stop() }
        shStuckEngine.updateDiscovery(guardSessions, records: guardRecords)
        try shStuckEngine.setAutomatic(guardID, enabled: true)
        configureAgy(shStuckEngine, nil)
        // Must NOT throw `.alreadyOwned`: non-agy app starts, agy stays fail-closed!
        try shStuckEngine.start(poll: false)
        try expectEqual(shStuckEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Sustained temporary LOCK_SH must isolate failure to agy without blocking non-agy start()")

        // 43) R17 P2-4: Repeated short-lived raw-only `agy` processes exiting MUST stay bounded (`<= 1_024`)
        //     in `endedAgySessionUptimes` without unbounded memory growth!
        let boundDir = URL(fileURLWithPath: "/tmp/aa-r18-6-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: boundDir) }
        let boundEngine = try ApprovalEngine(paths: AppPaths(directory: boundDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { boundEngine.stop() }
        let baseNow = ProcessInfo.processInfo.systemUptime
        var batchLines: [String] = []
        batchLines.reserveCapacity(1_150)
        for i in 0..<1_150 {
            let pid = 20_000 + i
            batchLines.append("\(pid) 1 ttys099 \(pid) \(pid) Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")
        }
        let burstRecs = ProcessDiscovery.parse(batchLines.joined(separator: "\n"))
        boundEngine.updateDiscovery([], records: burstRecs, capturedUptime: baseNow)
        boundEngine.updateDiscovery([], records: [], capturedUptime: baseNow + 1.0)
        try expect(boundEngine.agyEndedSessionUptimeCount <= 1_024, "endedAgySessionUptimes must be bounded at <= 1024 entries even during burst exits")
        // Advancing past retention window (60s) must prune expired raw-only tombstones cleanly:
        boundEngine.updateDiscovery([], records: [], capturedUptime: baseNow + 70.0)
        try expectEqual(boundEngine.agyEndedSessionUptimeCount, 0, "Expired raw-only exit tombstones must be pruned after retention window")

        try await checkAgyR19Hardening(
            guardRecords: guardRecords,
            guardSessions: guardSessions,
            guardAgent: guardAgent,
            guardID: guardID,
            conv1: conv1,
            safePwdHook: safePwdHook,
            noopITermAdapter: noopITermAdapter,
            vscKeyboard: vscKeyboard,
            decodeHook: decodeHook,
            configureAgy: configureAgy
        )
    }

    private func checkAgyR19Hardening(
        guardRecords: [ProcessRecord],
        guardSessions: [AgentSession],
        guardAgent: ProcessRecord,
        guardID: String,
        conv1: String,
        safePwdHook: AgyHookRequest,
        noopITermAdapter: ScreenHostAdapter,
        vscKeyboard: NativeTypingActivity,
        decodeHook: (String, String, [String: Any]) throws -> AgyHookRequest,
        configureAgy: (ApprovalEngine, String?) -> Void
    ) async throws {
        // 44) R18 P1-1: When `start()` cannot arm `.agy-owner.lock` (e.g. `chmod 000` / `.ioError` / `markActive` fail),
        //     non-agy app startup succeeds, `agyPermission` returns `ask`, BOTH `handleAgyHook(PreToolUse)` AND the
        //     Unix socket `agyHook` handler reject/deny EVERY agy hook (zero dialogs can open while unarmed)!
        let unarmedDir = URL(fileURLWithPath: "/tmp/aa-r19-1-\(UUID().uuidString.prefix(8))")
        let unarmedOwnerURL = unarmedDir.appendingPathComponent(".agy-owner.lock")
        defer {
            _ = chmod(unarmedOwnerURL.path, 0o600)
            try? FileManager.default.removeItem(at: unarmedDir)
        }
        try AppPaths(directory: unarmedDir).prepare()
        try Data().write(to: unarmedOwnerURL)
        try expectEqual(chmod(unarmedOwnerURL.path, 0o000), 0)
        let unarmedEngine = try ApprovalEngine(paths: AppPaths(directory: unarmedDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { unarmedEngine.stop() }
        unarmedEngine.updateDiscovery(guardSessions, records: guardRecords)
        try unarmedEngine.setAutomatic(guardID, enabled: true)
        configureAgy(unarmedEngine, nil)
        try unarmedEngine.start(poll: false)
        try expectEqual(unarmedEngine.handleAgyHook(safePwdHook, from: guardAgent)["decision"] as? String, "deny", "Unarmed running engine must deny even safe PreToolUse so zero agy dialogs can open")
        let unarmedStopReply = unarmedEngine.handleAgyHook(try decodeHook("Stop", conv1, ["fullyIdle": true]), from: guardAgent)
        try expect(unarmedStopReply.isEmpty && unarmedEngine.agyObservedCleanSessions.isEmpty, "Unarmed running engine must not record clean session boundaries")
        let unarmedSocketPath = AppPaths(directory: unarmedDir).socket
        let socketRejected: Bool = await Task.detached(priority: .utility) {
            do {
                _ = try SocketClient.request(path: unarmedSocketPath, message: [
                    "method": "agyHook",
                    "params": ["hookEventName": "PreToolUse", "conversationId": conv1]
                ], timeout: 3)
                return false
            } catch {
                return true
            }
        }.value
        try expect(socketRejected, "Unix socket agyHook handler must reject requests while owner slot is unarmed")

        // 45) R18 P1-2: Unlinking OR replacing `.agy-owner.lock` while Engine 1 is running MUST cause the first
        //     risky hook save to detect `.ownerPathLost`, preserve `agy-hook-guard-clean`, revoke live agyHook
        //     handling, AND durably create `agy-hook-guard-unsaved` at the live path so Engine 2 fails closed!
        for replaceWithClean in [false, true] {
            let lostDir = URL(fileURLWithPath: "/tmp/aa-r19-2-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: lostDir) }
            let lostEngine1 = try ApprovalEngine(paths: AppPaths(directory: lostDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
            lostEngine1.updateDiscovery(guardSessions, records: guardRecords)
            try lostEngine1.setAutomatic(guardID, enabled: true)
            configureAgy(lostEngine1, nil)
            try lostEngine1.start(poll: false)
            let lostSealBefore = try String(contentsOf: lostDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
            let lostOwnerURL = lostDir.appendingPathComponent(".agy-owner.lock")
            try expectEqual(unlink(lostOwnerURL.path), 0)
            if replaceWithClean {
                try Data(("clean\n" + String(repeating: " ", count: 58)).utf8).write(to: lostOwnerURL)
            }
            let lostDeny = lostEngine1.handleAgyHook(try decodeHook("PreToolUse", conv1, [
                "toolCall": ["id": "call-lost-owner", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
            ]), from: guardAgent)["decision"] as? String
            try expectEqual(lostDeny, "deny")
            try expect(FileManager.default.fileExists(atPath: lostDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Owner lock path loss/replacement must create permanent agy-hook-guard-unsaved marker")
            try expectEqual(try String(contentsOf: lostDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), lostSealBefore, "Owner lock path loss must preserve existing clean seal")
            // Subsequent safe PreToolUse on the same unarmed engine is also denied:
            try expectEqual(lostEngine1.handleAgyHook(safePwdHook, from: guardAgent)["decision"] as? String, "deny", "After losing owner lock path, subsequent PreToolUse must be denied")
            lostEngine1.stop()
            let lostEngine2 = try ApprovalEngine(paths: AppPaths(directory: lostDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
            defer { lostEngine2.stop() }
            lostEngine2.updateDiscovery(guardSessions, records: guardRecords)
            try lostEngine2.setAutomatic(guardID, enabled: true)
            configureAgy(lostEngine2, nil)
            try expectEqual(lostEngine2.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Fresh engine after owner lock path loss/replacement must fail closed")
        }

        // 46) R18 P2-1: `AuditStore(engineDatabasePath:)` MUST reject a pre-existing non-WAL/incomplete DB
        //     with ZERO mutations (never writing WAL or tables to a foreign/incomplete file).
        let incDir = URL(fileURLWithPath: "/tmp/aa-r19-3-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: incDir) }
        try AppPaths(directory: incDir).prepare()
        let incDBPath = AppPaths(directory: incDir).database
        var incRaw: OpaquePointer?
        try expectEqual(sqlite3_open(incDBPath, &incRaw), SQLITE_OK)
        try expectEqual(sqlite3_exec(incRaw, "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(incRaw)
        try expectThrows(try AuditStore(engineDatabasePath: incDBPath))
        var verifyInc: OpaquePointer?
        try expectEqual(sqlite3_open_v2(incDBPath, &verifyInc, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let db = verifyInc { sqlite3_close(db) } }
        var jStmt: OpaquePointer?
        try expectEqual(sqlite3_prepare_v2(verifyInc, "PRAGMA journal_mode", -1, &jStmt, nil), SQLITE_OK)
        defer { if let s = jStmt { sqlite3_finalize(s) } }
        try expectEqual(sqlite3_step(jStmt), SQLITE_ROW)
        let modeAfter = jStmt.flatMap { sqlite3_column_text($0, 0) }.map { String(cString: $0).lowercased() }
        try expect(modeAfter != "wal", "AuditStore(engineDatabasePath:) must never mutate a rejected incomplete DB to WAL")

        // 47) R18 P2-4: A POSIX FIFO at `.agy-owner.lock` (with NO writer!) MUST NOT block `ApprovalEngine.init`
        //     or `start()` — non-agy startup succeeds immediately while isolating agy fail-closed!
        let fifoDir = URL(fileURLWithPath: "/tmp/aa-r19-4-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: fifoDir) }
        try AppPaths(directory: fifoDir).prepare()
        let fifoOwnerPath = fifoDir.appendingPathComponent(".agy-owner.lock").path
        try expectEqual(mkfifo(fifoOwnerPath, 0o600), 0)
        let fifoEngine = try ApprovalEngine(paths: AppPaths(directory: fifoDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { fifoEngine.stop() }
        fifoEngine.updateDiscovery(guardSessions, records: guardRecords)
        try fifoEngine.setAutomatic(guardID, enabled: true)
        configureAgy(fifoEngine, nil)
        try fifoEngine.start(poll: false)
        try expectEqual(fifoEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "FIFO at .agy-owner.lock must isolate failure to agy without blocking app startup")
        try expectEqual(fifoEngine.handleAgyHook(safePwdHook, from: guardAgent)["decision"] as? String, "deny", "FIFO-unarmed engine must deny PreToolUse hooks")

        // 48) R18 P2-5: Even after >1,024 burst exits evict the oldest `endedAgySessionUptimes` entries,
        //     `endedAgyEvictionWatermark` MUST block a stale snapshot from resurrecting an evicted raw PID!
        let wmDir = URL(fileURLWithPath: "/tmp/aa-r19-5-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: wmDir) }
        let wmPaths = AppPaths(directory: wmDir)
        try wmPaths.prepare()
        let wmConv = UUID().uuidString.lowercased()
        let wmUnconfirmedJSON = String(decoding: try JSONEncoder().encode(["agy:\(wmConv):11:0"]), as: UTF8.self)
        let wmSID = UUID().uuidString, wmNonce = UUID().uuidString
        try AuditStore(path: wmPaths.database).setValues([
            "agyStoreID": wmSID,
            "agyWriteNonce": wmNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": wmUnconfirmedJSON,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: wmSID, writeNonce: wmNonce, completed: "[]", unconfirmed: wmUnconfirmedJSON, guards: "{}").utf8)
            .write(to: wmDir.appendingPathComponent("agy-hook-guard-clean"))
        let wmLiveRec = ProcessDiscovery.parse("9950 1 ttys095 9950 9950 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let wmLiveSess = AgentSession(id: wmLiveRec.key, agent: .agy, pid: wmLiveRec.pid, started: wmLiveRec.started, tty: "/dev/ttys095", cwd: "/tmp/proj", terminal: .iterm)
        let wmEngine = try ApprovalEngine(paths: wmPaths, processReader: { [wmLiveRec] }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { wmEngine.stop() }
        try wmEngine.start(poll: false)
        let wmT0 = ProcessInfo.processInfo.systemUptime
        var wmLines: [String] = []
        wmLines.reserveCapacity(1_150)
        for i in 0..<1_150 {
            let pid = 22_000 + i
            wmLines.append("\(pid) 9950 ttys095 \(pid) \(pid) Mon Jun 2 10:00:01 2025 /opt/homebrew/bin/agy")
        }
        let wmBurst = ProcessDiscovery.parse(wmLines.joined(separator: "\n"))
        // Step 1: Observe live PID + 1,150 short-lived raw PIDs at T0; then all 1,150 exit at T0+1 (evicting oldest entries!):
        wmEngine.updateDiscovery([wmLiveSess], records: [wmLiveRec] + wmBurst, agyIDs: [wmLiveRec.key: wmConv], capturedUptime: wmT0)
        wmEngine.updateDiscovery([wmLiveSess], records: [wmLiveRec], agyIDs: [wmLiveRec.key: wmConv], capturedUptime: wmT0 + 1.0)
        try expect(wmEngine.agyEndedSessionUptimeCount <= 1_024)
        // Step 2: Late stale snapshot captured at T0 arrives containing ALL 1,150 exited PIDs (including evicted ones!):
        wmEngine.updateDiscovery([wmLiveSess], records: [wmLiveRec] + wmBurst, agyIDs: [wmLiveRec.key: wmConv], capturedUptime: wmT0)
        // Because watermark blocked resurrection of evicted unidentified PIDs, idle Stop on wmLiveRec MUST graduate wmConv!
        _ = wmEngine.handleAgyHook(try decodeHook("Stop", wmConv, ["fullyIdle": true]), from: wmLiveRec)
        try expectEqual(try AuditStore(path: wmPaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), "[]", "Eviction watermark must prevent stale snapshot from resurrecting evicted raw PIDs")

        // 49) R18 P2-6: Process exit & guard completion MUST prune `agyObservedCleanSessions`,
        //     `agyOnlineRiskyConversations`, and `agyGuardRevisions` cleanly to 0!
        let metaDir = URL(fileURLWithPath: "/tmp/aa-r19-6-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: metaDir) }
        let metaEngine = try ApprovalEngine(paths: AppPaths(directory: metaDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { metaEngine.stop() }
        metaEngine.updateDiscovery(guardSessions, records: guardRecords)
        try metaEngine.setAutomatic(guardID, enabled: true)
        configureAgy(metaEngine, nil)
        try metaEngine.start(poll: false)
        let metaConv = UUID().uuidString.lowercased()
        _ = metaEngine.handleAgyHook(try decodeHook("PreToolUse", metaConv, [
            "toolCall": ["id": "call-meta-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: guardAgent)
        try expect(metaEngine.agyTrackedMetadataCounts.onlineRisky >= 1 && metaEngine.agyTrackedMetadataCounts.guardRevisions >= 1)
        _ = metaEngine.handleAgyHook(try decodeHook("PostToolUse", metaConv, [
            "toolCall": ["id": "call-meta-1", "name": "run_command"]
        ]), from: guardAgent)
        _ = metaEngine.handleAgyHook(try decodeHook("Stop", metaConv, ["fullyIdle": true]), from: guardAgent)
        try expectEqual(metaEngine.agyTrackedMetadataCounts.onlineRisky, 0, "Cleared guard must prune agyOnlineRiskyConversations")
        try expectEqual(metaEngine.agyTrackedMetadataCounts.guardRevisions, 0, "Cleared guard must prune agyGuardRevisions")
        try expect(metaEngine.agyTrackedMetadataCounts.cleanSessions >= 1)
        // Process exits -> clean sessions must prune to 0!
        metaEngine.updateDiscovery([], records: [])
        try expectEqual(metaEngine.agyTrackedMetadataCounts.cleanSessions, 0, "Exited agy process must prune agyObservedCleanSessions")

        // 50) R19 P1-1: Losing `.agy-owner.lock` WHILE `.agy-persistence.lock` is held (contended!) MUST
        //     still detect path loss immediately on both risky and non-risky hooks, preserve `agy-hook-guard-clean`,
        //     create `agy-hook-guard-unsaved` at the live path, and make Engine 2 fail closed!
        for replaceWithClean in [false, true] {
            let cLostDir = URL(fileURLWithPath: "/tmp/aa-r20-1-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: cLostDir) }
            let cEngine1 = try ApprovalEngine(paths: AppPaths(directory: cLostDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
            cEngine1.updateDiscovery(guardSessions, records: guardRecords)
            try cEngine1.setAutomatic(guardID, enabled: true)
            configureAgy(cEngine1, nil)
            try cEngine1.start(poll: false)
            let sealBefore = try String(contentsOf: cLostDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8)
            // Hold `.agy-persistence.lock` exclusively from another fd while unlinking/replacing `.agy-owner.lock`:
            let pLockPath = cLostDir.appendingPathComponent(".agy-persistence.lock").path
            let pLockFD = Darwin.open(pLockPath, O_RDWR | O_CREAT, 0o600)
            try expect(pLockFD >= 0)
            try expectEqual(flock(pLockFD, LOCK_EX | LOCK_NB), 0)
            let ownerURL = cLostDir.appendingPathComponent(".agy-owner.lock")
            try expectEqual(unlink(ownerURL.path), 0)
            if replaceWithClean {
                try Data(("clean\n" + String(repeating: " ", count: 58)).utf8).write(to: ownerURL)
            }
            // Even a safe PreToolUse (no guard write) MUST immediately detect owner path loss and deny!
            let safeReply = cEngine1.handleAgyHook(safePwdHook, from: guardAgent)["decision"] as? String
            try expectEqual(safeReply, "deny", "Owner path loss under lock contention must deny immediately even on safe PreToolUse")
            try expect(FileManager.default.fileExists(atPath: cLostDir.appendingPathComponent("agy-hook-guard-unsaved").path), "Owner path loss under lock contention must create agy-hook-guard-unsaved at live path")
            try expectEqual(try String(contentsOf: cLostDir.appendingPathComponent("agy-hook-guard-clean"), encoding: .utf8), sealBefore, "Owner path loss under lock contention must preserve existing clean seal")
            _ = flock(pLockFD, LOCK_UN)
            _ = Darwin.close(pLockFD)
            cEngine1.stop()
            let cEngine2 = try ApprovalEngine(paths: AppPaths(directory: cLostDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
            defer { cEngine2.stop() }
            cEngine2.updateDiscovery(guardSessions, records: guardRecords)
            try cEngine2.setAutomatic(guardID, enabled: true)
            configureAgy(cEngine2, nil)
            try expectEqual(cEngine2.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Fresh engine after owner path loss under contention must fail closed")
        }

        // 51) R19 P1-2: Stale discovery snapshot (`capturedUptime < latest`) MUST NOT revert a live PID's
        //     newer conversation ID (or clear it) so sibling presence on the newer conversation is preserved!
        let staleDir = URL(fileURLWithPath: "/tmp/aa-r20-2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: staleDir) }
        let stalePaths = AppPaths(directory: staleDir)
        try stalePaths.prepare()
        let staleConvOld = UUID().uuidString.lowercased()
        let staleConvNew = UUID().uuidString.lowercased()
        let staleUnconfirmed = String(decoding: try JSONEncoder().encode(["agy:\(staleConvNew):5:0"]), as: UTF8.self)
        let staleSID = UUID().uuidString, staleNonce = UUID().uuidString
        try AuditStore(path: stalePaths.database).setValues([
            "agyStoreID": staleSID,
            "agyWriteNonce": staleNonce,
            "agyApprovalReceipts": "[]",
            "agyUnconfirmedReceipts": staleUnconfirmed,
            "agyHookGuards": "{}",
            "agyHookGuardsInitialized": "true"
        ])
        try Data(ApprovalEngine.agyCleanSealDigest(storeID: staleSID, writeNonce: staleNonce, completed: "[]", unconfirmed: staleUnconfirmed, guards: "{}").utf8)
            .write(to: staleDir.appendingPathComponent("agy-hook-guard-clean"))
        let sibA = ProcessDiscovery.parse("9961 1 ttys096 9961 9961 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let sibB = ProcessDiscovery.parse("9962 1 ttys097 9962 9962 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let sessA = AgentSession(id: sibA.key, agent: .agy, pid: sibA.pid, started: sibA.started, tty: "/dev/ttys096", cwd: "/tmp/proj", terminal: .iterm)
        let sessB = AgentSession(id: sibB.key, agent: .agy, pid: sibB.pid, started: sibB.started, tty: "/dev/ttys097", cwd: "/tmp/proj", terminal: .iterm)
        let staleEngine = try ApprovalEngine(paths: stalePaths, processReader: { [sibA, sibB] }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { staleEngine.stop() }
        try staleEngine.start(poll: false)
        let tNow = ProcessInfo.processInfo.systemUptime
        // Newer discovery at tNow+5 observes sibB on staleConvNew (and sibA on staleConvNew):
        staleEngine.updateDiscovery([sessA, sessB], records: [sibA, sibB], agyIDs: [sibA.key: staleConvNew, sibB.key: staleConvNew], capturedUptime: tNow + 5)
        // Stale discovery captured earlier at tNow tries to revert sibB to staleConvOld:
        staleEngine.updateDiscovery([sessA, sessB], records: [sibA, sibB], agyIDs: [sibA.key: staleConvNew, sibB.key: staleConvOld], capturedUptime: tNow)
        try expectEqual(staleEngine.snapshot.sessions.first(where: { $0.id == sibB.key })?.providerID?.lowercased(), staleConvNew, "Stale discovery must not overwrite live PID's newer providerID")
        // Idle Stop on sibA MUST NOT graduate staleConvNew because sibB is still known to be on staleConvNew!
        _ = staleEngine.handleAgyHook(try decodeHook("Stop", staleConvNew, ["fullyIdle": true]), from: sibA)
        try expectEqual(try AuditStore(path: stalePaths.database, readOnly: true).strictValue("agyUnconfirmedReceipts"), staleUnconfirmed, "Stale discovery reverting sibling conversation must not prematurely graduate receipts")

        // 52) R19 P2-1 + P2-2:
        //     a) Foreign WAL DB containing only a generic `settings` table (or extra foreign table) MUST be rejected with ZERO writes.
        //     b) Normal complete non-WAL AutoApprove DB MUST open cleanly (zero non-agy startup regression!), and if pre-existing
        //        agy artifacts were present it still succeeds for non-agy while isolating agy fail-closed!
        let foreignWalDir = URL(fileURLWithPath: "/tmp/aa-r20-3a-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: foreignWalDir) }
        try AppPaths(directory: foreignWalDir).prepare()
        let foreignWalPath = AppPaths(directory: foreignWalDir).database
        var fwRaw: OpaquePointer?
        try expectEqual(sqlite3_open(foreignWalPath, &fwRaw), SQLITE_OK)
        try expectEqual(sqlite3_exec(fwRaw, "PRAGMA journal_mode=WAL; CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(fwRaw)
        try expectThrows(try AuditStore(engineDatabasePath: foreignWalPath))
        var fwCheck: OpaquePointer?
        try expectEqual(sqlite3_open_v2(foreignWalPath, &fwCheck, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let db = fwCheck { sqlite3_close(db) } }
        var fwCountStmt: OpaquePointer?
        try expectEqual(sqlite3_prepare_v2(fwCheck, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", -1, &fwCountStmt, nil), SQLITE_OK)
        defer { if let s = fwCountStmt { sqlite3_finalize(s) } }
        try expectEqual(sqlite3_step(fwCountStmt), SQLITE_ROW)
        try expectEqual(sqlite3_column_int(fwCountStmt, 0), 1, "Foreign WAL DB with generic settings table must not be mutated with AutoApprove tables")

        let legacyNonWalDir = URL(fileURLWithPath: "/tmp/aa-r20-3b-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: legacyNonWalDir) }
        let legacyPaths = AppPaths(directory: legacyNonWalDir)
        try legacyPaths.prepare()
        var legRaw: OpaquePointer?
        try expectEqual(sqlite3_open(legacyPaths.database, &legRaw), SQLITE_OK)
        let fullSchema = "PRAGMA journal_mode=DELETE; CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE events (id TEXT PRIMARY KEY, date REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX events_date ON events(date DESC, id DESC); CREATE TABLE claude_hooks (id TEXT PRIMARY KEY, logical_id TEXT, expires REAL NOT NULL, json TEXT NOT NULL); CREATE INDEX claude_hooks_logical ON claude_hooks(logical_id);"
        try expectEqual(sqlite3_exec(legRaw, fullSchema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(legRaw)
        let legacyEngine = try ApprovalEngine(paths: legacyPaths, processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { legacyEngine.stop() }
        try legacyEngine.start(poll: false)
        // With pre-existing agy clean seal alongside a non-WAL complete DB, engine STILL starts for non-agy while agy isolates fail-closed!
        let nonWalAgyDir = URL(fileURLWithPath: "/tmp/aa-r20-3c-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: nonWalAgyDir) }
        let nonWalAgyPaths = AppPaths(directory: nonWalAgyDir)
        try nonWalAgyPaths.prepare()
        var nwaRaw: OpaquePointer?
        try expectEqual(sqlite3_open(nonWalAgyPaths.database, &nwaRaw), SQLITE_OK)
        try expectEqual(sqlite3_exec(nwaRaw, fullSchema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(nwaRaw)
        try Data("stale-seal\n".utf8).write(to: nonWalAgyDir.appendingPathComponent("agy-hook-guard-clean"))
        let nonWalAgyEngine = try ApprovalEngine(paths: nonWalAgyPaths, processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { nonWalAgyEngine.stop() }
        nonWalAgyEngine.updateDiscovery(guardSessions, records: guardRecords)
        try nonWalAgyEngine.setAutomatic(guardID, enabled: true)
        configureAgy(nonWalAgyEngine, nil)
        try expectEqual(nonWalAgyEngine.agyPermission(safePwdHook, from: guardAgent)["decision"] as? String, "ask", "Non-WAL complete DB with preexisting agy artifacts must isolate agy fail-closed without blocking startup")

        // 53) R19 P2-3: Non-PreToolUse hooks on an unarmed running engine MUST return `{}` with ZERO state or disk mutation
        //     (neither direct handler nor Unix socket may write `agy-hook-guard-unsaved` on Stop/PostToolUse).
        let unarmNoMutDir = URL(fileURLWithPath: "/tmp/aa-r20-4-\(UUID().uuidString.prefix(8))")
        defer {
            _ = chmod(unarmNoMutDir.path, 0o700)
            _ = chmod(unarmNoMutDir.appendingPathComponent(".agy-owner.lock").path, 0o600)
            try? FileManager.default.removeItem(at: unarmNoMutDir)
        }
        try AppPaths(directory: unarmNoMutDir).prepare()
        let unarmNoMutOwner = unarmNoMutDir.appendingPathComponent(".agy-owner.lock")
        try Data().write(to: unarmNoMutOwner)
        try expectEqual(chmod(unarmNoMutOwner.path, 0o000), 0)
        // Also pre-remove unsaved marker if any and make dir read-only only during start so invalidation is NOT yet confirmed:
        let unarmNoMutEngine = try ApprovalEngine(paths: AppPaths(directory: unarmNoMutDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { unarmNoMutEngine.stop() }
        try unarmNoMutEngine.start(poll: false)
        // Remove any marker created during start so we can verify non-PreToolUse does NOT re-create it:
        let unarmMarkerPath = unarmNoMutDir.appendingPathComponent("agy-hook-guard-unsaved").path
        _ = unlink(unarmMarkerPath)
        let stopResDirect = unarmNoMutEngine.handleAgyHook(try decodeHook("Stop", conv1, ["fullyIdle": true]), from: guardAgent)
        try expect(stopResDirect.isEmpty && !FileManager.default.fileExists(atPath: unarmMarkerPath), "Direct non-PreToolUse on unarmed engine must not mutate disk or state")
        let unarmSocketPath = AppPaths(directory: unarmNoMutDir).socket
        let sockStopOK: Bool = await Task.detached(priority: .utility) {
            (try? SocketClient.request(path: unarmSocketPath, message: [
                "method": "agyHook",
                "params": ["hookEventName": "Stop", "conversationId": conv1, "fullyIdle": true]
            ], timeout: 3))?.isEmpty == true
        }.value
        try expect(sockStopOK && !FileManager.default.fileExists(atPath: unarmMarkerPath), "Socket non-PreToolUse on unarmed engine must return {} with zero disk/state mutation")

        // 54) R19 P2-4: Conversation switch via intermediate empty discovery (`conv1 -> nil -> conv2`) MUST
        //     prune `conv1` from `agyObservedCleanSessions` so returning to `conv1` requires a fresh clean boundary!
        let swDir = URL(fileURLWithPath: "/tmp/aa-r20-5-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: swDir) }
        let swEngine = try ApprovalEngine(paths: AppPaths(directory: swDir), processReader: { guardRecords }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { swEngine.stop() }
        try swEngine.start(poll: false)
        let swConv1 = UUID().uuidString.lowercased(), swConv2 = UUID().uuidString.lowercased()
        let swT0 = ProcessInfo.processInfo.systemUptime
        swEngine.updateDiscovery(guardSessions, records: guardRecords, agyIDs: [guardID: swConv1], capturedUptime: swT0)
        _ = swEngine.handleAgyHook(try decodeHook("Stop", swConv1, ["fullyIdle": true]), from: guardAgent)
        try expect(swEngine.agyObservedCleanSessions.contains(ApprovalEngine.agyCleanSessionKey(guardID, conversation: swConv1)))
        // Discovery sees conversation switch to swConv2 (even after intermediate missing discovery):
        swEngine.updateDiscovery(guardSessions, records: guardRecords, agyIDs: [:], capturedUptime: swT0 + 1)
        swEngine.updateDiscovery(guardSessions, records: guardRecords, agyIDs: [guardID: swConv2], capturedUptime: swT0 + 2)
        try expectFalse(swEngine.agyObservedCleanSessions.contains(ApprovalEngine.agyCleanSessionKey(guardID, conversation: swConv1)), "Conversation switch must prune prior conversation's clean key")

        // 55) R19 P2-5: An exited PID retained in `endedAgySessionKeys` only because an active guard referenced it
        //     MUST be pruned from `endedAgySessionKeys` once its `endedAgySessionUptimes` entry is evicted AND the guard clears!
        let orphDir = URL(fileURLWithPath: "/tmp/aa-r20-6-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: orphDir) }
        let orphRec1 = ProcessDiscovery.parse("9971 1 ttys098 9971 9971 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let orphRec2 = ProcessDiscovery.parse("9972 1 ttys099 9972 9972 Mon Jun 2 10:00:00 2025 /opt/homebrew/bin/agy")[0]
        let orphSess1 = AgentSession(id: orphRec1.key, agent: .agy, pid: orphRec1.pid, started: orphRec1.started, tty: "/dev/ttys098", cwd: "/tmp/proj", terminal: .iterm)
        let orphSess2 = AgentSession(id: orphRec2.key, agent: .agy, pid: orphRec2.pid, started: orphRec2.started, tty: "/dev/ttys099", cwd: "/tmp/proj", terminal: .iterm)
        let orphEngine = try ApprovalEngine(paths: AppPaths(directory: orphDir), processReader: { [orphRec1, orphRec2] }, screenAdapters: [.iterm: noopITermAdapter], nativeKeyboardActivity: vscKeyboard.activity)
        defer { orphEngine.stop() }
        try orphEngine.start(poll: false)
        let orphConv = UUID().uuidString.lowercased()
        let orphT0 = ProcessInfo.processInfo.systemUptime
        orphEngine.updateDiscovery([orphSess1, orphSess2], records: [orphRec1, orphRec2], agyIDs: [orphRec1.key: orphConv, orphRec2.key: orphConv], capturedUptime: orphT0)
        // orphRec1 triggers a risky call guard, then exits:
        _ = orphEngine.handleAgyHook(try decodeHook("PreToolUse", orphConv, [
            "toolCall": ["id": "call-orph-1", "name": "run_command", "args": ["CommandLine": "sudo shutdown -h now"]]
        ]), from: orphRec1)
        orphEngine.updateDiscovery([orphSess2], records: [orphRec2], agyIDs: [orphRec2.key: orphConv], capturedUptime: orphT0 + 1)
        // Now advance past retention (>60s) so `orphRec1`'s ended uptime expires while its guard STILL holds `endedAgySessionKeys`:
        orphEngine.updateDiscovery([orphSess2], records: [orphRec2], agyIDs: [orphRec2.key: orphConv], capturedUptime: orphT0 + 120)
        try expectEqual(orphEngine.agyEndedSessionUptimeCount, 0)
        try expectEqual(orphEngine.agyEndedSessionKeyCount, 1, "Guard-referenced exited PID key stays retained until guard clears")
        // Now resumed sibling clears that call guard -> orphaned ended key MUST prune cleanly to 0!
        _ = orphEngine.handleAgyHook(try decodeHook("PostToolUse", orphConv, [
            "toolCall": ["id": "call-orph-1", "name": "run_command"]
        ]), from: orphRec2)
        try expectEqual(orphEngine.agyEndedSessionKeyCount, 0, "Clearing guard must prune orphaned exited PID keys from endedAgySessionKeys")
    }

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
                    let focusOnRead = 0;
                    const tab = {tty:()=>'/dev/fixture', contents:()=>{
                      if (focusOnRead > 0 && --focusOnRead === 0) selectedTTY = '/dev/fixture';
                      return raw;
                    }, processes:()=>['codex']};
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
                context.evaluateScript("selectedTTY = '/dev/other'; focusOnRead = 2")
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "focusHeld", "The target became active on the last screen read")
                try expectEqual(context.evaluateScript("focusOnRead")?.toInt32(), 0)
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
    func testApprovalFollowupRecoversFromBusyRead() async throws {
        let probe = ApprovalRecoveryProbe(), frames = DeliveredFrameProbe("Working\nesc to interrupt")
        let (engine, sessions, directory) = try recoveryEngine(probe, host: .terminal, validation: { targets in
            let frame = frames.read(targets)
            switch frames.targets.count {
            case 1: throw AutomationIPC.Failure.busy
            case 2: throw AutomationIPC.ReadNotStarted(.busy)
            default: return frame
            }
        })
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id, generation = "busy-transition"
        engine.receiveScreen(sessionID: id, raw: computerUsePermission, generation: generation)
        try await waitForRecovery({ engine.snapshot.sessions.first?.phase == .working },
            "A busy first observation must not discard the remaining read budget")
        try expectEqual(frames.targets.count, 3)
        try expectEqual(probe.inputs.count, 1, "Retry the read only")
        engine.receiveScreen(sessionID: id, raw: computerUsePermission, generation: generation)
        try await waitForRecovery({ probe.inputs.count == 2 }, "A confirmed work transition separates identical requests")
    }

    func testApprovalFollowupAuditsUnconfirmedDeliveryOnce() async throws {
        let probe = ApprovalRecoveryProbe(), frames = DeliveredFrameProbe(computerUsePermission)
        let (engine, sessions, directory) = try recoveryEngine(probe, host: .terminal, validation: { targets in
            _ = frames.read(targets)
            throw AutomationIPC.Failure.busy
        })
        defer { engine.stop(); try? FileManager.default.removeItem(at: directory) }
        let id = sessions[0].id, generation = "unconfirmed"
        engine.receiveScreen(sessionID: id, raw: computerUsePermission, generation: generation)
        try await waitForRecovery({ probe.inputs.count == 1 }, "Initial delivery")
        try await Task.sleep(for: .seconds(4))
        engine.receiveScreen(sessionID: id, raw: computerUsePermission, generation: generation)
        try await Task.sleep(for: .milliseconds(4250))
        engine.receiveScreen(sessionID: id, raw: computerUsePermission, generation: generation)
        try await Task.sleep(for: .milliseconds(100))
        try expectEqual(frames.targets.count, 4)
        try expectEqual(probe.inputs.count, 1, "Busy reads must never trigger a repeat write")
        try expect(engine.snapshot.sessions.first?.pendingInTerminal == true)
        let audit = engine.snapshot.events.filter { $0.source == "승인 결과 확인" }
        try expectEqual(audit.count, 1)
        try expect(audit[0].outcome.contains("같은 요청") && audit[0].request == nil && audit[0].answer == nil)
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
        let sibling = sessions[1]
        engine.receiveScreen(sessionID: sibling.id, raw: "Working\nesc to interrupt", generation: "same-tabs")
        engine.receiveScreen(sessionID: sibling.id, raw: recoveryPrompt("pwd", agent: sibling.agent), generation: "same-tabs")
        try await waitForRecovery({ probe.inputs.count == 2 }, "Typing in another tab must not hide a genuine work boundary")
        try expectEqual(probe.inputs.map { $0.0.tty }, [sibling.tty, sibling.tty])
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

    func testScrollingCodexApprovalDelivery() async throws {
        try await exerciseScrollingApproval(clipped: false)
    }

    func testScrollingCodexApprovalHiddenTail() async throws {
        try await exerciseScrollingApproval(clipped: true)
    }

    private func exerciseScrollingApproval(clipped: Bool) async throws {
        final class Observations: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var calls: Int { lock.withLock { count } }
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let observations = Observations()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-scrolling-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("82042 1 ttys893 82042 82042 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")
        var session = AgentSession(id: records[0].key, agent: .codex, pid: records[0].pid, started: records[0].started,
            tty: "/dev/" + records[0].tty, cwd: directory.path, terminal: .terminal)
        session.channel = .terminalScreen
        let probe = ApprovalRecoveryProbe()
        let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { target, raw, _ in
            try expect(target.serverVerifiedCodexApproval)
            return try probe.approve(target, raw)
        }, reveal: { _ in nil })
        let target = CodexReplyTarget(executable: "", home: directory.path, threadID: UUID().uuidString)
        let transport = CodexReplyTransport(prepare: { _, _ in target }, send: { _, _ in "queued" },
            prepareMessage: { _ in target }, prepareQueue: { _, _ in target })
        var queue = CodexQueueTransport(list: { _ in [] }, delete: { _, _ in .init(removed: []) })
        let protected = clipped ? "sudo rm -rf /tmp/fixture" : "sudo rm -rf /tmp/autoapprove-protected-fixture"
        queue.corroborateFencedApproval = { owner, cwd, prompt in
            let call = observations.next()
            let request: JSONObject
            if clipped {
                // The full command is unchanged on screen. First hide a protected
                // operand, then replace the pending item during pre-dispatch validation.
                let argument = ScrollingApprovalFixture.command + (call == 1 ? " && " + protected : "")
                request = ScrollingApprovalFixture.clippedRequest(thread: owner.threadID, cwd: cwd, argument: argument,
                    replacing: call == 3 ? ["itemId": "other-item"] : [:])
            } else {
                let command = prompt.dialog.contains(protected) ?
                    ScrollingApprovalFixture.serverCommand.replacingOccurrences(of: " end", with: " end && " + protected) :
                    ScrollingApprovalFixture.serverCommand
                request = ScrollingApprovalFixture.request(thread: owner.threadID, cwd: cwd, replacing: ["command": command])
            }
            return CodexSubagentApprovals.verifyScrollingCommand(prompt: prompt, home: owner.home, threadID: owner.threadID,
                turnID: "turn-1", activeItems: [], requests: [request], resolved: [])
        }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory), questionTransport: transport,
            processReader: { records }, screenAdapters: [.terminal: adapter], codexQueue: queue)
        defer { engine.stop() }
        engine.updateDiscovery([session], records: records)
        try engine.setAutomatic(session.id, enabled: true)
        let raw = clipped ? ScrollingApprovalFixture.clippedScreen : ScrollingApprovalFixture.compactScreen
        let danger = clipped ? raw : raw.replacingOccurrences(of: " end", with: " end && " + protected)
        engine.receiveScreen(sessionID: session.id, raw: danger, generation: "guarded")
        try await waitForRecovery({ engine.snapshot.sessions.first?.systemCommandRisk != nil }, "Check the entire command beyond the visible scope")
        try expect(probe.inputs.isEmpty)
        if clipped {
            engine.receiveScreen(sessionID: session.id, raw: raw, generation: "changed")
            try await waitForRecovery({ observations.calls >= 3 }, "Recheck the hidden command before dispatch")
            try await Task.sleep(nanoseconds: 150_000_000)
            try expect(probe.inputs.isEmpty, "Never answer a different item with an identical visible prefix")
        }
        engine.receiveScreen(sessionID: session.id, raw: raw, generation: "scroll")
        try await waitForRecovery({ probe.inputs.count == 1 }, "A verified scrolling menu must reach the terminal")
        if clipped { try expectEqual(observations.calls, 5) }
        for frame in [raw, ScrollingApprovalFixture.screen, raw, ScrollingApprovalFixture.screen, raw] {
            engine.receiveScreen(sessionID: session.id, raw: frame, generation: "scroll")
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        try expectEqual(probe.inputs.map { $0.1 }, [raw], "The same pending command must not be retried on repaint")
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
        pauseEngine.screens[session.id]?.dispatchDeferrals = 2
        pauseEngine.clearFencedCodexVerification(session.id)
        try expectEqual(pauseEngine.screens[session.id]?.isCurrent, false)
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-cap")
        try await waitForRecovery({ pauseEngine.screens[session.id]?.isCurrent == true }, "Revalidate the original server item")
        try expectEqual(pauseEngine.screens[session.id]?.dispatchDeferrals, 2, "Verification expiry cannot replenish the same item's budget")
        pauseEngine.clearFencedCodexVerification(session.id)
        verifier.item = ["id": "item-next", "type": "commandExecution", "status": "inProgress", "command": payloadCmd]
        pauseEngine.receiveScreen(sessionID: session.id, raw: payloadFence, generation: "fenced-cap")
        try await waitForRecovery({ pauseEngine.screens[session.id]?.isCurrent == true }, "A different server item can reuse the same command")
        try expectEqual(pauseEngine.screens[session.id]?.dispatchDeferrals, 0)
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
                    if method == "thread/resume", mode.hasPrefix("scrolling_"),
                       params["threadId"] as? String == rootID, params["excludeTurns"] as? Bool == true {
                        sendFrame(fd, ScrollingApprovalFixture.request(thread: rootID, cwd: cwd,
                            replacing: ["command": ScrollingApprovalFixture.quotedServerCommand]))
                        if mode == "scrolling_resolved" {
                            sendFrame(fd, ["method": "serverRequest/resolved", "params": ["requestId": "fixture-rpc"]])
                        }
                    }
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
                case "thread/read", "thread/resume":
                    let tid = params["threadId"] as? String ?? rootID
                    let includeTurns = params["includeTurns"] as? Bool == true
                    var row: JSONObject
                    if tid == childA { row = childRowA }
                    else if tid == childB { row = childRowB }
                    else { row = ["id": rootID, "cwd": cwd, "status": (mode == "unloaded_child" || mode == "ambiguous_children" || mode == "legacy_child_32601") ? idleStatus : waitingStatus] }
                    if includeTurns { row["turns"] = [activeTurn] }
                    return ["id": id, "result": ["thread": row]]
                case "thread/turns/list":
                    if mode.hasPrefix("scrolling_") {
                        guard params["itemsView"] as? String == "notLoaded" else {
                            return ["id": id, "error": ["code": -32600, "message": "Full history exceeds transport limit"]]
                        }
                        let changed = mode == "scrolling_changed" && params["limit"] as? Int == 1
                        return ["id": id, "result": ["data": [["id": changed ? "turn-2" : "turn-1", "status": "inProgress"]]]]
                    }
                    if mode == "fallback_32601" {
                        return ["id": id, "error": ["code": -32601, "message": "Method not found"]]
                    }
                    return ["id": id, "result": ["data": [activeTurn]]]
                case "thread/items/list":
                    guard params["turnId"] as? String == "turn-1", params["threadId"] as? String == rootID,
                          params["deferOutput"] as? [String: Bool] == ["commandExecution": true, "mcpToolCall": true] else {
                        return ["id": id, "error": ["code": -32602, "message": "Unexpected item query"]]
                    }
                    if params["cursor"] == nil || mode == "scrolling_loop" {
                        let row: JSONObject = ["turnId": "turn-1", "item": ["type": "userMessage", "id": "prompt"]]
                        return ["id": id, "result": ["data": [row], "nextCursor": "older"]]
                    }
                    let item: JSONObject = mode == "scrolling_parallel" ? runningWithPIDItem :
                        ["id": "done", "type": "commandExecution", "status": "completed"]
                    let row: JSONObject = ["turnId": mode == "scrolling_foreign" ? "turn-2" : "turn-1", "item": item]
                    return ["id": id, "result": ["data": [row], "nextCursor": NSNull()]]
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

        // Turn output exceeds the frame limit. Check the pending quoted command
        // only after looking for competing operations on every page.
        guard let scrolling = PromptDetector.detectServerVerifiedCodex(ScrollingApprovalFixture.quotedScreen) else {
            throw AppError.message("Expected scrolling command prompt")
        }
        server.mode = "scrolling_pending"
        let pending = try await Task.detached {
            try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: scrolling)
        }.value
        try expectEqual(pending?.serverCommand, ScrollingApprovalFixture.quotedServerCommand)
        for mode in ["scrolling_resolved", "scrolling_parallel", "scrolling_changed", "scrolling_loop", "scrolling_foreign"] {
            server.mode = mode
            let result = try await Task.detached {
                try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: scrolling)
            }.value
            try expectNil(result, "Must hold \(mode)")
        }
    }

    func testStaticApprovalRecoversPartialProcessSnapshot() async throws {
        final class Reader: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func next(_ first: [ProcessRecord], _ live: [ProcessRecord]) -> [ProcessRecord] {
                lock.withLock { count += 1; return count == 1 ? first : live }
            }
        }
        for (agent, group) in [(AgentKind.codex, 0), (.claude, 82058), (.codex, 82057)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-static-approval-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let probe = ApprovalRecoveryProbe(), reader = Reader()
            let row = "82057 1 ttys897 82057 82057 Mon Sep 21 09:00:00 2026 /usr/local/bin/\(agent.rawValue)"
            let records = ProcessDiscovery.parse(row)
            let replaced = group == 82057
            let first = group == 0 ? [] : ProcessDiscovery.parse(replaced
                ? row.replacingOccurrences(of: "09:00:00", with: "09:00:01")
                : row.replacingOccurrences(of: "82057 82057", with: "82057 \(group)"))
            var session = AgentSession(id: records[0].key, agent: agent, pid: records[0].pid, started: records[0].started,
                tty: "/dev/" + records[0].tty, cwd: "/tmp/approval-fixture", terminal: .terminal)
            session.channel = .terminalScreen
            let adapter = ScreenHostAdapter(screens: { _ in TerminalSnapshot() },
                approve: { target, raw, _ in try probe.approve(target, raw) }, reveal: { _ in nil })
            let engine = try ApprovalEngine(paths: AppPaths(directory: directory), processReader: { reader.next(first, records) },
                screenAdapters: [.terminal: adapter], nativeKeyboardActivity: .inactive)
            defer { engine.stop() }
            engine.updateDiscovery([session], records: records)
            try engine.setAutomatic(session.id, enabled: true)
            engine.receiveScreen(sessionID: session.id, raw: recoveryPrompt("echo fixture", agent: agent), generation: "static")
            try await Task.sleep(for: .milliseconds(120))
            try expect(probe.inputs.isEmpty, "A partial or mismatched process must not receive input")
            if replaced {
                try await Task.sleep(for: .milliseconds(650))
                try expectEqual(reader.lock.withLock { reader.count }, 1, "A reused PID is not a temporary miss")
                try expect(probe.inputs.isEmpty)
            } else {
                try await waitForRecovery({ probe.inputs.count == 1 }, "Revalidate the original CLI without waiting for another screen")
                try expectEqual(reader.lock.withLock { reader.count }, 2)
            }
        }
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
        var writes = [], mode = 'minimized_other', idle = 0, backgroundTabReads = 0;
        const ObjC = {import: () => {}};
        const $ = {CGEventSourceSecondsSinceLastEventType: () => idle, CGEventSourceFlagsState: () => 0};
        const targetTab = {tty: () => '/dev/fixture', contents: () => {
          if (mode === 'typing_during_read') idle = 0;
          return dialog;
        }, processes: () => ['codex']};
        const otherTab = {tty: () => '/dev/other', contents: () => 'idle', processes: () => ['zsh']};
        function makeWindows() {
          if (mode === 'typing_during_read') {
            const front = {frontmost: () => true, miniaturized: () => false, tabs: () => [targetTab], selectedTab: () => targetTab};
            const back = {frontmost: () => false, miniaturized: () => false, tabs: () => { backgroundTabReads++; return [otherTab]; }};
            // Resolve the original tab through the bulk address query, independently of the typing guard.
            return Object.assign(() => [front, back], {
              0: front, id: () => [1, 2], tabs: {tty: () => [['/dev/fixture'], ['/dev/other']]},
              byId: id => ({tabs: {whose: query => () => id === 1 && query.tty === '/dev/fixture' ? [targetTab] : []}})
            });
          }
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
        js.evaluateScript("mode = 'typing_during_read'; idle = 10")
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "inputHeld", "Typing started while reading the unchanged dialog")
        try expectEqual(js.evaluateScript("idle")?.toInt32(), 0)
        try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 3, "No Return may be sent after typing begins")
        try expectEqual(js.evaluateScript("backgroundTabReads")?.toInt32(), 0, "The typing guard should only inspect tabs in front windows")
    }

#if DEBUG
    func testTerminalSelectionChangesDuringContinuousTyping() async throws {
        final class Selection: @unchecked Sendable {
            let lock = NSLock()
            var reads = 0
            func read() -> String {
                lock.withLock {
                    reads += 1
                    return reads == 1 ? "/dev/ttys891" : "/dev/other"
                }
            }
        }
        let tab = Selection(), probe = ApprovalRecoveryProbe()
        let keyboard = NativeKeyboardActivity(idleSeconds: { 0 }, frontmostBundle: { ScreenHost.terminal.bundleID },
            inputTargetTTY: { _ in tab.read() })
        let (engine, sessions, dir) = try recoveryEngine(probe, nativeKeyboardActivity: keyboard, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: dir) }
        let start = Date()
        engine.receiveScreen(sessionID: sessions[0].id, raw: recoveryPrompt("echo switch"), generation: "switch")
        while probe.inputs.isEmpty && Date().timeIntervalSince(start) < 12 { try await Task.sleep(for: .milliseconds(50)) }
        try expectEqual(probe.inputs.count, 1, "A held tab eventually resumes when typing moves to another tab")
        try expect(Date().timeIntervalSince(start) >= 7.9, "Do not probe Terminal every second during continuous typing")
        try expectEqual(tab.lock.withLock { tab.reads }, 3, "One initial hold and the two normal preflight checks after a switch")
    }

    func testTerminalTypingParksUntilQuietAcrossRepaints() async throws {
        final class SelectedTab: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func read() -> String { lock.withLock { count += 1 }; return "/dev/ttys891" }
        }
        let tab = SelectedTab(), activity = NativeTypingActivity(), probe = ApprovalRecoveryProbe()
        activity.set(idle: 0, bundle: ScreenHost.terminal.bundleID)
        var keyboard = activity.activity
        keyboard.inputTargetTTY = { _ in tab.read() }
        let (engine, sessions, dir) = try recoveryEngine(probe, nativeKeyboardActivity: keyboard, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: dir) }
        let id = sessions[0].id, prompt = recoveryPrompt("echo typing"), generation = "typing-repaint"
        func show(_ text: String) { engine.receiveScreen(sessionID: id, raw: text, generation: generation) }
        show(prompt)
        try await waitForRecovery({ engine.screens[id]?.retryAfter != nil }, "The selected Terminal tab must yield")
        for _ in 0..<12 {
            show("Working\nesc to interrupt")
            show(prompt)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(1050))
        try expectEqual(tab.lock.withLock { tab.count }, 1, "Stale timers and repaints must not query the selected tab while typing")
        try expectEqual(probe.inputs.count, 0)
        try expectEqual(engine.screens[id]?.validationFailures, 0)
        try expectEqual(engine.screens[id]?.dispatchDeferrals, 0)
        activity.set(idle: 2, bundle: ScreenHost.terminal.bundleID)
        try await waitForRecovery({ probe.inputs.count == 1 }, "A quiet unchanged dialog resumes automatically")
        activity.set(idle: 0, bundle: ScreenHost.terminal.bundleID)
        show("Working\nesc to interrupt")
        show(prompt)
        activity.set(idle: 2, bundle: ScreenHost.terminal.bundleID)
        try await Task.sleep(for: .milliseconds(1100))
        try expectEqual(probe.inputs.count, 1, "A transient working frame during typing cannot rearm a sent prompt")
        show("Working\nesc to interrupt")
        show(prompt)
        try await waitForRecovery({ probe.inputs.count == 2 }, "Work observed when quiet releases the previous receipt")
    }

    func testTerminalRefusedDispatchesStopAtFive() async throws {
        let probe = ApprovalRecoveryProbe()
        probe.alternateRefusals = true
        let (engine, sessions, dir) = try recoveryEngine(probe, nativeKeyboardActivity: .inactive, host: .terminal)
        defer { engine.stop(); try? FileManager.default.removeItem(at: dir) }
        let id = sessions[0].id, prompt = recoveryPrompt("echo collisions"), generation = "collision-test"
        func show(_ text: String) { engine.receiveScreen(sessionID: id, raw: text, generation: generation) }
        show(prompt)
        for count in 1...5 {
            try await waitForRecovery({ engine.screens[id]?.dispatchDeferrals == count }, "Each definite refusal consumes one attempt")
            try expectEqual(probe.inputs.count, count)
            show("Done\n› Draft 한글\nGPT-6.1-Sol max · ~/fixture · Ready · Context 35% left\n⚠ 1 warning · f2 to view")
            try expectEqual(engine.screens[id]?.dispatchDeferrals, count)
            try expectEqual(engine.screens[id]?.validationFailures, 0)
            if count < 5 {
                let delay = engine.screens[id]?.retryAfter?.timeIntervalSinceNow ?? 0
                try expect(delay >= min(8, 1.5 * pow(2, Double(count - 1))) - 0.5, "Back off before retrying")
                // Advance only the fixture's deadline after invalidating the old timer.
                engine.screens[id]?.retryAfter = .distantPast
            }
            show(prompt)
        }
        for _ in 0..<10 { show(prompt) }
        try await Task.sleep(for: .milliseconds(100))
        try expectEqual(probe.inputs.count, 5)
        try expect(engine.screens[id]?.reviewDetail != nil && engine.screens[id]?.scheduledID == nil)
        try expectEqual(engine.sessions[id]?.pendingInTerminal, true)
        show(recoveryPrompt("echo next"))
        try await waitForRecovery({ probe.inputs.count == 6 }, "The next genuinely different command is independent")
    }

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
