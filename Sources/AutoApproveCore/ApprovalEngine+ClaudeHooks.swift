import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    /// Legacy helpers pass unanswered requests back to Claude. New helpers use the durable bridge below.
    public func handleHook(_ payload: JSONObject, deferApproval: Bool = false) -> JSONObject {
        handleHook(payload, deferApproval: deferApproval, prepared: nil)
    }

    /// Resolve previously unseen workers with the CLI-only inventory. Steady-state
    /// hooks verify just the sending process and the owner whose policy they use.
    private func verifyClaudeHookSource(_ id: String, pid: Int32, verifyOwner: Bool) -> Bool {
        func live(_ key: String, _ pid: Int32) -> Bool {
            guard let rows = try? singleProcessReader(pid) else { return false }
            return rows.contains { $0.pid == pid && $0.key == key && $0.agent == .claude }
        }
        if sessions[id] == nil || sessions[id]?.phase == .ended || !records.contains(where: { $0.key == id }) {
            guard let snapshot = try? discoveryReader(), snapshot.contains(where: { $0.key == id && $0.agent == .claude }) else { return false }
            updateDiscovery(ProcessDiscovery.sessions(snapshot), records: snapshot)
        } else {
            guard live(id, pid) else { return false }
            if verifyOwner { reconcileClaudeParents(registrations: claudeRegistryReader(records)) }
        }
        guard verifyOwner, claudeParents[id] != nil else { return true }
        guard let owner = ownerID(id), let parent = sessions[owner] else { return false }
        if live(owner, parent.pid) { return true }
        // A missing owner invalidates inherited approval; reconcile the exceptional
        // exit so manual child requests and the session list see the same policy.
        if let snapshot = try? discoveryReader() {
            updateDiscovery(ProcessDiscovery.sessions(snapshot), records: snapshot)
        }
        return false
    }

    func handleHook(_ payload: JSONObject, deferApproval: Bool, prepared: ClaudeHookRequest?) -> JSONObject {
        guard let event = payload["hook_event_name"] as? String,
              let providerID = payload["session_id"] as? String, !providerID.isEmpty,
              let requestID = payload["requestID"] as? String else { return [:] }
        let pid = (payload["agentPID"] as? NSNumber)?.int32Value ?? 0
        let started = payload["agentStarted"] as? String ?? ""
        let key = pid > 0 && !started.isEmpty ? "process:\(pid):\(started)" : "claude:\(providerID)"
        guard event == "SessionStart" || !retiredProviderEvent(key, providerID) else { return [:] }
        // A new child may call its hook before the polling loop has discovered it.
        var lineageVerified = true
        if pid > 0, !records.contains(where: { $0.key == key }) || claudeParents[key] != nil || sessions[key]?.terminal == .claudeBackground {
            let verified = verifyClaudeHookSource(key, pid: pid, verifyOwner: true)
            lineageVerified = verified || (claudeParents[key] == nil && sessions[key]?.terminal != .claudeBackground)
        } else {
            reconcileClaudeParents(registrations: claudeRegistryReader(records))
        }
        var session = sessions[key] ?? AgentSession(id: key, agent: .claude, pid: pid, started: started, tty: payload["tty"] as? String ?? "", cwd: payload["cwd"] as? String ?? "", terminal: .unknown)
        guard session.agent == .claude else { return [:] }
        if event != "Notification" {
            claudeHookObservedAt[key] = Date()
            recoveredClaudeStates.remove(key)
        }
        // Hooks can arrive before the first process scan after an app restart.
        if sessions[key] == nil { restorePreferences(&session) }
        if let cwd = payload["cwd"] as? String, !cwd.isEmpty, session.cwd != cwd {
            session.cwd = cwd; session.gitBranch = nil
        }
        if event == "SessionStart", payload["source"] as? String == "clear", lineageVerified,
           let before = session.providerID ?? groupConversationStarts[key]?.id, before != providerID,
           (try? profileStore.autosaveProfileID()) != nil, let record = records.first(where: { $0.key == key }),
           !isBackgroundGroupSession(session) {
            let home = TerminalProfileExecutionSettingsReader.home(for: .claude, environment: ProcessEnvironment.read(record) ?? [:])
            autosaveClearedConversation(.init(session: session, conversationID: providerID, providerHome: home), previous: [before])
        }
        if event == "SessionStart", lineageVerified {
            noteProviderTransition(key, previous: session.providerID ?? groupConversationStarts[key]?.id, current: providerID)
        }
        session.providerID = providerID; session.lastActivity = Date()
        // A hook owns this session now; any queued screen approval is obsolete.
        clearScreen(key, keepRemote: false)
        session.channel = event == "SessionEnd" ? .none : .hook
        session.detail = "Claude의 권한 요청을 직접 받습니다. 네트워크 확인 등 일부 요청은 터미널에서 처리합니다."
        if !lineageVerified { session.detail = "메인 세션의 실행 상태를 확인하지 못해 백그라운드 자동 승인을 멈췄습니다." }
        let tool = payload["tool_name"] as? String ?? ""
        let input = payload["tool_input"] as? JSONObject ?? [:]
        let summary = prepared?.summary ?? QuestionDetector.hookSummary(tool: tool, input: input, message: payload["message"] as? String)
        let request: String?
        if let prepared { request = prepared.inputJSON }
        else { request = (try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } }
        let needsAnswer = ["AskUserQuestion", "ExitPlanMode", "EnterPlanMode"].contains(tool)
        let risk: SystemCommandRisk?
        // A missing/empty payload cwd can inherit a different session cwd.
        // Reinspect in that effective directory; never cache installer sources.
        if let prepared, (payload["cwd"] as? String ?? "") == session.cwd { risk = prepared.systemCommandRisk }
        else { risk = ["PreToolUse", "PermissionRequest"].contains(event)
            ? sessionCommandRisk(tool: tool, input: input, summary: summary, cwd: session.cwd) : nil
        }
        if event != "Notification" {
            session.systemCommandRisk = risk
            groupDeletionHooks[key] = nil
            groupHookRisk[key] = nil
            if let risk, lineageVerified, let prepared,
               records.contains(where: { $0.key == key && $0.agent == .claude }), pid > 0,
               let assignments = try? groupOrchestration().assignments.filter({
                   $0.workerSessionID == key && $0.status == .working && $0.isDelivered
               }), !assignments.isEmpty {
                groupHookRisk[key] = risk
                if assignments.count == 1, let task = assignments.first {
                    groupDeletionHooks[key] = GroupDeletionHook(request: prepared, task: task, session: session, risk: risk)
                }
            }
        }
        if ["UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest"].contains(event) {
            if event == "UserPromptSubmit" || claudeWorkIDs[key] == nil { claudeWorkIDs[key] = UUID().uuidString }
            session.completion = nil
        } else if event == "SessionStart" || event == "SessionEnd" {
            agyEvents.removeValue(forKey: key)
            claudeWorkIDs.removeValue(forKey: key); session.completion = nil
        }
        if event == "UserPromptSubmit" {
            claudeGroupPrompts.removeValue(forKey: key)
            if lineageVerified, let prompt = payload["prompt"] as? String {
                let turn = "claude:" + requestID
                claudeGroupPrompts[key] = (prompt, turn)
                if SessionGroupMessage.terminalMessageID(prompt) != nil {
                    receiveGroupTurn(conversation: providerID, turn: turn, prompt: prompt, response: nil)
                } else if let task = try? groupOrchestration().assignments.last(where: {
                    $0.workerSessionID == key && $0.workerConversationID?.lowercased() == providerID.lowercased() &&
                        $0.status == .working
                }), let box = try? groupMailbox() {
                    _ = try? box.transaction {
                        if try box.confirmedPrompt(task.id, conversation: providerID, prompt: prompt),
                           try box.claimTurn(task.id, turn: turn) {
                            try box.notePromptReceipt(task.id)
                        }
                    }
                }
            }
        } else if ["SessionStart", "SessionEnd", "StopFailure"].contains(event) {
            claudeGroupPrompts.removeValue(forKey: key)
        }
        var response: JSONObject = [:]
        if let risk {
            let toolID = (payload["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? requestID
            recordGuardDecision(risk, session: session, identity: "hook:" + providerID + ":" + toolID, summary: summary)
            if !risk.blocksAutomatically {
                session.systemSafety = nil
                session.setPhase(.approval, detail: risk.detail)
                session.pendingSummary = summary; session.pendingInTerminal = true
                sessions[key] = session
                publish()
                return event == "PreToolUse" ? risk.manualHookResponse : [:]
            }
            session.systemSafety = SystemSafetyNotice(id: "hook:" + providerID + ":" + toolID, risk: risk, request: summary)
            session.setPhase(.approval, detail: risk.detail); session.pendingSummary = summary; session.pendingInTerminal = true
            if !deferApproval, lineageVerified, effectiveAutomatic(key, fallback: session), !snapshot.paused {
                let audit = AuditEvent(sessionID: key, summary: summary, outcome: "시스템 변경 거절 · 안전한 대안 안내", source: "Claude 훅",
                    tool: tool, request: request, answer: risk.guidance)
                if log(audit, session: session) {
                    response = risk.denial(event: event)
                    session.systemSafety?.phase = .guided
                    session.systemSafety?.message = "시스템 변경을 거절하고 같은 Claude 대화에 안전한 대안을 전달했습니다."
                    session.setPhase(.working, detail: session.systemSafety!.message)
                    session.pendingSummary = nil; session.pendingInTerminal = false; session.pendingRequestID = nil
                }
            }
            sessions[key] = session
            snapshot.health.claude = "연결됨 · 세션 이벤트 수신 중"; publish()
            return response
        }
        if tool == "AskUserQuestion", ["PreToolUse", "PermissionRequest"].contains(event),
           let confirmation = AutomaticQuestionDecision.detect(input) {
            // tool_use_id joins PreToolUse and PermissionRequest for one logical question.
            let toolID = (payload["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? requestID
            let first = rememberHook(key + ":question:" + providerID + ":" + toolID)
            if first {
                session.setPhase(.input, detail: "Claude가 자동 확인 질문의 응답을 기다리고 있습니다.")
                session.pendingSummary = summary; session.pendingInTerminal = true
                session.pendingRequestID = "hook:\(providerID):\(toolID)"
                if !deferApproval, lineageVerified, effectiveAutomatic(key, fallback: session), !snapshot.paused,
                   risk == nil {
                    let audit = AuditEvent(sessionID: key, summary: summary, outcome: "질문 응답 전달", source: "Claude 훅",
                        tool: tool, request: request, answer: confirmation.answer)
                    if log(audit, session: session) {
                        let updated = confirmation.updatedInput(input)
                        if event == "PreToolUse" {
                            response = ["hookSpecificOutput": ["hookEventName": event, "permissionDecision": "allow", "updatedInput": updated]]
                        } else {
                            response = ["hookSpecificOutput": ["hookEventName": event, "decision": ["behavior": "allow", "updatedInput": updated]]]
                        }
                        session.setPhase(.working, detail: "확인 질문에 ‘\(confirmation.answer)’ 응답을 전달했습니다.")
                        session.pendingSummary = nil; session.pendingInTerminal = false
                        session.pendingRequestID = nil
                    } else {
                        session.activityDetail = "응답 내역을 저장하지 못했습니다. 터미널에서 질문에 답해주세요."
                    }
                } else if !deferApproval {
                    session.activityDetail = snapshot.paused
                        ? "전체 자동 승인이 일시정지되어 ‘예’로 응답하지 않았습니다. 현재 질문은 원래 세션에서 답해주세요."
                        : "이 세션의 자동 승인이 꺼져 있어 ‘예’로 응답하지 않았습니다. 켜면 다음 예·아니오 질문부터 응답합니다."
                    log(AuditEvent(sessionID: key, summary: summary, outcome: "터미널에서 확인", source: "Claude 훅", tool: tool, request: request), session: session)
                }
            }
            sessions[key] = session; snapshot.health.claude = "연결됨 · 세션 이벤트 수신 중"; publish()
            return response
        }
        switch event {
        case "SessionStart": session.setPhase(.unknown, detail: "Claude 세션을 연결했습니다. 다음 작업 이벤트를 기다리고 있습니다."); session.pendingSummary = nil; session.pendingInTerminal = false
        case "PermissionRequest":
            session.setPhase(needsAnswer ? .input : .approval, detail: needsAnswer ? "Claude가 질문에 대한 응답을 기다리고 있습니다." : "Claude가 실행 권한에 대한 응답을 기다리고 있습니다."); session.pendingSummary = summary; session.pendingInTerminal = true
            let fingerprint = key + ":" + requestID
            let first = rememberHook(fingerprint)
            if !deferApproval, lineageVerified, effectiveAutomatic(key, fallback: session), !snapshot.paused, first, !needsAnswer,
               risk == nil {
                response = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]]]
                session.setPhase(.working, detail: "권한을 승인해 작업을 계속합니다."); session.pendingSummary = nil; session.pendingInTerminal = false
                if !log(AuditEvent(sessionID: key, summary: summary, outcome: "승인 전달", source: "Claude 훅", tool: tool, request: request), session: session) {
                    response = [:]
                    session.setPhase(.approval, detail: "승인 내역을 저장하지 못했습니다. 터미널에서 요청을 확인해주세요.")
                    session.pendingSummary = summary; session.pendingInTerminal = true
                }
            } else if first && !deferApproval {
                log(AuditEvent(sessionID: key, summary: summary, outcome: "터미널에서 확인", source: "Claude 훅", tool: tool, request: request), session: session)
            }
        case "SessionEnd":
            sessions[key] = session
            prepareExitRecovery(key, userEnded: SessionExitRecovery.userEndedClaudeSession(reason: payload["reason"] as? String))
            session = sessions[key] ?? session
            session.setPhase(.ended, detail: "Claude 세션 종료 이벤트를 받았습니다."); session.automatic = false; session.pendingSummary = nil; session.pendingInTerminal = false
        case "StopFailure":
            let failure = payload["error"] as? String ?? "unknown"
            let detail = payload["last_assistant_message"] as? String ?? payload["error_details"] as? String ?? failure
            session.completion = nil
            session.setPhase(.idle,detail:"Claude가 오류로 요청을 중단했습니다.",monitoring:false)
            session.pendingSummary = nil; session.pendingInTerminal = false; session.pendingRequestID = nil
            if session.interruption?.needsAttention != true {
                session.interruption = SessionInterruption(id:UUID().uuidString,kind:.claudeFailure(failure),detail:detail)
            }
        case "Stop":
            let groupPrompt = claudeGroupPrompts.removeValue(forKey: key)
            guard !session.pendingInTerminal else { break }
            // A normal completion supersedes the preceding failed turn. Keeping its
            // error active would restart the CLI later when the user exits normally.
            if session.interruption?.needsAttention == true {
                session.interruption?.recoveredAt = Date(); session.interruption?.resumeUncertain = false
            }
            capacityStates.removeValue(forKey: key)
            let background = payload["background_tasks"] as? [Any] ?? []
            let scheduled = payload["session_crons"] as? [Any] ?? []
            if !background.isEmpty || !scheduled.isEmpty {
                session.completion = nil
                session.setPhase(.idle, detail: "Claude 응답은 끝났고 다음 지시를 받을 수 있습니다. 백그라운드 작업 또는 예약된 후속 작업을 모니터링 중입니다.", monitoring: true)
                session.pendingSummary = nil
            } else {
                if lineageVerified, let groupPrompt {
                    receiveGroupTurn(conversation: providerID, turn: groupPrompt.turn, prompt: groupPrompt.prompt, response: payload["last_assistant_message"] as? String)
                }
                if let workID = claudeWorkIDs.removeValue(forKey: key) ?? (session.phase == .working ? UUID().uuidString : nil) {
                    let completion = WorkCompletion(id: "claude:\(providerID):\(workID)", summary: payload["last_assistant_message"] as? String)
                    session.completion = completion
                    if groupPrompt.flatMap({ SessionGroupMessage.terminalMessageID($0.prompt) }) == nil {
                        noteGroupCompletion(key, completion, conversation: providerID, prompt: groupPrompt?.prompt, turn: groupPrompt?.turn)
                    }
                }
                session.setPhase(.idle, detail: "Claude의 응답 완료 이벤트를 받았습니다. 다음 지시를 기다리고 있습니다.", monitoring: false); session.pendingSummary = nil
            }
        case "Notification":
            let type = payload["notification_type"] as? String ?? ""
            // Generic reminders must not erase the actual question and its choices.
            if type == "permission_prompt", !(session.phase == .input && session.pendingInTerminal) { session.setPhase(.approval, detail: "Claude가 실행 권한에 대한 응답을 기다리고 있습니다."); session.pendingInTerminal = true; if session.pendingSummary == nil, !summary.isEmpty { session.pendingSummary = summary } }
            else if type == "idle_prompt", !session.pendingInTerminal { session.setPhase(.idle, detail: session.backgroundMonitoring == true ? "Claude는 다음 지시를 기다리며 백그라운드 작업을 모니터링하고 있습니다." : "Claude의 입력 대기 알림을 받았습니다."); session.pendingSummary = nil }
            else if type == "elicitation_dialog" { session.setPhase(.input, detail: "Claude가 질문에 대한 응답을 기다리고 있습니다."); session.pendingSummary = summary; session.pendingInTerminal = true }
        case "PreToolUse":
            session.setPhase(needsAnswer ? .input : .working, detail: needsAnswer ? "Claude가 질문에 대한 응답을 기다리고 있습니다." : "Claude의 도구 실행 이벤트를 받았습니다.")
            session.pendingSummary = needsAnswer ? summary : nil; session.pendingInTerminal = needsAnswer
        case "UserPromptSubmit", "PostToolUse":
            if session.interruption?.needsAttention == true { session.interruption?.recoveredAt = Date(); session.interruption?.resumeUncertain = false }
            session.setPhase(.working, detail: "Claude가 요청을 처리하고 있습니다."); session.pendingSummary = nil; session.pendingInTerminal = false
        default: break
        }
        if session.pendingSummary == nil {
            session.pendingRequestID = nil
        } else if ["PreToolUse", "PermissionRequest"].contains(event) {
            if let toolID = payload["tool_use_id"] as? String, !toolID.isEmpty {
                session.pendingRequestID = "hook:\(providerID):\(toolID)"
            } else if event == "PreToolUse" || session.pendingRequestID == nil {
                session.pendingRequestID = "hook:\(providerID):\(requestID)"
            }
        }
        let newPermission = session.phase == .approval && session.pendingInTerminal &&
            (sessions[key]?.phase != .approval || sessions[key]?.pendingRequestID != session.pendingRequestID)
        sessions[key] = session
        if !deferApproval, newPermission,
           event == "PermissionRequest" || (event == "Notification" && payload["notification_type"] as? String == "permission_prompt") {
            requestApprovalScreen(session)
        }
        if session.phase == .idle,
           event == "Stop" || (event == "Notification" && payload["notification_type"] as? String == "idle_prompt") {
            wakeGroupMailbox(key)
        }
        if session.interruption != nil { persistInterruption(key) }
        snapshot.health.claude = "연결됨 · 세션 이벤트 수신 중"; publish()
        if event == "UserPromptSubmit", let context = groupDelegationContext(sessionID: key, prompt: payload["prompt"] as? String) {
            response["hookSpecificOutput"] = ["hookEventName": "UserPromptSubmit", "additionalContext": context]
        }
        return response
    }

    private func groupDelegationContext(sessionID: String, prompt: String?, at now: Date = Date()) -> String? {
        guard let prompt, let id = SessionGroupMessage.terminalMessageID(prompt),
              let receipt = groupMailboxDelegations[id], receipt.sessionID == sessionID,
              now.timeIntervalSince(receipt.at) < 600, prompt == receipt.prompt,
              let message = try? groupMailbox().message(id), message.lastError != "queueCleared" else { return nil }
        return receipt.context
    }

    func rememberHook(_ fingerprint: String) -> Bool {
        guard handledHookIDs.insert(fingerprint).inserted else { return false }
        hookIDOrder.append(fingerprint)
        if hookIDOrder.count > 4096 { handledHookIDs.remove(hookIDOrder.removeFirst()) }
        return true
    }

    private func bridgeResponse(_ response: JSONObject? = nil) -> JSONObject {
        if let response { return ["autoapproveBridge": ["response": response, "waitSupported": true]] }
        return ["autoapproveBridge": ["waiting": true, "waitSupported": true]]
    }

    /// Hold Claude's hook only for an answer AutoApprove sends within its confirmation delay.
    /// Every other request returns at once, so Claude's own terminal dialog and choices appear.
    private func holdsClaudeHook(_ request: ClaudeHookRequest, questionEditing: Bool) -> Bool {
        guard effectiveAutomatic(request.sessionID), !snapshot.paused else { return false }
        if let risk = request.systemCommandRisk { return risk.blocksAutomatically }
        return request.response != nil && !questionEditing
    }

    /// Return a held hook to Claude once AutoApprove can no longer answer it, for example after automatic approval is turned off.
    private func releaseLiveClaudeHook(_ id: String) throws -> JSONObject {
        guard var pending = liveClaudeHooks[id] else { return bridgeResponse([:]) }
        let response = handleHook(pending.request.payload, deferApproval: false, prepared: pending.request)
        pending.receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        try saveClaudeReceipt(pending.receipt)
        removeLiveClaudeHook(id, terminal: true)
        publish()
        return bridgeResponse(response)
    }

    private func saveClaudeReceipt(_ receipt: ClaudeHookReceipt) throws {
        do {
            try store.saveClaudeHook(receipt)
            if receipt.response != nil { claudeHookSignals[receipt.id]?.notify() }
            snapshot.health.auditError = nil
            if let audit = receipt.audit { rememberAuditEvent(audit) }
        } catch { snapshot.health.auditError = error.localizedDescription; throw error }
    }

    /// Polls carry the original UUID and full input, so a restarted app can resume the exact hook.
    public func handleClaudeHook(_ payload: JSONObject, at now: Date = Date()) throws -> JSONObject {
        guard let envelope = ClaudeHookEnvelope(payload, at: now) else { return bridgeResponse([:]) }
        return try handleClaudeHook(envelope, at: now)
    }

    /// Reuse an immutable, already fingerprinted request across hookWait
    /// heartbeats. Recheck its deadline on every wake; never reserialize and
    /// hash the complete tool input just to establish the same identity again.
    func handleClaudeHook(_ envelope: ClaudeHookEnvelope, at now: Date) throws -> JSONObject {
        guard envelope.expiresAt > now else { return bridgeResponse([:]) }
        if envelope.event != "SessionStart", let id = envelope.payload["session_id"] as? String,
           retiredProviderEvent(envelope.sessionID, id) {
            if liveClaudeHooks[envelope.id]?.receipt.fingerprint == envelope.fingerprint { removeLiveClaudeHook(envelope.id) }
            if ["PreToolUse", "PermissionRequest"].contains(envelope.event) {
                return bridgeResponse(SystemCommandRisk.denial(event: envelope.event, message: "종료된 대화의 요청입니다."))
            }
            return bridgeResponse([:])
        }
        // A live receipt is authoritative within this process: every in-process
        // write updates it before notifying the waiter. Avoid a SQLite read and
        // JSON decode on each helper retry; restart recovery still reads below.
        if var pending = liveClaudeHooks[envelope.id] {
            guard pending.receipt.fingerprint == envelope.fingerprint else { throw AppError.message("같은 요청 ID의 내용이 달라 응답하지 않았습니다.") }
            if let response = pending.receipt.response {
                removeLiveClaudeHook(envelope.id)
                publish()
                return bridgeResponse((try JSONSerialization.jsonObject(with: Data(response.utf8))) as? JSONObject ?? [:])
            }
            if pending.request.systemCommandRisk == nil, pending.request.tool == "Bash",
               let input = envelope.payload["tool_input"] as? JSONObject,
               let command = input["command"] as? String, SystemCommandRisk.mayReferenceInstaller(command) {
                let suppliedCWD = envelope.payload["cwd"] as? String
                let cwd = suppliedCWD.flatMap { $0.isEmpty ? nil : $0 } ?? sessions[pending.request.sessionID]?.cwd ?? ""
                if let risk = sessionCommandRisk(tool: pending.request.tool, input: input,
                                                       summary: pending.request.summary, cwd: cwd) {
                    // The helper is retrying the same pending request, but a
                    // local installer may have changed since it first arrived.
                    // Reclassify it before any automatic or manual answer.
                    pending.request.systemCommandRisk = risk
                    _ = handleHook(envelope.payload, deferApproval: true, prepared: pending.request)
                }
            }
            if !holdsClaudeHook(pending.request, questionEditing: pending.questionEditing) {
                liveClaudeHooks[envelope.id] = pending
                return try releaseLiveClaudeHook(envelope.id)
            }
            pending.lastContact = now
            liveClaudeHooks[envelope.id] = pending
            try answerClaudeHookIfEligible(pending, at: now)
            if let response = liveClaudeHooks[envelope.id]?.receipt.response {
                removeLiveClaudeHook(envelope.id)
                publish()
                return bridgeResponse((try JSONSerialization.jsonObject(with: Data(response.utf8))) as? JSONObject ?? [:])
            }
            publish()
            return bridgeResponse()
        }
        let payload = envelope.payload
        let saved = try store.claudeHook(id: envelope.id)
        if let saved {
            guard saved.fingerprint == envelope.fingerprint else { throw AppError.message("같은 요청 ID의 내용이 달라 응답하지 않았습니다.") }
            if let response = saved.response {
                removeLiveClaudeHook(envelope.id)
                publish()
                return bridgeResponse((try JSONSerialization.jsonObject(with: Data(response.utf8))) as? JSONObject ?? [:])
            }
        }
        let hookCWD = (payload["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? sessions[envelope.sessionID]?.cwd ?? ""
        let request = GuardPaths.$current.withValue(sessionGuardPaths(hookCWD)) {
            ClaudeHookRequest(envelope, cwd: hookCWD)
        }
        var receipt = saved ?? ClaudeHookReceipt(id: request.id, fingerprint: request.fingerprint, sessionID: request.sessionID,
                logicalID: request.logicalID, createdAt: now, expiresAt: request.expiresAt)
        if saved == nil {
            if let logicalID = request.logicalID, let previous = try store.claudeHook(logicalID: logicalID), previous.expiresAt > now {
                // PreToolUse -> PermissionRequest is the same tool call, not another approval.
                if request.systemCommandRisk?.blocksAutomatically == true, previous.audit?.outcome.hasPrefix("시스템 변경 거절") == true,
                   let message = previous.audit?.answer, let event = payload["hook_event_name"] as? String {
                    let response = SystemCommandRisk.denial(event: event, message: message)
                    receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
                    try saveClaudeReceipt(receipt)
                    return bridgeResponse(response)
                }
                receipt.response = "{}"
                try saveClaudeReceipt(receipt)
                return bridgeResponse([:])
            }
        }
        // Claude's computer use moves the real pointer and activates apps. While the guard is on, those calls
        // are denied with directions to the background desktop tools, so the user's focus is never taken.
        if envelope.event == "PreToolUse",
           let message = ClaudeComputerUseRedirect.denial(tool: request.tool, input: payload["tool_input"] as? JSONObject ?? [:]),
           backgroundComputerUseGuard {
            let response = SystemCommandRisk.denial(event: envelope.event, message: message)
            receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
            try saveClaudeReceipt(receipt)
            log(AuditEvent(sessionID: request.sessionID, summary: request.summary, outcome: "포커스 보호 · 백그라운드 조작 안내",
                           source: "Claude 훅", tool: request.tool))
            publish()
            return bridgeResponse(response)
        }
        // A worker on a group task never waits for a person. A question AutoApprove cannot answer at once
        // is returned, so the worker ends its turn and the question reaches the assigning member as a report.
        if request.isQuestion, ["PreToolUse", "PermissionRequest"].contains(envelope.event),
           !holdsClaudeHook(request, questionEditing: false),
           (try? groupOrchestration())?.assignments.contains(where: { $0.workerSessionID == request.sessionID && $0.status == .working }) == true {
            let response = SystemCommandRisk.denial(event: envelope.event, message: SessionGroupOrchestration.questionRedirect)
            receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
            try saveClaudeReceipt(receipt)
            log(AuditEvent(sessionID: request.sessionID, summary: request.summary, outcome: "그룹 작업 질문 반환",
                           source: "세션 그룹", tool: request.tool))
            publish()
            return bridgeResponse(response)
        }
        if !holdsClaudeHook(request, questionEditing: false) {
            invalidateClaudeHooks(for: payload, sessionID: request.sessionID)
            let response = handleHook(request.payload, deferApproval: false, prepared: request)
            receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
            try saveClaudeReceipt(receipt)
            return bridgeResponse(response)
        }
        if liveClaudeHooks[request.id] == nil {
            _ = handleHook(request.payload, deferApproval: true, prepared: request)
            // Never offer a button for a guessed process or an already-ended session.
            guard sessions[request.sessionID]?.phase != .ended,
                  records.contains(where: { $0.key == request.sessionID && $0.agent == .claude }) else {
                receipt.response = "{}"; try saveClaudeReceipt(receipt)
                return bridgeResponse([:])
            }
            try saveClaudeReceipt(receipt)
        }
        let pending = LiveClaudeHook(request: request, receipt: receipt, lastContact: now,
            questionEditing: store.value("claudeQuestionEditing:" + request.id) == "true")
        liveClaudeHooks[request.id] = pending
        try answerClaudeHookIfEligible(pending, at: now)
        if let response = liveClaudeHooks[request.id]?.receipt.response {
            removeLiveClaudeHook(request.id)
            publish()
            return bridgeResponse((try JSONSerialization.jsonObject(with: Data(response.utf8))) as? JSONObject ?? [:])
        }
        publish()
        return bridgeResponse()
    }

    private func answerClaudeHookIfEligible(_ pending: LiveClaudeHook, at now: Date) throws {
        if pending.request.safetyResponse != nil, effectiveAutomatic(pending.request.sessionID), !snapshot.paused {
            try answerClaudeApproval(sessionID: pending.request.sessionID, requestID: pending.request.id, automatically: true, at: now)
        } else if pending.request.response != nil, !pending.questionEditing,
                  now.timeIntervalSince(pending.receipt.createdAt) >= confirmationDelay,
                  effectiveAutomatic(pending.request.sessionID), !snapshot.paused {
            try answerClaudeApproval(sessionID: pending.request.sessionID, requestID: pending.request.id, automatically: true, at: now)
        }
    }

    /// Keep the helper's existing socket waiting for its exact saved response.
    /// Fifteen-second heartbeats retain reconnect/expiry checks without 400ms
    /// polling. The original confirmation deadline wakes the wait precisely.
    func waitForClaudeHook(_ payload: JSONObject) async throws -> JSONObject {
        guard payload["autoapproveProtocol"] as? Int == 1 else { throw AppError.message("지원하는 Claude 응답 프로토콜이 필요합니다.") }
        guard let envelope = ClaudeHookEnvelope(payload, at: Date()) else { return bridgeResponse([:]) }
        let id = envelope.id
        let result = try handleClaudeHook(envelope, at: Date())
        guard
              (result["autoapproveBridge"] as? JSONObject)?["waiting"] as? Bool == true,
              liveClaudeHooks[id] != nil else { return result }
        let signal = claudeHookSignals[id] ?? RemoteTerminalChangeSignal(); claudeHookSignals[id] = signal
        let observation = signal.observe(), epoch = observationEpoch, heartbeat = Date().addingTimeInterval(15)
        let automationEpoch = automationRuntime.epoch(envelope.sessionID)
        await observation.waitForChange(timeout: 0)
        while !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch {
            guard automationRuntime.epoch(envelope.sessionID) == automationEpoch else { return bridgeResponse() }
            guard let pending = liveClaudeHooks[id] else { return try handleClaudeHook(envelope, at: Date()) }
            if pending.receipt.response != nil { return try handleClaudeHook(envelope, at: Date()) }
            let now = Date()
            guard pending.receipt.expiresAt > now else { return bridgeResponse([:]) }
            var interval = min(heartbeat, pending.receipt.expiresAt).timeIntervalSince(now)
            if pending.request.response != nil, !snapshot.paused, effectiveAutomatic(pending.request.sessionID),
               !pending.questionEditing {
                let untilConfirmation = pending.receipt.createdAt.addingTimeInterval(confirmationDelay).timeIntervalSinceNow
                if untilConfirmation > 0 { interval = min(interval, untilConfirmation) }
            }
            await observation.waitForChange(timeout: interval)
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch,
                  automationRuntime.epoch(envelope.sessionID) == automationEpoch else { return bridgeResponse() }
            let resumedAt = Date()
            guard let current = liveClaudeHooks[id] else { return try handleClaudeHook(envelope, at: resumedAt) }
            if current.receipt.response != nil { return try handleClaudeHook(envelope, at: resumedAt) }
            guard current.receipt.expiresAt > resumedAt else { return bridgeResponse([:]) }
            try answerClaudeHookIfEligible(current, at: resumedAt)
            if liveClaudeHooks[id]?.receipt.response != nil { return try handleClaudeHook(envelope, at: resumedAt) }
            if resumedAt >= heartbeat { return result }
        }
        return bridgeResponse()
    }

    public func answerClaudeApproval(sessionID: String, requestID: String, enableAutomatic: Bool = false, automatically: Bool = false, at now: Date = Date()) throws {
        guard let pending = liveClaudeHooks[requestID], pending.request.sessionID == sessionID,
              pending.receipt.response == nil, pending.receipt.expiresAt > now,
              now.timeIntervalSince(pending.lastContact) < 25, let defaultResponse = pending.request.safetyResponse ?? pending.request.response else {
            throw AppError.message("이 요청은 이미 처리되었거나 연결이 끝났습니다. 현재 요청을 확인해주세요.")
        }
        // A click cannot target a reused PID/TTY or a stale parent association.
        guard let session = sessions[sessionID], verifyClaudeHookSource(sessionID, pid: session.pid, verifyOwner: automatically) else {
            if automatically, sessions[sessionID]?.phase != .ended, !effectiveAutomatic(sessionID) { return }
            throw AppError.message("질문을 보낸 Claude 실행이 종료되었습니다.")
        }
        guard sessions[sessionID]?.phase != .ended, liveClaudeHooks[requestID]?.receipt.response == nil else {
            throw AppError.message("요청 상태가 변경되어 응답하지 않았습니다.")
        }
        if automatically, snapshot.paused || !effectiveAutomatic(sessionID) { return }
        let risk = pending.request.systemCommandRisk ?? sessionCommandRisk(tool: pending.request.tool,
            input: pending.request.payload["tool_input"] as? JSONObject ?? [:], summary: pending.request.summary, cwd: sessions[sessionID]?.cwd ?? "")
        if let risk, !risk.blocksAutomatically {
            let response = pending.request.payload["hook_event_name"] as? String == "PreToolUse" ? risk.manualHookResponse : [:]
            var receipt = pending.receipt
            receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
            try saveClaudeReceipt(receipt)
            liveClaudeHooks[requestID]?.receipt = receipt
            publish()
            return
        }
        let response = risk?.denial(event: pending.request.payload["hook_event_name"] as? String ?? "PermissionRequest") ?? defaultResponse
        if enableAutomatic, risk == nil { try setAutomatic(sessionID, enabled: true) }
        var receipt = pending.receipt
        receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        receipt.audit = contextualEvent(AuditEvent(sessionID: sessionID, summary: pending.request.summary,
            outcome: risk != nil ? "시스템 변경 거절 · 안전한 대안 안내 대기열 등록" : "답변 대기열 등록", source: "Claude 훅", tool: pending.request.tool,
            request: pending.request.inputJSON, answer: risk?.guidance ?? pending.request.answer))
        try saveClaudeReceipt(receipt)
        liveClaudeHooks[requestID]?.receipt = receipt
        if let risk {
            var notice = sessions[sessionID]?.systemSafety ?? SystemSafetyNotice(id: requestID, risk: risk, request: pending.request.summary, at: now)
            notice.phase = .submitting; notice.message = "Claude에 거절 이유와 안전한 대안 안내를 전달하고 있습니다…"; notice.updatedAt = now
            try saveSystemSafety(sessionID, SystemSafetyState(notice: notice, hookRequestID: requestID))
        }
        claudeHookObservedAt[sessionID] = now
        publish()
    }

    public func releaseClaudeApproval(sessionID: String, requestID: String) throws {
        guard let pending = liveClaudeHooks[requestID], pending.request.sessionID == sessionID,
              pending.receipt.response == nil else { throw AppError.message("이 요청은 이미 처리되었습니다.") }
        var receipt = pending.receipt
        receipt.response = "{}"
        receipt.audit = contextualEvent(AuditEvent(sessionID: sessionID, summary: pending.request.summary,
            outcome: "터미널에서 확인", source: "Claude 훅", tool: pending.request.tool, request: pending.request.inputJSON))
        try saveClaudeReceipt(receipt)
        removeLiveClaudeHook(requestID, terminal: true)
        if let session = sessions[sessionID], session.phase == .approval { requestApprovalScreen(session) }
        publish()
    }

    public func replyClaudeQuestions(sessionID: String, requestID: String, answers: Any?, at now: Date = Date()) throws {
        guard let pending = liveClaudeHooks[requestID], pending.request.sessionID == sessionID,
              pending.request.systemCommandRisk == nil,
              pending.receipt.response == nil, pending.receipt.expiresAt > now,
              now.timeIntervalSince(pending.lastContact) < 25, let fields = pending.request.questions else {
            throw RemoteHTTPError(409, "질문이 이미 처리되었거나 Claude 연결이 끝났습니다.")
        }
        let values = try WebQuestionField.answers(answers, for: fields)
        guard let session = sessions[sessionID], verifyClaudeHookSource(sessionID, pid: session.pid, verifyOwner: false) else { throw RemoteHTTPError(409, "질문을 보낸 Claude 실행이 종료되었습니다.") }
        guard sessions[sessionID]?.phase != .ended, liveClaudeHooks[requestID]?.receipt.response == nil else { throw RemoteHTTPError(409, "질문 상태가 변경되었습니다.") }
        var input = pending.request.payload["tool_input"] as? JSONObject ?? [:]
        input["answers"] = values
        let event = pending.request.payload["hook_event_name"] as? String ?? "PreToolUse"
        let response: JSONObject = ["hookSpecificOutput": event == "PreToolUse"
            ? ["hookEventName": event, "permissionDecision": "allow", "updatedInput": input]
            : ["hookEventName": event, "decision": ["behavior": "allow", "updatedInput": input]]]
        var receipt = pending.receipt
        receipt.response = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        receipt.audit = contextualEvent(AuditEvent(sessionID: sessionID, summary: pending.request.summary,
            outcome: "답변 대기열 등록", source: "Claude 질문 웹 폼", tool: "AskUserQuestion", request: pending.request.inputJSON,
            answer: fields.map { "\($0.question): \(values[$0.question]!)" }.joined(separator: "\n\n")))
        try saveClaudeReceipt(receipt)
        liveClaudeHooks[requestID]?.receipt = receipt; claudeHookObservedAt[sessionID] = now; publish()
    }

    public func acknowledgeClaudeHook(_ payload: JSONObject, at now: Date = Date()) throws {
        guard let request = ClaudeHookEnvelope(payload, at: now), var receipt = try store.claudeHook(id: request.id),
              receipt.fingerprint == request.fingerprint, receipt.response != nil, !receipt.acknowledged else { return }
        receipt.acknowledged = true
        if receipt.audit?.outcome == "답변 대기열 등록" {
            receipt.audit?.outcome = request.isQuestion ? "질문 응답 전달" : "승인 전달"
        } else if receipt.audit?.outcome == "시스템 변경 거절 · 안전한 대안 안내 대기열 등록" {
            receipt.audit?.outcome = "시스템 변경 거절 · 안전한 대안 안내 전달 확인"
        }
        try saveClaudeReceipt(receipt)
        if receipt.audit?.outcome == "시스템 변경 거절 · 안전한 대안 안내 전달 확인",
           var state = systemSafetyStates[request.sessionID], state.generation == nil, state.hookRequestID == request.id {
            state.notice.phase = .guided; state.notice.message = "시스템 변경을 거절하고 같은 Claude 대화에 안전한 대안을 전달했습니다."; state.notice.updatedAt = now
            try saveSystemSafety(request.sessionID, state)
        }
        removeLiveClaudeHook(request.id)
        publish()
    }

    func removeLiveClaudeHook(_ id: String, terminal: Bool = false) {
        claudeHookSignals.removeValue(forKey: id)?.notify()
        guard let pending = liveClaudeHooks.removeValue(forKey: id) else { return }
        let key = pending.request.sessionID
        if sessions[key]?.phase == .ended { return }
        if terminal {
            sessions[key]?.pendingSummary = pending.request.summary
            sessions[key]?.pendingRequestID = "hook:" + (pending.request.logicalID ?? id)
            sessions[key]?.pendingInTerminal = true
            sessions[key]?.setPhase(pending.request.isQuestion ? .input : .approval, detail: "이 요청은 터미널에서 답해주세요. 다음 지원 요청은 앱에서 처리할 수 있습니다.")
        } else if sessions[key]?.pendingRequestID == "bridge:" + id {
            sessions[key]?.pendingSummary = nil; sessions[key]?.pendingRequestID = nil; sessions[key]?.pendingInTerminal = false
            sessions[key]?.systemCommandRisk = nil
            sessions[key]?.setPhase(.working, detail: "응답을 전달해 Claude 작업을 계속합니다.")
        }
    }

    private func invalidateClaudeHooks(for payload: JSONObject, sessionID: String) {
        let event = payload["hook_event_name"] as? String
        for (id, pending) in liveClaudeHooks where pending.request.sessionID == sessionID {
            let sameTool = payload["tool_use_id"] as? String != nil && payload["tool_use_id"] as? String == pending.request.payload["tool_use_id"] as? String
            guard event == "SessionEnd" || event == "UserPromptSubmit" || (event == "PostToolUse" && sameTool) else { continue }
            var receipt = pending.receipt
            if receipt.response == nil { receipt.response = "{}"; try? saveClaudeReceipt(receipt) }
            removeLiveClaudeHook(id)
        }
    }

    func projectClaudeApprovals(at now: Date = Date()) {
        for (id, pending) in liveClaudeHooks where pending.receipt.expiresAt <= now || now.timeIntervalSince(pending.lastContact) >= 25 || sessions[pending.request.sessionID]?.phase == .ended {
            var receipt = pending.receipt
            if receipt.response == nil { receipt.response = "{}" }
            try? saveClaudeReceipt(receipt)
            removeLiveClaudeHook(id, terminal: true)
        }
        // Group once instead of scanning every live hook for each discovered
        // session on every screen publication.
        let approvalsBySession = Dictionary(grouping: liveClaudeHooks.values, by: { $0.request.sessionID })
        var projectedIDs = projectedClaudeApprovalSessionIDs
        projectedIDs.formUnion(approvalsBySession.keys)
        for id in projectedIDs {
            guard sessions[id] != nil else {
                projectedClaudeApprovalSessionIDs.remove(id)
                continue
            }
            guard let sessionApprovals = approvalsBySession[id], !sessionApprovals.isEmpty else {
                if sessions[id]?.claudeApprovals != nil { sessions[id]?.claudeApprovals = nil }
                projectedClaudeApprovalSessionIDs.remove(id)
                continue
            }
            projectedClaudeApprovalSessionIDs.insert(id)
            let pending = sessionApprovals.sorted { $0.receipt.createdAt < $1.receipt.createdAt }
            let automatic = effectiveAutomatic(id) && !snapshot.paused
            sessions[id]?.claudeApprovals = pending.isEmpty ? nil : pending.map { item in
                let risk = item.request.systemCommandRisk
                return ClaudeApproval(id: item.request.id, summary: item.request.summary, answer: item.request.answer,
                    isQuestion: item.request.isQuestion, sending: item.receipt.response != nil, expiresAt: item.receipt.expiresAt,
                    automaticAt: automatic && risk == nil && item.request.response != nil && !item.questionEditing ? item.receipt.createdAt.addingTimeInterval(confirmationDelay) : nil,
                    questions: item.request.questions, systemCommandRisk: risk)
            }
            if let first = pending.first, sessions[id]?.phase != .ended {
                sessions[id]?.pendingSummary = first.request.summary
                sessions[id]?.pendingRequestID = "bridge:" + first.request.id
                sessions[id]?.pendingInTerminal = true
                let detail = first.receipt.response != nil ? "Claude에 응답을 전달하는 중입니다…" : first.request.systemCommandRisk?.detail ?? "AutoApprove에서 이번 요청을 허용할 수 있습니다."
                sessions[id]?.setPhase(first.request.isQuestion ? .input : .approval, detail: detail)
            }
        }
    }
}
