import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    func codexGoalTarget(_ session:AgentSession,threadID:String?) async throws -> CodexReplyTarget {
        let target:CodexReplyTarget
        if let threadID {target=try await questionTransport.prepareQueue(session,threadID)}
        else {target=try await questionTransport.prepareMessage(session)}
        guard UUID(uuidString:target.threadID) != nil,threadID==nil || threadID==target.threadID else {throw RemoteHTTPError(409,"원래 Codex 대화를 다시 선택해주세요.")}
        // Without a control server, only the thread opened by this exact CLI
        // can receive a slash command. A same-folder thread is not sufficient.
        if !target.queueAvailable,threadID != nil {
            let original=try await questionTransport.prepareMessage(session)
            guard original.threadID==target.threadID,original.home==target.home else {throw RemoteHTTPError(409,"선택한 대화가 원래 터미널의 대화와 다릅니다.")}
        }
        try validateCodexQueueSession(session,threadID:target.threadID)
        return target
    }
    private func manualGoalHold(_ id:String)->String {
        if let value=manualGoalHoldCache[id] {return value}
        let value=store.value("manualGoalHold:"+id) ?? "";manualGoalHoldCache[id]=value
        if manualGoalHoldCache.count>512 {manualGoalHoldCache=manualGoalHoldCache.filter {sessions[$0.key] != nil || $0.key==id}}
        return value
    }
    func hasManualGoalHold(_ id:String)->Bool {groupBlockedGoals.contains(id) || codexAccountInputHeld(id) || codexAccountContinuationHeld(id) || !manualGoalHold(id).isEmpty}
    func codexAccountContinuationHeld(_ id: String) -> Bool {
        guard let session = sessions[id], session.agent == .codex else { return false }
        for state in codexAccountTransitionStates.values {
            var holds=state.continuationHolds ?? state.threads.filter{!$0.active}.reduce(into:[:]){$0[$1.id]=$1.stopToken}
            for (thread,turn) in state.reservations {holds[thread]=turn}
            guard !holds.isEmpty else {continue}
            guard state.witnesses.contains(where: { $0.pid == session.pid && $0.started == session.started && $0.tty == session.tty }) else { continue }
            // Without fresh per-session turn evidence, keep recovery paused.
            // This does not change automatic-approval preferences or block a
            // user's native/web continuation. A new authoritative turn releases
            // only the old turn's continuation hold, including after restore.
            guard let current = codexTurns[id], current.observedAt >= state.since else { return true }
            if let stopped = holds[current.state.threadID] {
                if current.state.turnID == nil || current.state.turnID == stopped { return true }
            }
        }
        return false
    }
    func setManualGoalHold(_ id:String,_ value:String) throws {
        try store.set("manualGoalHold:"+id,value);manualGoalHoldCache[id]=value
    }
    public func codexDefaultSpeed(home: String, expected: CodexSpeedSettings? = nil,
                                  change: CodexProcessingSpeed? = nil) async throws -> CodexSpeedSettings {
        try await Task.detached(priority: .userInitiated) {
            try CodexSpeedControl.defaults(home: home, expected: expected, change: change)
        }.value
    }

    public func codexSessionSpeed(_ id: String, expected: CodexSpeedSettings? = nil,
                                  change: CodexProcessingSpeed? = nil) async throws -> CodexSpeedSettings {
        let updated = try await withCodexSessionSettings(id) { target, cwd, connection in
            try CodexSpeedControl.settings(home: target.home, threadID: target.threadID, cwd: cwd, expected: expected, change: change) {
                try connection.request($0, $1, classifyError: true)
            }
        }
        if let change, let thread = updated.threadID {
            let selected = TerminalProfileExecutionSettings(model: updated.model, serviceTier: change.rawValue)
            try rememberCodexSettings(selected.fillingMissing(from: selectedCodexSettings(home: updated.home, thread: thread)),
                                      home: updated.home, thread: thread)
        }
        return updated
    }

    public func codexModelOptions(_ id: String) async throws -> CodexSessionModelOptions {
        try await withCodexSessionSettings(id) { target, cwd, connection in
            try CodexSessionModelOptions.read(target, cwd: cwd, connection: connection)
        }
    }

    public func applyCodexModelSettings(_ id: String, expected: CodexSessionModelOptions, model: String?, effort: String?, speed: CodexProcessingSpeed?) async throws -> CodexSessionModelOptions {
        let updated = try await withCodexSessionSettings(id) { target, cwd, connection in
            guard target.threadID == expected.threadID, target.home == expected.home else {
                throw AppError.message("선택한 세션의 대화가 바뀌었습니다.")
            }
            let current = try CodexSessionModelOptions.read(target, cwd: cwd, connection: connection, includeSpeed: false)
            if model == nil, current.currentModel != expected.currentModel {
                throw AppError.message("설정 창을 연 뒤 모델이 변경되었습니다. 창을 다시 열어 현재 모델의 설정을 확인해주세요.")
            }
            guard let option = current.models.first(where: { $0.id == (model ?? current.currentModel) }),
                  effort.map(option.efforts.contains) ?? true, speed.map(option.speeds.contains) ?? true else {
                throw AppError.message("현재 모델이 선택한 설정을 지원하지 않습니다.")
            }
            var params: JSONObject = ["threadId": target.threadID]
            if let model { params["model"] = model }
            if let effort { params["effort"] = effort }
            if let speed { params["serviceTier"] = speed.rawValue }
            guard params.count > 1 else { return current }
            _ = try connection.request("thread/settings/update", params)
            for delay in [0.0, 0.1, 0.3] {
                try Task.checkCancellation()
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                let row = try CodexSessionModelOptions.thread(target, cwd: cwd, connection: connection)
                let actualModel = row["model"] as? String
                let actualEffort = row["reasoningEffort"] as? String
                if (model == nil || actualModel == model) && (effort == nil || actualEffort == effort) {
                    var currentSpeed = actualModel == expected.currentModel ? expected.currentSpeed : nil
                    if let speed {
                        let tier = try CodexSpeedControl.currentTier(id: target.threadID, row: row) {
                            try connection.request($0, $1, classifyError: true)
                        }
                        guard tier == nil || tier == speed.rawValue else {
                            throw AppError.message("처리 속도 변경을 요청했지만 Codex에서 선택한 속도를 아직 확인하지 못했습니다.")
                        }
                        currentSpeed = speed
                    }
                    return CodexSessionModelOptions(currentModel: actualModel, currentEffort: actualEffort, currentSpeed: currentSpeed,
                        models: current.models, threadID: target.threadID, home: target.home)
                }
            }
            throw AppError.message("Codex에 변경 요청을 보냈지만 현재 대화에서 선택한 모델·추론 수준을 확인하지 못했습니다.")
        }
        if model != nil || effort != nil || speed != nil {
            let settings = TerminalProfileExecutionSettings(model: updated.currentModel, reasoningEffort: updated.currentEffort,
                                                            serviceTier: updated.currentSpeed?.rawValue)
            let prior = selectedCodexSettings(home: updated.home, thread: updated.threadID)
            try rememberCodexSettings(settings.fillingMissing(from: prior), home: updated.home, thread: updated.threadID)
        }
        return updated
    }

    private func withCodexSessionSettings<T: Sendable>(_ id: String, operation: @escaping @Sendable (CodexReplyTarget, String, CodexQueueConnection) throws -> T) async throws -> T {
        guard let session = sessions[id], session.agent == .codex, session.phase != .ended else {
            throw AppError.message("실행 중인 Codex 세션을 선택해주세요.")
        }
        let conversationStarted = groupConversationStarts[id]?.since
        func validateSession() throws {
            try Task.checkCancellation()
            try validateCodexQueueSession(session, threadID: nil)
            guard groupConversationStarts[id]?.since == conversationStarted,
                  sessions[id]?.codexApprovalBinding?.threadID == session.codexApprovalBinding?.threadID else {
                throw AppError.message("설정을 확인하는 동안 현재 대화가 바뀌었습니다.")
            }
        }
        guard let observed = try await readSessionGroupSessions(runtimeID: id, reconcile: false).first,
              !observed.providerIdentityAmbiguous else { throw AppError.message("이 터미널의 현재 대화 ID를 확인해주세요.") }
        var server = try await questionTransport.queueHome(session)
        guard server.queueAvailable else { throw AppError.message("이 대화의 설정을 변경하려면 세션 상세에서 Codex 서버에 연결해주세요.") }
        if let known = observed.conversationID ?? session.codexApprovalBinding?.threadID {
            server.threadID = known
        } else if let named = await groupNamedConversation(session, checkResumeTitle: true), named.home == server.home {
            server.threadID = named.id
        } else {
            try validateSession()
            server.threadID = try await statusConversationID(session, backgroundOnly: true, markRepeatedCard: true)
        }
        let target = server
        guard let uuid = UUID(uuidString: target.threadID),
              invalidatedGroupConversationIDs[id]?.contains(uuid) != true,
              observed.providerHome == nil || observed.providerHome == target.home else {
            throw AppError.message("설정을 변경할 현재 대화 ID를 확인하지 못했습니다.")
        }
        try validateSession()
        let result = try await Task.detached(priority: .userInitiated) {
            let connection = try CodexQueueConnection(home: target.home, requestScopedDeadline: true)
            guard CodexServerLocation.connectedHome(pid: session.pid, hints: [target.home], peerPID: try connection.peerProcessID()) == target.home else {
                throw AppError.message("이 대화의 설정을 변경하려면 세션 상세에서 Codex 서버에 연결해주세요.")
            }
            return try operation(target, session.cwd, connection)
        }.value
        try validateSession()
        return result
    }

    public func remoteCodexGoal(sessionID:String,threadID:String?=nil) async throws -> RemoteCodexGoal {
        guard let session=sessions[sessionID],session.agent == .codex,session.phase != .ended else {throw RemoteHTTPError(404,"실행 중인 Codex 세션을 선택해주세요.")}
        let target=try await codexGoalTarget(session,threadID:threadID)
        let goal=try await codexGoals.read(target,session.cwd)
        try validateCodexQueueSession(session,threadID:target.threadID)
        if let goal,let hold=try? JSONDecoder().decode(ManualGoalHold.self,from:Data(manualGoalHold(sessionID).utf8)),
           !hold.belongs(to:goal) || hold.action=="resume" && goal.status == .active {
            try setManualGoalHold(sessionID,"")
        }
        var ready=target.queueAvailable,detail="Goal 취소는 목표를 해제합니다. 대화는 보존되며 실행 중인 작업은 계속될 수 있습니다."
        if !ready,goal != nil {
            let frame=try await remoteTerminal(sessionID:sessionID,realtime:true)
            ready=frame.inputReason==nil && frame.keys.contains("submit") && CodexGoalScreen.ready(frame.screen)
            detail=ready ? "원래 터미널에 Goal 명령을 전달합니다. 목표를 취소해도 대화는 보존됩니다.":"원래 터미널이 빈 입력 대기 상태가 되면 Goal을 변경할 수 있습니다. 작성 중인 입력과 실행 중인 작업을 먼저 확인해주세요."
        }
        try validateCodexQueueSession(session,threadID:target.threadID)
        return RemoteCodexGoal(sessionID:sessionID,threadID:target.threadID,goal:goal,revision:goal?.revision,transport:target.queueAvailable ? "control":"terminal",canResume:ready && goal?.canResume==true,canCancel:ready && goal != nil,detail:detail)
    }
    func changeCodexGoal(_ session:AgentSession,object:JSONObject,action:CodexGoalAction) async throws -> JSONObject {
        let id=session.id
        guard session.agent == .codex,let thread=object["threadID"] as? String,let revision=object["goalRevision"] as? String,
              !changingGoals.contains(id),!automaticInputBusy(id),!remoteInputSessions.contains(id) else {throw RemoteHTTPError(409,"현재 Goal과 진행 중인 입력을 다시 확인해주세요.",diagnostics:["delivery":"not_started"])}
        changingGoals.insert(id);defer {changingGoals.remove(id)}
        let target=try await codexGoalTarget(session,threadID:thread),threadKey=target.home+"\u{0}"+thread
        guard changingGoalThreads.insert(threadKey).inserted else {throw RemoteHTTPError(409,"이 대화의 Goal을 변경 중입니다. 결과를 기다려주세요.",diagnostics:["delivery":"not_started"])}
        defer {changingGoalThreads.remove(threadKey)}
        guard let expected=try await codexGoals.read(target,session.cwd),expected.revision==revision,
              action == .cancel || expected.canResume else {throw RemoteHTTPError(409,"Goal이나 재개 조건이 바뀌었습니다. 최신 목표를 확인해주세요.",diagnostics:["delivery":"not_started"])}
        try validateCodexQueueSession(session,threadID:thread)
        guard !automaticInputBusy(id) else {throw RemoteHTTPError(409,"이미 진행 중인 승인 입력의 결과를 기다려주세요.",diagnostics:["delivery":"not_started"])}
        // Persist the hold before any write. A lost acknowledgement or restart
        // must not let a stale blocked footer revive this user's cancelled Goal.
        try setManualGoalHold(id,String(decoding:JSONEncoder().encode(ManualGoalHold(goal:expected,action:action.rawValue)),as:UTF8.self))
        cancelCapacityResume(id);cancelCodexProgressCheck(id)
        var event=AuditEvent(sessionID:id,summary:action == .resume ? "Goal 재개":"Goal 취소",outcome:"Goal 명령 전달 확인 중",source:"웹 Goal 관리",context:AuditContext(session:session),answer:action.command)
        guard log(event) else {throw RemoteHTTPError(503,"Goal 변경 기록을 저장하지 못했습니다.",diagnostics:["delivery":"not_started"])}
        var started=false
        do {
            if target.queueAvailable {
                try validateCodexQueueSession(session,threadID:thread)
                started=true
                _ = try await codexGoals.change(target,session.cwd,expected,action)
            } else {
                let frame=try await remoteTerminal(sessionID:id,realtime:true)
                guard frame.inputReason==nil,frame.keys.contains("submit"),CodexGoalScreen.ready(frame.screen) else {throw RemoteHTTPError(409,"원래 Codex의 빈 입력창을 확인해주세요. 초안이나 작업을 변경하지 않았습니다.",diagnostics:["delivery":"not_started"])}
                let freshTarget=try await questionTransport.prepareMessage(session)
                guard freshTarget.threadID==thread,freshTarget.home==target.home,
                      try await codexGoals.read(freshTarget,session.cwd)?.revision==revision else {throw RemoteHTTPError(409,"원래 대화나 Goal이 바뀌었습니다.",diagnostics:["delivery":"not_started"])}
                // The input path rechecks process, TTY, exact screen and source
                // immediately before writing, and never retries this command.
                started=true
                _ = try await remoteInput(["sessionID":id,"revision":frame.revision,"kind":"submit","text":action.command],automaticAuthorization:{
                    try self.validateCodexQueueSession(session,threadID:thread)
                    guard self.changingGoals.contains(id) else {throw CancellationError()}
                }, callerConfirmsCommand:true)
                // Read-only confirmation; never type the command again.
                var confirmed=false
                for _ in 0..<8 {
                    try await Task.sleep(for:.milliseconds(150))
                    let value=try await codexGoals.read(freshTarget,session.cwd)
                    try validateCodexQueueSession(session,threadID:thread)
                    if action == .cancel ? value==nil:value?.status == .active && value?.createdAt==expected.createdAt && value?.objective==expected.objective {confirmed=true;break}
                }
                guard confirmed else {throw AppError.message("Goal 명령의 반영을 아직 확인하지 못했습니다. 자동으로 다시 보내지 않습니다. 상태를 갱신해주세요.")}
            }
            if action == .resume {try setManualGoalHold(id,"")}
            event.outcome=action == .resume ? "Goal 재개 확인":"Goal 취소 확인";_ = log(event)
            return ["ok":true,"message":action == .resume ? "Goal을 재개했습니다.":"Goal을 취소했습니다. 대화는 보존됩니다. 현재 실행 중인 작업은 계속될 수 있습니다."]
        } catch {
            event.outcome=started ? "Goal 결과 확인 필요":"Goal 미전달";_ = log(event)
            var diagnostics=(error as? RemoteHTTPError)?.diagnostics ?? [:]
            if diagnostics["delivery"]==nil {diagnostics["delivery"]=started ? "unknown":"not_started"}
            throw RemoteHTTPError((error as? RemoteHTTPError)?.status ?? 503,error.localizedDescription,diagnostics:diagnostics)
        }
    }
}
